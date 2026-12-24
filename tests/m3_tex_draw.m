// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M3: draw a sampled triangle into an offscreen texture and compare every pixel.

#import "include/nx_test_device.h"
#include <stddef.h>

static NSString *const nx_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct In { float2 pos [[attribute(0)]]; float2 uv [[attribute(2)]]; float4 tint [[attribute(3)]]; };\n"
     "struct Out { float4 pos [[position]]; float2 uv [[user(locn0)]]; float4 tint [[user(locn1)]]; };\n"
     "vertex Out tex_vs(In in [[stage_in]]) { return { float4(in.pos, 0.0, 1.0), in.uv, in.tint }; }\n"
     "fragment float4 tex_fs(Out in [[stage_in]], texture2d<float> image [[texture(0)]],\n"
     "                       sampler sampling [[sampler(0)]]) { return image.sample(sampling, in.uv) * in.tint; }\n"
     "fragment float4 feedback_fs(Out in [[stage_in]], texture2d<float> image [[texture(0)]]) {\n"
     "    float4 pixel = image.read(uint2(in.pos.xy));\n"
     "    return float4(pixel.rgb * 0.5f, pixel.a);\n"
     "}\n";

typedef struct nx_test_vertex {
    float x, y, u, v;
    uint8_t tint[4];
} nx_test_vertex;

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
        vertex.attributes[2].offset = offsetof(nx_test_vertex, u);
        vertex.attributes[3].format = MTLVertexFormatUChar4Normalized;
        vertex.attributes[3].offset = offsetof(nx_test_vertex, tint);
        vertex.attributes[0].bufferIndex = 1;
        vertex.attributes[2].bufferIndex = 1;
        vertex.attributes[3].bufferIndex = 1;
        vertex.layouts[1].stride = sizeof(nx_test_vertex);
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
        const NSUInteger textureOffset = 256;
        id<MTLBuffer> samples = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        id<MTLTexture> image = [samples newTextureWithDescriptor:sampleDesc offset:textureOffset
                                                     bytesPerRow:64];
        if ([samples newTextureWithDescriptor:sampleDesc offset:textureOffset + 1 bytesPerRow:64]) {
            fprintf(stderr, "linear view accepted an unaligned offset\n");
            return 1;
        }
        [image replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0
                   withBytes:texels bytesPerRow:2 * sizeof(uint32_t)];
        if (!image || *(const uint32_t *)((const uint8_t *)samples.contents + textureOffset) != texels[0]) {
            fprintf(stderr, "texture upload did not update the backing buffer\n");
            return 1;
        }

        MTLSamplerDescriptor *samplerDesc = [MTLSamplerDescriptor new];
        id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:samplerDesc];

        // Skip one vertex via the buffer offset and another via vertexStart.
        const nx_test_vertex vertices[] = {
            {0, 0, 0, 0, {0}}, {0, 0, 0, 0, {0}},
            {-1, 1, 0, 0, {128, 252, 64, 255}},
            {1, 1, 1, 0, {128, 252, 64, 255}},
            {-1, 0.5, 0, 1, {128, 252, 64, 255}},
        };
        id<MTLBuffer> buffer = [device newBufferWithBytes:vertices length:sizeof(vertices)
                                                 options:MTLResourceStorageModeShared];

        enum { width = 64, height = 64 };
        MTLTextureDescriptor *targetDesc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:width height:height mipmapped:NO];
        targetDesc.storageMode = MTLStorageModeShared;
        targetDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        const NSUInteger targetPitch = width * sizeof(uint32_t);
        const NSUInteger targetBytes = targetPitch * height;
        id<MTLBuffer> backing = [device newBufferWithLength:targetBytes + 4096
                                                  options:MTLResourceStorageModeShared];
        SEL linearView = NSSelectorFromString(@"newLinearTextureWithDescriptor:offset:bytesPerRow:bytesPerImage:");
        id<MTLTexture> (*makeView)(id, SEL, MTLTextureDescriptor *, NSUInteger, NSUInteger, NSUInteger) =
            (id<MTLTexture> (*)(id, SEL, MTLTextureDescriptor *, NSUInteger, NSUInteger, NSUInteger))objc_msgSend;
        id<MTLTexture> target = makeView(backing, linearView, targetDesc, textureOffset, targetPitch, targetBytes);
        const NSUInteger overrunOffset = (backing.length - targetBytes + targetPitch + 63) & ~(NSUInteger)63;
        if (makeView(backing, linearView, targetDesc, overrunOffset, targetPitch, targetBytes)) {
            fprintf(stderr, "linear view accepted a truncated image\n");
            return 1;
        }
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
        [encoder setVertexBuffer:buffer offset:sizeof(vertices[0]) atIndex:1];
        [encoder setFragmentTexture:image atIndex:0];
        [encoder setFragmentSamplerState:sampler atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:1 vertexCount:3];
        [encoder setVertexBuffer:nil offset:0 atIndex:1];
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
        if (memcmp(pixels, (const uint8_t *)backing.contents + textureOffset, sizeof(pixels))) {
            fprintf(stderr, "rendered texture did not update the backing buffer\n");
            return 1;
        }
        unsigned wrong = 0;
        const uint32_t tinted[] = {0xff800000, 0xff00fc00, 0xff000040, 0xff80fc40};
        for (int y = 0; y < height; y++) {
            for (int x = 0; x < width; x++) {
                uint32_t expected = x + 4 * y < 62 ? tinted[2 * (y >= 8) + (x >= 32)] : 0xff000000;
                if (pixels[y][x] != expected) {
                    if (wrong == 0)
                        fprintf(stderr, "pixel (%d,%d): expected 0x%08x, got 0x%08x\n",
                                x, y, expected, pixels[y][x]);
                    wrong++;
                }
            }
        }
        if (wrong)
            return 1;

        pipelineDesc.fragmentFunction = [library newFunctionWithName:@"feedback_fs"];
        pipeline = [device newRenderPipelineStateWithDescriptor:pipelineDesc error:&error];
        if (!pipeline) {
            fprintf(stderr, "feedback pipeline: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }
        pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
        commands = [queue commandBuffer];
        encoder = [commands renderCommandEncoderWithDescriptor:pass];
        [encoder setRenderPipelineState:pipeline];
        [encoder setVertexBuffer:buffer offset:sizeof(vertices[0]) atIndex:1];
        [encoder setFragmentTexture:target atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:1 vertexCount:3];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:1 vertexCount:3];
        [encoder endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        if (commands.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "feedback draw: %s\n", commands.error.localizedDescription.UTF8String);
            return 1;
        }
        uint32_t first = 0;
        [target getBytes:&first bytesPerRow:sizeof(first)
               fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
        if (first != 0xff200000) {
            fprintf(stderr, "feedback snapshot: expected 0xff200000, got %#010x\n", first);
            return 1;
        }
        printf("m3_tex_draw: PASS (4096 pixels correct, feedback snapshot refreshed)\n");
        return 0;
    }
}
