// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M3: mipmap chains — per-level upload/readback, blit generateMipmaps and
// per-level copies, explicit LOD sampling (txl), sampler LOD clamp/trilinear blending,
// and get_num_mip_levels (query_levels).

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
     "fragment float4 fs_level(VOut in [[stage_in]], texture2d<float> t [[texture(0)]],\n"
     "                         sampler s [[sampler(0)]], constant uint &lvl [[buffer(0)]]) {\n"
     "    return t.sample(s, in.uv, level(float(lvl)));\n"
     "}\n"
     "fragment float4 fs_auto(VOut in [[stage_in]], texture2d<float> t [[texture(0)]],\n"
     "                        sampler s [[sampler(0)]]) {\n"
     "    return t.sample(s, in.uv);\n"
     "}\n"
     "fragment float4 fs_levels(VOut in [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
     "    return float4(float(t.get_num_mip_levels()) * 0.25, 0.0, 0.0, 1.0);\n"
     "}\n";

static id<MTLRenderPipelineState> nx_pipeline(id<MTLDevice> device, id<MTLLibrary> lib,
                                              NSString *frag, NSError **error)
{
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [lib newFunctionWithName:@"vs"];
    desc.fragmentFunction = [lib newFunctionWithName:frag];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    return [device newRenderPipelineStateWithDescriptor:desc error:error];
}

static id<MTLSamplerState> nx_sampler(id<MTLDevice> device, MTLSamplerMinMagFilter minFilter,
                                      MTLSamplerMinMagFilter magFilter,
                                      MTLSamplerMipFilter mipFilter,
                                      double lodMin, double lodMax)
{
    MTLSamplerDescriptor *desc = [MTLSamplerDescriptor new];
    desc.minFilter = minFilter;
    desc.magFilter = magFilter;
    desc.mipFilter = mipFilter;
    desc.sAddressMode = MTLSamplerAddressModeClampToEdge;
    desc.tAddressMode = MTLSamplerAddressModeClampToEdge;
    desc.rAddressMode = MTLSamplerAddressModeClampToEdge;
    desc.lodMinClamp = lodMin;
    desc.lodMaxClamp = lodMax;
    return [device newSamplerStateWithDescriptor:desc];
}

static void nx_fill_level(id<MTLTexture> texture, NSUInteger level, uint32_t color)
{
    const uint32_t w = (uint32_t)texture.width >> level ? (uint32_t)texture.width >> level : 1;
    const uint32_t h = (uint32_t)texture.height >> level ? (uint32_t)texture.height >> level : 1;
    uint32_t pixels[8 * 8];
    for (uint32_t i = 0; i < w * h; i++)
        pixels[i] = color;
    [texture replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:level
                 withBytes:pixels bytesPerRow:w * 4];
}

static void nx_draw_cell(id<MTLRenderCommandEncoder> enc, id<MTLRenderPipelineState> pso,
                         id<MTLTexture> texture, id<MTLSamplerState> sampler,
                         unsigned cell, float u, float v, BOOL withLevel, uint32_t level)
{
    [enc setRenderPipelineState:pso];
    [enc setViewport:(MTLViewport){ cell * 16.0, 0.0, 16.0, 16.0, 0.0, 1.0 }];
    float uv[4] = { u, v, 0.0f, 0.0f };
    [enc setVertexBytes:uv length:sizeof(uv) atIndex:0];
    [enc setFragmentTexture:texture atIndex:0];
    if (sampler)
        [enc setFragmentSamplerState:sampler atIndex:0];
    if (withLevel)
        [enc setFragmentBytes:&level length:sizeof(level) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> device = nx_test_device();
        if (!device) {
            fprintf(stderr, "m3_mipmap: no NativeXe device\n");
            return 2;
        }
        NSError *error = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:nx_source options:nil error:&error];
        id<MTLRenderPipelineState> psLevel = lib ? nx_pipeline(device, lib, @"fs_level", &error) : nil;
        id<MTLRenderPipelineState> psAuto = lib ? nx_pipeline(device, lib, @"fs_auto", &error) : nil;
        id<MTLRenderPipelineState> psLevels = lib ? nx_pipeline(device, lib, @"fs_levels", &error) : nil;

        MTLTextureDescriptor *solidDesc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:8 height:8 mipmapped:YES];
        solidDesc.storageMode = MTLStorageModeShared;
        solidDesc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> solid = [device newTextureWithDescriptor:solidDesc];
        id<MTLTexture> gen = [device newTextureWithDescriptor:solidDesc];
        MTLTextureDescriptor *copyDesc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:4 height:4 mipmapped:YES];
        copyDesc.storageMode = MTLStorageModeShared;
        copyDesc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> genCopy = [device newTextureWithDescriptor:copyDesc];
        MTLTextureDescriptor *targetDesc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:128 height:16 mipmapped:NO];
        targetDesc.storageMode = MTLStorageModeShared;
        targetDesc.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [device newTextureWithDescriptor:targetDesc];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLSamplerState> smpLevel = nx_sampler(device, MTLSamplerMinMagFilterNearest,
                                                  MTLSamplerMinMagFilterNearest,
                                                  MTLSamplerMipFilterNearest, 0.0, 4.0);
        id<MTLSamplerState> smpTrilinear = nx_sampler(device, MTLSamplerMinMagFilterLinear,
                                                      MTLSamplerMinMagFilterLinear,
                                                      MTLSamplerMipFilterLinear, 0.5, 0.5);
        id<MTLSamplerState> smpClamp2 = nx_sampler(device, MTLSamplerMinMagFilterNearest,
                                                   MTLSamplerMinMagFilterNearest,
                                                   MTLSamplerMipFilterNearest, 2.0, 2.0);
        id<MTLSamplerState> smpNoMip = nx_sampler(device, MTLSamplerMinMagFilterNearest,
                                                  MTLSamplerMinMagFilterNearest,
                                                  MTLSamplerMipFilterNotMipmapped, 0.0, 4.0);
        if (!psLevel || !psAuto || !psLevels || !solid || !gen || !genCopy || !target || !queue ||
            !smpLevel || !smpTrilinear || !smpClamp2 || !smpNoMip) {
            fprintf(stderr, "m3_mipmap: setup failed: %s\n",
                    error.localizedDescription.UTF8String ?: "");
            return 1;
        }
        if (solid.mipmapLevelCount != 4) {
            fprintf(stderr, "m3_mipmap: expected 4 mip levels, got %lu\n",
                    (unsigned long)solid.mipmapLevelCount);
            return 1;
        }

        const uint32_t red = 0xffff0000, green = 0xff00ff00, blue = 0xff0000ff, white = 0xffffffff;
        const uint32_t levelColors[4] = { red, green, blue, white };
        for (NSUInteger level = 0; level < 4; level++)
            nx_fill_level(solid, level, levelColors[level]);

        unsigned cpuWrong = 0;
        for (NSUInteger level = 0; level < 4; level++) {
            const uint32_t w = (uint32_t)solid.width >> level ? (uint32_t)solid.width >> level : 1;
            const uint32_t h = (uint32_t)solid.height >> level ? (uint32_t)solid.height >> level : 1;
            uint32_t pixels[8 * 8] = {};
            [solid getBytes:pixels bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h)
                mipmapLevel:level];
            for (uint32_t i = 0; i < w * h; i++) {
                if (pixels[i] != levelColors[level]) {
                    if (cpuWrong == 0)
                        fprintf(stderr, "level %lu pixel %u: expected 0x%08x, got 0x%08x\n",
                                (unsigned long)level, i, levelColors[level], pixels[i]);
                    cpuWrong++;
                }
            }
        }

        /* Level 0 of gen is four 4x4 quadrants; generateMipmaps box-filters levels 1..3. */
        uint32_t base[8 * 8];
        for (unsigned y = 0; y < 8; y++) {
            for (unsigned x = 0; x < 8; x++) {
                base[y * 8 + x] = x < 4 ? (y < 4 ? red : blue) : (y < 4 ? green : white);
            }
        }
        [gen replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0
                 withBytes:base bytesPerRow:8 * 4];

        id<MTLBuffer> levelBuf = [device newBufferWithLength:64
                                                    options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> genCmds = [queue commandBuffer];
        id<MTLBlitCommandEncoder> genBlit = [genCmds blitCommandEncoder];
        [genBlit generateMipmapsForTexture:gen];
        [genBlit copyFromTexture:gen sourceSlice:0 sourceLevel:1 sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:MTLSizeMake(4, 4, 1) toBuffer:levelBuf destinationOffset:0
            destinationBytesPerRow:16 destinationBytesPerImage:64];
        [genBlit copyFromTexture:gen sourceSlice:0 sourceLevel:1 toTexture:genCopy
                destinationSlice:0 destinationLevel:0 sliceCount:1 levelCount:3];
        [genBlit endEncoding];
        [genCmds commit];
        [genCmds waitUntilCompleted];
        unsigned genWrong = 0;
        if (genCmds.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "generateMipmaps failed: %s\n",
                    genCmds.error.localizedDescription.UTF8String ?: "");
            genWrong++;
        } else {
            uint32_t lvl1[4 * 4] = {};
            [gen getBytes:lvl1 bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:1];
            for (unsigned y = 0; y < 4; y++) {
                for (unsigned x = 0; x < 4; x++) {
                    const uint32_t expected = x < 2 ? (y < 2 ? red : blue) : (y < 2 ? green : white);
                    if (lvl1[y * 4 + x] != expected) {
                        if (genWrong == 0)
                            fprintf(stderr, "gen level 1 (%u,%u): expected 0x%08x, got 0x%08x\n",
                                    x, y, expected, lvl1[y * 4 + x]);
                        genWrong++;
                    }
                }
            }
            uint32_t lvl2[2 * 2] = {};
            [gen getBytes:lvl2 bytesPerRow:8 fromRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:2];
            const uint32_t exp2[4] = { red, green, blue, white };
            for (unsigned i = 0; i < 4; i++) {
                if (lvl2[i] != exp2[i]) {
                    if (genWrong == 0)
                        fprintf(stderr, "gen level 2 pixel %u: expected 0x%08x, got 0x%08x\n",
                                i, exp2[i], lvl2[i]);
                    genWrong++;
                }
            }
            uint32_t lvl3 = 0;
            [gen getBytes:&lvl3 bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:3];
            if (lvl3 != 0xff808080u) {
                fprintf(stderr, "gen level 3: expected 0xff808080, got 0x%08x\n", lvl3);
                genWrong++;
            }
            const uint32_t *copied = (const uint32_t *)levelBuf.contents;
            for (unsigned i = 0; i < 16; i++) {
                const unsigned x = i % 4, y = i / 4;
                const uint32_t expected = x < 2 ? (y < 2 ? red : blue) : (y < 2 ? green : white);
                if (copied[i] != expected) {
                    if (genWrong == 0)
                        fprintf(stderr, "blit level 1 copy pixel %u: expected 0x%08x, got 0x%08x\n",
                                i, expected, copied[i]);
                    genWrong++;
                }
            }
            /* Whole-texture multi-level copy: gen levels 1..3 -> genCopy levels 0..2. */
            uint32_t c0[4 * 4] = {}, c1[2 * 2] = {}, c2 = 0;
            [genCopy getBytes:c0 bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];
            [genCopy getBytes:c1 bytesPerRow:8 fromRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:1];
            [genCopy getBytes:&c2 bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:2];
            for (unsigned i = 0; i < 16; i++) {
                const unsigned x = i % 4, y = i / 4;
                const uint32_t expected = x < 2 ? (y < 2 ? red : blue) : (y < 2 ? green : white);
                if (c0[i] != expected) {
                    if (genWrong == 0)
                        fprintf(stderr, "copy level 0 pixel %u: expected 0x%08x, got 0x%08x\n",
                                i, expected, c0[i]);
                    genWrong++;
                }
            }
            for (unsigned i = 0; i < 4; i++) {
                if (c1[i] != exp2[i]) {
                    if (genWrong == 0)
                        fprintf(stderr, "copy level 1 pixel %u: expected 0x%08x, got 0x%08x\n",
                                i, exp2[i], c1[i]);
                    genWrong++;
                }
            }
            if (c2 != 0xff808080u) {
                fprintf(stderr, "copy level 2: expected 0xff808080, got 0x%08x\n", c2);
                genWrong++;
            }
        }

        /* GPU sampling: cells 0..3 explicit txl levels, 4 trilinear, 5 LOD clamp,
         * 6 no-mipmapped sampler, 7 query_levels. */
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        id<MTLCommandBuffer> cmds = [queue commandBuffer];
        id<MTLRenderCommandEncoder> enc = [cmds renderCommandEncoderWithDescriptor:pass];
        if (!enc) {
            fprintf(stderr, "m3_mipmap: render encoder creation failed\n");
            return 1;
        }
        for (unsigned cell = 0; cell < 4; cell++)
            nx_draw_cell(enc, psLevel, solid, smpLevel, cell, 0.5f, 0.5f, YES, cell);
        nx_draw_cell(enc, psAuto, solid, smpTrilinear, 4, 0.5f, 0.5f, NO, 0);
        nx_draw_cell(enc, psAuto, solid, smpClamp2, 5, 0.5f, 0.5f, NO, 0);
        nx_draw_cell(enc, psAuto, gen, smpNoMip, 6, 0.5f, 0.5f, NO, 0);
        nx_draw_cell(enc, psLevels, solid, nil, 7, 0.5f, 0.5f, NO, 0);
        [enc endEncoding];
        [cmds commit];
        [cmds waitUntilCompleted];
        if (cmds.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m3_mipmap: render failed: %s\n",
                    cmds.error.localizedDescription.UTF8String ?: "");
            return 1;
        }

        uint32_t pixels[16][128] = {};
        [target getBytes:pixels bytesPerRow:sizeof(pixels[0])
              fromRegion:MTLRegionMake2D(0, 0, 128, 16) mipmapLevel:0];
        unsigned gpuWrong = 0;
        for (unsigned cell = 0; cell < 8; cell++) {
            for (unsigned y = 0; y < 16; y++) {
                for (unsigned x = cell * 16; x < (cell + 1) * 16; x++) {
                    const uint32_t got = pixels[y][x];
                    bool ok = false;
                    if (cell < 4) {
                        ok = got == levelColors[cell];
                    } else if (cell == 4) {
                        /* trilinear at LOD 0.5 between red and green: B=0, A=255, R≈G≈128 */
                        const unsigned r = (got >> 16) & 0xff, g = (got >> 8) & 0xff;
                        const unsigned b = got & 0xff, a = got >> 24;
                        ok = b == 0 && a == 255 && r >= 126 && r <= 129 && g >= 126 && g <= 129;
                    } else if (cell == 5) {
                        ok = got == blue;
                    } else if (cell == 6) {
                        ok = got == white;
                    } else {
                        ok = got == red;
                    }
                    if (!ok) {
                        if (gpuWrong == 0)
                            fprintf(stderr, "cell %u pixel (%u,%u): got 0x%08x\n", cell, x, y, got);
                        gpuWrong++;
                    }
                }
            }
        }

        /* Error paths: too many mip levels, generateMipmaps on a single-level texture,
         * and blit copy from an out-of-range level. */
        unsigned failures = 0;
        MTLTextureDescriptor *badDesc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:8 height:8 mipmapped:YES];
        badDesc.mipmapLevelCount = 5;
        badDesc.storageMode = MTLStorageModeShared;
        badDesc.usage = MTLTextureUsageShaderRead;
        if ([device newTextureWithDescriptor:badDesc] != nil) {
            fprintf(stderr, "m3_mipmap: 5 levels for 8x8 should be rejected\n");
            failures++;
        }
        MTLTextureDescriptor *plainDesc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:4 height:4 mipmapped:NO];
        plainDesc.storageMode = MTLStorageModeShared;
        plainDesc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> plain = [device newTextureWithDescriptor:plainDesc];
        id<MTLCommandBuffer> badCmds = [queue commandBuffer];
        id<MTLBlitCommandEncoder> badBlit = [badCmds blitCommandEncoder];
        [badBlit generateMipmapsForTexture:plain];
        [badBlit endEncoding];
        [badCmds commit];
        [badCmds waitUntilCompleted];
        if (badCmds.status != MTLCommandBufferStatusError) {
            fprintf(stderr, "m3_mipmap: generateMipmaps on non-mipmapped texture was not rejected\n");
            failures++;
        }
        id<MTLCommandBuffer> badCmds2 = [queue commandBuffer];
        id<MTLBlitCommandEncoder> badBlit2 = [badCmds2 blitCommandEncoder];
        [badBlit2 copyFromTexture:gen sourceSlice:0 sourceLevel:4 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(1, 1, 1) toBuffer:levelBuf destinationOffset:0
            destinationBytesPerRow:4 destinationBytesPerImage:4];
        [badBlit2 endEncoding];
        [badCmds2 commit];
        [badCmds2 waitUntilCompleted];
        if (badCmds2.status != MTLCommandBufferStatusError) {
            fprintf(stderr, "m3_mipmap: out-of-range source level was not rejected\n");
            failures++;
        }

        const unsigned wrong = cpuWrong + genWrong + gpuWrong + failures;
        printf("m3_mipmap: %s (cpu %u wrong, generate %u wrong, gpu %u wrong, %u failures)\n",
               wrong ? "FAIL" : "PASS", cpuWrong, genWrong, gpuWrong, failures);
        return wrong != 0;
    }
}
