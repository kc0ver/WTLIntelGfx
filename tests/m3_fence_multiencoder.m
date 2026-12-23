// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M3: multi-encoder command buffer order with MTLFence between blit/render/compute.

#import "include/nx_test_device.h"
#include <string.h>

static NSString *const nx_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct VOut { float4 pos [[position]]; float2 uv [[user(locn0)]]; };\n"
     "vertex VOut vs(uint vid [[vertex_id]], constant float4 &uv [[buffer(0)]]) {\n"
     "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
     "    VOut o; o.pos = float4(p, 0.0, 1.0); o.uv = uv.xy; return o;\n"
     "}\n"
     "fragment float4 fs(VOut in [[stage_in]], texture2d<float> image [[texture(0)]],\n"
     "                   sampler smp [[sampler(0)]]) {\n"
     "    return image.sample(smp, in.uv);\n"
     "}\n"
     "kernel void addOne(device uint *in [[buffer(0)]], device uint *out [[buffer(1)]],\n"
     "                   uint id [[thread_position_in_grid]]) {\n"
     "    out[id] = in[id] + 1u;\n"
     "}\n";

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> device = nx_test_device();
        if (!device)
            return 2;
        enum { W = 32, H = 16, COUNT = W * H };
        NSError *error = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:nx_source options:nil error:&error];
        if (!lib) {
            fprintf(stderr, "m3_fence_multiencoder: library: %s\n",
                    error.localizedDescription.UTF8String ?: "");
            return 1;
        }
        MTLRenderPipelineDescriptor *pdesc = [MTLRenderPipelineDescriptor new];
        pdesc.vertexFunction = [lib newFunctionWithName:@"vs"];
        pdesc.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pdesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> renderPs = [device newRenderPipelineStateWithDescriptor:pdesc error:&error];
        id<MTLFunction> kernel = [lib newFunctionWithName:@"addOne"];
        id<MTLComputePipelineState> computePs = kernel
            ? [device newComputePipelineStateWithFunction:kernel error:&error] : nil;
        if (!renderPs || !computePs) {
            fprintf(stderr, "m3_fence_multiencoder: pipeline: %s\n",
                    error.localizedDescription.UTF8String ?: "");
            return 1;
        }

        const uint32_t texels[4] = { 0xffff0000, 0xffff0000, 0xffff0000, 0xffff0000 };
        id<MTLBuffer> upload = [device newBufferWithBytes:texels length:sizeof(texels)
                                                 options:MTLResourceStorageModeShared];
        id<MTLBuffer> pixels = [device newBufferWithLength:COUNT * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> result = [device newBufferWithLength:COUNT * 4 options:MTLResourceStorageModeShared];
        MTLTextureDescriptor *texDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                      width:2 height:2 mipmapped:NO];
        texDesc.storageMode = MTLStorageModeShared;
        texDesc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> image = [device newTextureWithDescriptor:texDesc];
        MTLTextureDescriptor *targetDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                             width:W height:H mipmapped:NO];
        targetDesc.storageMode = MTLStorageModeShared;
        targetDesc.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [device newTextureWithDescriptor:targetDesc];
        id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLFence> f1 = [device newFence];
        id<MTLFence> f2 = [device newFence];
        id<MTLFence> f3 = [device newFence];
        id<MTLFence> f4 = [device newFence];
        if (!upload || !pixels || !result || !image || !target || !sampler || !queue ||
            !f1 || !f2 || !f3 || !f4) {
            fprintf(stderr, "m3_fence_multiencoder: resource or fence creation failed\n");
            return 1;
        }
        f1.label = @"upload";
        const BOOL fencesValid = f1.device == device && [f1.label isEqualToString:@"upload"] &&
                                 f2.device == device && f4.device == device;
        memset(result.contents, 0xEE, result.length);

        id<MTLCommandBuffer> cb = [queue commandBuffer];
        __block BOOL completed = NO;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> _) { completed = YES; }];

        // 1. Blit: fill result, upload texture.
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit fillBuffer:result range:NSMakeRange(0, result.length) value:0xEE];
        [blit copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:8 sourceBytesPerImage:0
                  sourceSize:MTLSizeMake(2, 2, 1) toTexture:image destinationSlice:0
           destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit updateFence:f1];
        [blit endEncoding];

        // 2. Render: sample uploaded texture, signal f2.
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> render = [cb renderCommandEncoderWithDescriptor:pass];
        [render waitForFence:f1 beforeStages:MTLRenderStageFragment];
        [render setRenderPipelineState:renderPs];
        float uv[4] = { 0.25f, 0.25f, 0, 0 };
        [render setVertexBytes:uv length:sizeof(uv) atIndex:0];
        [render setFragmentTexture:image atIndex:0];
        [render setFragmentSamplerState:sampler atIndex:0];
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [render updateFence:f2 afterStages:MTLRenderStageFragment];
        [render endEncoding];

        // 3. Blit: read target back into a buffer, signal f3.
        blit = [cb blitCommandEncoder];
        [blit waitForFence:f2];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(W, H, 1) toBuffer:pixels destinationOffset:0
        destinationBytesPerRow:W * 4 destinationBytesPerImage:0];
        [blit updateFence:f3];
        [blit endEncoding];

        // 4. Compute: add 1 to every rendered pixel, signal f4.
        id<MTLComputeCommandEncoder> comp = [cb computeCommandEncoder];
        [comp waitForFence:f3];
        [comp setComputePipelineState:computePs];
        [comp setBuffer:pixels offset:0 atIndex:0];
        [comp setBuffer:result offset:0 atIndex:1];
        [comp dispatchThreads:MTLSizeMake(COUNT, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [comp updateFence:f4];
        [comp endEncoding];

        // 5. Blit: wait for compute and declare result synchronized.
        blit = [cb blitCommandEncoder];
        [blit waitForFence:f4];
        [blit synchronizeResource:result];
        [blit endEncoding];

        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m3_fence_multiencoder: command buffer: %s\n",
                    cb.error.localizedDescription.UTF8String ?: "");
            return 1;
        }

        const uint32_t *px = pixels.contents;
        const uint32_t *out = result.contents;
        unsigned pixelWrong = 0, computeWrong = 0;
        for (unsigned i = 0; i < COUNT; i++) {
            if (px[i] != 0xff0000ffu) pixelWrong++;
            if (out[i] != 0xff000100u) computeWrong++;
        }
        const BOOL ok = fencesValid && completed && !pixelWrong && !computeWrong;
        printf("m3_fence_multiencoder: %s (pixels %u wrong, compute %u wrong, fences %s, handler %s)\n",
               ok ? "PASS" : "FAIL", pixelWrong, computeWrong,
               fencesValid ? "valid" : "invalid", completed ? "called" : "missing");
        return ok ? 0 : 1;
    }
}
