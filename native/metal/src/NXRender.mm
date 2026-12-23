// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXRenderPipelineState / NXRenderCommandEncoder（M2：单 color attachment 3D）。

#import "NXMetal.h"

#include "nx_cmd.h"
#include "air_to_nir/air_to_nir_cabi.h"

#include <algorithm>
#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

namespace {

NXBuffer *nx_render_buffer(NXDevice *device, id<MTLBuffer> buffer)
{
    return [buffer isKindOfClass:[NXBuffer class]] && buffer.device == device
        ? (NXBuffer *)buffer : nil;
}

NXBuffer *nx_render_bytes(NXDevice *device, const void *bytes, NSUInteger length)
{
    if (!bytes || !length || length > 4096)
        return nil;
    return (NXBuffer *)[device newBufferWithBytes:bytes length:length options:MTLResourceStorageModeShared];
}

void nx_add_render_bo(nx_bo **bos, size_t *count, nx_bo *bo)
{
    if (std::find(bos, bos + *count, bo) == bos + *count)
        bos[(*count)++] = bo;
}

bool nx_validate_render_constants(const nx_shader_bin &shader, const nx_mtl_buffer_binding *bindings,
                                  NSString *stage, NSError **err)
{
    for (unsigned slot = 0; slot < NX_MAX_RENDER_BUFFERS; slot++) {
        const uint32_t required = shader.constant_min_size[slot];
        if (!required)
            continue;
        NXBuffer *buffer = bindings[slot].buffer;
        const NSUInteger offset = bindings[slot].offset;
        if (!buffer || (offset & 15u) || offset > buffer->_length ||
            required > buffer->_length - offset) {
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: %@ constant buffer(%u) needs %u bytes at an aligned offset",
                                                    stage, slot, required]);
            return false;
        }
    }
    return true;
}

void nx_bind_render_constants(const nx_shader_bin &shader, const nx_mtl_buffer_binding *bindings,
                              nx_cmd_constant_buffer *constants, nx_bo **bos, size_t *count)
{
    for (unsigned slot = 0; slot < NX_MAX_RENDER_BUFFERS; slot++) {
        if (!shader.constant_min_size[slot])
            continue;
        NXBuffer *buffer = bindings[slot].buffer;
        const NSUInteger offset = bindings[slot].offset;
        const uint32_t size = (uint32_t)std::min<NSUInteger>(buffer->_length - offset, NX_RENDER_CONSTANT_MAX_SIZE);
        constants[slot] = {nx_bo_gpu_addr(buffer->_bo) + offset, size,
                           shader.constant_bti[slot]};
        nx_add_render_bo(bos, count, buffer->_bo);
    }
}

bool nx_inline_sampler(const NmAirInlineSamplerInfo &in, nx_cmd_sampler *out)
{
    constexpr uint8_t address[] = {
        NX_ADDR_CLAMP_TO_BORDER, NX_ADDR_CLAMP_TO_EDGE, NX_ADDR_REPEAT, NX_ADDR_MIRROR_REPEAT,
    };
    if (in.address_s >= std::size(address) || in.address_t >= std::size(address) ||
        in.address_r >= std::size(address) || in.min_filter > 1 || in.mag_filter > 1 ||
        in.mip_filter > 2 || in.max_anisotropy < 1 || in.max_anisotropy > 16 ||
        in.border_color > NX_BORDER_OPAQUE_WHITE || isnan(in.lod_min) || isnan(in.lod_max))
        return false;
    out->present = 1;
    out->normalized = !in.unnormalized_coords;
    out->min_linear = in.min_filter;
    out->mag_linear = in.mag_filter;
    out->mip_filter = in.mip_filter;
    out->address_u = address[in.address_s];
    out->address_v = address[in.address_t];
    out->address_w = address[in.address_r];
    out->border_color = in.border_color;
    out->max_anisotropy = in.max_anisotropy;
    out->lod_min = std::clamp(in.lod_min, 0.0f, 14.0f);
    out->lod_max = std::clamp(in.lod_max, out->lod_min, 14.0f);
    return true;
}

int nx_pipeline_compile_stage(NXDevice *dev, NXFunction *fn, nx_air_stage stage,
                              nx_shader_bin *out_bin, nx_bo **out_bo,
                              nx_cmd_sampler *inlineSamplers, NSError **err)
{
    if (!fn || !fn->_library || !fn->_library->_module) {
        nx_fail(err, @"NativeXe: render pipeline function has no library");
        return -EINVAL;
    }
    const struct nir_shader_compiler_options *opts = nx_compile_nir_options(stage);
    if (!opts) {
        nx_fail(err, @"NativeXe: nx_compile_nir_options failed");
        return -ENODEV;
    }
    char e[512] = {};
    nx_air_options aopts = {};
    NmAirInlineSamplerInfo inlineInfo[NX_AIR_MAX_INLINE_SAMPLERS] = {};
    aopts.inline_samplers = inlineSamplers ? inlineInfo : nullptr;
    if (fn->_funcConstantCount && fn->_funcConstants) {
        aopts.func_constants = (const nx_air_func_constant *)fn->_funcConstants.bytes;
        aopts.func_constant_count = fn->_funcConstantCount;
    }
    struct nir_shader *nir = nx_air_to_nir_ex(fn->_library->_module, fn->_index,
                                              opts, &aopts, e, sizeof(e));
    if (!nir) {
        nx_oslog_msg("compile '%s' stage=%d AIR->NIR failed: %s",
                     fn->_name.UTF8String ?: "?", (int)stage, e);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: AIR->NIR: %s", e]);
        return -EINVAL;
    }

    nx_shader_bin bin = {};
    nx_devinfo devinfo = dev->_devinfo;
    int ret = nx_compile(stage, &devinfo, nir, &bin, e, sizeof(e));
    nx_nir_destroy(nir);
    if (ret != 0) {
        nx_oslog_msg("compile '%s' stage=%d NIR->Xe failed: %s",
                     fn->_name.UTF8String ?: "?", (int)stage, e);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: NIR->Xe: %s", e]);
        return ret;
    }

    if (inlineSamplers) {
        for (unsigned i = 0; i < NX_AIR_MAX_INLINE_SAMPLERS; i++) {
            const unsigned slot = bin.inline_sampler_slots[i];
            if (slot == 0xff)
                continue;
            if (!nx_inline_sampler(inlineInfo[i], &inlineSamplers[slot])) {
                nx_shader_bin_destroy(&bin);
                nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: unsupported inline sampler %u (raw 0x%llx)", i,
                    (unsigned long long)inlineInfo[i].raw_state[0]]);
                return -ENOTSUP;
            }
        }
    }

    nx_bo *bo = nx_bo_alloc(dev->_dev, bin.size, e, sizeof(e));
    if (!bo) {
        nx_shader_bin_destroy(&bin);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: code BO alloc: %s", e]);
        return -ENOMEM;
    }
    void *p = nx_bo_map(bo);
    if (!p) {
        nx_bo_free(dev->_dev, bo);
        nx_shader_bin_destroy(&bin);
        nx_fail(err, @"NativeXe: code BO map failed");
        return -EIO;
    }
    memcpy(p, bin.code, bin.size);
    __sync_synchronize();

    *out_bin = bin;
    *out_bo = bo;
    return 0;
}

uint32_t nx_render_cmd_format(MTLPixelFormat fmt)
{
    return nx_mtl_cmd_format(fmt);
}

uint32_t nx_render_ds_format(MTLPixelFormat depthFmt, MTLPixelFormat stencilFmt)
{
    if (depthFmt == MTLPixelFormatDepth32Float_Stencil8)
        return stencilFmt == MTLPixelFormatDepth32Float_Stencil8 ? NX_CMD_DS_DEPTH32_FLOAT_STENCIL8 : 0;
    if (depthFmt == MTLPixelFormatDepth24Unorm_Stencil8)
        return stencilFmt == MTLPixelFormatDepth24Unorm_Stencil8 ? NX_CMD_DS_DEPTH24_UNORM_STENCIL8 : 0;
    if (depthFmt == MTLPixelFormatDepth32Float)
        return stencilFmt == MTLPixelFormatInvalid ? NX_CMD_DS_DEPTH32_FLOAT
             : stencilFmt == MTLPixelFormatStencil8 ? NX_CMD_DS_DEPTH32_FLOAT_STENCIL8 : 0;
    if (depthFmt == MTLPixelFormatDepth16Unorm)
        return stencilFmt == MTLPixelFormatInvalid ? NX_CMD_DS_DEPTH16_UNORM
             : stencilFmt == MTLPixelFormatStencil8 ? NX_CMD_DS_DEPTH16_UNORM_STENCIL8 : 0;
    if (depthFmt == MTLPixelFormatInvalid && stencilFmt == MTLPixelFormatStencil8)
        return NX_CMD_DS_STENCIL8;
    return 0;
}

nx_cmd_sampler nx_cmd_sampler_from_mtl(NXSamplerState *s)
{
    nx_cmd_sampler c{};
    c.present = 1;
    c.normalized = s->_normalized ? 1 : 0;
    c.min_linear = s->_minLinear ? 1 : 0;
    c.mag_linear = s->_magLinear ? 1 : 0;
    c.mip_filter = s->_mipFilter;
    c.address_u = s->_address[0];
    c.address_v = s->_address[1];
    c.address_w = s->_address[2];
    c.border_color = s->_borderColor;
    c.max_anisotropy = s->_maxAnisotropy;
    c.lod_min = s->_lodMin;
    c.lod_max = s->_lodMax;
    c.lod_bias = s->_lodBias;
    return c;
}

} // namespace

@implementation NXSamplerState
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
@end

@implementation NXRenderPipelineState

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLRenderPipelineState), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (int)nx_compileWithError:(NSError **)err
{
    if (_compiled)
        return 0;
    if (!_vertexFunction || !_fragmentFunction || !_device || !_device->_dev) {
        nx_fail(err, @"NativeXe: render pipeline has no functions/device");
        return -EINVAL;
    }

    int ret = nx_pipeline_compile_stage(_device, _vertexFunction, NX_AIR_STAGE_VERTEX,
                                        &_vs_bin, &_vs_bo, nullptr, err);
    if (ret != 0)
        return ret;
    ret = nx_pipeline_compile_stage(_device, _fragmentFunction, NX_AIR_STAGE_FRAGMENT,
                                    &_fs_bin, &_fs_bo, _inlineSamplers, err);
    if (ret != 0) {
        if (_vs_bo) {
            nx_bo_free(_device->_dev, _vs_bo);
            _vs_bo = NULL;
        }
        nx_shader_bin_destroy(&_vs_bin);
        return ret;
    }
    _compiled = YES;
    nx_log_msg("render pipeline: vs=%zuB ps=%zuB vs_va=0x%llx ps_va=0x%llx",
               _vs_bin.size, _fs_bin.size,
               (unsigned long long)nx_bo_gpu_addr(_vs_bo),
               (unsigned long long)nx_bo_gpu_addr(_fs_bo));
    return 0;
}

- (void)dealloc
{
    if (_vs_bo && _device && _device->_dev)
        nx_bo_free(_device->_dev, _vs_bo);
    if (_fs_bo && _device && _device->_dev)
        nx_bo_free(_device->_dev, _fs_bo);
    _vs_bo = NULL;
    _fs_bo = NULL;
    nx_shader_bin_destroy(&_vs_bin);
    nx_shader_bin_destroy(&_fs_bin);
    _compiled = NO;
}

- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (id<MTLDevice>)device { return _device; }
- (MTLRenderPipelineReflection *)reflection { return nil; }

@end

@implementation NXRenderCommandEncoder

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLRenderCommandEncoder), sel) ||
        nx_install_protocol_stub(self, @protocol(MTLCommandEncoder), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }

- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)pipeline
{
    _pipeline = [pipeline isKindOfClass:[NXRenderPipelineState class]]
        ? (NXRenderPipelineState *)pipeline : nil;
}

- (void)setViewport:(MTLViewport)viewport
{
    _viewport = viewport;
    _haveViewport = YES;
}

- (void)setScissorRect:(MTLScissorRect)rect
{
    _scissor = rect;
    _haveScissor = YES;
}

- (nx_mtl_draw *)nx_addDraw:(MTLPrimitiveType)primitiveType
                      count:(NSUInteger)vertexCount instances:(NSUInteger)instanceCount
{
    if (_ended || _numDraws >= 64 || vertexCount == 0 || instanceCount == 0)
        return nullptr;
    nx_mtl_draw &d = _draws[_numDraws++];
    d.primitiveType = primitiveType;
    d.vertexCount = vertexCount;
    d.instanceCount = instanceCount;
    d.pipeline = _pipeline;
    for (unsigned i = 0; i < NX_MAX_RENDER_BUFFERS; i++) {
        d.vertexBuffers[i] = _vertexBuffers[i];
        d.fragmentBuffers[i] = _fragmentBuffers[i];
    }
    for (unsigned i = 0; i < NX_MAX_RENDER_TEXTURES; i++)
        d.fragmentTextures[i] = _fragmentTextures[i];
    for (unsigned i = 0; i < NX_MAX_RENDER_SAMPLERS; i++)
        d.fragmentSamplers[i] = _fragmentSamplers[i];
    d.depthState = _depthStencilState;
    d.stencilRefFront = _stencilRefFront;
    d.stencilRefBack = _stencilRefBack;
    d.depthBoundsEnable = _depthBoundsEnable;
    d.depthMinBound = _depthMinBound;
    d.depthMaxBound = _depthMaxBound;
    d.viewport = _viewport;
    d.haveViewport = _haveViewport;
    d.scissor = _scissor;
    d.haveScissor = _haveScissor;
    memcpy(d.blendColor, _blendColor, sizeof(d.blendColor));
    return &d;
}

- (void)setBlendColorRed:(float)red green:(float)green blue:(float)blue alpha:(float)alpha
{
    _blendColor[0] = red;
    _blendColor[1] = green;
    _blendColor[2] = blue;
    _blendColor[3] = alpha;
}

- (void)setDepthStencilState:(id<MTLDepthStencilState>)depthStencilState
{
    _depthStencilState = [depthStencilState isKindOfClass:[NXDepthStencilState class]] &&
        depthStencilState.device == _device
        ? (NXDepthStencilState *)depthStencilState : nil;
}

- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLRenderStages)stages
{
    if (fence && ![fence isKindOfClass:[NXFence class]])
        nx_log_msg("warning: ignoring foreign fence %p", fence);
    (void)stages;
}

- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLRenderStages)stages
{
    if (fence && ![fence isKindOfClass:[NXFence class]])
        nx_log_msg("warning: ignoring foreign fence %p", fence);
    (void)stages;
}

- (void)setStencilReferenceValue:(uint32_t)referenceValue
{
    _stencilRefFront = (uint8_t)(referenceValue & 0xffu);
    _stencilRefBack = (uint8_t)(referenceValue & 0xffu);
}

- (void)setStencilFrontReferenceValue:(uint32_t)frontReferenceValue
                   backReferenceValue:(uint32_t)backReferenceValue
{
    _stencilRefFront = (uint8_t)(frontReferenceValue & 0xffu);
    _stencilRefBack = (uint8_t)(backReferenceValue & 0xffu);
}

- (void)setDepthTestMinBound:(float)minBound maxBound:(float)maxBound
{
    _depthMinBound = minBound;
    _depthMaxBound = maxBound;
    _depthBoundsEnable = (minBound != 0.0f || maxBound != 1.0f);
}

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
           vertexStart:(NSUInteger)vertexStart vertexCount:(NSUInteger)vertexCount
         instanceCount:(NSUInteger)instanceCount baseInstance:(NSUInteger)baseInstance
{
    if (nx_mtl_draw *d = [self nx_addDraw:primitiveType count:vertexCount instances:instanceCount]) {
        d->vertexStart = vertexStart;
        d->baseInstance = baseInstance;
    }
}

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
           vertexStart:(NSUInteger)vertexStart vertexCount:(NSUInteger)vertexCount
         instanceCount:(NSUInteger)instanceCount
{
    [self drawPrimitives:primitiveType vertexStart:vertexStart vertexCount:vertexCount
           instanceCount:instanceCount baseInstance:0];
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instanceCount
                   baseVertex:(NSInteger)baseVertex baseInstance:(NSUInteger)baseInstance
{
    nx_mtl_draw *d = [self nx_addDraw:primitiveType count:indexCount instances:instanceCount];
    if (!d)
        return;
    d->indexed = YES;
    d->indexBuffer = nx_render_buffer(_device, indexBuffer);
    d->indexOffset = offset;
    d->indexSize = indexType == MTLIndexTypeUInt16 ? 2 : indexType == MTLIndexTypeUInt32 ? 4 : 0;
    d->baseVertex = baseVertex;
    d->baseInstance = baseInstance;
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instanceCount
{
    [self drawIndexedPrimitives:primitiveType indexCount:indexCount indexType:indexType
                    indexBuffer:indexBuffer indexBufferOffset:offset instanceCount:instanceCount
                     baseVertex:0 baseInstance:0];
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)offset
{
    [self drawIndexedPrimitives:primitiveType indexCount:indexCount indexType:indexType
                    indexBuffer:indexBuffer indexBufferOffset:offset instanceCount:1];
}

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
           vertexStart:(NSUInteger)vertexStart
           vertexCount:(NSUInteger)vertexCount
{
    [self drawPrimitives:primitiveType vertexStart:vertexStart vertexCount:vertexCount
           instanceCount:1];
}

- (void)endEncoding { _ended = YES; }

- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS)
        _vertexBuffers[index] = {nx_render_buffer(_device, buffer), offset};
}
- (void)setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS)
        _vertexBuffers[index].offset = offset;
}
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS)
        _vertexBuffers[index] = {nx_render_bytes(_device, bytes, length), 0};
}
- (void)setFragmentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS)
        _fragmentBuffers[index] = {nx_render_buffer(_device, buffer), offset};
}
- (void)setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS)
        _fragmentBuffers[index].offset = offset;
}
- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS)
        _fragmentBuffers[index] = {nx_render_bytes(_device, bytes, length), 0};
}
- (void)setFragmentTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_TEXTURES)
        _fragmentTextures[index] = [texture isKindOfClass:[NXTexture class]] &&
            texture.device == _device ? (NXTexture *)texture : nil;
}
- (void)setVertexTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
    (void)texture; (void)index;
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_SAMPLERS)
        _fragmentSamplers[index] = [sampler isKindOfClass:[NXSamplerState class]] &&
            sampler.device == _device ? (NXSamplerState *)sampler : nil;
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index
{
    (void)sampler; (void)index;
}

- (int)nx_executeWithError:(NSError **)err
{
    if (!_device || !_device->_dev || !_colorTexture || !_colorTexture->_bo) {
        nx_fail(err, @"NativeXe: render encoder has no color texture/device");
        return -EINVAL;
    }
    const MTLPixelFormat colorFmt = _colorTexture->_pixelFormat;
    if (!nx_mtl_format_renderable(colorFmt)) {
        nx_fail(err, @"NativeXe: unsupported render target pixel format");
        return -ENOTSUP;
    }

    NXDevice *dev = _device;
    nx_cmd_render_target rt = {};
    rt.addr = nx_bo_gpu_addr(_colorTexture->_bo);
    rt.width = (uint32_t)_colorTexture->_width;
    rt.height = (uint32_t)_colorTexture->_height;
    rt.pitch = (uint32_t)_colorTexture->_bytesPerRow;
    rt.format = nx_render_cmd_format(colorFmt);
    rt.mocs = 0;
    rt.levels = (uint32_t)_colorTexture.mipmapLevelCount;
    if (_colorTexture->_buffer) {
        rt.offset = _colorTexture->_bufferOffset;
        rt.buffer_size = nx_bo_size(_colorTexture->_bo);
    }

    const MTLPixelFormat passDepthFmt = _depthTexture ? _depthTexture->_pixelFormat
                                                      : MTLPixelFormatInvalid;
    MTLPixelFormat passStencilFmt = MTLPixelFormatInvalid;
    if (passDepthFmt == MTLPixelFormatDepth32Float_Stencil8 ||
        passDepthFmt == MTLPixelFormatDepth24Unorm_Stencil8) {
        passStencilFmt = passDepthFmt;
    } else if (_stencilTexture) {
        passStencilFmt = _stencilTexture->_pixelFormat;
    }
    const bool hasDepth = _depthTexture != nil;
    const bool hasStencil = passStencilFmt != MTLPixelFormatInvalid;
    nx_bo *depthBo = hasDepth ? _depthTexture->_bo : NULL;
    nx_bo *stencilBo = NULL;
    if (hasStencil) {
        if (passDepthFmt == MTLPixelFormatDepth32Float_Stencil8 ||
            passDepthFmt == MTLPixelFormatDepth24Unorm_Stencil8)
            stencilBo = _depthTexture->_stencil_bo;
        else
            stencilBo = _stencilTexture->_stencil_bo ? _stencilTexture->_stencil_bo
                                                     : _stencilTexture->_bo;
    }
    const uint32_t dsFormat = nx_render_ds_format(passDepthFmt, passStencilFmt);
    if ((hasDepth && !depthBo) || (hasStencil && !stencilBo) ||
        ((hasDepth || hasStencil) && !dsFormat)) {
        nx_fail(err, @"NativeXe: invalid depth/stencil attachments");
        return -EINVAL;
    }

    const bool clearColor = _loadAction == MTLLoadActionClear;
    const bool clearDepth = hasDepth && _depthLoadAction == MTLLoadActionClear;
    const bool clearStencil = hasStencil && _stencilLoadAction == MTLLoadActionClear;
    float clearDepthValue = (float)_clearDepth;
    if (clearDepth) {
        if (clearDepthValue != clearDepthValue) {
            nx_fail(err, @"NativeXe: invalid depth clear value");
            return -EINVAL;
        }
        if (clearDepthValue < 0.0f) clearDepthValue = 0.0f;
        if (clearDepthValue > 1.0f) clearDepthValue = 1.0f;
    }
    const uint8_t clearStencilValue = (uint8_t)(_clearStencil & 0xffu);

    int ret = 0;

    struct Job {
        NXRenderPipelineState *ps;
        uint32_t x, y, w, h;
        uint32_t vertex_count, instance_count, first_vertex;
        NXBuffer *vertex_buffer;
        NSUInteger vertex_offset;
        NXTexture *textures[NX_MAX_RENDER_TEXTURES];
        bool reads_target;
        NXSamplerState *samplers[NX_MAX_RENDER_SAMPLERS];
        const nx_mtl_draw *draw;
        NXDepthStencilState *depth_state;
        uint8_t stencil_ref_front, stencil_ref_back;
        BOOL scissor_enable;
        MTLScissorRect scissor;
        BOOL bounds_enable;
        float bounds_min, bounds_max;
        BOOL clear_write_depth, clear_write_stencil;
        uint8_t clear_stencil;
    };
    Job jobs[65];
    unsigned njobs = 0;
    NXTexture *targetSnapshot = nil;

    if (clearColor || clearDepth || clearStencil) {
        NXRenderPipelineState *cps = [dev nx_clearPipelineWithColorFormat:colorFmt
                                                               writeColor:clearColor
                                                                    color:_clearColor
                                                              depthFormat:passDepthFmt
                                                               writeDepth:clearDepth
                                                               clearDepth:clearDepthValue
                                                            stencilFormat:passStencilFmt
                                                             writeStencil:clearStencil
                                                           clearStencil:clearStencilValue
                                                                    error:err];
        if (!cps)
            return -EINVAL;
        Job clearJob{};
        clearJob.ps = cps;
        clearJob.w = rt.width;
        clearJob.h = rt.height;
        clearJob.vertex_count = 3;
        clearJob.instance_count = 1;
        clearJob.clear_write_depth = clearDepth;
        clearJob.clear_write_stencil = clearStencil;
        clearJob.clear_stencil = clearStencilValue;
        jobs[njobs++] = clearJob;
    }

    for (unsigned i = 0; i < _numDraws; i++) {
        const nx_mtl_draw &dr = _draws[i];
        NXRenderPipelineState *ps = dr.pipeline;
        if (!ps || ps->_device != dev || ps->_pixelFormat != colorFmt) {
            nx_fail(err, @"NativeXe: draw pipeline must match the device and color attachment format");
            return -EINVAL;
        }
        if (ps->_depthFormat != passDepthFmt || ps->_stencilFormat != passStencilFmt) {
            nx_fail(err, @"NativeXe: draw pipeline depth/stencil attachment format does not match the render pass");
            return -EINVAL;
        }
        if (dr.primitiveType != MTLPrimitiveTypeTriangle ||
            dr.vertexStart > UINT32_MAX || dr.vertexCount > UINT32_MAX ||
            dr.vertexStart + dr.vertexCount - 1 > UINT32_MAX ||
            dr.instanceCount > UINT32_MAX || dr.baseInstance > UINT32_MAX ||
            dr.baseInstance + dr.instanceCount - 1 > UINT32_MAX ||
            dr.baseVertex < INT32_MIN || dr.baseVertex > INT32_MAX) {
            nx_fail(err, @"NativeXe: unsupported draw parameters");
            return -ENOTSUP;
        }
        if (dr.depthState && dr.depthState->_device != dev) {
            nx_fail(err, @"NativeXe: depth/stencil state belongs to another device");
            return -EINVAL;
        }
        if (dr.depthBoundsEnable &&
            (!hasDepth || !(dr.depthMinBound >= 0.0f) || !(dr.depthMaxBound <= 1.0f) ||
             !(dr.depthMinBound <= dr.depthMaxBound))) {
            nx_fail(err, @"NativeXe: invalid depth test bounds or missing depth attachment");
            return -EINVAL;
        }
        if (dr.indexed) {
            NXBuffer *indices = dr.indexBuffer;
            if (!indices || !dr.indexSize || (dr.indexOffset % dr.indexSize) ||
                dr.indexOffset > indices->_length ||
                dr.vertexCount > (indices->_length - dr.indexOffset) / dr.indexSize ||
                dr.vertexCount > UINT32_MAX / dr.indexSize) {
                nx_fail(err, @"NativeXe: invalid index buffer, type, alignment or range");
                return -EINVAL;
            }
        }
        if ([ps nx_compileWithError:err] != 0)
            return -EINVAL;
        if (!nx_validate_render_constants(ps->_vs_bin, dr.vertexBuffers, @"vertex", err) ||
            !nx_validate_render_constants(ps->_fs_bin, dr.fragmentBuffers, @"fragment", err))
            return -EINVAL;
        const nx_mtl_buffer_binding &vertexBinding = dr.vertexBuffers[ps->_vertexBufferIndex];
        NXBuffer *vertex = ps->_vertexStride ? vertexBinding.buffer : nil;
        if (ps->_vertexStride && (!vertex || vertexBinding.offset >= vertex->_length ||
                                 vertex->_length - vertexBinding.offset > UINT32_MAX ||
                                 vertexBinding.offset % sizeof(float))) {
            nx_fail(err, [NSString stringWithFormat: @"NativeXe: missing or invalid vertex buffer at index %lu",
                                                      (unsigned long)ps->_vertexBufferIndex]);
            return -EINVAL;
        }
        bool readsTarget = false;
        for (unsigned slot = 0; slot < NX_MAX_RENDER_TEXTURES; slot++) {
            if (!ps->_fs_bin.texture_bti[slot])
                continue;
            NXTexture *texture = dr.fragmentTextures[slot];
            const bool fmt_ok = texture && nx_mtl_format_supported(texture->_pixelFormat);
            const unsigned dimension = ps->_fs_bin.texture_dimension[slot];
            const bool type_ok = texture &&
                ((dimension == 1 && texture->_textureType == MTLTextureType1DArray &&
                  texture->_pixelFormat == MTLPixelFormatR32Float) ||
                 (dimension == 2 && texture->_textureType == MTLTextureType2D) ||
                 (dimension == 3 && texture->_textureType == MTLTextureType3D));
            const bool sharesTargetBuffer = texture && texture->_buffer && _colorTexture->_buffer &&
                texture->_bo == _colorTexture->_bo &&
                texture->_bufferOffset < _colorTexture->_bufferOffset + _colorTexture->_allocSize &&
                _colorTexture->_bufferOffset < texture->_bufferOffset + texture->_allocSize;
            const bool aliasesTarget = sharesTargetBuffer || texture == _colorTexture ||
                (texture && texture->_surface && texture->_surface == _colorTexture->_surface);
            const bool canSnapshot = aliasesTarget && texture->_cpu && _colorTexture->_cpu &&
                texture->_pixelFormat == colorFmt && texture->_width == _colorTexture->_width &&
                texture->_height == _colorTexture->_height && texture->_cpu == _colorTexture->_cpu &&
                texture->_bytesPerRow == _colorTexture->_bytesPerRow && texture.mipmapLevelCount == 1;
            if (!texture || !type_ok || !fmt_ok || (aliasesTarget && !canSnapshot) ||
                !(texture->_usage == MTLTextureUsageUnknown ||
                  (texture->_usage & MTLTextureUsageShaderRead)) ||
                texture == _depthTexture || texture == _stencilTexture) {
                nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: missing or invalid fragment texture at index %u: present=%d expectedDim=%u type=%lu "
                     "format=%lu usage=0x%lx aliasesTarget=%d", slot, texture != nil, dimension,
                    (unsigned long)texture.textureType, (unsigned long)texture.pixelFormat,
                    (unsigned long)texture.usage, aliasesTarget]);
                return -EINVAL;
            }
            readsTarget |= aliasesTarget;
        }
        for (unsigned slot = 0; slot < NX_MAX_RENDER_SAMPLERS; slot++) {
            if (!(ps->_fs_bin.sampler_used_mask & (1u << slot)) || ps->_inlineSamplers[slot].present)
                continue;
            NXSamplerState *sampler = dr.fragmentSamplers[slot];
            if (!sampler || sampler->_device != dev) {
                nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: missing or invalid fragment sampler at index %u", slot]);
                return -EINVAL;
            }
        }
        uint32_t vx = 0, vy = 0, vw = rt.width, vh = rt.height;
        if (dr.haveViewport) {
            vx = (uint32_t)lround(dr.viewport.originX);
            vy = (uint32_t)lround(dr.viewport.originY);
            vw = (uint32_t)lround(dr.viewport.width);
            vh = (uint32_t)lround(dr.viewport.height);
        }
        if (!vw || !vh || vx >= rt.width || vy >= rt.height) {
            nx_fail(err, @"NativeXe: invalid viewport");
            return -EINVAL;
        }
        if (vw > rt.width - vx) vw = rt.width - vx;
        if (vh > rt.height - vy) vh = rt.height - vy;
        Job j{};
        j.ps = ps;
        j.x = vx; j.y = vy; j.w = vw; j.h = vh;
        j.vertex_count = (uint32_t)dr.vertexCount;
        j.instance_count = (uint32_t)dr.instanceCount;
        j.first_vertex = (uint32_t)dr.vertexStart;
        j.vertex_buffer = vertex;
        j.vertex_offset = vertexBinding.offset;
        if (readsTarget && !targetSnapshot) {
            MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:colorFmt
                width:rt.width height:rt.height mipmapped:NO];
            desc.usage = MTLTextureUsageShaderRead;
            targetSnapshot = [[NXTexture alloc] initWithDevice:dev descriptor:desc];
            if (!targetSnapshot) {
                nx_fail(err, @"NativeXe: failed to allocate render-target snapshot");
                return -ENOMEM;
            }
        }
        j.reads_target = readsTarget;
        for (unsigned slot = 0; slot < NX_MAX_RENDER_TEXTURES; slot++) {
            NXTexture *tex = dr.fragmentTextures[slot];
            j.textures[slot] = readsTarget && tex && tex->_cpu == _colorTexture->_cpu
                ? targetSnapshot : tex;
        }
        for (unsigned slot = 0; slot < NX_MAX_RENDER_SAMPLERS; slot++)
            j.samplers[slot] = dr.fragmentSamplers[slot];
        j.draw = &dr;
        j.depth_state = dr.depthState;
        j.scissor_enable = dr.haveScissor;
        j.scissor = dr.scissor;
        j.stencil_ref_front = dr.stencilRefFront;
        j.stencil_ref_back = dr.stencilRefBack;
        j.bounds_enable = dr.depthBoundsEnable;
        j.bounds_min = dr.depthMinBound;
        j.bounds_max = dr.depthMaxBound;
        jobs[njobs++] = j;
    }

    if (!njobs)
        return 0;
    char berr[256] = {};
    nx_bo *state_bo = nx_bo_alloc(dev->_dev, NX_CMD_STATE_MEM_SIZE, berr, sizeof(berr));
    if (!state_bo) {
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: state BO alloc: %s", berr]);
        return -ENOMEM;
    }
    nx_cmd_state_mem state = {nx_bo_map(state_bo), nx_bo_gpu_addr(state_bo), dev->_devinfo.pci_device};
    if (!state.map) {
        nx_bo_free(dev->_dev, state_bo);
        nx_fail(err, @"NativeXe: state BO map failed");
        return -EIO;
    }
    for (unsigned j = 0; j < njobs && ret == 0; j++) {
        const Job &job = jobs[j];
        if (job.reads_target) {
            // Each preceding job has completed its flush and GEM_WAIT.
            const auto *src = (const uint8_t *)_colorTexture->_cpu;
            auto *dst = (uint8_t *)targetSnapshot->_cpu;
            const size_t rowBytes = (size_t)rt.width * _colorTexture->_bpp;
            for (uint32_t y = 0; y < rt.height; y++)
                memcpy(dst + y * targetSnapshot->_bytesPerRow,
                       src + y * rt.pitch, rowBytes);
        }
        nx_cmd_draw_3d d = {};
        d.state = &state;
        d.rt = rt;
        d.pipe.vs_addr = nx_bo_gpu_addr(job.ps->_vs_bo);
        d.pipe.vs_size = job.ps->_vs_bin.size;
        d.pipe.vs = job.ps->_vs_bin.vs;
        d.pipe.ps_addr = nx_bo_gpu_addr(job.ps->_fs_bo);
        d.pipe.ps_size = job.ps->_fs_bin.size;
        d.pipe.ps = job.ps->_fs_bin.ps;
        d.x = job.x; d.y = job.y; d.width = job.w; d.height = job.h;
        d.vertex_count = job.vertex_count;
        d.instance_count = job.instance_count;
        d.first_vertex = job.first_vertex;
        d.topology = 0;
        d.flip_y = 1;
        if (job.scissor_enable) {
            uint32_t sx = job.scissor.x, sy = job.scissor.y;
            uint32_t sw = job.scissor.width, sh = job.scissor.height;
            if (!sw || !sh || sx >= rt.width || sy >= rt.height) {
                nx_fail(err, @"NativeXe: invalid scissor rect");
                ret = -EINVAL;
                break;
            }
            if (sw > rt.width - sx) sw = rt.width - sx;
            if (sh > rt.height - sy) sh = rt.height - sy;
            d.have_scissor = 1;
            d.scissor_x = sx;
            d.scissor_y = sy;
            d.scissor_width = sw;
            d.scissor_height = sh;
        }
        d.blend = job.ps->_blend;
        nx_bo *bos[64] = {state_bo, _colorTexture->_bo, job.ps->_vs_bo, job.ps->_fs_bo};
        size_t n_bos = 4;
        if (dsFormat) {
            d.ds.format = dsFormat;
            d.ds.has_depth = hasDepth ? 1u : 0u;
            d.ds.has_stencil = hasStencil ? 1u : 0u;
            d.ds.width = rt.width;
            d.ds.height = rt.height;
            if (hasDepth)
                d.ds.depth_addr = nx_bo_gpu_addr(depthBo);
            if (hasStencil)
                d.ds.stencil_addr = nx_bo_gpu_addr(stencilBo);
            if (!job.draw) {
                d.ds.depth_compare = NX_CMP_ALWAYS;
                if (job.clear_write_depth) {
                    d.ds.depth_test = 1;
                    d.ds.depth_write = 1;
                }
                if (job.clear_write_stencil) {
                    nx_cmd_stencil_face face{};
                    face.compare = NX_CMP_ALWAYS;
                    face.fail = NX_STENCIL_REPLACE;
                    face.depth_fail = NX_STENCIL_REPLACE;
                    face.pass = NX_STENCIL_REPLACE;
                    face.read_mask = 0xff;
                    face.write_mask = 0xff;
                    d.ds.stencil_test = 1;
                    d.ds.stencil_write = 1;
                    d.ds.double_sided = 0;
                    d.ds.front = face;
                    d.ds.back = face;
                    d.ds.ref_front = job.clear_stencil;
                    d.ds.ref_back = job.clear_stencil;
                }
            } else {
                NXDepthStencilState *st = job.depth_state;
                d.ds.depth_test = hasDepth ? 1 : 0;
                d.ds.depth_write = (hasDepth && st && st->_depth_write) ? 1 : 0;
                d.ds.depth_compare = (hasDepth && st) ? st->_depth_compare : NX_CMP_ALWAYS;
                if (hasStencil) {
                    nx_cmd_stencil_face f{};
                    if (st) {
                        f = st->_front;
                    } else {
                        f.compare = NX_CMP_ALWAYS;
                        f.fail = NX_STENCIL_KEEP;
                        f.depth_fail = NX_STENCIL_KEEP;
                        f.pass = NX_STENCIL_KEEP;
                        f.read_mask = 0xff;
                        f.write_mask = 0xff;
                    }
                    const bool dsided = st && st->_double_sided;
                    const nx_cmd_stencil_face b = dsided ? st->_back : f;
                    d.ds.front = f;
                    d.ds.back = b;
                    d.ds.double_sided = dsided ? 1u : 0u;
                    d.ds.stencil_test = 1;
                    const bool writes =
                        (f.fail != NX_STENCIL_KEEP || f.depth_fail != NX_STENCIL_KEEP ||
                         f.pass != NX_STENCIL_KEEP ||
                         (dsided && (b.fail != NX_STENCIL_KEEP || b.depth_fail != NX_STENCIL_KEEP ||
                                     b.pass != NX_STENCIL_KEEP))) &&
                        (f.write_mask != 0 || (dsided && b.write_mask != 0));
                    d.ds.stencil_write = writes ? 1u : 0u;
                    d.ds.ref_front = job.stencil_ref_front;
                    d.ds.ref_back = job.stencil_ref_back;
                }
                if (hasDepth && job.bounds_enable) {
                    d.ds.bounds_enable = 1;
                    d.ds.bounds_min = job.bounds_min;
                    d.ds.bounds_max = job.bounds_max;
                }
            }
            if (hasDepth)
                nx_add_render_bo(bos, &n_bos, depthBo);
            if (hasStencil)
                nx_add_render_bo(bos, &n_bos, stencilBo);
        }
        if (job.vertex_buffer) {
            d.vertex_buffer = {nx_bo_gpu_addr(job.vertex_buffer->_bo) + job.vertex_offset,
                               (uint32_t)(job.vertex_buffer->_length - job.vertex_offset),
                               job.ps->_vertexStride};
            memcpy(d.attributes, job.ps->_vertexAttributes, sizeof(d.attributes));
            nx_add_render_bo(bos, &n_bos, job.vertex_buffer->_bo);
        }
        if (job.draw) {
            for (unsigned slot = 0; slot < NX_MAX_RENDER_TEXTURES; slot++) {
                const uint8_t bti = job.ps->_fs_bin.texture_bti[slot];
                if (!bti)
                    continue;
                NXTexture *tex = job.textures[slot];
                nx_cmd_render_target &st = d.sampled_textures[slot];
                st.addr = nx_bo_gpu_addr(tex->_bo);
                st.width = (uint32_t)tex->_width;
                st.height = (uint32_t)tex->_height;
                st.pitch = (uint32_t)tex->_bytesPerRow;
                st.format = nx_render_cmd_format(tex->_pixelFormat);
                st.mocs = 0;
                st.dim_1d = tex->_textureType == MTLTextureType1DArray ? 1u : 0u;
                st.array_len = (uint32_t)(tex->_arrayLength ? tex->_arrayLength : 1);
                st.levels = (uint32_t)tex.mipmapLevelCount;
                if (tex->_textureType == MTLTextureType3D)
                    st.volume_depth = (uint32_t)tex->_depth;
                if (tex->_buffer) {
                    st.offset = tex->_bufferOffset;
                    st.buffer_size = nx_bo_size(tex->_bo);
                }
                d.texture_bti[slot] = bti;
                nx_add_render_bo(bos, &n_bos, tex->_bo);
            }
            for (unsigned slot = 0; slot < NX_MAX_RENDER_SAMPLERS; slot++) {
                if (!(job.ps->_fs_bin.sampler_used_mask & (1u << slot)))
                    continue;
                d.samplers[slot] = job.ps->_inlineSamplers[slot].present
                    ? job.ps->_inlineSamplers[slot] : nx_cmd_sampler_from_mtl(job.samplers[slot]);
            }
            memcpy(d.blend_color, job.draw->blendColor, sizeof(d.blend_color));
            d.base_instance = (uint32_t)job.draw->baseInstance;
            if (job.draw->indexed) {
                const nx_mtl_draw &draw = *job.draw;
                nx_bo *indices = draw.indexBuffer->_bo;
                d.indices = {nx_bo_gpu_addr(indices) + draw.indexOffset,
                             (uint32_t)(draw.vertexCount * draw.indexSize),
                             (uint32_t)draw.indexSize,
                             (int32_t)draw.baseVertex};
                nx_add_render_bo(bos, &n_bos, indices);
            }
            nx_bind_render_constants(job.ps->_vs_bin, job.draw->vertexBuffers, d.vs_constants,
                                     bos, &n_bos);
            nx_bind_render_constants(job.ps->_fs_bin, job.draw->fragmentBuffers, d.ps_constants,
                                     bos, &n_bos);
        }
        if (n_bos >= 63) {
            ret = -ENOMEM;
            nx_fail(err, @"NativeXe: too many BOs in render job");
            break;
        }

        nx_cmd_buf *cb = nx_cmd_create(512);
        if (!cb) {
            ret = -ENOMEM;
            nx_fail(err, @"NativeXe: nx_cmd_create failed");
            break;
        }

        ret = nx_cmd_render_draw(cb, &d);
        if (ret == 0 && ((nx_cmd_len(cb) + 1) & 1))
            ret = nx_cmd_noop(cb, 1);
        if (ret == 0)
            ret = nx_cmd_batch_end(cb);
        if (ret != 0) {
            nx_cmd_destroy(cb);
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: render command emit failed (%d)", ret]);
            break;
        }

        const size_t n_dw = nx_cmd_len(cb);
        nx_bo *batch = nx_bo_alloc(dev->_dev, n_dw * sizeof(uint32_t), berr, sizeof(berr));
        if (!batch) {
            nx_cmd_destroy(cb);
            ret = -ENOMEM;
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: batch BO alloc: %s", berr]);
            break;
        }
        bos[n_bos++] = batch;

        nx_submit sub = {};
        sub.cmd = nx_cmd_data(cb);
        sub.cmd_dwords = n_dw;
        sub.bos = bos;
        sub.n_bos = n_bos;
        sub.ring = NX_RING_RENDER;

        nx_log_msg("render job %u/%u: %s, PS %zu bytes, %u vertices, %ux%u viewport",
                   j + 1, njobs, job.ps->_fragmentFunction->_name.UTF8String ?: "?",
                   d.pipe.ps_size, d.vertex_count, d.width, d.height);
        __sync_synchronize();
        ret = nx_submit_exec(dev->_dev, &sub, berr, sizeof(berr));
        nx_bo_free(dev->_dev, batch);
        nx_cmd_destroy(cb);
        if (ret != 0) {
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: render submit failed: %s", berr]);
            break;
        }
    }

    nx_bo_free(dev->_dev, state_bo);
    __sync_synchronize();
    return ret;
}

@end
