// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 (P2.2b) — benchmark I915_EXEC_BLT vs 3D copyPs (t.read()) on 8086:7D51
// for WindowServer's real copy shapes (2880x1800, 2880x1578, 384x192, 128x192).

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <IOSurface/IOSurface.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <stdio.h>
#include <stdint.h>
#include <time.h>

@interface NSObject (NXTestInit)
- (instancetype)initWithAcceleratorPort:(mach_port_t)port;
@end

static uint64_t now_us(void)
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000ull;
}

int main(void)
{
    @autoreleasepool {
        const char *plugin = getenv("NX_TEST_PLUGIN");
        if (!plugin || !dlopen(plugin, RTLD_NOW | RTLD_LOCAL)) {
            fprintf(stderr, "set NX_TEST_PLUGIN\n");
            return 1;
        }
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel"));
        if (!svc) { fprintf(stderr, "no NMXAccel\n"); return 1; }
        id<MTLDevice> dev = [[NSClassFromString(@"NXDevice") alloc] initWithAcceleratorPort:svc];
        if (!dev) { fprintf(stderr, "no NXDevice\n"); return 1; }
        id<MTLCommandQueue> q = [dev newCommandQueue];

        static NSString *const srcCode =
            @"#include <metal_stdlib>\n"
             "using namespace metal;\n"
             "struct O { float4 p [[position]]; };\n"
             "vertex O vs(uint v [[vertex_id]]) {\n"
             "  float2 p = float2((v==1)?3.0:-1.0, (v==2)?3.0:-1.0);\n"
             "  O o; o.p = float4(p,0,1); return o;\n"
             "}\n"
             "fragment float4 fs(O i [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
             "  return t.read(uint2(i.p.xy));\n"
             "}\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:srcCode options:nil error:&err];
        if (!lib) { fprintf(stderr, "lib fail: %s\n", err.localizedDescription.UTF8String); return 1; }
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!ps) { fprintf(stderr, "ps fail: %s\n", err.localizedDescription.UTF8String); return 1; }

        struct Case { uint32_t w, h, n; const char *name; } cases[] = {
            { 2880, 1800, 1, "2880x1800 x1" },
            { 2880, 1800, 3, "2880x1800 x3" },
            { 2880, 1578, 1, "2880x1578 x1" },
            { 384,  192,  4, "384x192 x4" },
            { 128,  192,  4, "128x192 x4" },
        };

        for (auto &c : cases) {
            MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:c.w height:c.h mipmapped:NO];
            sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            sd.storageMode = MTLStorageModeShared; /* LINEAR */
            id<MTLTexture> lin = [dev newTextureWithDescriptor:sd];

            MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:c.w height:c.h mipmapped:NO];
            dd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            dd.storageMode = MTLStorageModePrivate; /* Tile4 */
            id<MTLTexture> t4 = [dev newTextureWithDescriptor:dd];

            /* Warmup */
            for (int w = 0; w < 3; w++) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = t4;
                rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
                [en setRenderPipelineState:ps];
                [en setFragmentTexture:lin atIndex:0];
                [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [en endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }

            const int iters = 15;
            uint64_t t_ps0 = now_us();
            for (int it = 0; it < iters; it++) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = t4;
                rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
                [en setRenderPipelineState:ps];
                [en setFragmentTexture:lin atIndex:0];
                for (uint32_t k = 0; k < c.n; k++)
                    [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [en endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
            uint64_t ps_us = (now_us() - t_ps0) / iters;

            /* BLT via NXBlitCommandEncoder (I915_EXEC_BLT) */
            for (int w = 0; w < 3; w++) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
                [bl copyFromTexture:lin sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                         sourceSize:MTLSizeMake(c.w,c.h,1) toTexture:t4 destinationSlice:0 destinationLevel:0
                  destinationOrigin:MTLOriginMake(0,0,0)];
                [bl endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
            uint64_t t_bl0 = now_us();
            for (int it = 0; it < iters; it++) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
                for (uint32_t k = 0; k < c.n; k++) {
                    [bl copyFromTexture:lin sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                             sourceSize:MTLSizeMake(c.w,c.h,1) toTexture:t4 destinationSlice:0 destinationLevel:0
                      destinationOrigin:MTLOriginMake(0,0,0)];
                }
                [bl endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
            uint64_t blt_us = (now_us() - t_bl0) / iters;

            printf("  %-14s  copyPs=%5lluus   BLT=%5lluus   (ratio BLT/PS=%.2fx)\n",
                   c.name, (unsigned long long)ps_us, (unsigned long long)blt_us,
                   ps_us ? (double)blt_us / (double)ps_us : 0.0);
        }
        return 0;
    }
}
