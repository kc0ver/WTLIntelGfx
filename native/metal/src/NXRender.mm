// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXRenderPipelineState / NXRenderCommandEncoder（M2：单 color attachment 3D）。

#import "NXMetal.h"

#include "nx_cmd.h"

#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

namespace {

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

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
           vertexStart:(NSUInteger)vertexStart
           vertexCount:(NSUInteger)vertexCount
         instanceCount:(NSUInteger)instanceCount
{
    if (_ended || _numDraws >= 64 || vertexCount == 0)
        return;
    nx_mtl_draw &d = _draws[_numDraws++];
    d.primitiveType = primitiveType;
    d.vertexStart = vertexStart;
    d.vertexCount = vertexCount;
    d.instanceCount = instanceCount ? instanceCount : 1;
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
    (void)buffer; (void)offset; (void)index;
}
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    (void)bytes; (void)length; (void)index;
}
- (void)setFragmentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    (void)buffer; (void)offset; (void)index;
}
- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    (void)bytes; (void)length; (void)index;
}
- (void)setFragmentTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
    (void)texture; (void)index;
}
- (void)setVertexTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
    (void)texture; (void)index;
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index
{
    (void)sampler; (void)index;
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
    char berr[256] = {};
    nx_bo *state_bo = nx_bo_alloc(dev->_dev, NX_CMD_STATE_MEM_SIZE, berr, sizeof(berr));
    if (!state_bo) {
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: state BO alloc: %s", berr]);
        return -ENOMEM;
    }
    void *state_map = nx_bo_map(state_bo);
    if (!state_map) {
        nx_bo_free(dev->_dev, state_bo);
        nx_fail(err, @"NativeXe: state BO map failed");
        return -EIO;
    }

    nx_cmd_state_mem state = {};
    state.map = state_map;
    state.gpu_addr = nx_bo_gpu_addr(state_bo);
    state.pci_device = 0x7D51;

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
        uint32_t vertex_count, instance_count;
    };
    Job jobs[65];
    unsigned njobs = 0;

    if (_loadAction == MTLLoadActionClear) {
        NXRenderPipelineState *cps = [dev nx_clearPipelineForFormat:_colorTexture->_pixelFormat
                                                              color:_clearColor error:err];
        if (!cps) {
            nx_bo_free(dev->_dev, state_bo);
            return -EINVAL;
        }
        jobs[njobs++] = Job{ cps, 0, 0, rt.width, rt.height, 3, 1 };
    }
    for (unsigned i = 0; i < _numDraws; i++) {
        const nx_mtl_draw &dr = _draws[i];
        if (!_pipeline) {
            nx_fail(err, @"NativeXe: draw without render pipeline");
            nx_bo_free(dev->_dev, state_bo);
            return -EINVAL;
        }
        if (dr.primitiveType != MTLPrimitiveTypeTriangle) {
            nx_fail(err, @"NativeXe: M2 supports triangle list draws only");
            nx_bo_free(dev->_dev, state_bo);
            return -ENOTSUP;
        }
        if ([_pipeline nx_compileWithError:err] != 0) {
            nx_bo_free(dev->_dev, state_bo);
            return -EINVAL;
        }
        uint32_t vx = 0, vy = 0, vw = rt.width, vh = rt.height;
        if (_haveViewport) {
            vx = (uint32_t)lround(_viewport.originX);
            vy = (uint32_t)lround(_viewport.originY);
            vw = (uint32_t)lround(_viewport.width);
            vh = (uint32_t)lround(_viewport.height);
        }
        if (!vw || !vh || vx >= rt.width || vy >= rt.height) {
            nx_fail(err, @"NativeXe: invalid viewport");
            nx_bo_free(dev->_dev, state_bo);
            return -EINVAL;
        }
        if (vx + vw > rt.width) vw = rt.width - vx;
        if (vy + vh > rt.height) vh = rt.height - vy;
        jobs[njobs++] = Job{ _pipeline, vx, vy, vw, vh,
                             (uint32_t)dr.vertexCount, (uint32_t)dr.instanceCount };
    }

    for (unsigned j = 0; j < njobs && ret == 0; j++) {
        const Job &job = jobs[j];
        nx_cmd_buf *cb = nx_cmd_create(512);
        if (!cb) {
            ret = -ENOMEM;
            nx_fail(err, @"NativeXe: nx_cmd_create failed");
            break;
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
        d.topology = 0;
        d.flip_y = 1;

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
        nx_bo *bos[5];
        bos[0] = state_bo;
        bos[1] = _colorTexture->_bo;
        bos[2] = job.ps->_vs_bo;
        bos[3] = job.ps->_fs_bo;
        bos[4] = batch;

        nx_submit sub = {};
        sub.cmd = nx_cmd_data(cb);
        sub.cmd_dwords = n_dw;
        sub.bos = bos;
        sub.n_bos = 5;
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
