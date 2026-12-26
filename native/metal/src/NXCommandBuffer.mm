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

#include <IOSurface/IOSurface.h>
#include <atomic>
#include <errno.h>
#include <os/lock.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

namespace {

std::atomic<int> g_nx_ws_marks_on{-1};
std::atomic<uint64_t> g_nx_ws_marks_checked{0};
os_unfair_lock g_nx_ws_mark_lock = OS_UNFAIR_LOCK_INIT;
NSCountedSet<NSNumber *> *g_nx_ws_pending_holds = nil;

bool nx_ws_kernel_waits(void)
{
    static int is_ws = -1;
    if (is_ws < 0) {
        const char *me = getprogname();
        const char *off = getenv("NX_WS_NO_MARK");
        is_ws = (me && strcmp(me, "WindowServer") == 0 && !(off && *off && strcmp(off, "0") != 0)) ? 1 : 0;
    }
    if (!is_ws)
        return false;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const int cur = g_nx_ws_marks_on.load(std::memory_order_relaxed);
    const uint64_t last = g_nx_ws_marks_checked.load(std::memory_order_relaxed);
    if (cur < 0 || now - last > 1000000000ull) {
        const int on = (nx_ws_surface_mark(0, 0) == 0) ? 1 : 0;
        const int prev = g_nx_ws_marks_on.exchange(on, std::memory_order_relaxed);
        if (prev != on) {
            nx_oslog_msg("wsmark: %s",
                         on ? "enabled (swap waits in XeGfxAccel via XGDR selector 1)"
                            : "disabled (waiting for each composite in WindowServer)");
        }
        g_nx_ws_marks_checked.store(now, std::memory_order_relaxed);
        return on == 1;
    }
    return cur == 1;
}

void nx_ws_mark_pending(NXCommandBuffer *cb)
{
    if (!cb || !cb->_encoders.count)
        return;
    NSMutableSet<NSNumber *> *ids = nil;
    for (id enc in cb->_encoders) {
        if ([enc isKindOfClass:[NXRenderCommandEncoder class]]) {
            NXTexture *ct = ((NXRenderCommandEncoder *)enc)->_colorTexture;
            if (ct && ct->_surface) {
                const uint32_t sid = IOSurfaceGetID(ct->_surface);
                if (sid) {
                    if (!ids)
                        ids = [NSMutableSet new];
                    [ids addObject:@(sid)];
                }
            }
        } else if ([enc isKindOfClass:[NXBlitCommandEncoder class]]) {
            NSSet<NSNumber *> *wids = ((NXBlitCommandEncoder *)enc)->_writtenSurfaceIDs;
            if (wids.count) {
                if (!ids)
                    ids = [NSMutableSet new];
                [ids unionSet:wids];
            }
        }
    }
    if (!ids.count)
        return;
    NSArray<NSNumber *> *list = ids.allObjects;
    os_unfair_lock_lock(&g_nx_ws_mark_lock);
    if (!g_nx_ws_pending_holds)
        g_nx_ws_pending_holds = [NSCountedSet new];
    for (NSNumber *n in list) {
        [g_nx_ws_pending_holds addObject:n];
        (void)nx_ws_surface_mark(n.unsignedIntValue, 1);
    }
    os_unfair_lock_unlock(&g_nx_ws_mark_lock);
    cb->_wsMarkedSurfaces = list;
}

void nx_ws_mark_ready(NXCommandBuffer *cb)
{
    if (!cb || !cb->_wsMarkedSurfaces.count)
        return;
    NSArray<NSNumber *> *list = cb->_wsMarkedSurfaces;
    cb->_wsMarkedSurfaces = nil;
    os_unfair_lock_lock(&g_nx_ws_mark_lock);
    for (NSNumber *n in list) {
        [g_nx_ws_pending_holds removeObject:n];
        if ([g_nx_ws_pending_holds countForObject:n] == 0)
            (void)nx_ws_surface_mark(n.unsignedIntValue, 0);
    }
    os_unfair_lock_unlock(&g_nx_ws_mark_lock);
}

static bool nx_cb_vram_tag_enabled(void)
{
    static int is_ws = -1;
    if (is_ws < 0) {
        const char *me = getprogname();
        is_ws = (me && strcmp(me, "WindowServer") == 0) ? 1 : 0;
    }
    if (is_ws)
        return false; /* 只有客户端生产者发布 NXVramTag，WindowServer 为消费者 */
    static std::atomic<uint64_t> last_chk{0};
    static std::atomic<int> enabled{1};
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t prev = last_chk.load(std::memory_order_relaxed);
    if (now - prev > 1000000000ull &&
        last_chk.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
        enabled.store(access("/Library/XeGfx/novramtag", F_OK) != 0 ? 1 : 0, std::memory_order_relaxed);
    }
    return enabled.load(std::memory_order_relaxed) != 0;
}

static void nx_vram_tag_publish(NXCommandBuffer *cb)
{
    if (!cb || !cb->_device || !cb->_device->_dev || !cb->_encoders.count || !nx_cb_vram_tag_enabled())
        return;
    for (id enc in cb->_encoders) {
        if (![enc isKindOfClass:[NXRenderCommandEncoder class]])
            continue;
        NXTexture *ct = ((NXRenderCommandEncoder *)enc)->_colorTexture;
        if (!ct || !ct->_surface || !ct->_bo)
            continue;
        uint32_t flink = 0;
        char ferr[128] = {};
        if (nx_bo_flink(cb->_device->_dev, ct->_bo, &flink, ferr, sizeof(ferr)) != 0 || flink == 0)
            continue;
        struct nx_vram_tag tag{};
        tag.magic = NX_VRAM_TAG_MAGIC;
        tag.flink = flink;
        tag.seed = IOSurfaceGetSeed(ct->_surface);
        tag.width = (uint32_t)ct->_width;
        tag.height = (uint32_t)ct->_height;
        tag.bpr = (uint32_t)ct->_bytesPerRow;
        tag.fmt = (uint32_t)ct->_pixelFormat;
        tag.plane = (uint32_t)ct->_surfacePlane;
        CFDataRef data = CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&tag, sizeof(tag));
        if (data) {
            IOSurfaceSetValue(ct->_surface, CFSTR("NXVramTag"), data);
            CFRelease(data);
        }
    }
}

} // namespace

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
    if (_hostDealloc) {
        void (^d)(void *, NSUInteger) = _hostDealloc;
        _hostDealloc = nil;
        void *p = _hostPtr;
        NSUInteger l = _hostLen;
        _hostPtr = NULL;
        _hostLen = 0;
        d(p, l);
    }
}

- (void)nx_syncFromHost:(const char *)reason
{
    if (!_hostPtr || !_hostLen || !_bo)
        return;
    void *m = nx_bo_map(_bo);
    if (!m)
        return;
    if (memcmp(m, _hostPtr, _hostLen) != 0) {
        static unsigned s_rs = 0;
        if (s_rs < 16) {
            s_rs++;
            nx_oslog_msg("nocopy-resync(%s): len=%lu ptr=%p",
                         reason ?: "?", (unsigned long)_hostLen, _hostPtr);
        }
        memcpy(m, _hostPtr, _hostLen);
    }
}

- (void *)contents { return _hostPtr ? _hostPtr : (_bo ? nx_bo_map(_bo) : NULL); }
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
- (void)didModifyRange:(NSRange)range
{
    (void)range;
    if (_hostPtr)
        [self nx_syncFromHost:"didModify"];
}
- (void)makeAliasable {}
- (BOOL)isAliasable { return NO; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { (void)state; return MTLPurgeableStateNonVolatile; }
- (id<MTLTexture>)newTiledTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                           offset:(NSUInteger)offset
                                      bytesPerRow:(NSUInteger)bytesPerRow
{
    id<MTLTexture> t = [self newTextureWithDescriptor:descriptor offset:offset bytesPerRow:bytesPerRow];
    if (t || !descriptor)
        return t;
    void *base = [self contents];
    const NSUInteger bpp = nx_mtl_format_bpp(descriptor.pixelFormat);
    NSUInteger rowBytes = 0, lastRow = 0, imageBytes = 0;
    const bool boundsOk = base &&
                          descriptor.textureType == MTLTextureType2D &&
                          descriptor.width > 0 && descriptor.height > 0 &&
                          bpp > 0 &&
                          !__builtin_mul_overflow(descriptor.width, bpp, &rowBytes) &&
                          bytesPerRow >= rowBytes &&
                          !__builtin_mul_overflow(descriptor.height - 1, bytesPerRow, &lastRow) &&
                          !__builtin_add_overflow(lastRow, rowBytes, &imageBytes) &&
                          offset <= _length && imageBytes <= _length - offset;
    if (!boundsOk) {
        static unsigned s_reject = 0;
        if (s_reject < 4) {
            s_reject++;
            nx_oslog_msg("newTiledTextureWithDescriptor: rejected (fmt=%lu %lux%lu bpr=%lu off=%lu len=%lu "
                         "type=%lu mips=%lu usage=0x%lx) -> nil",
                         (unsigned long)descriptor.pixelFormat,
                         (unsigned long)descriptor.width, (unsigned long)descriptor.height,
                         (unsigned long)bytesPerRow, (unsigned long)offset, (unsigned long)_length,
                         (unsigned long)descriptor.textureType,
                         (unsigned long)descriptor.mipmapLevelCount,
                         (unsigned long)descriptor.usage);
        }
        return nil;
    }
    MTLTextureDescriptor *cd = [descriptor copy];
    cd.storageMode = MTLStorageModeShared;
    id<MTLTexture> copy = [[self device] newTextureWithDescriptor:cd];
    if (copy) {
        [copy replaceRegion:MTLRegionMake2D(0, 0, descriptor.width, descriptor.height)
                mipmapLevel:0
                  withBytes:(uint8_t *)base + offset
                bytesPerRow:bytesPerRow];
    }
    static unsigned s_fb = 0;
    if (s_fb < 4) {
        s_fb++;
        nx_oslog_msg("newTiledTextureWithDescriptor: linear view refused (fmt=%lu %lux%lu bpr=%lu off=%lu "
                     "len=%lu mips=%lu usage=0x%lx) -> %s",
                     (unsigned long)descriptor.pixelFormat,
                     (unsigned long)descriptor.width, (unsigned long)descriptor.height,
                     (unsigned long)bytesPerRow, (unsigned long)offset, (unsigned long)_length,
                     (unsigned long)descriptor.mipmapLevelCount, (unsigned long)descriptor.usage,
                     copy ? "copied shared texture" : "nil");
    }
    return copy;
}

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
    NXTexture *t = [[NXTexture alloc] initWithBuffer:self descriptor:descriptor offset:offset
                                          bytesPerRow:bytesPerRow bytesPerImage:bytesPerImage];
    if (!t)
        nx_oslog_msg("newLinearTexture failed: fmt=%lu %lux%lu bpr=%lu bpi=%lu off=%lu len=%lu "
                     "type=%lu mip=%lu usage=0x%lx",
                     (unsigned long)descriptor.pixelFormat,
                     (unsigned long)descriptor.width, (unsigned long)descriptor.height,
                     (unsigned long)bytesPerRow, (unsigned long)bytesPerImage,
                     (unsigned long)offset, (unsigned long)_length,
                     (unsigned long)descriptor.textureType,
                     (unsigned long)descriptor.mipmapLevelCount,
                     (unsigned long)descriptor.usage);
    return t;
}

@end

@implementation NXEventOp
@end

@implementation NXComputeDispatch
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
    nx_log_msg("compute setBuffer[%lu] = %s (%lu bytes) offset=%lu",
               (unsigned long)index, buffer ? "buf" : "nil",
               (unsigned long)buffer.length, (unsigned long)offset);
    if (index >= 32)
        return;
    _buffers[index] = [buffer isKindOfClass:[NXBuffer class]] ? (NXBuffer *)buffer : nil;
    _offsets[index] = offset;
    _hasBytes[index] = NO;
    _bytesLen[index] = 0;
}

- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
    if (index >= NX_MAX_COMPUTE_TEXTURES) {
        nx_oslog_msg("compute setTexture: index %lu >= %u ignored",
                     (unsigned long)index, (unsigned)NX_MAX_COMPUTE_TEXTURES);
        return;
    }
    nx_log_msg("compute setTexture[%lu] = %s (%lux%lu fmt=%lu)",
               (unsigned long)index, texture ? "tex" : "nil",
               (unsigned long)texture.width, (unsigned long)texture.height,
               (unsigned long)texture.pixelFormat);
    _textures[index] = texture;
}

- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index
{
    if (index >= NX_MAX_RENDER_SAMPLERS) {
        nx_oslog_msg("compute setSamplerState: index %lu >= %u ignored",
                     (unsigned long)index, (unsigned)NX_MAX_RENDER_SAMPLERS);
        return;
    }
    nx_log_msg("compute setSamplerState[%lu] = %s", (unsigned long)index, sampler ? "samp" : "nil");
    _samplers[index] = sampler;
}

- (void)setBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index < 32)
        _offsets[index] = offset;
}

- (void)setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    nx_log_msg("compute setBytes[%lu] len=%lu", (unsigned long)index, (unsigned long)length);
    if (index >= 8 || !bytes || length > 4096) {
        nx_log_msg("compute setBytes[%lu] rejected (len=%lu > 4096 or bad index/bytes)",
                   (unsigned long)index, (unsigned long)length);
        return;
    }
    memcpy(_bytesData[index], bytes, length);
    _bytesLen[index] = (uint32_t)length;
    _hasBytes[index] = YES;
    _buffers[index] = nil;
}

- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index
{
    if (index < 32)
        _tgMemBytes[index] = (uint32_t)length;
}

- (void)nx_captureDispatch
{
    NXComputeDispatch *d = [NXComputeDispatch new];
    d->_pipeline = _pipeline;
    for (int i = 0; i < 32; i++) {
        d->_buffers[i] = _buffers[i];
        d->_hasBytes[i] = _hasBytes[i];
    }
    for (unsigned i = 0; i < NX_MAX_COMPUTE_TEXTURES; i++)
        d->_textures[i] = _textures[i];
    for (unsigned i = 0; i < NX_MAX_RENDER_SAMPLERS; i++)
        d->_samplers[i] = _samplers[i];
    memcpy(d->_offsets, _offsets, sizeof(_offsets));
    memcpy(d->_bytesData, _bytesData, sizeof(_bytesData));
    memcpy(d->_bytesLen, _bytesLen, sizeof(_bytesLen));
    memcpy(d->_local_size, _local_size, sizeof(_local_size));
    memcpy(d->_num_groups, _num_groups, sizeof(_num_groups));
    memcpy(d->_tgMemBytes, _tgMemBytes, sizeof(_tgMemBytes));
    if (!_dispatches)
        _dispatches = [NSMutableArray new];
    [_dispatches addObject:d];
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
    [self nx_captureDispatch];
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
    [self nx_captureDispatch];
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
    if (_dispatches.count == 0) {
        nx_fail(err, @"NativeXe: compute encoder without dispatch");
        return -EINVAL;
    }
    for (NXComputeDispatch *d in _dispatches) {
        _pipeline = d->_pipeline;
        for (int i = 0; i < 32; i++) {
            _buffers[i] = d->_buffers[i];
            _hasBytes[i] = d->_hasBytes[i];
        }
        for (unsigned i = 0; i < NX_MAX_COMPUTE_TEXTURES; i++)
            _textures[i] = d->_textures[i];
        for (unsigned i = 0; i < NX_MAX_RENDER_SAMPLERS; i++)
            _samplers[i] = d->_samplers[i];
        memcpy(_offsets, d->_offsets, sizeof(_offsets));
        memcpy(_bytesData, d->_bytesData, sizeof(_bytesData));
        memcpy(_bytesLen, d->_bytesLen, sizeof(_bytesLen));
        memcpy(_local_size, d->_local_size, sizeof(_local_size));
        memcpy(_num_groups, d->_num_groups, sizeof(_num_groups));
        memcpy(_tgMemBytes, d->_tgMemBytes, sizeof(_tgMemBytes));
        _haveDispatch = YES;
        int ret = [self nx_executeOneWithError:err];
        if (ret != 0)
            return ret;
    }
    return 0;
}

- (int)nx_executeOneWithError:(NSError **)err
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
    uint32_t dyn_slm = 0;
    for (unsigned i = 0; i < 32; i++)
        dyn_slm += _tgMemBytes[i];
    cs.slm_bytes = bin.slm_size > dyn_slm ? bin.slm_size : dyn_slm;
    cs.uses_barrier = bin.uses_barrier;

    nx_bo *bos[96];
    size_t n_bos = 0;
    bos[n_bos++] = _pipeline->_code_bo;
    nx_bo *byte_bos[32] = {};
    auto free_byte_bos = [&]() {
        for (int k = 0; k < 32; k++) {
            if (byte_bos[k]) {
                nx_bo_free(dev->_dev, byte_bos[k]);
                byte_bos[k] = NULL;
            }
        }
    };

    /* MPS/SkyLight 计算内核的纹理与采样器绑定：填 surface state + 绑定表 + sampler。 */
    nx_cmd_render_target tex_targets[NX_MAX_COMPUTE_TEXTURES] = {};
    nx_cmd_sampler sampler_cfg[NX_MAX_RENDER_SAMPLERS] = {};
    nx_bo *state_bo = NULL;
    auto cleanup_state = [&]() {
        if (state_bo) {
            nx_bo_free(dev->_dev, state_bo);
            state_bo = NULL;
        }
    };
    if (bin.surface_count || bin.sampler_used_mask) {
        for (unsigned slot = 0; slot < NX_MAX_RENDER_TEXTURES; slot++) {
            const uint8_t bti = bin.texture_bti[slot];
            if (!bti)
                continue;
            if (slot >= NX_MAX_COMPUTE_TEXTURES) {
                nx_cmd_destroy(cb);
                nx_fail(err, [NSString stringWithFormat:
                              @"NativeXe: compute texture slot %u exceeds %u",
                              slot, (unsigned)NX_MAX_COMPUTE_TEXTURES]);
                return -ENOTSUP;
            }
            id<MTLTexture> t = _textures[slot];
            if (![t isKindOfClass:[NXTexture class]] || t.device != dev) {
                nx_cmd_destroy(cb);
                nx_fail(err, [NSString stringWithFormat:
                              @"NativeXe: missing compute texture at index %u", slot]);
                return -EINVAL;
            }
            NXTexture *tex = (NXTexture *)t;
            nx_cmd_render_target &st = tex_targets[slot];
            st.addr = nx_bo_gpu_addr(tex->_bo);
            st.width = (uint32_t)tex->_width;
            st.height = (uint32_t)tex->_height;
            st.pitch = (uint32_t)tex->_bytesPerRow;
            st.format = nx_mtl_cmd_format(tex->_pixelFormat);
            st.mocs = 0;
            st.dim_1d = tex->_textureType == MTLTextureType1DArray ? 1u : 0u;
            st.array_len = (uint32_t)(tex->_arrayLength ? tex->_arrayLength : 1);
            st.levels = (uint32_t)tex.mipmapLevelCount;
            st.tiled = tex->_tiled ? 1u : 0u;
            if (tex->_hasCustomSwizzle) {
                st.has_swizzle = 1;
                st.swizzle[0] = (uint8_t)tex->_swizzle.red;
                st.swizzle[1] = (uint8_t)tex->_swizzle.green;
                st.swizzle[2] = (uint8_t)tex->_swizzle.blue;
                st.swizzle[3] = (uint8_t)tex->_swizzle.alpha;
            }
            if (tex->_textureType == MTLTextureType3D)
                st.volume_depth = (uint32_t)tex->_depth;
            if (tex->_buffer || tex->_bufferOffset) {
                st.offset = tex->_bufferOffset;
                st.buffer_size = nx_bo_size(tex->_bo);
            }
            bool dup = false;
            for (size_t j = 0; j < n_bos; j++)
                dup = dup || (bos[j] == tex->_bo);
            if (!dup && n_bos < 92)
                bos[n_bos++] = tex->_bo;
        }
        for (unsigned slot = 0; slot < NX_MAX_RENDER_SAMPLERS; slot++) {
            if (!(bin.sampler_used_mask & (1u << slot)))
                continue;
            if (_pipeline->_inlineSamplers[slot].present) {
                sampler_cfg[slot] = _pipeline->_inlineSamplers[slot];
            } else if ([_samplers[slot] isKindOfClass:[NXSamplerState class]]) {
                sampler_cfg[slot] = nx_cmd_sampler_from_mtl((NXSamplerState *)_samplers[slot]);
            } else {
                nx_cmd_destroy(cb);
                nx_fail(err, [NSString stringWithFormat:
                              @"NativeXe: missing compute sampler at index %u", slot]);
                return -EINVAL;
            }
        }
        char serr[256] = {};
        state_bo = nx_bo_alloc(dev->_dev, NX_CMD_STATE_MEM_SIZE, serr, sizeof(serr));
        uint8_t *smap = state_bo ? (uint8_t *)nx_bo_map(state_bo) : NULL;
        if (!smap) {
            cleanup_state();
            nx_cmd_destroy(cb);
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: compute state BO alloc: %s",
                          serr[0] ? serr : "map failed"]);
            return -ENOMEM;
        }
        cs.state_map = smap;
        cs.state_addr = nx_bo_gpu_addr(state_bo);
        cs.pci_device = dev->_devinfo.pci_device;
        cs.textures = tex_targets;
        cs.texture_bti = bin.texture_bti;
        cs.samplers = sampler_cfg;
        if (n_bos < 92)
            bos[n_bos++] = state_bo;
    }

    nx_bo *table_bo = NULL;
    if (bin.uses_buffer_table) {
        /* buffer 槽 >= 4：InlineData[0..1] 指向 32 项的 GPU VA 指针表。 */
        char terr[256] = {};
        table_bo = nx_bo_alloc(dev->_dev, 8 * 32, terr, sizeof(terr));
        uint64_t *table = table_bo ? (uint64_t *)nx_bo_map(table_bo) : NULL;
        if (!table) {
            if (table_bo)
                nx_bo_free(dev->_dev, table_bo);
            cleanup_state();
            nx_cmd_destroy(cb);
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: buffer table alloc: %s", terr]);
            return -ENOMEM;
        }
        memset(table, 0, 8 * 32);
        for (unsigned i = 0; i < 32; i++) {
            nx_bo *src_bo = NULL;
            uint64_t src_off = 0;
            if (_hasBytes[i]) {
                /* MPS/WindowServer 用 setBytes 传小参数块：拷进临时 BO 再把 VA 填进表。 */
                char berr2[256] = {};
                nx_bo *bb = nx_bo_alloc(dev->_dev, _bytesLen[i] ? _bytesLen[i] : 4,
                                        berr2, sizeof(berr2));
                void *p = bb ? nx_bo_map(bb) : NULL;
                if (!p) {
                    if (bb)
                        nx_bo_free(dev->_dev, bb);
                    free_byte_bos();
                    nx_bo_free(dev->_dev, table_bo);
                    cleanup_state();
                    nx_cmd_destroy(cb);
                    nx_fail(err, [NSString stringWithFormat:@"NativeXe: setBytes BO alloc failed (%s)",
                                  berr2[0] ? berr2 : "map failed"]);
                    return -ENOMEM;
                }
                memcpy(p, _bytesData[i], _bytesLen[i]);
                __sync_synchronize();
                byte_bos[i] = bb;
                src_bo = bb;
            } else if (_buffers[i]) {
                src_bo = _buffers[i]->_bo;
                src_off = _offsets[i];
            }
            if (!src_bo)
                continue;
            table[i] = nx_bo_gpu_addr(src_bo) + src_off;
            bool dup = false;
            for (size_t j = 0; j < n_bos; j++)
                dup = dup || (bos[j] == src_bo);
            if (!dup && n_bos < 92)
                bos[n_bos++] = src_bo;
        }
        __sync_synchronize();
        const uint64_t tva = nx_bo_gpu_addr(table_bo);
        cs.inline_data[0] = (uint32_t)tva;
        cs.inline_data[1] = (uint32_t)(tva >> 32);
        if (bin.uses_num_workgroups) {
            cs.inline_data[2] = cs.num_groups[0];
            cs.inline_data[3] = cs.num_groups[1];
            cs.inline_data[4] = cs.num_groups[2];
            cs.inline_dwords = 5;
        } else {
            cs.inline_dwords = 2;
        }
        if (n_bos < 92)
            bos[n_bos++] = table_bo;
    } else {
        for (unsigned i = 0; i < 8; i++) {
            nx_bo *src_bo = NULL;
            uint64_t src_off = 0;
            if (_hasBytes[i]) {
                if (i >= 4) {
                    nx_fail(err, [NSString stringWithFormat:
                                  @"NativeXe: M1 inline data supports 4 buffers (got setBytes index %u)", i]);
                    free_byte_bos();
                    cleanup_state();
                    nx_cmd_destroy(cb);
                    return -ENOTSUP;
                }
                char berr2[256] = {};
                nx_bo *bb = nx_bo_alloc(dev->_dev, _bytesLen[i] ? _bytesLen[i] : 4,
                                        berr2, sizeof(berr2));
                void *p = bb ? nx_bo_map(bb) : NULL;
                if (!p) {
                    if (bb)
                        nx_bo_free(dev->_dev, bb);
                    free_byte_bos();
                    cleanup_state();
                    nx_cmd_destroy(cb);
                    nx_fail(err, [NSString stringWithFormat:@"NativeXe: setBytes BO alloc failed (%s)",
                                  berr2[0] ? berr2 : "map failed"]);
                    return -ENOMEM;
                }
                memcpy(p, _bytesData[i], _bytesLen[i]);
                __sync_synchronize();
                byte_bos[i] = bb;
                src_bo = bb;
            } else if (_buffers[i]) {
                if (i >= 4) {
                    nx_fail(err, [NSString stringWithFormat:
                                  @"NativeXe: M1 inline data supports 4 buffers (got index %u)", i]);
                    free_byte_bos();
                    cleanup_state();
                    nx_cmd_destroy(cb);
                    return -ENOTSUP;
                }
                src_bo = _buffers[i]->_bo;
                src_off = _offsets[i];
            }
            if (!src_bo)
                continue;
            uint64_t va = nx_bo_gpu_addr(src_bo) + src_off;
            cs.inline_data[2 * i] = (uint32_t)va;
            cs.inline_data[2 * i + 1] = (uint32_t)(va >> 32);
            if (2 * (i + 1) > cs.inline_dwords)
                cs.inline_dwords = 2 * (i + 1);

            bool dup = false;
            for (size_t j = 0; j < n_bos; j++)
                dup = dup || (bos[j] == src_bo);
            if (!dup && n_bos < 92)
                bos[n_bos++] = src_bo;
        }
    }

    ret = nx_cmd_emit_compute(cb, &cs);
    if (ret == 0 && ((nx_cmd_len(cb) + 1) & 1))
        ret = nx_cmd_noop(cb, 1);
    if (ret == 0)
        ret = nx_cmd_batch_end(cb);
    if (ret != 0) {
        free_byte_bos();
        cleanup_state();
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
        free_byte_bos();
        cleanup_state();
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
    cleanup_state();
    if (table_bo)
        nx_bo_free(dev->_dev, table_bo);
    free_byte_bos();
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

- (void)dealloc
{
    nx_ws_mark_ready(self);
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
    if (self.status >= MTLCommandBufferStatusCommitted)
        return nil;
    NXComputeCommandEncoder *e = [NXComputeCommandEncoder new];
    e->_device = _device;
    e->_dispatchType = MTLDispatchTypeSerial;
    if (!_encoders)
        _encoders = [NSMutableArray new];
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
    NXTexture *color1 = nil;
    NXTexture *depth = nil;
    NXTexture *stencil = nil;
    auto fail_msg = ^id(NSString *msg) {
        nx_log_msg("%s", msg.UTF8String);
        _error = nx_make_error(msg);
        return nil;
    };
    MTLRenderPassColorAttachmentDescriptor *ca1 = renderPassDescriptor.colorAttachments[1];
    if (ca1 && ca1.texture) {
        if (![ca1.texture isKindOfClass:[NXTexture class]] || ca1.texture.device != _device)
            return fail_msg(@"NativeXe: render pass color attachment 1 is not an NXTexture of this device");
        color1 = (NXTexture *)ca1.texture;
        if (ca1.level >= color1.mipmapLevelCount)
            return fail_msg(@"NativeXe: color attachment 1 level out of range");
    }
    if (color->_device != _device)
        return fail_msg(@"NativeXe: color attachment belongs to another device");
    if (ca.slice || ca.depthPlane) {
        /* 当前只支持 2D 单切片颜色目标（3D/数组 RT 创建阶段已被拒绝）；此时 slice/depthPlane
         * 无实际分片含义，WindowServer 会传入非零值，按 level 0/slice 0 处理并记录一次。 */
        static bool slice_logged = false;
        if (!slice_logged) {
            slice_logged = true;
            nx_oslog_msg("render pass color attachment slice=%lu depthPlane=%lu level=%lu on 2D texture",
                         (unsigned long)ca.slice, (unsigned long)ca.depthPlane, (unsigned long)ca.level);
        }
    }
    if (ca.level >= color.mipmapLevelCount)
        return fail_msg([NSString stringWithFormat:
            @"NativeXe: color attachment level %lu out of range (levels=%lu)",
            (unsigned long)ca.level, (unsigned long)color.mipmapLevelCount]);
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
    e->_colorLevel = ca.level;
    e->_colorSlice = ca.slice;
    e->_colorDepthPlane = ca.depthPlane;
    e->_colorTexture1 = color1;
    e->_colorLevel1 = color1 ? ca1.level : 0;
    e->_depthTexture = depth;
    e->_stencilTexture = stencil;
    e->_loadAction = ca.loadAction;
    e->_storeAction = ca.storeAction;
    e->_loadAction1 = color1 ? ca1.loadAction : MTLLoadActionDontCare;
    e->_storeAction1 = color1 ? ca1.storeAction : MTLStoreActionDontCare;
    e->_depthLoadAction = da ? da.loadAction : MTLLoadActionDontCare;
    e->_depthStoreAction = da ? da.storeAction : MTLStoreActionDontCare;
    e->_stencilLoadAction = sa ? sa.loadAction : MTLLoadActionDontCare;
    e->_stencilStoreAction = sa ? sa.storeAction : MTLStoreActionDontCare;
    e->_clearColor = ca.clearColor;
    e->_clearColor1 = color1 ? ca1.clearColor : MTLClearColorMake(0, 0, 0, 0);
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
    if (!_encoders)
        _encoders = [NSMutableArray new];
    [_encoders addObject:encoder];
    return encoder;
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)descriptor
{
    (void)descriptor;
    return [self blitCommandEncoder];
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor
                                                           label:(NSString *)label
{
    id<MTLRenderCommandEncoder> encoder = [self renderCommandEncoderWithDescriptor:descriptor];
    encoder.label = label;
    return encoder;
}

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
    bool has_error = false;
    [_cond lock];
    if (_status >= MTLCommandBufferStatusCommitted) {
        [_cond unlock];
        return;
    }
    _status = MTLCommandBufferStatusCommitted;
    _kernelStartTime = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    dev = _device;
    has_error = (_error != nil);
    const bool kernel_waits = !has_error && dev && dev->_execQueue && nx_ws_kernel_waits();
    _wsKernelWaits = kernel_waits ? YES : NO;
    [_cond unlock];
    if (!dev || !dev->_execQueue) {
        [self nx_run];   /* 没有设备执行队列时退回同步执行 */
        return;
    }
    if (kernel_waits)
        nx_ws_mark_pending(self);
    dispatch_async(dev->_execQueue, ^{
        [self nx_run];
    });
}

- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value
{
    if (!event)
        return;
    NXEventOp *op = [NXEventOp new];
    op->_event = event;
    op->_value = value;
    op->_signal = YES;
    if (!_encoders)
        _encoders = [NSMutableArray new];
    [_encoders addObject:op];
}

- (void)encodeWaitForEvent:(id<MTLEvent>)event value:(uint64_t)value
{
    if (!event)
        return;
    NXEventOp *op = [NXEventOp new];
    op->_event = event;
    op->_value = value;
    op->_signal = NO;
    if (!_encoders)
        _encoders = [NSMutableArray new];
    [_encoders addObject:op];
}

- (void)commitAndContinue { [self commit]; }

- (BOOL)commitAndWaitUntilSubmitted
{
    [self commit];
    // WindowServer 且内核开启 debug.nvaccel_surface_gpu_on=1 时，commit 已通过 'XGDR'
    // selector 1 标记了目标 IOSurface，由 XeGfxAccel 异步翻页线程等 ready，主线程只需等到
    // Scheduled（既实现 CPU/GPU 流水线重叠，又天然将 in-flight 深度限制为 1 帧）。
    if (_wsKernelWaits)
        [self waitUntilScheduled];
    else
        [self waitUntilCompleted];
    return self.status != MTLCommandBufferStatusError;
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

/* 在设备级提交队列 _execQueue 上执行：Scheduled -> 构建并提交（EXECBUFFER2），
 * 纯渲染末尾批次异步移交串行完成队列 _waitQueue 执行 GEM_WAIT / wsmark ready / Completed。 */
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
    nx_render_async_wait asyncWait = {};
    int ret = [self nx_executeEncoders:&asyncWait error:&err];

    dispatch_block_t finish = ^{
        int finalRet = ret;
        NSError *finalErr = err;
        if (finalRet == 0 && asyncWait.valid) {
            NSError *werr = nil;
            int wr = nx_render_async_wait_complete(&asyncWait, &werr);
            if (wr != 0) {
                finalRet = wr;
                finalErr = werr;
            }
        }
        if (finalRet == 0) {
            _gpuEndTime = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
            nx_vram_tag_publish(self);
        }
        nx_ws_mark_ready(self);

        NSArray *completed = nil;
        [_cond lock];
        if (finalRet != 0)
            _error = finalErr ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", finalRet]);
        _status = finalRet == 0 ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError;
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
    };
    if (_device && _device->_waitQueue)
        dispatch_async(_device->_waitQueue, finish);
    else
        finish();
}

- (int)nx_executeEncoders:(nx_render_async_wait *)outAsyncWait error:(NSError **)outErr
{
    if (outAsyncWait)
        *outAsyncWait = {};
    /* encoder 创建阶段失败（例如 texture 不是 NXTexture）已经记下错误：
     * 不能让 command buffer 静默走到 Completed。 */
    if (_error) {
        if (outErr)
            *outErr = _error;
        return -1;
    }
    _gpuStartTime = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    NSError *err = nil;
    nx_render_batch renderBatch = {};
    bool haveRenderBatch = false;
    auto flushRenderBatchSync = [&]() -> int {
        if (!haveRenderBatch)
            return 0;
        int fr = nx_render_batch_flush(&renderBatch, &err);
        nx_render_batch_end(&renderBatch);
        haveRenderBatch = false;
        return fr;
    };
    for (id enc in _encoders) {
        int ret;
        if ([enc isKindOfClass:[NXRenderCommandEncoder class]]) {
            if (!haveRenderBatch) {
                ret = nx_render_batch_begin(_device, &renderBatch, &err);
                if (ret != 0) {
                    if (outErr)
                        *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", ret]);
                    return ret;
                }
                haveRenderBatch = true;
            }
            ret = [(NXRenderCommandEncoder *)enc nx_executeWithBatch:&renderBatch error:&err];
            if (ret != 0) {
                nx_render_batch_end(&renderBatch);
                haveRenderBatch = false;
                if (outErr)
                    *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", ret]);
                return ret;
            }
            continue;
        }
        ret = flushRenderBatchSync();
        if (ret != 0) {
            if (outErr)
                *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", ret]);
            return ret;
        }
        /* CPU blit / compute / event 前排空更早异步提交的 render batch，保证跨命令缓冲顺序。 */
        [_device nx_drainWaitQueue];
        if ([enc isKindOfClass:[NXComputeCommandEncoder class]])
            ret = [(NXComputeCommandEncoder *)enc nx_executeWithError:&err];
        else if ([enc isKindOfClass:[NXBlitCommandEncoder class]])
            ret = [(NXBlitCommandEncoder *)enc nx_executeWithError:&err];
        else if ([enc isKindOfClass:[NXEventOp class]]) {
            NXEventOp *op = (NXEventOp *)enc;
            if ([op->_event isKindOfClass:[NXSharedEvent class]]) {
                NXSharedEvent *sev = (NXSharedEvent *)op->_event;
                if (op->_signal) {
                    [sev nx_setSignaledValue:op->_value];
                } else {
                    BOOL ok = [sev waitUntilSignaledValue:op->_value timeoutMS:5000];
                    if (!ok)
                        nx_oslog_msg("encodeWaitForEvent timeout: value=%llu current=%llu",
                                     (unsigned long long)op->_value,
                                     (unsigned long long)sev.signaledValue);
                }
            }
            continue;
        }
        else
            continue;
        if (ret != 0) {
            if (outErr)
                *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", ret]);
            return ret;
        }
    }
    if (haveRenderBatch) {
        if (renderBatch.pending && outAsyncWait && _device && _device->_waitQueue) {
            int fr = nx_render_batch_flush_async(&renderBatch, outAsyncWait, &err);
            if (fr != 0) {
                nx_render_batch_end(&renderBatch);
                if (outErr)
                    *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", fr]);
                return fr;
            }
        } else {
            int fr = flushRenderBatchSync();
            if (fr != 0) {
                if (outErr)
                    *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", fr]);
                return fr;
            }
        }
    }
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
