// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M2 用例：64x64 clear 黑 + 绿色三角形，验证恰好 512 个绿色像素。
//
// 三角形顶点（framebuffer 像素坐标，Metal 左上原点）：(0,0), (64,0), (0,16)。
// 面积 64*16/2 = 512；斜边不与任何像素中心相交，按 top-left 规则计数稳定为 512。
//
//   NX_TEST_PLUGIN=<path/NXMTLDriver> NX_LOG=info tests/m2_triangle

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static NSString *const kSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct VOut { float4 pos [[position]]; };\n"
     "vertex VOut tri_vs(uint vid [[vertex_id]]) {\n"
     "    float2 p;\n"
     "    if (vid == 1) p = float2(1.0, 1.0);\n"
     "    else if (vid == 2) p = float2(-1.0, 0.5);\n"
     "    else p = float2(-1.0, 1.0);\n"
     "    VOut o;\n"
     "    o.pos = float4(p, 0.0, 1.0);\n"
     "    return o;\n"
     "}\n"
     "fragment float4 green_fs() {\n"
     "    return float4(0.0, 1.0, 0.0, 1.0);\n"
     "}\n";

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

int main(void)
{
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        id<MTLDevice> dev = load_plugin_device();
        if (!dev) {
            printf("m2_triangle: FAIL (no device)\n");
            return 2;
        }
        printf("using %s\n", dev.name.UTF8String);

        const NSUInteger W = 64, H = 64;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:nil error:&err];
        printf("  library: %s\n", lib ? "OK" : (err ? err.localizedDescription.UTF8String : "nil"));
        if (!lib)
            return 1;
        id<MTLFunction> vs = [lib newFunctionWithName:@"tri_vs"];
        id<MTLFunction> fs = [lib newFunctionWithName:@"green_fs"];
        if (!vs || !fs) {
            printf("  functions missing (vs=%s fs=%s)\n", vs ? "OK" : "nil", fs ? "OK" : "nil");
            return 1;
        }

        MTLRenderPipelineDescriptor *pdesc = [MTLRenderPipelineDescriptor new];
        pdesc.vertexFunction = vs;
        pdesc.fragmentFunction = fs;
        pdesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pdesc error:&err];
        printf("  render pipeline: %s\n", ps ? "OK" : (err ? err.localizedDescription.UTF8String : "nil"));
        if (!ps)
            return 1;

        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
        if (!tex) {
            printf("  texture: nil\n");
            return 1;
        }

        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = tex;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);

        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
        printf("  render encoder: %s\n", enc ? "OK" : "nil");
        if (!enc)
            return 1;
        [enc setRenderPipelineState:ps];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:1];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        printf("  command buffer status %ld%s%s\n", (long)cb.status,
               cb.error ? " error " : "", cb.error ? cb.error.localizedDescription.UTF8String : "");

        uint32_t pixels[64 * 64];
        memset(pixels, 0, sizeof(pixels));
        [tex getBytes:pixels bytesPerRow:W * 4
           fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];

        size_t green = 0, black = 0, other = 0;
        for (size_t i = 0; i < W * H; i++) {
            if (pixels[i] == 0xFF00FF00u)
                green++;
            else if (pixels[i] == 0xFF000000u)
                black++;
            else
                other++;
        }
        printf("  pixels: green=%zu black=%zu other=%zu first=0x%08x\n",
               green, black, other, pixels[0]);
        int ok = green == 512 && green + black == W * H &&
                 cb.status == MTLCommandBufferStatusCompleted;
        printf("m2_triangle: %s\n", ok ? "PASS" : "FAIL");
        return ok ? 0 : 1;
    }
}
