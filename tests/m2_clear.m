// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M2 用例：render encoder 全屏 clear，读回 IOSurface 检查纯红（BGRA8）。
//
//   NX_TEST_PLUGIN=<path/NXMTLDriver> NX_LOG=info tests/m2_clear
//
// 另覆盖自有 BO 的 RGBA8 clear + getBytes 读回。

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static id<MTLDevice> load_plugin_device(void)
{
    const char *plugin = getenv("NX_TEST_PLUGIN");
    if (!plugin)
        plugin = getenv("NM_TEST_PLUGIN");
    if (!plugin) {
        NSArray<id<MTLDevice>> *all = MTLCopyAllDevices();
        for (id<MTLDevice> d in all)
            if ([d.name isEqualToString:@"Intel Arc 130T (NativeXe)"])
                return d;
        return nil;
    }
    if (!dlopen(plugin, RTLD_NOW | RTLD_LOCAL)) {
        printf("dlopen: %s\n", dlerror());
        return nil;
    }
    Class cls = NSClassFromString(@"NXDevice");
    if (!cls) {
        printf("NXDevice class not found in %s\n", plugin);
        return nil;
    }
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel"));
    if (!svc) {
        printf("no NMXAccel service (is the XeGfx kernel stack loaded?)\n");
        return nil;
    }
    id dev = ((id (*)(id, SEL, mach_port_t))objc_msgSend)([cls alloc],
        NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
    IOObjectRelease(svc);
    return dev;
}

static IOSurfaceRef create_bgra_surface(size_t w, size_t h)
{
    CFMutableDictionaryRef props = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    int32_t iw = (int32_t)w, ih = (int32_t)h, pf = 'BGRA';
    size_t bpr = w * 4;
    CFDictionarySetValue(props, kIOSurfaceWidth, CFNumberCreate(NULL, kCFNumberSInt32Type, &iw));
    CFDictionarySetValue(props, kIOSurfaceHeight, CFNumberCreate(NULL, kCFNumberSInt32Type, &ih));
    CFDictionarySetValue(props, kIOSurfaceBytesPerRow, CFNumberCreate(NULL, kCFNumberSInt64Type, &bpr));
    CFDictionarySetValue(props, kIOSurfacePixelFormat, CFNumberCreate(NULL, kCFNumberSInt32Type, &pf));
    IOSurfaceRef surf = IOSurfaceCreate(props);
    CFRelease(props);
    return surf;
}

static int run_iosurface_clear(id<MTLDevice> dev)
{
    const size_t W = 64, H = 64;
    IOSurfaceRef surf = create_bgra_surface(W, H);
    if (!surf) {
        printf("  IOSurfaceCreate failed\n");
        return 1;
    }
    memset(IOSurfaceGetBaseAddress(surf), 0, IOSurfaceGetAllocSize(surf));

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:W height:H mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> tex = ((id (*)(id, SEL, MTLTextureDescriptor *, IOSurfaceRef, NSUInteger))objc_msgSend)(
        dev, @selector(newTextureWithDescriptor:iosurface:plane:), td, surf, 0);
    printf("  iosurface texture: %s\n", tex ? "OK" : "nil");
    if (!tex) {
        CFRelease(surf);
        return 1;
    }

    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture = tex;
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);

    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
    printf("  render encoder: %s\n", enc ? "OK" : "nil");
    if (!enc) {
        CFRelease(surf);
        return 1;
    }
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    printf("  command buffer status %ld%s%s\n", (long)cb.status,
           cb.error ? " error " : "", cb.error ? cb.error.localizedDescription.UTF8String : "");

    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
    const size_t bpr = IOSurfaceGetBytesPerRow(surf);
    __sync_synchronize();
    size_t bad = 0;
    uint32_t first = 0;
    for (size_t y = 0; y < H; y++) {
        const uint32_t *row = (const uint32_t *)(base + y * bpr);
        for (size_t x = 0; x < W; x++) {
            uint32_t v = row[x];
            if (x == 0 && y == 0)
                first = v;
            if (v != 0xFFFF0000u)   /* little-endian BGRA8 bytes {B=0, G=0, R=255, A=255} */
                bad++;
        }
    }
    printf("  iosurface clear: first=0x%08x, %zu of %zu pixels wrong\n",
           first, bad, W * H);
    CFRelease(surf);
    return (bad == 0 && cb.status == MTLCommandBufferStatusCompleted) ? 0 : 1;
}

static int run_own_bo_clear(id<MTLDevice> dev)
{
    const size_t W = 64, H = 64;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:W height:H mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    printf("  own texture: %s\n", tex ? "OK" : "nil");
    if (!tex)
        return 1;

    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
    rpd.colorAttachments[0].texture = tex;
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 1.0, 0.0, 1.0);

    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
    if (!enc)
        return 1;
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    printf("  command buffer status %ld%s%s\n", (long)cb.status,
           cb.error ? " error " : "", cb.error ? cb.error.localizedDescription.UTF8String : "");

    uint32_t pixels[64 * 64];
    memset(pixels, 0, sizeof(pixels));
    [tex getBytes:pixels bytesPerRow:W * 4
       fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    size_t bad = 0;
    for (size_t i = 0; i < W * H; i++)
        if (pixels[i] != 0xFF00FF00u)   /* RGBA8: R=0 G=255 B=0 A=255 */
            bad++;
    printf("  own texture clear: first=0x%08x, %zu of %zu pixels wrong\n",
           pixels[0], bad, W * H);
    return (bad == 0 && cb.status == MTLCommandBufferStatusCompleted) ? 0 : 1;
}

int main(void)
{
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        id<MTLDevice> dev = load_plugin_device();
        if (!dev) {
            printf("m2_clear: FAIL (no device)\n");
            return 2;
        }
        printf("using %s\n", dev.name.UTF8String);
        int rc = 0;
        printf("-- iosurface BGRA8 clear --\n");
        rc |= run_iosurface_clear(dev);
        printf("-- own BO RGBA8 clear --\n");
        rc |= run_own_bo_clear(dev);
        printf("m2_clear: %s\n", rc == 0 ? "PASS" : "FAIL");
        return rc;
    }
}
