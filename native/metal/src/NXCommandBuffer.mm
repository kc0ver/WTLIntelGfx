// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXBuffer / NXComputeCommandEncoder / NXCommandBuffer。
//
// commit 的一次提交等价于：
//   AIR -> NIR -> nx_compile -> Xe code BO
//   nx_cmd_emit_compute（InlineData 填 buffer 的 GPU VA）-> EXECBUFFER2(softpin) -> GEM_WAIT
// commit 异步返回：设备级串行队列上执行 nx_run（Scheduled -> 执行各 encoder -> Completed/Error），
// waitUntilCompleted 返回时结果已在 CPU 映射里可见。

#import "NXMetal.h"

#include "nx_cmd.h"

#include <errno.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

@implementation NXBuffer

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLBuffer), sel) ||
        nx_install_protocol_stub(self, @protocol(MTLResource), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (instancetype)initWithDevice:(NXDevice *)dev length:(NSUInteger)length
                       options:(MTLResourceOptions)options
{
    self = [super init];
    if (!self)
        return nil;
    _device = dev;
    _length = length;
    _options = options;
    char err[256] = {};
    _bo = nx_bo_alloc(dev->_dev, length, err, sizeof(err));
    if (!_bo) {
        nx_log_msg("buffer alloc %lu failed: %s", (unsigned long)length, err);
        return nil;
    }
    if (!nx_bo_map(_bo)) {
        nx_log_msg("buffer map %lu failed", (unsigned long)length);
        nx_bo_free(dev->_dev, _bo);
        _bo = NULL;
        return nil;
    }
    return self;
}

- (void)dealloc
{
    if (_bo && _device && _device->_dev)
        nx_bo_free(_device->_dev, _bo);
    _bo = NULL;
}

- (void *)contents { return _bo ? nx_bo_map(_bo) : NULL; }
- (NSUInteger)length { return _length; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (MTLResourceOptions)resourceOptions { return _options; }
- (MTLStorageMode)storageMode
{
    return (MTLStorageMode)((_options >> MTLResourceStorageModeShift) & 0xF);
}
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheModeDefaultCache; }
- (MTLHazardTrackingMode)hazardTrackingMode
{
    return (MTLHazardTrackingMode)((_options >> MTLResourceHazardTrackingModeShift) & 0x3);
}
- (NSUInteger)allocatedSize { return _bo ? nx_bo_size(_bo) : 0; }
- (NSUInteger)heapOffset { return 0; }
- (void)didModifyRange:(NSRange)range { (void)range; }
- (void)makeAliasable {}
- (BOOL)isAliasable { return NO; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { (void)state; return MTLPurgeableStateNonVolatile; }
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor offset:(NSUInteger)offset
                              bytesPerRow:(NSUInteger)bytesPerRow
{
    NSUInteger bytesPerImage;
    if (__builtin_mul_overflow(bytesPerRow, descriptor.height, &bytesPerImage))
        return nil;
    return [self newLinearTextureWithDescriptor:descriptor offset:offset
                                     bytesPerRow:bytesPerRow bytesPerImage:bytesPerImage];
}

- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                           offset:(NSUInteger)offset
                                      bytesPerRow:(NSUInteger)bytesPerRow
                                    bytesPerImage:(NSUInteger)bytesPerImage
{
    return [[NXTexture alloc] initWithBuffer:self descriptor:descriptor offset:offset
                                  bytesPerRow:bytesPerRow bytesPerImage:bytesPerImage];
}

@end

@implementation NXComputeCommandEncoder

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLComputeCommandEncoder), sel) ||
        nx_install_protocol_stub(self, @protocol(MTLCommandEncoder), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _dispatchType = MTLDispatchTypeSerial;
    }
    return self;
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (MTLDispatchType)dispatchType { return _dispatchType; }

- (void)setComputePipelineState:(id<MTLComputePipelineState>)state
{
    _pipeline = [state isKindOfClass:[NXComputePipelineState class]] ? (NXComputePipelineState *)state : nil;
}

- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index >= 32)
        return;
    _buffers[index] = [buffer isKindOfClass:[NXBuffer class]] ? (NXBuffer *)buffer : nil;
    _offsets[index] = offset;
    _hasBytes[index] = NO;
    _bytesLen[index] = 0;
}

- (void)setBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index < 32)
        _offsets[index] = offset;
}

- (void)setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    if (index >= 8 || !bytes || length > 64)
        return;
    memcpy(_bytesData[index], bytes, length);
    _bytesLen[index] = (uint32_t)length;
    _hasBytes[index] = YES;
    _buffers[index] = nil;
}

- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index
{
    (void)length; (void)index;
}

- (void)dispatchThreads:(MTLSize)threadsPerGrid threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup
{
    _dispatchThreads = YES;
    _local_size[0] = (uint32_t)threadsPerThreadgroup.width;
    _local_size[1] = (uint32_t)threadsPerThreadgroup.height;
    _local_size[2] = (uint32_t)threadsPerThreadgroup.depth;
    for (int d = 0; d < 3; d++) {
        uint64_t grid = d == 0 ? threadsPerGrid.width
                      : d == 1 ? threadsPerGrid.height : threadsPerGrid.depth;
        uint64_t ls = _local_size[d] ? _local_size[d] : 1u;
        uint64_t g = (grid + ls - 1u) / ls;
        _num_groups[d] = g ? (uint32_t)g : 1u;
    }
    _haveDispatch = YES;
}

- (void)dispatchThreadgroups:(MTLSize)threadgroupsPerGrid threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup
{
    _dispatchThreads = NO;
    _local_size[0] = (uint32_t)threadsPerThreadgroup.width;
    _local_size[1] = (uint32_t)threadsPerThreadgroup.height;
    _local_size[2] = (uint32_t)threadsPerThreadgroup.depth;
    _num_groups[0] = (uint32_t)(threadgroupsPerGrid.width ? threadgroupsPerGrid.width : 1);
    _num_groups[1] = (uint32_t)(threadgroupsPerGrid.height ? threadgroupsPerGrid.height : 1);
    _num_groups[2] = (uint32_t)(threadgroupsPerGrid.depth ? threadgroupsPerGrid.depth : 1);
    _haveDispatch = YES;
}

- (void)dispatchThreadgroups:(MTLSize)threadgroupsPerGrid threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup
                       barrier:(BOOL)barrier
{
    (void)barrier;
    [self dispatchThreadgroups:threadgroupsPerGrid threadsPerThreadgroup:threadsPerThreadgroup];
}

- (void)endEncoding { _ended = YES; }
- (void)memoryBarrier { }
- (void)updateFence:(id<MTLFence>)fence { (void)fence; }
- (void)waitForFence:(id<MTLFence>)fence { (void)fence; }
- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLBarrierScope)stages { (void)fence; (void)stages; }
- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLBarrierScope)stages { (void)fence; (void)stages; }
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage { (void)resource; (void)usage; }
- (void)setImageblockWidth:(NSUInteger)width height:(NSUInteger)height { (void)width; (void)height; }

- (int)nx_executeWithError:(NSError **)err
{
    if (!_pipeline || !_haveDispatch) {
        nx_fail(err, @"NativeXe: compute encoder without pipeline or dispatch");
        return -EINVAL;
    }
    NXDevice *dev = _pipeline->_device;
    if (!dev || !dev->_dev) {
        nx_fail(err, @"NativeXe: no backend device");
        return -ENODEV;
    }

    int ret = [_pipeline nx_ensureCompiledForLocalSize:_local_size error:err];
    if (ret != 0)
        return ret;
    const nx_shader_bin &bin = _pipeline->_bin;

    nx_cmd_buf *cb = nx_cmd_create(128);
    if (!cb) {
        nx_fail(err, @"NativeXe: nx_cmd_create failed");
        return -ENOMEM;
    }

    nx_cmd_compute cs{};
    cs.code_addr = nx_bo_gpu_addr(_pipeline->_code_bo);
    cs.code_size = bin.size;
    cs.simd = bin.simd;
    cs.threads = bin.threads;
    cs.right_mask = bin.right_mask;
    for (int d = 0; d < 3; d++) {
        cs.local_size[d] = _local_size[d] ? _local_size[d] : 1u;
        cs.num_groups[d] = _num_groups[d] ? _num_groups[d] : 1u;
    }
    cs.max_threads = bin.max_threads;
    cs.generate_local_id = bin.generate_local_id;
    cs.walk_order = bin.walk_order;
    cs.mocs = nx_mocs_default(&dev->_devinfo);

    nx_bo *bos[40];
    size_t n_bos = 0;
    bos[n_bos++] = _pipeline->_code_bo;

    nx_bo *table_bo = NULL;
    if (bin.uses_buffer_table) {
        /* buffer 槽 >= 4：InlineData[0..1] 指向 32 项的 GPU VA 指针表。 */
        char terr[256] = {};
        table_bo = nx_bo_alloc(dev->_dev, 8 * 32, terr, sizeof(terr));
        uint64_t *table = table_bo ? (uint64_t *)nx_bo_map(table_bo) : NULL;
        if (!table) {
            if (table_bo)
                nx_bo_free(dev->_dev, table_bo);
            nx_cmd_destroy(cb);
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: buffer table alloc: %s", terr]);
            return -ENOMEM;
        }
        memset(table, 0, 8 * 32);
        for (unsigned i = 0; i < 32; i++) {
            if (_hasBytes[i]) {
                nx_bo_free(dev->_dev, table_bo);
                nx_cmd_destroy(cb);
                nx_fail(err, [NSString stringWithFormat:@"NativeXe: setBytes at index %u not supported", i]);
                return -ENOTSUP;
            }
            if (!_buffers[i])
                continue;
            table[i] = nx_bo_gpu_addr(_buffers[i]->_bo) + _offsets[i];
            bool dup = false;
            for (size_t j = 0; j < n_bos; j++)
                dup = dup || (bos[j] == _buffers[i]->_bo);
            if (!dup && n_bos < 38)
                bos[n_bos++] = _buffers[i]->_bo;
        }
        __sync_synchronize();
        const uint64_t tva = nx_bo_gpu_addr(table_bo);
        cs.inline_data[0] = (uint32_t)tva;
        cs.inline_data[1] = (uint32_t)(tva >> 32);
        cs.inline_dwords = 2;
        bos[n_bos++] = table_bo;
    } else {
        for (unsigned i = 0; i < 8; i++) {
            if (_hasBytes[i]) {
                nx_fail(err, [NSString stringWithFormat:@"NativeXe: setBytes at index %u not supported in M1", i]);
                nx_cmd_destroy(cb);
                return -ENOTSUP;
            }
            if (!_buffers[i])
                continue;
            if (i >= 4) {
                nx_fail(err, [NSString stringWithFormat:@"NativeXe: M1 inline data supports 4 buffers (got index %u)", i]);
                nx_cmd_destroy(cb);
                return -ENOTSUP;
            }
            uint64_t va = nx_bo_gpu_addr(_buffers[i]->_bo) + _offsets[i];
            cs.inline_data[2 * i] = (uint32_t)va;
            cs.inline_data[2 * i + 1] = (uint32_t)(va >> 32);
            if (2 * (i + 1) > cs.inline_dwords)
                cs.inline_dwords = 2 * (i + 1);

            bool dup = false;
            for (size_t j = 0; j < n_bos; j++)
                dup = dup || (bos[j] == _buffers[i]->_bo);
            if (!dup && n_bos < 38)
                bos[n_bos++] = _buffers[i]->_bo;
        }
    }

    ret = nx_cmd_emit_compute(cb, &cs);
    if (ret == 0 && ((nx_cmd_len(cb) + 1) & 1))
        ret = nx_cmd_noop(cb, 1);
    if (ret == 0)
        ret = nx_cmd_batch_end(cb);
    if (ret != 0) {
        if (table_bo)
            nx_bo_free(dev->_dev, table_bo);
        nx_cmd_destroy(cb);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: command emit failed (%d)", ret]);
        return ret;
    }

    const size_t n_dw = nx_cmd_len(cb);
    char berr[256] = {};
    nx_bo *batch = nx_bo_alloc(dev->_dev, n_dw * sizeof(uint32_t), berr, sizeof(berr));
    if (!batch) {
        if (table_bo)
            nx_bo_free(dev->_dev, table_bo);
        nx_cmd_destroy(cb);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: batch BO alloc: %s", berr]);
        return -ENOMEM;
    }
    bos[n_bos++] = batch;   // i915 约定：batch 必须是对象表最后一项

    nx_submit sub{};
    sub.cmd = nx_cmd_data(cb);
    sub.cmd_dwords = n_dw;
    sub.bos = bos;
    sub.n_bos = n_bos;
    sub.ring = NX_RING_RENDER;

    if (nx_log_enabled()) {
        nx_log_msg("submit: ring=render groups=%ux%ux%u ls=%ux%ux%u cmd=%zu dwords bos=%zu",
                   cs.num_groups[0], cs.num_groups[1], cs.num_groups[2],
                   cs.local_size[0], cs.local_size[1], cs.local_size[2], n_dw, n_bos);
        for (size_t i = 0; i < n_bos; i++) {
            nx_log_msg("  bo[%zu] va=0x%llx size=%zu%s", i,
                       (unsigned long long)nx_bo_gpu_addr(bos[i]), nx_bo_size(bos[i]),
                       i + 1 == n_bos ? " (batch)" : "");
        }
        for (unsigned i = 0; i < 4; i++) {
            if (_buffers[i])
                nx_log_msg("  bind[%u] va=0x%llx offset=%lu",
                           i, (unsigned long long)nx_bo_gpu_addr(_buffers[i]->_bo),
                           (unsigned long)_offsets[i]);
        }
    }

    ret = nx_submit_exec(dev->_dev, &sub, berr, sizeof(berr));
    nx_bo_free(dev->_dev, batch);
    if (table_bo)
        nx_bo_free(dev->_dev, table_bo);
    nx_cmd_destroy(cb);
    if (ret != 0) {
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: submit failed: %s", berr]);
        return ret;
    }
    nx_log_msg("submit: done (fence GEM_WAIT ok)");
    return 0;
}

@end

@implementation NXCommandBuffer

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLCommandBuffer), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _userDictionary = [NSMutableDictionary new];
        _scheduledHandlers = [NSMutableArray new];
        _completedHandlers = [NSMutableArray new];
        _cond = [NSCondition new];
        _status = MTLCommandBufferStatusNotEnqueued;
    }
    return self;
}

- (id<MTLDevice>)device { return _device; }
- (id<MTLCommandQueue>)commandQueue { return _queue; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (BOOL)retainedReferences { return _retainedReferences; }
- (MTLCommandBufferStatus)status
{
    [_cond lock];
    MTLCommandBufferStatus s = _status;
    [_cond unlock];
    return s;
}
- (NSError *)error
{
    [_cond lock];
    NSError *e = _error;
    [_cond unlock];
    return e;
}
- (NSMutableDictionary *)userDictionary
{
    if (!_userDictionary)
        _userDictionary = [NSMutableDictionary new];
    return _userDictionary;
}
- (NSTimeInterval)kernelStartTime { return _kernelStartTime; }
- (NSTimeInterval)kernelEndTime { return _kernelEndTime; }
- (NSTimeInterval)GPUStartTime { return _gpuStartTime; }
- (NSTimeInterval)GPUEndTime { return _gpuEndTime; }

- (id<MTLComputeCommandEncoder>)computeCommandEncoder
{
    NXComputeCommandEncoder *e = [NXComputeCommandEncoder new];
    e->_device = _device;
    e->_dispatchType = MTLDispatchTypeSerial;
    [_encoders addObject:e];
    return e;
}

- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)dispatchType
{
    NXComputeCommandEncoder *e = (NXComputeCommandEncoder *)[self computeCommandEncoder];
    e->_dispatchType = dispatchType;
    return e;
}

- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)descriptor
{
    (void)descriptor;
    return [self computeCommandEncoder];
}

- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
{
    if (!renderPassDescriptor) {
        _error = nx_make_error(@"NativeXe: nil render pass descriptor");
        return nil;
    }
    MTLRenderPassColorAttachmentDescriptor *ca = renderPassDescriptor.colorAttachments[0];
    id<MTLTexture> tex = ca ? ca.texture : nil;
    if (![tex isKindOfClass:[NXTexture class]]) {
        NSString *msg = @"NativeXe: render pass color attachment 0 is not an NXTexture";
        nx_log_msg("%s", msg.UTF8String);
        _error = nx_make_error(msg);
        return nil;
    }
    NXTexture *color = (NXTexture *)tex;
    NXTexture *depth = nil;
    NXTexture *stencil = nil;
    auto fail_msg = ^id(NSString *msg) {
        nx_log_msg("%s", msg.UTF8String);
        _error = nx_make_error(msg);
        return nil;
    };
    if (color->_device != _device)
        return fail_msg(@"NativeXe: color attachment belongs to another device");
    if (ca.level || ca.slice || ca.depthPlane)
        return fail_msg(@"NativeXe: non-zero color attachment level/slice/depth plane");
    MTLRenderPassDepthAttachmentDescriptor *da = renderPassDescriptor.depthAttachment;
    MTLRenderPassStencilAttachmentDescriptor *sa = renderPassDescriptor.stencilAttachment;
    id<MTLTexture> dtex = da ? da.texture : nil;
    id<MTLTexture> stex = sa ? sa.texture : nil;
    if (dtex) {
        if (![dtex isKindOfClass:[NXTexture class]] || dtex.device != _device)
            return fail_msg(@"NativeXe: depth attachment is not an NXTexture of this device");
        depth = (NXTexture *)dtex;
        const MTLPixelFormat f = depth->_pixelFormat;
        if (f != MTLPixelFormatDepth32Float && f != MTLPixelFormatDepth16Unorm &&
            f != MTLPixelFormatDepth32Float_Stencil8 && f != MTLPixelFormatDepth24Unorm_Stencil8)
            return fail_msg(@"NativeXe: unsupported depth attachment pixel format");
        if (depth->_width != color->_width || depth->_height != color->_height)
            return fail_msg(@"NativeXe: depth attachment size differs from color attachment");
        if (da.level || da.slice || da.depthPlane)
            return fail_msg(@"NativeXe: non-zero depth attachment level/slice/depth plane");
    }
    if (stex) {
        if (![stex isKindOfClass:[NXTexture class]] || stex.device != _device)
            return fail_msg(@"NativeXe: stencil attachment is not an NXTexture of this device");
        stencil = (NXTexture *)stex;
        const MTLPixelFormat f = stencil->_pixelFormat;
        if (f != MTLPixelFormatStencil8 && f != MTLPixelFormatDepth32Float_Stencil8 &&
            f != MTLPixelFormatDepth24Unorm_Stencil8)
            return fail_msg(@"NativeXe: unsupported stencil attachment pixel format");
        if (stencil->_width != color->_width || stencil->_height != color->_height)
            return fail_msg(@"NativeXe: stencil attachment size differs from color attachment");
        if (sa.level || sa.slice || sa.depthPlane)
            return fail_msg(@"NativeXe: non-zero stencil attachment level/slice/depth plane");
    }
    const bool depthCombined = depth && (depth->_pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ||
                                         depth->_pixelFormat == MTLPixelFormatDepth24Unorm_Stencil8);
    const bool stencilCombined = stencil && (stencil->_pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ||
                                             stencil->_pixelFormat == MTLPixelFormatDepth24Unorm_Stencil8);
    if ((depthCombined || stencilCombined) && depth != stencil)
        return fail_msg(@"NativeXe: combined depth/stencil format requires the same texture on both attachments");
    const MTLLoadAction depthLoad = da ? da.loadAction : MTLLoadActionDontCare;
    const MTLLoadAction stencilLoad = sa ? sa.loadAction : MTLLoadActionDontCare;
    if (depthLoad > MTLLoadActionClear || stencilLoad > MTLLoadActionClear)
        return fail_msg(@"NativeXe: unsupported depth/stencil load action");
    if (da && da.storeAction != MTLStoreActionDontCare && da.storeAction != MTLStoreActionStore)
        return fail_msg(@"NativeXe: unsupported depth store action");
    if (sa && sa.storeAction != MTLStoreActionDontCare && sa.storeAction != MTLStoreActionStore)
        return fail_msg(@"NativeXe: unsupported stencil store action");

    NXRenderCommandEncoder *e = [NXRenderCommandEncoder new];
    e->_device = _device;
    e->_colorTexture = color;
    e->_depthTexture = depth;
    e->_stencilTexture = stencil;
    e->_loadAction = ca.loadAction;
    e->_storeAction = ca.storeAction;
    e->_depthLoadAction = da ? da.loadAction : MTLLoadActionDontCare;
    e->_depthStoreAction = da ? da.storeAction : MTLStoreActionDontCare;
    e->_stencilLoadAction = sa ? sa.loadAction : MTLLoadActionDontCare;
    e->_stencilStoreAction = sa ? sa.storeAction : MTLStoreActionDontCare;
    e->_clearColor = ca.clearColor;
    e->_clearDepth = da ? da.clearDepth : 1.0;
    e->_clearStencil = sa ? sa.clearStencil : 0;
    e->_stencilRefFront = 0;
    e->_stencilRefBack = 0;
    e->_depthBoundsEnable = NO;
    e->_depthMinBound = 0.0f;
    e->_depthMaxBound = 1.0f;
    e->_haveViewport = NO;
    e->_numDraws = 0;
    if (!_encoders)
        _encoders = [NSMutableArray new];
    [_encoders addObject:e];
    return e;
}

- (id<MTLBlitCommandEncoder>)blitCommandEncoder
{
    if (self.status >= MTLCommandBufferStatusCommitted)
        return nil;
    NXBlitCommandEncoder *encoder = [NXBlitCommandEncoder new];
    encoder->_device = _device;
    [_encoders addObject:encoder];
    return encoder;
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)descriptor
{
    (void)descriptor;
    return [self blitCommandEncoder];
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor
                                                           label:(NSString *)label { (void)descriptor; (void)label; return nil; }

- (void)enqueue
{
    [_cond lock];
    if (_status == MTLCommandBufferStatusNotEnqueued)
        _status = MTLCommandBufferStatusEnqueued;
    [_cond unlock];
}

- (void)commit
{
    NXDevice *dev = nil;
    [_cond lock];
    if (_status >= MTLCommandBufferStatusCommitted) {
        [_cond unlock];
        return;
    }
    _status = MTLCommandBufferStatusCommitted;
    _kernelStartTime = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    dev = _device;
    [_cond unlock];
    if (!dev || !dev->_execQueue) {
        [self nx_run];   /* 没有设备执行队列时退回同步执行 */
        return;
    }
    dispatch_async(dev->_execQueue, ^{
        [self nx_run];
    });
}

- (void)commitAndContinue { [self commit]; }

- (BOOL)commitAndWaitUntilSubmitted
{
    [self commit];
    // Scheduled precedes encoder execution. In particular, CoreDisplay may
    // hand off the IOSurface as soon as this method returns.
    [self waitUntilCompleted];
    return self.status == MTLCommandBufferStatusCompleted;
}

- (void)waitUntilScheduled
{
    [_cond lock];
    while (_status < MTLCommandBufferStatusScheduled)
        [_cond wait];
    [_cond unlock];
}

- (void)waitUntilCompleted
{
    [_cond lock];
    while (_status != MTLCommandBufferStatusCompleted && _status != MTLCommandBufferStatusError)
        [_cond wait];
    [_cond unlock];
}

/* 在设备级串行队列上执行：Scheduled -> 执行所有 encoder（每个 encoder 内部同步提交并等待）-> Completed/Error。 */
- (void)nx_run
{
    NSArray *scheduled = nil;
    [_cond lock];
    _status = MTLCommandBufferStatusScheduled;
    scheduled = [_scheduledHandlers copy];
    [_scheduledHandlers removeAllObjects];
    [_cond broadcast];
    [_cond unlock];
    for (MTLCommandBufferHandler handler in scheduled)
        handler(self);

    NSError *err = nil;
    int ret = [self nx_executeEncoders:&err];

    NSArray *completed = nil;
    [_cond lock];
    if (ret != 0)
        _error = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", ret]);
    _status = ret == 0 ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError;
    _kernelEndTime = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    completed = [_completedHandlers copy];
    [_completedHandlers removeAllObjects];
    [_cond unlock];
    /* 先跑完完成回调再唤醒 waitUntilCompleted：等待返回时 handler 已经执行过。 */
    for (MTLCommandBufferHandler handler in completed)
        handler(self);
    [_cond lock];
    [_cond broadcast];
    [_cond unlock];
}

- (int)nx_executeEncoders:(NSError **)outErr
{
    /* encoder 创建阶段失败（例如 texture 不是 NXTexture）已经记下错误：
     * 不能让 command buffer 静默走到 Completed。 */
    if (_error) {
        if (outErr)
            *outErr = _error;
        return -1;
    }
    _gpuStartTime = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    NSError *err = nil;
    for (id enc in _encoders) {
        int ret;
        if ([enc isKindOfClass:[NXComputeCommandEncoder class]])
            ret = [(NXComputeCommandEncoder *)enc nx_executeWithError:&err];
        else if ([enc isKindOfClass:[NXRenderCommandEncoder class]])
            ret = [(NXRenderCommandEncoder *)enc nx_executeWithError:&err];
        else if ([enc isKindOfClass:[NXBlitCommandEncoder class]])
            ret = [(NXBlitCommandEncoder *)enc nx_executeWithError:&err];
        else
            continue;
        if (ret != 0) {
            if (outErr)
                *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", ret]);
            return ret;
        }
    }
    _gpuEndTime = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    return 0;
}

- (void)addCompletedHandler:(MTLCommandBufferHandler)block
{
    if (!block)
        return;
    MTLCommandBufferHandler handler = [block copy];
    BOOL call_now = NO;
    [_cond lock];
    if (_status == MTLCommandBufferStatusCompleted || _status == MTLCommandBufferStatusError)
        call_now = YES;
    else
        [_completedHandlers addObject:handler];
    [_cond unlock];
    if (call_now)
        handler(self);
}

- (void)addScheduledHandler:(MTLCommandBufferHandler)block
{
    if (!block)
        return;
    MTLCommandBufferHandler handler = [block copy];
    BOOL call_now = NO;
    [_cond lock];
    if (_status >= MTLCommandBufferStatusScheduled)
        call_now = YES;
    else
        [_scheduledHandlers addObject:handler];
    [_cond unlock];
    if (call_now)
        handler(self);
}

@end
