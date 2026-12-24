// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M3: multiple texture/sampler slots, sparse bindings and sampler modes.

#import "include/nx_test_device.h"
#include <string.h>

static NSString *const nx_multi_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct VOut { float4 pos [[position]]; float2 uv [[user(locn0)]]; };\n"
     "vertex VOut vs(uint vid [[vertex_id]], constant float4 &uv [[buffer(0)]]) {\n"
     "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
     "    VOut o; o.pos = float4(p, 0.0, 1.0); o.uv = uv.xy; return o;\n"
     "}\n"
     "fragment float4 fs(VOut in [[stage_in]],\n"
     "                   texture2d<float> a [[texture(0)]], sampler sa [[sampler(0)]],\n"
     "                   texture2d<float> b [[texture(2)]], sampler sb [[sampler(3)]],\n"
     "                   constant float4 &weights [[buffer(5)]]) {\n"
     "    return a.sample(sa, in.uv) * weights.x + b.sample(sb, in.uv) * weights.y;\n"
     "}\n";

static NSString *const nx_single_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct VOut { float4 pos [[position]]; float2 uv [[user(locn0)]]; };\n"
     "vertex VOut vs(uint vid [[vertex_id]], constant float4 &uv [[buffer(0)]]) {\n"
     "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
     "    VOut o; o.pos = float4(p, 0.0, 1.0); o.uv = uv.xy; return o;\n"
     "}\n"
     "fragment float4 fs(VOut in [[stage_in]], texture2d<float> a [[texture(0)]],\n"
     "                   sampler sa [[sampler(0)]]) {\n"
     "    return a.sample(sa, in.uv);\n"
     "}\n";

enum { W = 64, H = 16, CELL = 8, COLS = 8, ROWS = 2 };

static id<MTLTexture> nx_tex(id<MTLDevice> device, MTLPixelFormat format, MTLTextureUsage usage)
{
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                    width:2 height:2 mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = usage;
    return [device newTextureWithDescriptor:desc];
}

static id<MTLRenderPipelineState> nx_pipeline(id<MTLDevice> device, id<MTLLibrary> lib,
                                              NSError **error)
{
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [lib newFunctionWithName:@"vs"];
    desc.fragmentFunction = [lib newFunctionWithName:@"fs"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return [device newRenderPipelineStateWithDescriptor:desc error:error];
}

static id<MTLSamplerState> nx_sampler(id<MTLDevice> device, MTLSamplerMinMagFilter minFilter,
                                      MTLSamplerMinMagFilter magFilter, MTLSamplerAddressMode mode,
                                      MTLSamplerBorderColor border, NSUInteger anisotropy)
{
    MTLSamplerDescriptor *desc = [MTLSamplerDescriptor new];
    desc.minFilter = minFilter;
    desc.magFilter = magFilter;
    desc.sAddressMode = mode;
    desc.tAddressMode = mode;
    desc.rAddressMode = mode;
    desc.borderColor = border;
    desc.maxAnisotropy = anisotropy;
    return [device newSamplerStateWithDescriptor:desc];
}

static void nx_draw_cell(id<MTLRenderCommandEncoder> enc, id<MTLRenderPipelineState> pso,
                         id<MTLTexture> texture, id<MTLSamplerState> sampler,
                         unsigned col, unsigned row, float u, float v)
{
    [enc setRenderPipelineState:pso];
    [enc setViewport:(MTLViewport){ col * CELL, row * CELL, CELL, CELL, 0, 1 }];
    float uv[4] = { u, v, 0, 0 };
    [enc setVertexBytes:uv length:sizeof(uv) atIndex:0];
    [enc setFragmentTexture:texture atIndex:0];
    [enc setFragmentSamplerState:sampler atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> device = nx_test_device();
        if (!device)
            return 2;
        NSError *error = nil;
        id<MTLLibrary> multiLib = [device newLibraryWithSource:nx_multi_source options:nil error:&error];
        id<MTLLibrary> singleLib = nil;
        if (multiLib)
            singleLib = [device newLibraryWithSource:nx_single_source options:nil error:&error];
        id<MTLRenderPipelineState> multiPs = multiLib ? nx_pipeline(device, multiLib, &error) : nil;
        id<MTLRenderPipelineState> singlePs = singleLib ? nx_pipeline(device, singleLib, &error) : nil;
        MTLTextureDescriptor *targetDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                             width:W height:H mipmapped:NO];
        targetDesc.storageMode = MTLStorageModeShared;
        targetDesc.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [device newTextureWithDescriptor:targetDesc];
        id<MTLTexture> texA = nx_tex(device, MTLPixelFormatBGRA8Unorm, MTLTextureUsageShaderRead);
        id<MTLTexture> texB = nx_tex(device, MTLPixelFormatBGRA8Unorm, MTLTextureUsageShaderRead);
        id<MTLTexture> texC = nx_tex(device, MTLPixelFormatBGRA8Unorm, MTLTextureUsageShaderRead);
        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!multiPs || !singlePs || !target || !texA || !texB || !texC || !queue) {
            fprintf(stderr, "m3_texture_sampler: setup failed: %s\n",
                    error.localizedDescription.UTF8String ?: "");
            return 1;
        }

        const uint32_t solidRed[4] = { 0xffff0000, 0xffff0000, 0xffff0000, 0xffff0000 };
        const uint32_t solidBlue[4] = { 0xff0000ff, 0xff0000ff, 0xff0000ff, 0xff0000ff };
        const uint32_t quad[4] = { 0xffff0000, 0xff00ff00, 0xff0000ff, 0xffffffff };
        [texA replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0
                  withBytes:solidRed bytesPerRow:2 * sizeof(uint32_t)];
        [texB replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0
                  withBytes:solidBlue bytesPerRow:2 * sizeof(uint32_t)];
        [texC replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0
                  withBytes:quad bytesPerRow:2 * sizeof(uint32_t)];

        id<MTLSamplerState> nearestEdge = nx_sampler(device, MTLSamplerMinMagFilterNearest,
            MTLSamplerMinMagFilterNearest, MTLSamplerAddressModeClampToEdge,
            MTLSamplerBorderColorTransparentBlack, 1);
        id<MTLSamplerState> nearestRepeat = nx_sampler(device, MTLSamplerMinMagFilterNearest,
            MTLSamplerMinMagFilterNearest, MTLSamplerAddressModeRepeat,
            MTLSamplerBorderColorTransparentBlack, 1);
        id<MTLSamplerState> nearestMirror = nx_sampler(device, MTLSamplerMinMagFilterNearest,
            MTLSamplerMinMagFilterNearest, MTLSamplerAddressModeMirrorRepeat,
            MTLSamplerBorderColorTransparentBlack, 1);
        id<MTLSamplerState> nearestZero = nx_sampler(device, MTLSamplerMinMagFilterNearest,
            MTLSamplerMinMagFilterNearest, MTLSamplerAddressModeClampToZero,
            MTLSamplerBorderColorTransparentBlack, 1);
        id<MTLSamplerState> nearestWhite = nx_sampler(device, MTLSamplerMinMagFilterNearest,
            MTLSamplerMinMagFilterNearest, MTLSamplerAddressModeClampToBorderColor,
            MTLSamplerBorderColorOpaqueWhite, 1);
        id<MTLSamplerState> nearestBlack = nx_sampler(device, MTLSamplerMinMagFilterNearest,
            MTLSamplerMinMagFilterNearest, MTLSamplerAddressModeClampToBorderColor,
            MTLSamplerBorderColorOpaqueBlack, 1);
        id<MTLSamplerState> linearEdge = nx_sampler(device, MTLSamplerMinMagFilterLinear,
            MTLSamplerMinMagFilterLinear, MTLSamplerAddressModeClampToEdge,
            MTLSamplerBorderColorTransparentBlack, 1);
        id<MTLSamplerState> anisoRepeat = nx_sampler(device, MTLSamplerMinMagFilterLinear,
            MTLSamplerMinMagFilterLinear, MTLSamplerAddressModeRepeat,
            MTLSamplerBorderColorTransparentBlack, 16);
        if (!nearestEdge || !nearestRepeat || !nearestMirror || !nearestZero || !nearestWhite ||
            !nearestBlack || !linearEdge || !anisoRepeat) {
            fprintf(stderr, "m3_texture_sampler: sampler creation failed\n");
            return 1;
        }

        MTLRenderPassDescriptor *multiPass = [MTLRenderPassDescriptor renderPassDescriptor];
        multiPass.colorAttachments[0].texture = target;
        multiPass.colorAttachments[0].loadAction = MTLLoadActionClear;
        multiPass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        multiPass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:multiPass];
        [enc setViewport:(MTLViewport){ 0, 0, W, H, 0, 1 }];
        float uvTopLeftEdge[4] = { -0.25f, 0.25f, 0, 0 };
        float weights[4] = { 0.5f, 0.5f, 0, 0 };
        [enc setRenderPipelineState:multiPs];
        [enc setVertexBytes:uvTopLeftEdge length:sizeof(uvTopLeftEdge) atIndex:0];
        [enc setFragmentTexture:texA atIndex:0];
        [enc setFragmentSamplerState:nearestEdge atIndex:0];
        [enc setFragmentTexture:texB atIndex:2];
        // The sparse sampler must return its white border instead of a texel from the blue texture.
        [enc setFragmentSamplerState:nearestWhite atIndex:3];
        [enc setFragmentBytes:weights length:sizeof(weights) atIndex:5];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        unsigned wrong = 0;
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m3_texture_sampler: multi draw: %s\n",
                    cb.error.localizedDescription.UTF8String ?: "");
            return 1;
        }
        uint8_t pixels[H][W][4] = {};
        [target getBytes:pixels bytesPerRow:sizeof(pixels[0])
              fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        for (unsigned y = 0; y < H; y++) {
            for (unsigned x = 0; x < W; x++) {
                const uint8_t expected[4] = { 255, 128, 128, 255 };
                for (unsigned c = 0; c < 4; c++) {
                    int d = (int)pixels[y][x][c] - (int)expected[c];
                    if (d < -1 || d > 1) wrong++;
                }
            }
        }

        // Sampler mode cells: each cell is drawn with a constant uv.
        struct Cell { unsigned col, row; float u, v; id<MTLSamplerState> sampler;
                      uint8_t rgba[4]; int tolerance; };
        const uint8_t red[4] = { 255, 0, 0, 255 };
        const uint8_t green[4] = { 0, 255, 0, 255 };
        const uint8_t white[4] = { 255, 255, 255, 255 };
        const uint8_t zero[4] = { 0, 0, 0, 0 };
        const uint8_t black[4] = { 0, 0, 0, 255 };
        const uint8_t linear_top[4] = { 128, 128, 0, 255 };
        const uint8_t linear_bottom[4] = { 128, 128, 255, 255 };
        const struct Cell cells[] = {
            { 0, 0, -0.25f, 0.25f, nearestEdge,   { red[0], red[1], red[2], red[3] }, 0 },
            { 1, 0,  1.25f, 0.25f, nearestEdge,   { green[0], green[1], green[2], green[3] }, 0 },
            { 2, 0,  1.25f, 0.25f, nearestRepeat, { red[0], red[1], red[2], red[3] }, 0 },
            { 3, 0, -0.25f, 0.75f, nearestRepeat, { white[0], white[1], white[2], white[3] }, 0 },
            { 4, 0,  1.25f, 0.25f, nearestMirror, { green[0], green[1], green[2], green[3] }, 0 },
            { 5, 0, -0.25f, 0.25f, nearestZero,   { zero[0], zero[1], zero[2], zero[3] }, 0 },
            { 6, 0, -0.25f, 0.25f, nearestWhite,  { white[0], white[1], white[2], white[3] }, 1 },
            { 7, 0,  0.5f,  0.25f, linearEdge,    { linear_top[0], linear_top[1], linear_top[2], linear_top[3] }, 1 },
            { 0, 1,  0.25f, 1.25f, nearestBlack,  { black[0], black[1], black[2], black[3] }, 1 },
            { 1, 1,  0.5f,  0.75f, linearEdge,    { linear_bottom[0], linear_bottom[1], linear_bottom[2], linear_bottom[3] }, 1 },
            { 2, 1,  0.25f, 0.25f, nearestZero,   { red[0], red[1], red[2], red[3] }, 0 },
            { 3, 1,  1.25f, 0.25f, anisoRepeat,   { red[0], red[1], red[2], red[3] }, 1 },
        };
        const unsigned n_cells = sizeof(cells) / sizeof(cells[0]);
        cb = [queue commandBuffer];
        enc = [cb renderCommandEncoderWithDescriptor:multiPass];
        for (unsigned i = 0; i < n_cells; i++) {
            const struct Cell *cell = &cells[i];
            nx_draw_cell(enc, singlePs, texC, cell->sampler, cell->col, cell->row,
                         cell->u, cell->v);
        }
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m3_texture_sampler: sampler cells: %s\n",
                    cb.error.localizedDescription.UTF8String ?: "");
            return 1;
        }
        [target getBytes:pixels bytesPerRow:sizeof(pixels[0])
              fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        unsigned cellWrong = 0;
        for (unsigned i = 0; i < n_cells; i++) {
            const struct Cell *cell = &cells[i];
            for (unsigned py = 0; py < CELL; py++) {
                for (unsigned px = 0; px < CELL; px++) {
                    const uint8_t *p = pixels[cell->row * CELL + py][cell->col * CELL + px];
                    for (unsigned c = 0; c < 4; c++) {
                        int d = (int)p[c] - (int)cell->rgba[c];
                        if (d < -cell->tolerance || d > cell->tolerance) {
                            if (cellWrong == 0)
                                fprintf(stderr, "cell %u pixel (%u,%u) ch %u: got %u expected %u\n",
                                        i, px, py, c, p[c], cell->rgba[c]);
                            cellWrong++;
                        }
                    }
                }
            }
        }

        // Missing texture at slot 2 must fail and preserve the target.
        cb = [queue commandBuffer];
        MTLRenderPassDescriptor *loadPass = [MTLRenderPassDescriptor renderPassDescriptor];
        loadPass.colorAttachments[0].texture = target;
        loadPass.colorAttachments[0].loadAction = MTLLoadActionLoad;
        loadPass.colorAttachments[0].storeAction = MTLStoreActionStore;
        enc = [cb renderCommandEncoderWithDescriptor:loadPass];
        [enc setRenderPipelineState:multiPs];
        [enc setVertexBytes:uvTopLeftEdge length:sizeof(uvTopLeftEdge) atIndex:0];
        [enc setFragmentTexture:texA atIndex:0];
        [enc setFragmentSamplerState:nearestEdge atIndex:0];
        [enc setFragmentSamplerState:nearestRepeat atIndex:3];
        [enc setFragmentBytes:weights length:sizeof(weights) atIndex:5];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        uint8_t before[4];
        memcpy(before, pixels[0][0], sizeof(before));
        uint8_t after[4] = {};
        [target getBytes:after bytesPerRow:sizeof(after)
             fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
        BOOL rejected = cb.status == MTLCommandBufferStatusError &&
            [cb.error.localizedDescription containsString:@"fragment texture at index 2"] &&
            !memcmp(before, after, sizeof(before));

        printf("m3_texture_sampler: %s (multi %u wrong, sampler cells %u wrong, %u cells, missing binding %s)\n",
               (!wrong && !cellWrong && rejected) ? "PASS" : "FAIL",
               wrong, cellWrong, n_cells, rejected ? "rejected" : "not rejected");
        return (wrong || cellWrong || !rejected) ? 1 : 0;
    }
}
