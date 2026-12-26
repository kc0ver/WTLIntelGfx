// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 (P2.2b) — multi-encoder batch-scoped lazy snapshot dirty-tile correctness test.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

@interface NSObject (NXTestInit)
- (instancetype)initWithAcceleratorPort:(mach_port_t)port;
@end

static int check_px(const uint32_t *px, uint32_t stride, uint32_t x, uint32_t y,
                    uint32_t want, const char *label)
{
    uint32_t got = px[y * stride + x];
    if (got != want) {
        fprintf(stderr, "FAIL [%s] (%u,%u): got=0x%08x want=0x%08x\n", label, x, y, got, want);
        return 1;
    }
    return 0;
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
        id<MTLCommandQueue> q = [dev newCommandQueue];

        static NSString *const src =
            @"#include <metal_stdlib>\n"
             "using namespace metal;\n"
             "struct O { float4 p [[position]]; };\n"
             "vertex O vs(uint v [[vertex_id]]) {\n"
             "  float2 p = float2((v==1)?3.0:-1.0, (v==2)?3.0:-1.0);\n"
             "  O o; o.p = float4(p,0,1); return o;\n"
             "}\n"
             "fragment float4 fs_copy(O i [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
             "  return t.read(uint2(i.p.xy));\n"
             "}\n"
             "fragment float4 fs_red(O i [[stage_in]]) { return float4(1,0,0,1); }\n"
             "fragment float4 fs_green(O i [[stage_in]]) { return float4(0,1,0,1); }\n"
             "fragment float4 fs_blue(O i [[stage_in]]) { return float4(0,0,1,1); }\n"
             "fragment float4 fs_read_shift(O i [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
             "  uint2 c = uint2(i.p.xy);\n"
             "  return t.read(uint2(c.x > 0 ? c.x : 0, c.y));\n"
             "}\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) { fprintf(stderr, "lib fail: %s\n", err.localizedDescription.UTF8String); return 1; }

        auto make_ps = [&](NSString *fn) -> id<MTLRenderPipelineState> {
            MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [lib newFunctionWithName:@"vs"];
            d.fragmentFunction = [lib newFunctionWithName:fn];
            d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            NSError *e = nil;
            id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&e];
            if (!p) fprintf(stderr, "ps %s fail: %s\n", fn.UTF8String, e.localizedDescription.UTF8String);
            return p;
        };
        id<MTLRenderPipelineState> pRed = make_ps(@"fs_red");
        id<MTLRenderPipelineState> pGreen = make_ps(@"fs_green");
        id<MTLRenderPipelineState> pBlue = make_ps(@"fs_blue");
        id<MTLRenderPipelineState> pRead = make_ps(@"fs_read_shift");
        if (!pRed || !pGreen || !pBlue || !pRead) return 1;

        const uint32_t W = 512, H = 128;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> rt = [dev newTextureWithDescriptor:td];

        /* Encoder 0: clear black, draw red left [0..64], green right [448..512], self-read left (syncs snapshot).
         * Encoder 1: load, draw blue middle [224..288] (NO reads_target -> must still dirty batch snapshot!).
         * Encoder 2: load, self-read middle [224..288] -> must see blue (NOT stale black!) into [224..288]
         *            AND self-read left [0..64] -> must still see red, right [448..512] -> green. */
        id<MTLCommandBuffer> cb = [q commandBuffer];
        {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = rt;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
            id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
            [en setRenderPipelineState:pRed];
            [en setScissorRect:(MTLScissorRect){0, 0, 64, H}];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en setRenderPipelineState:pGreen];
            [en setScissorRect:(MTLScissorRect){448, 0, 64, H}];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en setRenderPipelineState:pRead];
            [en setFragmentTexture:rt atIndex:0];
            [en setScissorRect:(MTLScissorRect){0, 0, 64, H}];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en endEncoding];
        }
        {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = rt;
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
            [en setRenderPipelineState:pBlue];
            [en setScissorRect:(MTLScissorRect){224, 0, 64, H}];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en endEncoding];
        }
        {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = rt;
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
            [en setRenderPipelineState:pRead];
            [en setFragmentTexture:rt atIndex:0];
            /* Disjoint rects: left (clean!), middle (dirty blue!), right (clean green!) */
            [en setScissorRect:(MTLScissorRect){0, 0, 64, H}];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en setScissorRect:(MTLScissorRect){224, 0, 64, H}];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en setScissorRect:(MTLScissorRect){448, 0, 64, H}];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en endEncoding];
        }
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m4_batch_snap: status=%ld err=%s\n", (long)cb.status,
                    cb.error ? cb.error.localizedDescription.UTF8String : "nil");
            return 1;
        }

        uint32_t buf[W * H]{};
        [rt getBytes:buf bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        int fails = 0;
        fails += check_px(buf, W, 32, 64, 0xffff0000u, "left red");
        fails += check_px(buf, W, 128, 64, 0xff000000u, "gap black");
        fails += check_px(buf, W, 256, 64, 0xff0000ffu, "mid blue");
        fails += check_px(buf, W, 480, 64, 0xff00ff00u, "right green");
        if (fails) {
            fprintf(stderr, "m4_batch_snap: FAIL (%d)\n", fails);
            return 1;
        }
        puts("m4_batch_snap: PASS");
        return 0;
    }
}
