// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M3: draw a sampled triangle into an offscreen texture and compare every pixel.

#import "include/nx_test_device.h"

static NSString *const nx_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct In { float2 pos [[attribute(0)]]; float2 uv [[attribute(2)]]; };\n"
     "struct Out { float4 pos [[position]]; float2 uv [[user(locn0)]]; };\n"
     "vertex Out tex_vs(In in [[stage_in]]) { return { float4(in.pos, 0.0, 1.0), in.uv }; }\n"
     "fragment float4 tex_fs(Out in [[stage_in]], texture2d<float> image [[texture(0)]],\n"
     "                       sampler sampling [[sampler(0)]]) { return image.sample(sampling, in.uv); }\n";

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> device = nx_test_device();
        if (!device) {
            fprintf(stderr, "m3_tex_draw: no NativeXe device\n");
            return 2;
        }
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:nx_source options:nil error:&error];
        if (!library) {
            fprintf(stderr, "library: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }

        MTLVertexDescriptor *vertex = [MTLVertexDescriptor vertexDescriptor];
        vertex.attributes[0].format = MTLVertexFormatFloat2;
        vertex.attributes[2].format = MTLVertexFormatFloat2;
        vertex.attributes[2].offset = 2 * sizeof(float);
        vertex.layouts[0].stride = 4 * sizeof(float);
        MTLRenderPipelineDescriptor *pipelineDesc = [MTLRenderPipelineDescriptor new];
        pipelineDesc.vertexDescriptor = vertex;
        pipelineDesc.vertexFunction = [library newFunctionWithName:@"tex_vs"];
        pipelineDesc.fragmentFunction = [library newFunctionWithName:@"tex_fs"];
        pipelineDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLRenderPipelineState> pipeline = [device newRenderPipelineStateWithDescriptor:pipelineDesc error:&error];
        if (!pipeline) {
            fprintf(stderr, "pipeline: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }

        const uint32_t texels[] = {0xffff0000, 0xff00ff00, 0xff0000ff, 0xffffffff};
        MTLTextureDescriptor *sampleDesc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:2 height:2 mipmapped:NO];
        sampleDesc.storageMode = MTLStorageModeShared;
        sampleDesc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> image = [device newTextureWithDescriptor:sampleDesc];
        [image replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0
                   withBytes:texels bytesPerRow:2 * sizeof(uint32_t)];

        MTLSamplerDescriptor *samplerDesc = [MTLSamplerDescriptor new];
        id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:samplerDesc];

        // Skip one vertex via the buffer offset and another via vertexStart.
        const float vertices[][4] = {
            {0, 0, 0, 0}, {0, 0, 0, 0},
            {-1, 1, 0, 0}, {1, 1, 1, 0}, {-1, 0.5, 0, 1},
        };
        id<MTLBuffer> buffer = [device newBufferWithBytes:vertices length:sizeof(vertices)
                                                 options:MTLResourceStorageModeShared];

        enum { width = 64, height = 64 };
        MTLTextureDescriptor *targetDesc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:width height:height mipmapped:NO];
        targetDesc.storageMode = MTLStorageModeShared;
        targetDesc.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [device newTextureWithDescriptor:targetDesc];
        if (!image || !sampler || !buffer || !target) {
            fprintf(stderr, "resource creation failed\n");
            return 1;
        }

        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
        if (!encoder) {
            fprintf(stderr, "render encoder creation failed\n");
            return 1;
        }
        [encoder setRenderPipelineState:pipeline];
        [encoder setVertexBuffer:buffer offset:sizeof(vertices[0]) atIndex:0];
        [encoder setFragmentTexture:image atIndex:0];
        [encoder setFragmentSamplerState:sampler atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:1 vertexCount:3];
        [encoder setVertexBuffer:nil offset:0 atIndex:0];
        [encoder setFragmentTexture:nil atIndex:0];
        [encoder setFragmentSamplerState:nil atIndex:0];
        [encoder endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        if (commands.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "render submission: %s\n", commands.error.localizedDescription.UTF8String);
            return 1;
        }

        uint32_t pixels[height][width] = {};
        [target getBytes:pixels bytesPerRow:sizeof(pixels[0])
               fromRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0];
        unsigned wrong = 0;
        for (int y = 0; y < height; y++) {
            for (int x = 0; x < width; x++) {
                uint32_t expected = x + 4 * y < 62 ? texels[2 * (y >= 8) + (x >= 32)] : 0xff000000;
                if (pixels[y][x] != expected) {
                    if (wrong == 0)
                        fprintf(stderr, "pixel (%d,%d): expected 0x%08x, got 0x%08x\n",
                                x, y, expected, pixels[y][x]);
                    wrong++;
                }
            }
        }
        printf("m3_tex_draw: %s (%u of %d pixels wrong)\n", wrong ? "FAIL" : "PASS", wrong, width * height);
        return wrong != 0;
    }
}
