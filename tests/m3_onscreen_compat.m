// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M3: onscreen compatibility pieces (BGR10A2 RT, 1DArray R32Float LUT,
// function constants and Metal's inherited texture limits).

#import "include/nx_test_device.h"
#include <math.h>
#include <string.h>

static NSString *const nx_bgr_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct Out { float4 color [[color(0)]]; };\n"
     "vertex float4 vs(uint vid [[vertex_id]]) {\n"
     "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
     "    return float4(p, 0.0, 1.0);\n"
     "}\n"
     "fragment Out fs() { Out o; o.color = float4(0.0, 1.0, 0.0, 1.0); return o; }\n";

static NSString *const nx_lut_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct Out { float4 color [[color(0)]]; };\n"
     "vertex float4 vs(uint vid [[vertex_id]]) {\n"
     "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
     "    return float4(p, 0.0, 1.0);\n"
     "}\n"
     "fragment Out fs(constant float &slice [[buffer(0)]],\n"
     "                texture1d_array<float> lut [[texture(0)]],\n"
     "                sampler s [[sampler(0)]]) {\n"
     "    Out o;\n"
     "    float v = lut.sample(s, 0.5f, uint(slice)).x;\n"
     "    o.color = float4(v, v, v, 1.0);\n"
     "    return o;\n"
     "}\n"
     "fragment float4 fs_volume(texture3d<float> lut [[texture(0)]], sampler s [[sampler(0)]],\n"
     "                          float4 p [[position]]) {\n"
     "    constexpr sampler fixed(coord::normalized, address::clamp_to_edge, filter::nearest);\n"
     "    float3 pos = float3(0.25f, 0.25f, p.x < 1.0f ? 0.25f : 0.75f);\n"
     "    return float4(lut.sample(s, pos).r, lut.sample(fixed, pos).g, 0, 1);\n"
     "}\n";

static NSString *const nx_fc_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "constant uint kMode [[function_constant(0)]];\n"
     "struct Out { float4 color [[color(0)]]; };\n"
     "vertex float4 vs(uint vid [[vertex_id]]) {\n"
     "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
     "    return float4(p, 0.0, 1.0);\n"
     "}\n"
     "fragment Out fs() {\n"
     "    Out o;\n"
     "    o.color = (kMode == 1) ? float4(0.0, 1.0, 0.0, 1.0) : float4(0.0, 0.0, 1.0, 1.0);\n"
     "    return o;\n"
     "}\n";

static id<MTLTexture> nx_make_target(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h)
{
    MTLTextureDescriptor *d = [[MTLTextureDescriptor alloc] init];
    d.textureType = MTLTextureType2D;
    d.pixelFormat = fmt;
    d.width = w;
    d.height = h;
    d.depth = 1;
    d.mipmapLevelCount = 1;
    d.arrayLength = 1;
    d.sampleCount = 1;
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageRenderTarget;
    return [dev newTextureWithDescriptor:d];
}

static id<MTLRenderPipelineState> nx_make_pipeline(id<MTLDevice> dev, id<MTLFunction> vs,
                                                   id<MTLFunction> fs, MTLPixelFormat fmt,
                                                   NSError **err)
{
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = vs;
    d.fragmentFunction = fs;
    d.colorAttachments[0].pixelFormat = fmt;
    return [dev newRenderPipelineStateWithDescriptor:d error:err];
}

static bool nx_commit(id<MTLCommandBuffer> cb)
{
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "command buffer failed: %s\n",
                cb.error.localizedDescription.UTF8String ?: "unknown");
        return false;
    }
    return true;
}

static void nx_read_row(id<MTLTexture> tex, NSUInteger w, NSUInteger y, uint32_t *out)
{
    [tex getBytes:out bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, y, w, 1) mipmapLevel:0];
}

static bool nx_test_volume(id<MTLDevice> device, id<MTLCommandQueue> queue, id<MTLLibrary> library)
{
    MTLTextureDescriptor *desc = [MTLTextureDescriptor new];
    desc.textureType = MTLTextureType3D;
    desc.pixelFormat = MTLPixelFormatRGBA8Unorm;
    desc.width = 2;
    desc.height = 3;
    desc.depth = 2;
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> volume = [device newTextureWithDescriptor:desc];
    id<MTLTexture> target = nx_make_target(device, MTLPixelFormatRGBA8Unorm, 2, 1);
    NSError *err = nil;
    id<MTLRenderPipelineState> pipeline = nx_make_pipeline(device, [library newFunctionWithName:@"vs"],
        [library newFunctionWithName:@"fs_volume"], MTLPixelFormatRGBA8Unorm, &err);
    id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    if (!volume || !target || !pipeline || !sampler) {
        fprintf(stderr, "volume setup failed: %s\n", err.localizedDescription.UTF8String ?: "");
        return false;
    }
    const uint32_t values[2][3][2] = {
        {{0xff0000ff, 0}, {0xff0000ff, 0}, {0xff0000ff, 0}},
        {{0xff00ff00, 0}, {0xff00ff00, 0}, {0xff00ff00, 0}},
    };
    const MTLRegion region = MTLRegionMake3D(0, 0, 0, 2, 3, 2);
    [volume replaceRegion:region mipmapLevel:0 slice:0 withBytes:values
              bytesPerRow:sizeof(values[0][0]) bytesPerImage:sizeof(values[0])];
    uint32_t data[2][3][2] = {};
    [volume getBytes:data bytesPerRow:sizeof(data[0][0]) bytesPerImage:sizeof(data[0])
          fromRegion:region mipmapLevel:0 slice:0];
    if (memcmp(data, values, sizeof(data))) {
        fprintf(stderr, "volume CPU readback did not match upload\n");
        return false;
    }
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
    [enc setRenderPipelineState:pipeline];
    [enc setFragmentTexture:volume atIndex:0];
    [enc setFragmentSamplerState:sampler atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    if (!nx_commit(cb))
        return false;
    uint32_t pixels[2] = {};
    nx_read_row(target, 2, 0, pixels);
    if (pixels[0] == values[0][0][0] && pixels[1] == values[1][0][0])
        return true;
    fprintf(stderr, "volume GPU readback: %08x %08x\n", pixels[0], pixels[1]);
    return false;
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> device = nx_test_device();
        if (!device)
            return 2;
        SEL maxWidth = NSSelectorFromString(@"maxTextureWidth2D");
        SEL maxHeight = NSSelectorFromString(@"maxTextureHeight2D");
        NSUInteger (*limit)(id, SEL) = (NSUInteger (*)(id, SEL))objc_msgSend;
        const NSUInteger widthLimit = limit(device, maxWidth);
        const NSUInteger heightLimit = limit(device, maxHeight);
        if (widthLimit < 128 || heightLimit < 128) {
            fprintf(stderr, "m3_onscreen_compat: 2D texture limits too small: %lux%lu\n",
                    (unsigned long)widthLimit, (unsigned long)heightLimit);
            return 1;
        }
        id<MTLCommandQueue> queue = [device newCommandQueue];
        NSError *error = nil;
        id<MTLLibrary> bgrLib = [device newLibraryWithSource:nx_bgr_source options:nil error:&error];
        id<MTLLibrary> lutLib = [device newLibraryWithSource:nx_lut_source options:nil error:&error];
        id<MTLLibrary> fcLib = [device newLibraryWithSource:nx_fc_source options:nil error:&error];
        if (!queue || !bgrLib || !lutLib || !fcLib) {
            fprintf(stderr, "m3_onscreen_compat: library/setup failed: %s\n",
                    error.localizedDescription.UTF8String ?: "");
            return 1;
        }

        unsigned failures = !nx_test_volume(device, queue, lutLib);

        // A. BGR10A2Unorm render target (CoreDisplay GPUPass output).
        id<MTLTexture> bgrTarget = nx_make_target(device, MTLPixelFormatBGR10A2Unorm, 8, 8);
        id<MTLRenderPipelineState> bgrPs =
            nx_make_pipeline(device, [bgrLib newFunctionWithName:@"vs"],
                             [bgrLib newFunctionWithName:@"fs"],
                             MTLPixelFormatBGR10A2Unorm, &error);
        if (!bgrTarget || !bgrPs) {
            fprintf(stderr, "BGR10A2 pipeline/target failed: %s\n",
                    error.localizedDescription.UTF8String ?: "");
            failures++;
        } else {
            // Clear to red: BGR10A2 memory layout = B low 10, G next, R next, A top 2.
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = bgrTarget;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            [enc endEncoding];
            if (!nx_commit(cb)) {
                failures++;
            } else {
                uint32_t px[8 * 8] = {};
                nx_read_row(bgrTarget, 8, 0, px);
                const uint32_t expectRed = (3u << 30) | (1023u << 20);
                if (px[0] != expectRed) {
                    fprintf(stderr, "BGR10A2 clear pixel: got 0x%08x expected 0x%08x\n", px[0], expectRed);
                    failures++;
                }
            }
            // Draw green via a BGR10A2 pipeline.
            cb = [queue commandBuffer];
            pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = bgrTarget;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
            enc = [cb renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:bgrPs];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            if (!nx_commit(cb)) {
                failures++;
            } else {
                uint32_t px[8 * 8] = {};
                nx_read_row(bgrTarget, 8, 0, px);
                const uint32_t expectGreen = (3u << 30) | (1023u << 10);
                if (px[0] != expectGreen) {
                    fprintf(stderr, "BGR10A2 draw pixel: got 0x%08x expected 0x%08x\n", px[0], expectGreen);
                    failures++;
                }
            }
        }

        // B. 1DArray R32Float texture sampling (CoreDisplay combined LUT).
        MTLTextureDescriptor *lutDesc = [[MTLTextureDescriptor alloc] init];
        lutDesc.textureType = MTLTextureType1DArray;
        lutDesc.pixelFormat = MTLPixelFormatR32Float;
        lutDesc.width = 64;
        lutDesc.height = 1;
        lutDesc.depth = 1;
        lutDesc.mipmapLevelCount = 1;
        lutDesc.arrayLength = 2;
        lutDesc.sampleCount = 1;
        lutDesc.storageMode = MTLStorageModeShared;
        lutDesc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> lut = [device newTextureWithDescriptor:lutDesc];
        MTLSamplerDescriptor *sdesc = [MTLSamplerDescriptor new];
        sdesc.minFilter = MTLSamplerMinMagFilterLinear;
        sdesc.magFilter = MTLSamplerMinMagFilterLinear;
        sdesc.mipFilter = MTLSamplerMipFilterNotMipmapped;
        sdesc.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sdesc.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sdesc.rAddressMode = MTLSamplerAddressModeClampToEdge;
        id<MTLSamplerState> lutSampler = [device newSamplerStateWithDescriptor:sdesc];
        id<MTLRenderPipelineState> lutPs =
            nx_make_pipeline(device, [lutLib newFunctionWithName:@"vs"],
                             [lutLib newFunctionWithName:@"fs"],
                             MTLPixelFormatRGBA8Unorm, &error);
        id<MTLTexture> lutTarget = nx_make_target(device, MTLPixelFormatRGBA8Unorm, 32, 8);
        if (!lut || !lutSampler || !lutPs || !lutTarget) {
            fprintf(stderr, "1DArray LUT setup failed: %s\n",
                    error.localizedDescription.UTF8String ?: "");
            failures++;
        } else {
            float row0[64], row1[64];
            for (unsigned i = 0; i < 64; i++) {
                row0[i] = 0.25f;
                row1[i] = 0.75f;
            }
            [lut replaceRegion:MTLRegionMake2D(0, 0, 64, 1) mipmapLevel:0 slice:0
                     withBytes:row0 bytesPerRow:64 * 4 bytesPerImage:64 * 4];
            [lut replaceRegion:MTLRegionMake2D(0, 0, 64, 1) mipmapLevel:0 slice:1
                     withBytes:row1 bytesPerRow:64 * 4 bytesPerImage:64 * 4];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = lutTarget;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:lutPs];
            [enc setFragmentTexture:lut atIndex:0];
            [enc setFragmentSamplerState:lutSampler atIndex:0];
            for (unsigned i = 0; i < 2; i++) {
                float slice = (float)i;
                [enc setViewport:(MTLViewport){ i * 16.0, 0.0, 16.0, 8.0, 0.0, 1.0 }];
                [enc setFragmentBytes:&slice length:sizeof(slice) atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
            [enc endEncoding];
            if (!nx_commit(cb)) {
                failures++;
            } else {
                uint8_t px[32 * 4] = {};
                [lutTarget getBytes:px bytesPerRow:32 * 4 fromRegion:MTLRegionMake2D(0, 0, 32, 1) mipmapLevel:0];
                const int exp[2] = { 64, 191 };
                const unsigned xs[2] = { 4, 20 };
                for (int i = 0; i < 2; i++) {
                    for (int c = 0; c < 3; c++) {
                        int got = px[xs[i] * 4 + c];
                        if (abs(got - exp[i]) > 3) {
                            fprintf(stderr, "1DArray LUT slice %d ch %d: got %d expected %d\n",
                                    i, c, got, exp[i]);
                            failures++;
                        }
                    }
                    if (px[xs[i] * 4 + 3] != 255) {
                        fprintf(stderr, "1DArray LUT slice %d alpha: got %u\n", i, px[xs[i] * 4 + 3]);
                        failures++;
                    }
                }
            }
        }

        // C. Function constants specialization.
        MTLFunctionConstantValues *indexed = [MTLFunctionConstantValues new];
        uint32_t mode = 1;
        [indexed setConstantValue:&mode type:MTLDataTypeUInt atIndex:0];
        id<MTLFunction> fcFs = [fcLib newFunctionWithName:@"fs" constantValues:indexed error:&error];
        id<MTLRenderPipelineState> fcPs = fcFs
            ? nx_make_pipeline(device, [fcLib newFunctionWithName:@"vs"], fcFs,
                               MTLPixelFormatRGBA8Unorm, &error)
            : nil;
        MTLFunctionConstantValues *named = [MTLFunctionConstantValues new];
        [named setConstantValue:&mode type:MTLDataTypeUInt withName:@"kMode"];
        id<MTLFunction> fcNamedFs = [fcLib newFunctionWithName:@"fs" constantValues:named error:&error];
        id<MTLRenderPipelineState> fcNamedPs = fcNamedFs
            ? nx_make_pipeline(device, [fcLib newFunctionWithName:@"vs"], fcNamedFs,
                               MTLPixelFormatRGBA8Unorm, &error)
            : nil;
        // QuartzCore specializes through MTLFunctionDescriptor.
        MTLFunctionDescriptor *fdesc = [MTLFunctionDescriptor functionDescriptor];
        fdesc.name = @"fs";
        fdesc.constantValues = indexed;
        id<MTLFunction> fcDescFs = [fcLib newFunctionWithDescriptor:fdesc error:&error];
        id<MTLRenderPipelineState> fcDescPs = fcDescFs
            ? nx_make_pipeline(device, [fcLib newFunctionWithName:@"vs"], fcDescFs,
                               MTLPixelFormatRGBA8Unorm, &error)
            : nil;
        id<MTLTexture> fcTarget = nx_make_target(device, MTLPixelFormatRGBA8Unorm, 12, 8);
        if (!fcPs || !fcNamedPs || !fcDescPs || !fcTarget) {
            fprintf(stderr, "function constant pipeline failed: %s\n",
                    error.localizedDescription.UTF8String ?: "");
            failures++;
        } else {
            id<MTLRenderCommandEncoder> enc = nil;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = fcTarget;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
            enc = [cb renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:fcPs];
            [enc setViewport:(MTLViewport){ 0, 0, 4, 8, 0, 1 }];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc setRenderPipelineState:fcNamedPs];
            [enc setViewport:(MTLViewport){ 4, 0, 4, 8, 0, 1 }];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc setRenderPipelineState:fcDescPs];
            [enc setViewport:(MTLViewport){ 8, 0, 4, 8, 0, 1 }];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            if (!nx_commit(cb)) {
                failures++;
            } else {
                uint8_t px[12 * 4] = {};
                [fcTarget getBytes:px bytesPerRow:12 * 4 fromRegion:MTLRegionMake2D(0, 0, 12, 1) mipmapLevel:0];
                const unsigned xs[3] = { 1, 5, 9 };
                for (unsigned i = 0; i < 3; i++) {
                    const unsigned x = xs[i];
                    if (px[x * 4 + 1] != 255 || px[x * 4 + 0] != 0 || px[x * 4 + 2] != 0) {
                        fprintf(stderr, "function constant x=%u: got %u,%u,%u\n", x,
                                px[x * 4 + 0], px[x * 4 + 1], px[x * 4 + 2]);
                        failures++;
                    }
                }
            }
        }

        printf("m3_onscreen_compat: %s (%u failures)\n", failures ? "FAIL" : "PASS", failures);
        return failures ? 1 : 0;
    }
}
