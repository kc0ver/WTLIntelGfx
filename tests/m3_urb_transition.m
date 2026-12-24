// SPDX-License-Identifier: BSD-2-Clause
// Alternate single-row and double-row VS URB entries across command buffers.
#import "include/nx_test_device.h"

static NSString *const nx_urb_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct Vertex { float2 p [[attribute(0)]]; float4 color [[attribute(1)]]; };\n"
     "struct Small { float4 p [[position]]; float4 a [[user(locn0)]]; float4 b [[user(locn1)]]; };\n"
     "struct Large { float4 p [[position]]; float4 a [[user(locn0)]]; float4 b [[user(locn1)]];\n"
     "  float4 c [[user(locn2)]]; float4 d [[user(locn3)]]; float4 e [[user(locn4)]]; float4 f [[user(locn5)]]; };\n"
     "vertex Small smallVS(Vertex v [[stage_in]]) { return {float4(v.p, 0, 1), v.color, v.color}; }\n"
     "fragment float4 smallFS(Small v [[stage_in]]) { return (v.a + v.b) * 0.5; }\n"
     "vertex Large largeVS(uint id [[vertex_id]], constant float4 *c [[buffer(0)]]) {\n"
     "  return {float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0, 1),\n"
     "          c[0], c[1], c[2], c[3], c[4], c[5]};\n"
     "}\n"
     "fragment float4 largeFS(Large v [[stage_in]]) { return (v.a + v.b + v.c + v.d + v.e + v.f) / 6.0; }\n";

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> device = nx_test_device();
        if (!device)
            return 2;
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:nx_urb_source options:nil error:&error];
        if (!library) {
            fprintf(stderr, "m3_urb_transition: library: %s\n", error.localizedDescription.UTF8String ?: "");
            return 2;
        }
        MTLRenderPipelineDescriptor *pipeline = [MTLRenderPipelineDescriptor new];
        pipeline.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        pipeline.vertexFunction = [library newFunctionWithName:@"largeVS"];
        pipeline.fragmentFunction = [library newFunctionWithName:@"largeFS"];
        id<MTLRenderPipelineState> large = [device newRenderPipelineStateWithDescriptor:pipeline error:&error];
        MTLVertexDescriptor *vertex = [MTLVertexDescriptor vertexDescriptor];
        vertex.attributes[0].format = MTLVertexFormatFloat2;
        vertex.attributes[0].bufferIndex = 1;
        vertex.attributes[1].format = MTLVertexFormatFloat4;
        vertex.attributes[1].offset = 2 * sizeof(float);
        vertex.attributes[1].bufferIndex = 1;
        vertex.layouts[1].stride = 6 * sizeof(float);
        pipeline.vertexDescriptor = vertex;
        pipeline.vertexFunction = [library newFunctionWithName:@"smallVS"];
        pipeline.fragmentFunction = [library newFunctionWithName:@"smallFS"];
        id<MTLRenderPipelineState> small = [device newRenderPipelineStateWithDescriptor:pipeline error:&error];

        MTLTextureDescriptor *desc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64 mipmapped:NO];
        desc.storageMode = MTLStorageModeShared;
        desc.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [device newTextureWithDescriptor:desc];
        const float vertices[][6] = {{-1, -1, 1, 0, 0, 1}, {3, -1, 1, 0, 0, 1}, {-1, 3, 1, 0, 0, 1}};
        const float green[][4] = {{0, 1, 0, 1}, {0, 1, 0, 1}, {0, 1, 0, 1}, {0, 1, 0, 1}, {0, 1, 0, 1}, {0, 1, 0, 1}};
        const uint16_t indices[] = {0, 1, 2};
        id<MTLBuffer> vb = [device newBufferWithBytes:vertices length:sizeof(vertices) options:0];
        id<MTLBuffer> ib = [device newBufferWithBytes:indices length:sizeof(indices) options:0];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!small || !large || !target || !vb || !ib || !queue) {
            fprintf(stderr, "m3_urb_transition: setup: %s\n", error.localizedDescription.UTF8String ?: "");
            return 2;
        }

        for (unsigned frame = 0; frame < 4; frame++) {
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = target;
            pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLCommandBuffer> buffer = [queue commandBuffer];
            id<MTLRenderCommandEncoder> enc = [buffer renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:small];
            [enc setVertexBuffer:vb offset:0 atIndex:1];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3
                 indexType:MTLIndexTypeUInt16 indexBuffer:ib indexBufferOffset:0];
            [enc setRenderPipelineState:large];
            [enc setVertexBytes:green length:sizeof(green) atIndex:0];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3
                 indexType:MTLIndexTypeUInt16 indexBuffer:ib indexBufferOffset:0];
            [enc endEncoding];
            [buffer commit];
            [buffer waitUntilCompleted];

            uint32_t center = 0;
            [target getBytes:&center bytesPerRow:sizeof(center)
                    fromRegion:MTLRegionMake2D(32, 32, 1, 1) mipmapLevel:0];
            if (buffer.status != MTLCommandBufferStatusCompleted || center != 0xff00ff00u) {
                fprintf(stderr, "m3_urb_transition: frame %u status %lu pixel %08x: %s\n",
                        frame, (unsigned long)buffer.status, center, buffer.error.localizedDescription.UTF8String ?: "");
                return 1;
            }
        }
        puts("m3_urb_transition: PASS (4 frames)");
        return 0;
    }
}
