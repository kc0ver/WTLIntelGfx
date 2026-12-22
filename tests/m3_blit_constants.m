// SPDX-License-Identifier: BSD-2-Clause
// GPU draw consumes blitted inputs and its output is read back through blit.

#import "include/nx_test_device.h"
#include <string.h>

static NSString *const nx_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "vertex float4 vs(uint i [[vertex_id]], constant float4 &shift [[buffer(3)]]) {\n"
     "    float2 p = float2(i == 1 ? 1.0 : -3.0, i == 2 ? -3.0 : 1.0);\n"
     "    return float4(p + shift.xy, 0.0, 1.0);\n"
     "}\n"
     "fragment float4 fs(texture2d<float> image [[texture(0)]], sampler smp [[sampler(0)]],\n"
     "                   constant float4 &bias [[buffer(2)]], constant float4 &params [[buffer(5)]]) {\n"
     "    return image.sample(smp, params.xy) * float4(params.zw, 0.0, 1.0) + bias;\n"
     "}\n";

static BOOL nx_expect_command(id<MTLCommandBuffer> commands, MTLCommandBufferStatus expected)
{
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.status == expected)
        return YES;
    fprintf(stderr, "command buffer status %lu, expected %lu (%s)\n",
            commands.status, expected, commands.error.localizedDescription.UTF8String ?: "");
    return NO;
}

static BOOL nx_invalid_fill(id<MTLCommandQueue> queue, id<MTLBuffer> buffer)
{
    uint8_t before = ((const uint8_t *)buffer.contents)[0];
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit fillBuffer:buffer range:NSMakeRange(0, 1) value:0];
    [blit fillBuffer:buffer range:NSMakeRange(buffer.length, 1) value:0];
    [blit endEncoding];
    return nx_expect_command(commands, MTLCommandBufferStatusError) &&
           ((const uint8_t *)buffer.contents)[0] == before;
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> device = nx_test_device();
        if (!device) {
            fprintf(stderr, "m3_blit_constants: no NativeXe device\n");
            return 2;
        }
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:nx_source options:nil error:&error];
        MTLRenderPipelineDescriptor *pipelineDesc = [MTLRenderPipelineDescriptor new];
        pipelineDesc.vertexFunction = [library newFunctionWithName:@"vs"];
        pipelineDesc.fragmentFunction = [library newFunctionWithName:@"fs"];
        pipelineDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLRenderPipelineState> pipeline = library
            ? [device newRenderPipelineStateWithDescriptor:pipelineDesc error:&error] : nil;
        if (!pipeline) {
            fprintf(stderr, "constant-buffer pipeline: %s\n", error.localizedDescription.UTF8String ?: "");
            return 1;
        }

        enum { width = 64, height = 64, prefix = 16, rowBytes = width * 4, pitch = rowBytes + 16 };
        const uint32_t uploadPixels[2][4] = {
            {0xffff0000, 0xff0000ff, 0, 0}, {0xff00ff00, 0xffffffff, 0, 0},
        };
        const float uploadConstants[3][4] = {
            {0, 0, 1, 0}, {2, 0, 0, 0}, {0.75f, 0.75f, 0, 1},
        };
        id<MTLBuffer> upload = [device newBufferWithBytes:uploadPixels length:sizeof(uploadPixels)
                                                 options:MTLResourceStorageModeShared];
        id<MTLBuffer> uploads = [device newBufferWithBytes:uploadConstants length:sizeof(uploadConstants)
                                                  options:MTLResourceStorageModeShared];
        id<MTLBuffer> constants = [device newBufferWithLength:prefix + sizeof(uploadConstants)
                                                     options:MTLResourceStorageModeShared];
        id<MTLBuffer> output = [device newBufferWithLength:prefix + height * pitch + prefix
                                                  options:MTLResourceStorageModeShared];
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                       width:2 height:2 mipmapped:NO];
        desc.storageMode = MTLStorageModeShared;
        desc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> staging = [device newTextureWithDescriptor:desc];
        id<MTLTexture> image = [device newTextureWithDescriptor:desc];
        desc.width = width;
        desc.height = height;
        desc.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [device newTextureWithDescriptor:desc];
        id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        if (!upload || !uploads || !constants || !output || !staging || !image || !target || !sampler || !commands) {
            fprintf(stderr, "blit/constant resource creation failed\n");
            return 1;
        }

        const uint8_t initialValue = 0x3c;
        memset(output.contents, initialValue, output.length);
        id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoderWithDescriptor:[MTLBlitPassDescriptor new]];
        if (!blit)
            return 1;
        [blit fillBuffer:output range:NSMakeRange(0, output.length) value:0xa5];
        [blit fillBuffer:constants range:NSMakeRange(0, prefix) value:0x5a];
        [blit copyFromBuffer:uploads sourceOffset:0 toBuffer:constants destinationOffset:prefix size:sizeof(uploadConstants)];
        [blit copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:sizeof(uploadPixels[0])
         sourceBytesPerImage:0 sourceSize:MTLSizeMake(2, 2, 1) toTexture:staging
            destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromTexture:staging toTexture:image];
        [blit endEncoding];
        if (((const uint8_t *)output.contents)[0] != initialValue) {
            fprintf(stderr, "blit executed before commit\n");
            return 1;
        }

        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        id<MTLRenderCommandEncoder> render = [commands renderCommandEncoderWithDescriptor:pass];
        if (!render)
            return 1;
        [render setRenderPipelineState:pipeline];
        [render setFragmentTexture:image atIndex:0];
        [render setFragmentSamplerState:sampler atIndex:0];
        [render setFragmentBuffer:constants offset:prefix atIndex:2];
        [render setVertexBuffer:constants offset:prefix atIndex:3];
        [render setVertexBufferOffset:prefix + sizeof(uploadConstants[0]) atIndex:3];

        float firstParams[4] = {0.25f, 0.25f, 1, 1};
        [render setFragmentBytes:firstParams length:sizeof(firstParams) atIndex:5];
        firstParams[0] = firstParams[1] = 0.75f;
        [render setViewport:(MTLViewport){0, 0, width / 2, height, 0, 1}];
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

        [render setVertexBytes:uploadConstants[1] length:sizeof(uploadConstants[1]) atIndex:3];
        [render setFragmentBuffer:constants offset:prefix atIndex:5];
        [render setFragmentBufferOffset:prefix + 2 * sizeof(uploadConstants[0]) atIndex:5];
        [render setViewport:(MTLViewport){width / 2, 0, width / 2, height, 0, 1}];
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [render endEncoding];

        blit = [commands blitCommandEncoder];
        [blit copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                    sourceSize:MTLSizeMake(width, height, 1) toBuffer:output destinationOffset:prefix
        destinationBytesPerRow:pitch destinationBytesPerImage:0];
        [blit endEncoding];
        if (!nx_expect_command(commands, MTLCommandBufferStatusCompleted))
            return 1;

        unsigned wrongPixels = 0, wrongPadding = 0;
        const uint8_t *bytes = output.contents;
        for (NSUInteger i = 0; i < output.length; i++) {
            if (i < prefix || i >= prefix + height * pitch || (i - prefix) % pitch >= rowBytes)
                wrongPadding += bytes[i] != 0xa5;
        }
        for (unsigned y = 0; y < height; y++) {
            for (unsigned x = 0; x < width; x++) {
                uint32_t pixel;
                memcpy(&pixel, bytes + prefix + y * pitch + x * sizeof(pixel), sizeof(pixel));
                const uint32_t expected = x < width / 2 ? 0xffff00ff : 0xff00ffff;
                if (pixel != expected) {
                    if (wrongPixels == 0)
                        fprintf(stderr, "pixel (%u,%u): expected 0x%08x, got 0x%08x\n", x, y, expected, pixel);
                    wrongPixels++;
                }
            }
        }
        const uint8_t *constantBytes = constants.contents;
        unsigned wrongConstants = 0;
        for (unsigned i = 0; i < prefix; i++)
            wrongConstants += constantBytes[i] != 0x5a;
        wrongConstants += memcmp(constantBytes + prefix, uploadConstants, sizeof(uploadConstants)) != 0;
        const BOOL badRangeRejected = nx_invalid_fill(queue, output);

        commands = [queue commandBuffer];
        render = [commands renderCommandEncoderWithDescriptor:pass];
        [render setRenderPipelineState:pipeline];
        [render setVertexBytes:uploadConstants[1] length:sizeof(uploadConstants[1]) atIndex:3];
        [render setFragmentBytes:uploadConstants[0] length:sizeof(float) atIndex:2];
        [render setFragmentBytes:uploadConstants[2] length:sizeof(uploadConstants[2]) atIndex:5];
        [render setFragmentTexture:image atIndex:0];
        [render setFragmentSamplerState:sampler atIndex:0];
        [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [render endEncoding];
        uint32_t retainedPixel = 0;
        const BOOL shortCommandFailed = nx_expect_command(commands, MTLCommandBufferStatusError);
        [target getBytes:&retainedPixel bytesPerRow:sizeof(retainedPixel)
               fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
        const BOOL shortConstantRejected = shortCommandFailed && retainedPixel == 0xffff00ff &&
            [commands.error.localizedDescription containsString:@"fragment constant buffer(2)"];
        const BOOL passTest = !wrongPixels && !wrongPadding && !wrongConstants &&
                              badRangeRejected && shortConstantRejected;
        printf("m3_blit_constants: %s (%u of %d pixels wrong, %u padding bytes wrong, constants %s, "
               "invalid blit range %s, short constant binding %s)\n",
               passTest ? "PASS" : "FAIL", wrongPixels, width * height, wrongPadding,
               wrongConstants ? "wrong" : "correct", badRangeRejected ? "rejected" : "accepted",
               shortConstantRejected ? "rejected" : "failed validation check");
        return passTest ? 0 : 1;
    }
}
