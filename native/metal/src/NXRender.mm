// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXRenderPipelineState / NXRenderCommandEncoder（M2：单 color attachment 3D）。

#import "NXMetal.h"

#include "nx_cmd.h"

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
        constants[slot] = {nx_bo_gpu_addr(buffer->_bo) + offset, size};
        nx_add_render_bo(bos, count, buffer->_bo);
    }
}

int nx_pipeline_compile_stage(NXDevice *dev, NXFunction *fn, nx_air_stage stage,
                              nx_shader_bin *out_bin, nx_bo **out_bo, NSError **err)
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
    struct nir_shader *nir = nx_air_to_nir_ex(fn->_library->_module, fn->_index,
                                              opts, &aopts, e, sizeof(e));
    if (!nir) {
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: AIR->NIR: %s", e]);
        return -EINVAL;
    }

    nx_shader_bin bin = {};
    nx_devinfo devinfo = dev->_devinfo;
    int ret = nx_compile(stage, &devinfo, nir, &bin, e, sizeof(e));
    nx_nir_destroy(nir);
    if (ret != 0) {
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: NIR->Xe: %s", e]);
        return ret;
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
                                        &_vs_bin, &_vs_bo, err);
    if (ret != 0)
        return ret;
    ret = nx_pipeline_compile_stage(_device, _fragmentFunction, NX_AIR_STAGE_FRAGMENT,
                                    &_fs_bin, &_fs_bo, err);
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

- (void)setScissorRect:(MTLScissorRect)rect { (void)rect; }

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
    d.fragmentTexture = _fragmentTexture;
    d.fragmentSampler = _fragmentSampler;
    d.viewport = _viewport;
    d.haveViewport = _haveViewport;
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
    if (index == 0)
        _fragmentTexture = [texture isKindOfClass:[NXTexture class]] && texture.device == _device
            ? (NXTexture *)texture : nil;
}
- (void)setVertexTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
    (void)texture; (void)index;
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index
{
    if (index == 0)
        _fragmentSampler = [sampler isKindOfClass:[NXSamplerState class]] && sampler.device == _device
            ? (NXSamplerState *)sampler : nil;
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
    if (_colorTexture->_pixelFormat != MTLPixelFormatBGRA8Unorm &&
        _colorTexture->_pixelFormat != MTLPixelFormatRGBA8Unorm) {
        nx_fail(err, @"NativeXe: unsupported render target pixel format");
        return -ENOTSUP;
    }

    NXDevice *dev = _device;
    nx_cmd_render_target rt = {};
    rt.addr = nx_bo_gpu_addr(_colorTexture->_bo);
    rt.width = (uint32_t)_colorTexture->_width;
    rt.height = (uint32_t)_colorTexture->_height;
    rt.pitch = (uint32_t)_colorTexture->_bytesPerRow;
    rt.format = _colorTexture->_pixelFormat == MTLPixelFormatBGRA8Unorm
        ? NX_CMD_RT_BGRA8 : NX_CMD_RT_RGBA8;
    rt.mocs = 0;

    int ret = 0;

    struct Job {
        NXRenderPipelineState *ps;
        uint32_t x, y, w, h;
        uint32_t vertex_count, instance_count, first_vertex;
        NXBuffer *vertex_buffer;
        NSUInteger vertex_offset;
        NXTexture *texture;
        NXSamplerState *sampler;
        const nx_mtl_draw *draw;
    };
    Job jobs[65];
    unsigned njobs = 0;

    if (_loadAction == MTLLoadActionClear) {
        NXRenderPipelineState *cps = [dev nx_clearPipelineForFormat:_colorTexture->_pixelFormat
                                                              color:_clearColor error:err];
        if (!cps)
            return -EINVAL;
        jobs[njobs++] = Job{ cps, 0, 0, rt.width, rt.height, 3, 1 };
    }
    for (unsigned i = 0; i < _numDraws; i++) {
        const nx_mtl_draw &dr = _draws[i];
        NXRenderPipelineState *ps = dr.pipeline;
        if (!ps || ps->_device != dev || ps->_pixelFormat != _colorTexture->_pixelFormat) {
            nx_fail(err, @"NativeXe: draw pipeline must match the device and color attachment format");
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
        const nx_mtl_buffer_binding &vertexBinding = dr.vertexBuffers[0];
        NXBuffer *vertex = ps->_vertexStride ? vertexBinding.buffer : nil;
        if (ps->_vertexStride && (!vertex || vertexBinding.offset >= vertex->_length ||
                                 vertex->_length - vertexBinding.offset > UINT32_MAX ||
                                 vertexBinding.offset % sizeof(float))) {
            nx_fail(err, @"NativeXe: missing or invalid vertex buffer at index 0");
            return -EINVAL;
        }
        NXTexture *texture = ps->_fs_bin.surface_count ? dr.fragmentTexture : nil;
        NXSamplerState *sampler = ps->_fs_bin.sampler_count ? dr.fragmentSampler : nil;
        if (ps->_fs_bin.surface_count &&
            (!texture || !sampler || !(texture->_usage == MTLTextureUsageUnknown ||
                                       (texture->_usage & MTLTextureUsageShaderRead)) ||
             texture == _colorTexture ||
             (texture->_surface && texture->_surface == _colorTexture->_surface))) {
            nx_fail(err, @"NativeXe: missing or invalid fragment texture and sampler at index 0");
            return -EINVAL;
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
        jobs[njobs++] = Job{ ps, vx, vy, vw, vh, (uint32_t)dr.vertexCount,
                             (uint32_t)dr.instanceCount, (uint32_t)dr.vertexStart,
                             vertex, vertexBinding.offset, texture, sampler, &dr };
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
        d.blend = job.ps->_blend;
        nx_bo *bos[8 + 2 * NX_MAX_RENDER_BUFFERS] =
            {state_bo, _colorTexture->_bo, job.ps->_vs_bo, job.ps->_fs_bo};
        size_t n_bos = 4;
        if (job.vertex_buffer) {
            d.vertex_buffer = {nx_bo_gpu_addr(job.vertex_buffer->_bo) + job.vertex_offset,
                               (uint32_t)(job.vertex_buffer->_length - job.vertex_offset),
                               job.ps->_vertexStride};
            memcpy(d.attributes, job.ps->_vertexAttributes, sizeof(d.attributes));
            nx_add_render_bo(bos, &n_bos, job.vertex_buffer->_bo);
        }
        if (job.texture) {
            NXTexture *tex = job.texture;
            d.sampled_texture = {nx_bo_gpu_addr(tex->_bo), (uint32_t)tex->_width,
                                 (uint32_t)tex->_height, (uint32_t)tex->_bytesPerRow,
                                 tex->_pixelFormat == MTLPixelFormatBGRA8Unorm
                                    ? NX_CMD_RT_BGRA8 : NX_CMD_RT_RGBA8, 0};
            d.sampler_min_linear = job.sampler->_minLinear;
            d.sampler_mag_linear = job.sampler->_magLinear;
            d.sampler_max_lod = job.sampler->_maxLOD;
            nx_add_render_bo(bos, &n_bos, tex->_bo);
        }
        if (job.draw) {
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
