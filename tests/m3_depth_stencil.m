// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M3: depth test/write/clear, depth bounds and stencil test/write/clear.

#import "include/nx_test_device.h"
#include <string.h>

static NSString *const nx_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct VOut { float4 pos [[position]]; float4 color [[user(locn0)]]; };\n"
     "vertex VOut vs(uint vid [[vertex_id]], constant float4 &depth [[buffer(0)]],\n"
     "               constant float4 &color [[buffer(1)]]) {\n"
     "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
     "    VOut o; o.pos = float4(p, depth.x, 1.0); o.color = color; return o;\n"
     "}\n"
     "fragment float4 fs(VOut in [[stage_in]]) { return in.color; }\n";

enum { W = 32, H = 16 };

static id<MTLTexture> nx_make_tex(id<MTLDevice> device, MTLPixelFormat format,
                                  MTLTextureUsage usage)
{
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                    width:W height:H mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = usage;
    return [device newTextureWithDescriptor:desc];
}

static id<MTLRenderPipelineState> nx_make_pipeline(id<MTLDevice> device, id<MTLLibrary> lib,
                                                   MTLPixelFormat depthFmt,
                                                   MTLPixelFormat stencilFmt, NSError **error)
{
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [lib newFunctionWithName:@"vs"];
    desc.fragmentFunction = [lib newFunctionWithName:@"fs"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    desc.depthAttachmentPixelFormat = depthFmt;
    desc.stencilAttachmentPixelFormat = stencilFmt;
    return [device newRenderPipelineStateWithDescriptor:desc error:error];
}

static id<MTLDepthStencilState> nx_make_ds(id<MTLDevice> device, MTLCompareFunction compare,
                                           BOOL write)
{
    MTLDepthStencilDescriptor *desc = [MTLDepthStencilDescriptor new];
    desc.depthCompareFunction = compare;
    desc.depthWriteEnabled = write;
    return [device newDepthStencilStateWithDescriptor:desc];
}

static id<MTLDepthStencilState> nx_make_stencil(id<MTLDevice> device,
                                                MTLCompareFunction compare,
                                                MTLStencilOperation passOp,
                                                uint32_t readMask, uint32_t writeMask)
{
    MTLDepthStencilDescriptor *desc = [MTLDepthStencilDescriptor new];
    desc.depthCompareFunction = MTLCompareFunctionAlways;
    desc.depthWriteEnabled = NO;
    MTLStencilDescriptor *s = [MTLStencilDescriptor new];
    s.stencilCompareFunction = compare;
    s.stencilFailureOperation = MTLStencilOperationKeep;
    s.depthFailureOperation = MTLStencilOperationKeep;
    s.depthStencilPassOperation = passOp;
    s.readMask = readMask;
    s.writeMask = writeMask;
    desc.frontFaceStencil = s;
    desc.backFaceStencil = s;
    return [device newDepthStencilStateWithDescriptor:desc];
}

static void nx_draw(id<MTLRenderCommandEncoder> enc, id<MTLRenderPipelineState> pso,
                    id<MTLDepthStencilState> ds, uint32_t ref, float z,
                    float r, float g, float b, float a)
{
    [enc setRenderPipelineState:pso];
    [enc setDepthStencilState:ds];
    [enc setStencilReferenceValue:ref];
    float depth[4] = { z, 0, 0, 0 };
    float color[4] = { r, g, b, a };
    [enc setVertexBytes:depth length:sizeof(depth) atIndex:0];
    [enc setVertexBytes:color length:sizeof(color) atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

static MTLRenderPassDescriptor *nx_pass(id<MTLTexture> color, MTLLoadAction colorLoad,
                                        id<MTLTexture> depth, MTLLoadAction depthLoad,
                                        double clearDepth, id<MTLTexture> stencil,
                                        MTLLoadAction stencilLoad, uint32_t clearStencil)
{
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = color;
    pass.colorAttachments[0].loadAction = colorLoad;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (depth) {
        pass.depthAttachment.texture = depth;
        pass.depthAttachment.loadAction = depthLoad;
        pass.depthAttachment.clearDepth = clearDepth;
        pass.depthAttachment.storeAction = MTLStoreActionStore;
    }
    if (stencil) {
        pass.stencilAttachment.texture = stencil;
        pass.stencilAttachment.loadAction = stencilLoad;
        pass.stencilAttachment.clearStencil = clearStencil;
        pass.stencilAttachment.storeAction = MTLStoreActionStore;
    }
    return pass;
}

static unsigned nx_wrong(id<MTLTexture> target, uint8_t r, uint8_t g, uint8_t b, uint8_t a)
{
    uint8_t pixels[H][W][4] = {};
    [target getBytes:pixels bytesPerRow:sizeof(pixels[0])
          fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    const uint8_t expected[4] = { r, g, b, a };
    unsigned wrong = 0;
    for (unsigned y = 0; y < H; y++) {
        for (unsigned x = 0; x < W; x++) {
            if (memcmp(pixels[y][x], expected, 4) != 0) {
                if (wrong == 0) {
                    fprintf(stderr, "pixel (%u,%u): expected %u %u %u %u, got %u %u %u %u\n",
                            x, y, r, g, b, a, pixels[y][x][0], pixels[y][x][1],
                            pixels[y][x][2], pixels[y][x][3]);
                }
                wrong++;
            }
        }
    }
    return wrong;
}

static BOOL nx_commit(id<MTLCommandBuffer> commands)
{
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.status == MTLCommandBufferStatusCompleted)
        return YES;
    fprintf(stderr, "command buffer status %lu (%s)\n", commands.status,
            commands.error.localizedDescription.UTF8String ?: "");
    return NO;
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> device = nx_test_device();
        if (!device)
            return 2;
        NSError *error = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:nx_source options:nil error:&error];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLRenderPipelineState> depthPipeline = lib
            ? nx_make_pipeline(device, lib, MTLPixelFormatDepth32Float, MTLPixelFormatInvalid, &error)
            : nil;
        id<MTLRenderPipelineState> noDepthPipeline = lib
            ? nx_make_pipeline(device, lib, MTLPixelFormatInvalid, MTLPixelFormatInvalid, &error)
            : nil;
        id<MTLRenderPipelineState> dsPipeline = lib
            ? nx_make_pipeline(device, lib, MTLPixelFormatDepth32Float_Stencil8,
                               MTLPixelFormatDepth32Float_Stencil8, &error)
            : nil;
        id<MTLTexture> color = nx_make_tex(device, MTLPixelFormatRGBA8Unorm, MTLTextureUsageRenderTarget);
        id<MTLTexture> depth = nx_make_tex(device, MTLPixelFormatDepth32Float, MTLTextureUsageRenderTarget);
        id<MTLTexture> ds = nx_make_tex(device, MTLPixelFormatDepth32Float_Stencil8, MTLTextureUsageRenderTarget);
        id<MTLTexture> stencilOnly = nx_make_tex(device, MTLPixelFormatStencil8, MTLTextureUsageRenderTarget);
        id<MTLRenderPipelineState> sepPipeline = lib
            ? nx_make_pipeline(device, lib, MTLPixelFormatDepth32Float, MTLPixelFormatStencil8, &error)
            : nil;
        if (!depthPipeline || !noDepthPipeline || !dsPipeline || !sepPipeline || !color || !depth ||
            !ds || !stencilOnly || !queue) {
            fprintf(stderr, "m3_depth_stencil: setup failed: %s\n",
                    error.localizedDescription.UTF8String ?: "");
            return 1;
        }

        id<MTLDepthStencilState> lessWrite = nx_make_ds(device, MTLCompareFunctionLess, YES);
        id<MTLDepthStencilState> equalNoWrite = nx_make_ds(device, MTLCompareFunctionEqual, NO);
        unsigned failures = 0;
        unsigned depthWrong = 0;

        // Pass 1: clear depth 1.0; 0.5 red, 0.25 green pass; 0.75 yellow fails.
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = nx_pass(color, MTLLoadActionClear, depth,
                                                    MTLLoadActionClear, 1.0, nil,
                                                    MTLLoadActionDontCare, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            nx_draw(enc, depthPipeline, lessWrite, 0, 0.5f, 1, 0, 0, 1);
            nx_draw(enc, depthPipeline, lessWrite, 0, 0.25f, 0, 1, 0, 1);
            nx_draw(enc, depthPipeline, lessWrite, 0, 0.75f, 1, 1, 0, 1);
            [enc endEncoding];
            if (!nx_commit(cb)) return 1;
            unsigned wrong = nx_wrong(color, 0, 255, 0, 255);
            printf("depth order: %u wrong\n", wrong);
            depthWrong += wrong;
        }
        // Pass 2: clear depth 0.75; 0.5 red passes, writes 0.5; 0.9 green fails.
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = nx_pass(color, MTLLoadActionClear, depth,
                                                    MTLLoadActionClear, 0.75, nil,
                                                    MTLLoadActionDontCare, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            nx_draw(enc, depthPipeline, lessWrite, 0, 0.5f, 1, 0, 0, 1);
            nx_draw(enc, depthPipeline, lessWrite, 0, 0.9f, 0, 1, 0, 1);
            [enc endEncoding];
            if (!nx_commit(cb)) return 1;
            unsigned wrong = nx_wrong(color, 255, 0, 0, 255);
            printf("depth clear value: %u wrong\n", wrong);
            depthWrong += wrong;
        }
        // Pass 3: load color/depth; Equal + no depth write draws blue at stored 0.5.
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = nx_pass(color, MTLLoadActionLoad, depth,
                                                    MTLLoadActionLoad, 1.0, nil,
                                                    MTLLoadActionDontCare, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            nx_draw(enc, depthPipeline, equalNoWrite, 0, 0.5f, 0, 0, 1, 1);
            [enc endEncoding];
            if (!nx_commit(cb)) return 1;
            unsigned wrong = nx_wrong(color, 0, 0, 255, 255);
            printf("depth load/equal: %u wrong\n", wrong);
            depthWrong += wrong;
        }
        // Pass 4: depth bounds [0.6, 0.9] reject stored depth 0.5; disabling bounds accepts it.
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = nx_pass(color, MTLLoadActionLoad, depth,
                                                    MTLLoadActionLoad, 1.0, nil,
                                                    MTLLoadActionDontCare, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            [enc setDepthTestMinBound:0.6f maxBound:0.9f];
            nx_draw(enc, depthPipeline, equalNoWrite, 0, 0.5f, 1, 1, 0, 1);
            [enc setDepthTestMinBound:0.0f maxBound:1.0f];
            nx_draw(enc, depthPipeline, equalNoWrite, 0, 0.5f, 0, 1, 0, 1);
            [enc endEncoding];
            if (!nx_commit(cb)) return 1;
            unsigned wrong = nx_wrong(color, 0, 255, 0, 255);
            printf("depth bounds: %u wrong\n", wrong);
            depthWrong += wrong;
        }

        unsigned stencilWrong = 0;
        // Pass S1: clear depth 1.0, stencil 5; Equal 5 passes and stays 5; Replace writes ref 2.
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = nx_pass(color, MTLLoadActionClear, ds,
                                                    MTLLoadActionClear, 1.0, ds,
                                                    MTLLoadActionClear, 5);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            id<MTLDepthStencilState> keep5 = nx_make_stencil(device, MTLCompareFunctionEqual,
                                                             MTLStencilOperationKeep, 0xff, 0xff);
            id<MTLDepthStencilState> equal0 = nx_make_stencil(device, MTLCompareFunctionEqual,
                                                              MTLStencilOperationReplace, 0xff, 0xff);
            id<MTLDepthStencilState> replace = nx_make_stencil(device, MTLCompareFunctionAlways,
                                                               MTLStencilOperationReplace, 0xff, 0xff);
            nx_draw(enc, dsPipeline, keep5, 5, 0.5f, 1, 0, 0, 1);
            nx_draw(enc, dsPipeline, equal0, 0, 0.5f, 0, 1, 0, 1); // fails: stencil is 5
            nx_draw(enc, dsPipeline, replace, 2, 0.7f, 0, 0, 1, 1); // passes: writes stencil 2
            [enc endEncoding];
            if (!nx_commit(cb)) return 1;
            unsigned wrong = nx_wrong(color, 0, 0, 255, 255);
            printf("stencil clear5/replace2: %u wrong\n", wrong);
            stencilWrong += wrong;
        }
        // Pass S2: stencil still 2 -> Equal 2 passes green; Equal 5 fails.
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = nx_pass(color, MTLLoadActionLoad, ds,
                                                    MTLLoadActionLoad, 1.0, ds,
                                                    MTLLoadActionLoad, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            id<MTLDepthStencilState> keep2 = nx_make_stencil(device, MTLCompareFunctionEqual,
                                                             MTLStencilOperationKeep, 0xff, 0xff);
            id<MTLDepthStencilState> equal5 = nx_make_stencil(device, MTLCompareFunctionEqual,
                                                              MTLStencilOperationKeep, 0xff, 0xff);
            nx_draw(enc, dsPipeline, equal5, 5, 0.5f, 1, 1, 0, 1);
            nx_draw(enc, dsPipeline, keep2, 2, 0.5f, 0, 1, 0, 1);
            [enc endEncoding];
            if (!nx_commit(cb)) return 1;
            unsigned wrong = nx_wrong(color, 0, 255, 0, 255);
            printf("stencil stored value: %u wrong\n", wrong);
            stencilWrong += wrong;
        }

        // Pass T1: separate Depth32Float + Stencil8 attachments, stencil clear 3, equal-3 draw.
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = nx_pass(color, MTLLoadActionLoad, depth,
                                                    MTLLoadActionLoad, 1.0, stencilOnly,
                                                    MTLLoadActionClear, 3);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            id<MTLDepthStencilState> keep3 = nx_make_stencil(device, MTLCompareFunctionEqual,
                                                             MTLStencilOperationKeep, 0xff, 0xff);
            nx_draw(enc, sepPipeline, keep3, 3, 0.5f, 1, 0, 1, 1);
            [enc endEncoding];
            if (!nx_commit(cb)) return 1;
            unsigned wrong = nx_wrong(color, 255, 0, 255, 255);
            printf("separate stencil8: %u wrong\n", wrong);
            stencilWrong += wrong;
        }
        // Pass D2: color Load + depth Clear 0.9; 0.95 fails and the loaded color stays magenta.
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = nx_pass(color, MTLLoadActionLoad, depth,
                                                    MTLLoadActionClear, 0.9, nil,
                                                    MTLLoadActionDontCare, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            nx_draw(enc, depthPipeline, lessWrite, 0, 0.95f, 0, 1, 0, 1);
            [enc endEncoding];
            if (!nx_commit(cb)) return 1;
            unsigned wrong = nx_wrong(color, 255, 0, 255, 255);
            printf("depth clear with color load: %u wrong\n", wrong);
            depthWrong += wrong;
        }
        // Pass D3: depth was cleared to 0.9 -> 0.7 red passes.
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = nx_pass(color, MTLLoadActionLoad, depth,
                                                    MTLLoadActionLoad, 1.0, nil,
                                                    MTLLoadActionDontCare, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            nx_draw(enc, depthPipeline, lessWrite, 0, 0.7f, 1, 0, 0, 1);
            [enc endEncoding];
            if (!nx_commit(cb)) return 1;
            unsigned wrong = nx_wrong(color, 255, 0, 0, 255);
            printf("depth clear 0.9 stored: %u wrong\n", wrong);
            depthWrong += wrong;
        }

        // Pass E: pipeline without depth format must be rejected and preserve the target.
        {
            uint8_t before[4];
            [color getBytes:before bytesPerRow:sizeof(before)
                 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = nx_pass(color, MTLLoadActionLoad, depth,
                                                    MTLLoadActionLoad, 1.0, nil,
                                                    MTLLoadActionDontCare, 0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            nx_draw(enc, noDepthPipeline, lessWrite, 0, 0.1f, 1, 0, 1, 1);
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            uint8_t after[4];
            [color getBytes:after bytesPerRow:sizeof(after)
                 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
            BOOL rejected = cb.status == MTLCommandBufferStatusError &&
                !memcmp(before, after, sizeof(before)) &&
                [cb.error.localizedDescription containsString:@"depth/stencil"];
            printf("mismatched pipeline: %s\n", rejected ? "rejected" : "not rejected");
            if (!rejected)
                failures++;
        }

        failures += depthWrong + stencilWrong;
        printf("m3_depth_stencil: %s (depth %u wrong, stencil %u wrong, %u failures)\n",
               failures ? "FAIL" : "PASS", depthWrong, stencilWrong, failures);
        return failures ? 1 : 0;
    }
}
