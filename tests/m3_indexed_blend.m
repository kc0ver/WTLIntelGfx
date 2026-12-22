// SPDX-License-Identifier: BSD-2-Clause
#import "include/nx_test_device.h"

static NSString *const nx_source =
    @"#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct Input { float3 position [[attribute(0)]]; };\n"
    "vertex float4 vs(Input in [[stage_in]], uint id [[vertex_id]], uint instance [[instance_id]],\n"
    "                 constant uint &expectedInstance [[buffer(1)]]) {\n"
    "    return id == uint(in.position.z) && instance == expectedInstance\n"
    "         ? float4(in.position.xy, 0, 1) : float4(5, 5, 0, 1);\n"
    "}\n"
    "fragment float4 fs() { return float4(1, 0, 0, 0.5); }\n";

static id<MTLRenderPipelineState> nx_pipeline(id<MTLDevice> device, id<MTLLibrary> library,
                                              BOOL constantBlend, NSError **error)
{
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [library newFunctionWithName:@"vs"];
    desc.fragmentFunction = [library newFunctionWithName:@"fs"];
    MTLVertexDescriptor *vertex = [MTLVertexDescriptor vertexDescriptor];
    vertex.attributes[0].format = MTLVertexFormatFloat3;
    vertex.layouts[0].stride = 3 * sizeof(float);
    desc.vertexDescriptor = vertex;
    MTLRenderPipelineColorAttachmentDescriptor *color = desc.colorAttachments[0];
    color.pixelFormat = MTLPixelFormatRGBA8Unorm;
    color.blendingEnabled = YES;
    color.sourceRGBBlendFactor = constantBlend ? MTLBlendFactorBlendColor : MTLBlendFactorSourceAlpha;
    color.destinationRGBBlendFactor = constantBlend ? MTLBlendFactorOneMinusBlendColor : MTLBlendFactorOneMinusSourceAlpha;
    color.sourceAlphaBlendFactor = MTLBlendFactorOne;
    color.destinationAlphaBlendFactor = MTLBlendFactorZero;
    if (constantBlend)
        color.writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen;
    return [device newRenderPipelineStateWithDescriptor:desc error:error];
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> device = nx_test_device();
        if (!device)
            return 2;
        NSError *error = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:nx_source options:nil error:&error];
        id<MTLRenderPipelineState> alpha = lib ? nx_pipeline(device, lib, NO, &error) : nil;
        id<MTLRenderPipelineState> constant = alpha ? nx_pipeline(device, lib, YES, &error) : nil;
        if (!constant) {
            fprintf(stderr, "m3_indexed_blend: pipeline: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }
        const float vertices[][3] = {{5,5,0}, {5,5,1}, {-1,-1,2}, {3,-1,3}, {-1,3,4}};
        const uint16_t indices16[] = {UINT16_MAX, 1, 3, 2};
        const uint32_t indices32[] = {UINT32_MAX, 5, 3, 4};
        id<MTLBuffer> vb = [device newBufferWithBytes:vertices length:sizeof(vertices) options:0];
        id<MTLBuffer> ib16 = [device newBufferWithBytes:indices16 length:sizeof(indices16) options:0];
        id<MTLBuffer> ib32 = [device newBufferWithBytes:indices32 length:sizeof(indices32) options:0];
        MTLTextureDescriptor *texDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                           width:24 height:8 mipmapped:NO];
        texDesc.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [device newTextureWithDescriptor:texDesc];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!vb || !ib16 || !ib32 || !target || !queue)
            return 1;
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
        [enc setVertexBuffer:vb offset:0 atIndex:0];
        const uint32_t first = 2, second = 5;
        [enc setVertexBytes:&first length:sizeof(first) atIndex:1];
        [enc setViewport:(MTLViewport){0, 0, 8, 8, 0, 1}];
        [enc setRenderPipelineState:alpha];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16
                       indexBuffer:ib16 indexBufferOffset:2 instanceCount:1 baseVertex:1 baseInstance:first];
        [enc setVertexBytes:&second length:sizeof(second) atIndex:1];
        [enc setViewport:(MTLViewport){8, 0, 8, 8, 0, 1}];
        [enc setRenderPipelineState:constant];
        [enc setBlendColorRed:0.25f green:0.25f blue:0.25f alpha:0.25f];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt32
                       indexBuffer:ib32 indexBufferOffset:4 instanceCount:1 baseVertex:-1 baseInstance:second];
        [enc setBlendColorRed:0 green:0 blue:0 alpha:0];
        const uint32_t third = 7;
        [enc setVertexBytes:&third length:sizeof(third) atIndex:1];
        [enc setViewport:(MTLViewport){16, 0, 8, 8, 0, 1}];
        [enc setRenderPipelineState:alpha];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:2 vertexCount:3 instanceCount:1 baseInstance:third];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m3_indexed_blend: draw: %s\n", cb.error.localizedDescription.UTF8String);
            return 1;
        }
        uint8_t pixels[8][24][4];
        [target getBytes:pixels bytesPerRow:sizeof(pixels[0]) fromRegion:MTLRegionMake2D(0, 0, 24, 8) mipmapLevel:0];
        const int expected[2][4] = {{128,0,128,128}, {64,0,255,255}};
        unsigned wrong = 0;
        for (unsigned y = 0; y < 8; y++) {
            for (unsigned x = 0; x < 24; x++) {
                uint8_t *p = pixels[y][x];
                const int *e = expected[x >= 8 && x < 16];
                if (abs(p[0]-e[0]) > 1 || p[1] != e[1] || abs(p[2]-e[2]) > 1 || abs(p[3]-e[3]) > 1) {
                    if (!wrong)
                        fprintf(stderr, "m3_indexed_blend: pixel (%u,%u): %u %u %u %u\n", x, y, p[0], p[1], p[2], p[3]);
                    wrong++;
                }
            }
        }
        uint8_t before[4];
        memcpy(before, pixels[0][0], sizeof(before));
        cb = [queue commandBuffer];
        enc = [cb renderCommandEncoderWithDescriptor:pass];
        [enc setRenderPipelineState:alpha];
        [enc setVertexBuffer:vb offset:0 atIndex:0];
        [enc setVertexBytes:&first length:sizeof(first) atIndex:1];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16
                       indexBuffer:ib16 indexBufferOffset:4];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        uint8_t after[4];
        [target getBytes:after bytesPerRow:sizeof(after) fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
        BOOL rejected = cb.status == MTLCommandBufferStatusError &&
            [cb.error.localizedDescription containsString:@"index buffer"] && !memcmp(before, after, sizeof(before));
        printf("m3_indexed_blend: %s (%u of 192 pixels wrong, out-of-range indices %s)\n",
               !wrong && rejected ? "PASS" : "FAIL", wrong, rejected ? "rejected" : "not rejected");
        return wrong || !rejected;
    }
}
