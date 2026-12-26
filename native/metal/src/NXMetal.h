// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — Metal 设备插件内部声明（M1 compute 子集）。
//
// MTLIOAccelDevice / MTLDeviceSPI 是系统私有接口，这里只声明需要的最小部分；
// 签名以 macOS 26 SDK 编译校验为准，加载方式对照上游 plugin/NVMTLDevice.m（只读参考）。

#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <os/lock.h>

#include "nx_air.h"
#include "nx_backend.h"
#include "nx_compile.h"
#include "nx_cmd.h"

@interface MTLIOAccelDevice : NSObject
- (instancetype)initWithAcceleratorPort:(mach_port_t)port;
- (void)initLimits;
@end

@protocol MTLDeviceSPI <NSObject>
@end

@class NXDevice;
@class NXCommandQueue;
@class NXCommandBuffer;
@class NXComputePipelineState;
@class NXComputeCommandEncoder;
@class NXBuffer;
@class NXTexture;
@class NXSamplerState;
@class NXRenderPipelineState;
@class NXRenderCommandEncoder;
@class NXDepthStencilState;
struct nx_shader_bin;

static inline NSError *nx_make_error(NSString *msg)
{
    return [NSError errorWithDomain:@"NXErrorDomain" code:1
                           userInfo:@{ NSLocalizedDescriptionKey : msg ?: @"NativeXe error" }];
}

// 日志：NX_LOG=info / all / plan / cmd 控制；默认静默。
void nx_log_msg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
void nx_oslog_msg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
int nx_log_enabled(void);

// M2：MTL* 协议里未实现的选择器兜底（返回类型为 void/id/标量时装 no-op）。
extern "C" BOOL nx_install_protocol_stub(Class cls, Protocol *proto, SEL sel);
// 协议里也没有的私有 SPI（如 WindowServer 的 setCompletionQueue:）的最终兜底：装返回 0 的 no-op。
extern "C" BOOL nx_install_catchall_stub(Class cls, SEL sel);

// 内部辅助：把 NSError 写回 out 并返回 nil。
id nx_fail(NSError **out, NSString *msg);

// 像素格式 → nx_cmd 格式码 / 每像素字节数；不支持的格式返回 0。
uint32_t nx_mtl_cmd_format(MTLPixelFormat fmt);
uint32_t nx_mtl_format_bpp(MTLPixelFormat fmt);
BOOL nx_mtl_format_supported(MTLPixelFormat fmt);
BOOL nx_mtl_format_renderable(MTLPixelFormat fmt);

// Metal 设备。一个进程一个实例；持有 backend（xnu-i915）的 nx_device。
#define NX_RENDER_STATE_SLICES 512
#define NX_RENDER_SCRATCH_SLOTS 3
#define NX_SHM_FREE_MAX 128
@interface NXDevice : MTLIOAccelDevice <MTLDevice, MTLDeviceSPI> {
@public
    nx_device *_dev;
    mach_port_t _accelPort;
    nx_devinfo _devinfo;
    uint32_t _urbSizeKb;
    NSMutableDictionary *_clearPipelineCache;
    dispatch_queue_t _execQueue;   /* 设备级串行提交队列：构建命令并执行 EXECBUFFER2 */
    dispatch_queue_t _waitQueue;   /* 设备级串行完成队列：执行 GEM_WAIT、释放槽位并触发完成回调 */
    nx_bo *_renderStateBO[NX_RENDER_SCRATCH_SLOTS]; /* 3 槽复用 512x8KB (4 MiB，2x2 MiB BT 窗口) 状态池 */
    void *_renderStateMap[NX_RENDER_SCRATCH_SLOTS];
    nx_bo *_renderBatchBO[NX_RENDER_SCRATCH_SLOTS]; /* 3 槽复用批处理命令缓冲 */
    nx_cmd_buf *_renderCmdBuf[NX_RENDER_SCRATCH_SLOTS];
    dispatch_semaphore_t _renderSlotFree[NX_RENDER_SCRATCH_SLOTS];
    uint32_t _renderNextSlot;
    nx_timeline *_renderTimeline;                /* P2.4: 异步 render batch timeline syncobj（不支持时为 NULL） */
    uint64_t _renderTimelineSeq;
    nx_bo *_computeStateBO;                      /* 复用的 compute 64 KiB 状态池（_execQueue 串行） */
    void *_computeStateMap;
    nx_bo *_computeTableBO;                      /* 复用的 compute 32 项 buffer VA 指针表 */
    void *_computeTableMap;
    nx_bo *_computeBytesBO;                      /* 复用的 compute 8×4 KiB setBytes 槽 */
    void *_computeBytesMap;
    nx_bo *_computeBatchBO;                      /* 复用的 compute batch BO */
    nx_cmd_buf *_computeCmdBuf;                  /* 复用的 compute 命令流缓冲 */
    NSMutableArray<NXTexture *> *_snapshotCache; /* 复用的 render-target 自采样快照（最多 32 张） */
    NXRenderPipelineState *_copyPipeline;        /* GPU targetSnapshot 拷贝管线（txf，按需编译） */
    os_unfair_lock _rtSurfCacheLock;             /* 仅缓存 WindowServer RenderTarget IOSurface（最多 32 项 / 192 MiB） */
    NSMutableArray *_rtSurfCache;
    size_t _rtSurfCacheBytes;
    uint64_t _rtSurfHits;
    uint64_t _rtSurfMisses;
    os_unfair_lock _shmSurfCacheLock;            /* WindowServer 只读 ShaderRead IOSurface 的 shmem staging 缓存（零 GEM_USERPTR） */
    NSMutableArray *_shmSurfCache;
    size_t _shmSurfCacheBytes;
    nx_bo *_shmFreeBOs[NX_SHM_FREE_MAX];
    size_t _shmFreeCount;
    size_t _shmFreeBytes;
    uint64_t _shmHits;
    uint64_t _shmSeedSkips;
    uint64_t _shmRecopies;
    uint64_t _shmMisses;
    uint64_t _shmFreeReuses;
    uint64_t _shmFlinkHits;
    uint64_t _shmFlinkOpens;
    uint64_t _shmLockUs;
    uint64_t _shmCopyUs;
    uint64_t _shmUnlockUs;
    uint64_t _shmCopyBytes;
    uint64_t _shmCopyMaxUs;
    uint64_t _shmCopies;
    uint32_t _shmLastW;
    uint32_t _shmLastH;
    uint32_t _shmLastFmt;
    uint32_t _shmSlowSids[128];
    uint32_t _shmSlowW[128];
    uint32_t _shmSlowH[128];
    uint32_t _shmSlowFmt[128];
    size_t _shmSlowBpr[128];
    uint8_t _shmSlowStrikes[128];
    uint32_t _shmSlowNext;
    uint64_t _shmBypassHits;
}
- (id)nx_newLibraryWithData:(NSData *)bytes error:(NSError **)err;
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                 iosurface:(IOSurfaceRef)surface
                                     plane:(NSUInteger)plane;
- (NXTexture *)nx_snapshotTextureForFormat:(MTLPixelFormat)fmt
                                     width:(NSUInteger)width
                                    height:(NSUInteger)height
                                    levels:(NSUInteger)levels;
- (BOOL)nx_ensureRenderScratchSlot:(uint32_t)slot batchBytes:(size_t)batchBytes error:(NSError **)err;
- (BOOL)nx_ensureComputeScratchNeedState:(BOOL)needState
                               needTable:(BOOL)needTable
                               needBytes:(BOOL)needBytes
                              batchBytes:(size_t)batchBytes
                                   error:(NSError **)err;
- (void)nx_drainWaitQueue;
- (NXRenderPipelineState *)nx_copyPipelineWithError:(NSError **)err;
- (NXRenderPipelineState *)nx_clearPipelineWithColorFormat:(MTLPixelFormat)colorFormat
                                                writeColor:(BOOL)writeColor
                                                     color:(MTLClearColor)color
                                               depthFormat:(MTLPixelFormat)depthFormat
                                                writeDepth:(BOOL)writeDepth
                                                clearDepth:(float)depthValue
                                             stencilFormat:(MTLPixelFormat)stencilFormat
                                              writeStencil:(BOOL)writeStencil
                                            clearStencil:(uint8_t)stencilValue
                                                     error:(NSError **)err;
@end

// Metal buffer：一块 GEM BO + WC CPU 映射（newBufferWithBytesNoCopy 另记 hostPtr 并按需回灌）。
@interface NXBuffer : NSObject <MTLBuffer> {
@public
    NXDevice *_device;
    nx_bo *_bo;
    NSUInteger _length;
    MTLResourceOptions _options;
    NSString *_label;
    void *_hostPtr;
    NSUInteger _hostLen;
    void (^_hostDealloc)(void *, NSUInteger);
}
- (instancetype)initWithDevice:(NXDevice *)dev length:(NSUInteger)length
                       options:(MTLResourceOptions)options;
- (void)nx_syncFromHost:(const char *)reason;
@end

// .metallib 库：持有一个 nx_air_module（含字节副本）。
@interface NXLibrary : NSObject <MTLLibrary> {
@public
    NXDevice *_device;
    nx_air_module *_module;
    NSData *_data;
    NSString *_label;
    NSString *_sourcePath;
    id _appleTwin;
    BOOL _appleTwinTried;
}
@end

// 入口点。持有所在 library 与入口索引。
@interface NXFunction : NSObject <MTLFunction> {
@public
    NXLibrary *_library;
    NSUInteger _index;
    NSString *_name;
    NSString *_label;
    NSString *_specializedName;
    MTLFunctionType _type;
    MTLFunctionConstantValues *_constantValues;
    NSData *_funcConstants;       /* nx_air_func_constant[] */
    uint32_t _funcConstantCount;
    uint8_t _bcHash[32];
    BOOL _bcHashed;
}
@end

// 仅用于 WindowServer RenderTarget swapchain IOSurface 的共享 BO 缓存（最多 32 项 / 192 MiB）。
@interface NXSurfaceBO : NSObject {
@public
    __unsafe_unretained NXDevice *_device;
    nx_bo *_bo;
    IOSurfaceRef _surface;
    uint32_t _surfaceID;
    NSUInteger _plane;
    void *_aligned;
    size_t _size;
    size_t _allocSize;
    uint32_t _seed;
    uint32_t _width;
    uint32_t _height;
    size_t _bpr;
    MTLPixelFormat _pixelFormat;
    BOOL _isShmem;   /* YES = GEM_CREATE staging BO（无 GEM_USERPTR，不 hold IOSurfaceRef） */
    BOOL _isFlink;   /* YES = GEM_OPEN 跨进程零拷贝共享 BO（释放仅 GEM_CLOSE，延后到 _waitQueue） */
    uint32_t _flinkName;
}
@end

/* 跨进程 GPU 零拷贝共享元数据（存入 IOSurface property "NXVramTag"）。 */
#define NX_VRAM_TAG_MAGIC 0x4e585654u /* 'NXVT' */
struct nx_vram_tag {
    uint32_t magic;
    uint32_t flink;
    uint32_t seed;
    uint32_t width;
    uint32_t height;
    uint32_t bpr;
    uint32_t fmt;
    uint32_t plane;
};

// 纹理可持有自有 BO、导入 IOSurface，或引用 NXBuffer 中的一段线性内存。
#define NX_MAX_TEXTURE_MIP_LEVELS 16
@interface NXTexture : NSObject <MTLTexture> {
@public
    NXDevice *_device;
    nx_bo *_bo;
    nx_bo *_stencil_bo;
    void *_cpu;
    IOSurfaceRef _surface;
    NSUInteger _surfacePlane;
    NXSurfaceBO *_surfaceBO;
    NXBuffer *_buffer;
    NXTexture *_parentTexture;
    NSUInteger _bufferOffset;
    NSUInteger _width, _height, _depth;
    NSUInteger _arrayLength;
    NSUInteger _bytesPerRow;
    NSUInteger _volumeSlicePitch;
    uint32_t _bpp;
    NSUInteger _allocSize;
    MTLPixelFormat _pixelFormat;
    MTLTextureUsage _usage;
    MTLStorageMode _storageMode;
    MTLTextureType _textureType;
    NSInteger _textureTypeRaw;
    MTLTextureSwizzleChannels _swizzle;
    BOOL _hasCustomSwizzle;
    NSUInteger _mipmapLevels;
    nx_cmd_texture_level _levels[NX_MAX_TEXTURE_MIP_LEVELS];
    BOOL _tiled;
    NSString *_label;
}
- (instancetype)initWithDevice:(NXDevice *)dev
                    descriptor:(MTLTextureDescriptor *)desc;
- (instancetype)initWithDevice:(NXDevice *)dev
                    descriptor:(MTLTextureDescriptor *)desc
                      zeroFill:(BOOL)zeroFill;
- (instancetype)initWithBuffer:(NXBuffer *)buffer
                    descriptor:(MTLTextureDescriptor *)desc
                        offset:(NSUInteger)offset
                   bytesPerRow:(NSUInteger)bytesPerRow
                 bytesPerImage:(NSUInteger)bytesPerImage;
- (instancetype)initWithDevice:(NXDevice *)dev
                    descriptor:(MTLTextureDescriptor *)desc
                     iosurface:(IOSurfaceRef)surface
                         plane:(NSUInteger)plane;
@end

@interface NXSamplerState : NSObject <MTLSamplerState> {
@public
    NXDevice *_device;
    NSString *_label;
    BOOL _normalized;
    BOOL _minLinear;
    BOOL _magLinear;
    uint8_t _mipFilter;        /* 0 none, 1 nearest, 2 linear */
    uint8_t _address[3];       /* MTLSamplerAddressMode */
    uint8_t _borderColor;      /* MTLSamplerBorderColor */
    uint8_t _maxAnisotropy;    /* 1..16 */
    float _lodMin, _lodMax, _lodBias;
}
@end

#ifdef __cplusplus
bool nx_inline_sampler(const NmAirInlineSamplerInfo &in, nx_cmd_sampler *out);
nx_cmd_sampler nx_cmd_sampler_from_mtl(NXSamplerState *s);
void nx_tile4_copy_linear_to_tiled(uint8_t *dstTiled, uint32_t dstPitch,
                                   const uint8_t *srcLin, uint32_t srcPitch,
                                   uint32_t dstXByte, uint32_t dstY,
                                   uint32_t wBytes, uint32_t h);
void nx_tile4_copy_tiled_to_linear(uint8_t *dstLin, uint32_t dstPitch,
                                   const uint8_t *srcTiled, uint32_t srcPitch,
                                   uint32_t srcXByte, uint32_t srcY,
                                   uint32_t wBytes, uint32_t h);
#endif

// MTLFence：单 command buffer 内 encoder 之间的同步标记。本实现各 encoder 同步串行，
// update/wait 语义由执行顺序直接满足（记录并校验对象设备）。
@interface NXFence : NSObject <MTLFence> {
@public
    NXDevice *_device;
    NSString *_label;
}
@end

// MTLDepthStencilState：保存深度比较/写使能与前后模板状态（8-bit 模板掩码）。
@interface NXDepthStencilState : NSObject <MTLDepthStencilState> {
@public
    NXDevice *_device;
    NSString *_label;
    uint8_t _depth_compare;
    BOOL _depth_write;
    BOOL _double_sided;
    nx_cmd_stencil_face _front;
    nx_cmd_stencil_face _back;
}
@end

// MTLRenderPipelineState：VS + FS 两个 AIR 入口点经 nx_compile 编成 Xe-LPG，各占一个 code BO。
@interface NXRenderPipelineState : NSObject <MTLRenderPipelineState> {
@public
    NXDevice *_device;
    NXFunction *_vertexFunction;
    NXFunction *_fragmentFunction;
    NSArray *_vertexLinked;    /* MTLLinkedFunctions.functions（NXFunction） */
    NSArray *_fragmentLinked;
    nx_shader_bin _vs_bin;
    nx_shader_bin _fs_bin;
    nx_bo *_vs_bo;
    nx_bo *_fs_bo;
    uint32_t _vertexBufferCount;
    NSUInteger _vertexBufferMetalIndices[NX_CMD_MAX_VERTEX_BUFFERS];
    uint32_t _vertexBufferStrides[NX_CMD_MAX_VERTEX_BUFFERS];
    uint32_t _vertexBufferStepRates[NX_CMD_MAX_VERTEX_BUFFERS];
    nx_cmd_vertex_attribute _vertexAttributes[NX_CMD_MAX_VERTEX_ATTRIBUTES];
    nx_cmd_sampler _inlineSamplers[NX_MAX_RENDER_SAMPLERS];
    nx_cmd_blend _blend;
    nx_cmd_blend _blend1;
    MTLPixelFormat _pixelFormat;
    MTLPixelFormat _pixelFormat1;
    MTLPixelFormat _depthFormat;
    MTLPixelFormat _stencilFormat;
    NSString *_label;
    BOOL _compiled;
}
- (int)nx_compileWithError:(NSError **)err;
@end

typedef struct nx_mtl_buffer_binding {
    NXBuffer *buffer;
    NSUInteger offset;
} nx_mtl_buffer_binding;

// command buffer 里收集的一次 draw。
typedef struct nx_mtl_draw {
    MTLPrimitiveType primitiveType;
    NSUInteger vertexStart;
    NSUInteger vertexCount;
    NSUInteger instanceCount;
    NXBuffer *indexBuffer;
    NSUInteger indexOffset;
    NSUInteger indexSize;
    NSInteger baseVertex;
    NSUInteger baseInstance;
    BOOL indexed;
    NXRenderPipelineState *pipeline;
    nx_mtl_buffer_binding vertexBuffers[NX_MAX_RENDER_BUFFERS];
    nx_mtl_buffer_binding fragmentBuffers[NX_MAX_RENDER_BUFFERS];
    NXTexture *fragmentTextures[NX_MAX_RENDER_TEXTURES];
    NXSamplerState *fragmentSamplers[NX_MAX_RENDER_SAMPLERS];
    bool haveSamplerLod[NX_MAX_RENDER_SAMPLERS];
    float samplerLodMin[NX_MAX_RENDER_SAMPLERS];
    float samplerLodMax[NX_MAX_RENDER_SAMPLERS];
    NXDepthStencilState *depthState;
    MTLViewport viewport;
    BOOL haveViewport;
    MTLScissorRect scissor;
    BOOL haveScissor;
    uint8_t stencilRefFront;
    uint8_t stencilRefBack;
    BOOL depthBoundsEnable;
    float depthMinBound;
    float depthMaxBound;
    BOOL barrierBefore;
    float blendColor[4];
} nx_mtl_draw;

// render encoder：clear（loadAction=Clear）+ draw 收集，commit 时逐笔发 nx_cmd_render_draw。
@interface NXRenderCommandEncoder : NSObject <MTLRenderCommandEncoder> {
@public
    NXDevice *_device;
    NXRenderPipelineState *_pipeline;
    NXTexture *_colorTexture;
    NSUInteger _colorLevel, _colorSlice, _colorDepthPlane;
    NXTexture *_colorTexture1;
    NSUInteger _colorLevel1;
    NXTexture *_depthTexture;
    NXTexture *_stencilTexture;
    nx_mtl_buffer_binding _vertexBuffers[NX_MAX_RENDER_BUFFERS];
    nx_mtl_buffer_binding _fragmentBuffers[NX_MAX_RENDER_BUFFERS];
    NXTexture *_fragmentTextures[NX_MAX_RENDER_TEXTURES];
    NXSamplerState *_fragmentSamplers[NX_MAX_RENDER_SAMPLERS];
    bool _haveSamplerLod[NX_MAX_RENDER_SAMPLERS];
    float _samplerLodMin[NX_MAX_RENDER_SAMPLERS];
    float _samplerLodMax[NX_MAX_RENDER_SAMPLERS];
    NXDepthStencilState *_depthStencilState;
    MTLLoadAction _loadAction;
    MTLStoreAction _storeAction;
    MTLLoadAction _loadAction1;
    MTLStoreAction _storeAction1;
    MTLLoadAction _depthLoadAction;
    MTLStoreAction _depthStoreAction;
    MTLLoadAction _stencilLoadAction;
    MTLStoreAction _stencilStoreAction;
    MTLClearColor _clearColor;
    MTLClearColor _clearColor1;
    double _clearDepth;
    uint32_t _clearStencil;
    uint8_t _stencilRefFront;
    uint8_t _stencilRefBack;
    BOOL _depthBoundsEnable;
    float _depthMinBound;
    float _depthMaxBound;
    MTLViewport _viewport;
    BOOL _haveViewport;
    MTLScissorRect _scissor;
    BOOL _haveScissor;
    float _blendColor[4];
    nx_mtl_draw *_draws;
    unsigned _drawsCap;
    unsigned _numDraws;
    NXTexture *_snapshotUsed;
    BOOL _pendingBarrier;
    BOOL _ended;
    NSString *_label;
}
- (int)nx_executeWithError:(NSError **)err;
@end

#ifdef __cplusplus
#define NX_RENDER_BATCH_MAX_BOS 512
struct nx_render_async_wait {
    NXDevice *dev;
    uint32_t slot;
    uint32_t batch_handle;
    uint64_t timeline_seq;
    uint32_t draws;
    uint32_t bos;
    uint32_t reason;
    uint32_t fresh_up_n;
    uint32_t fresh_up_kb;
    uint32_t cached_up_n;
    uint32_t cached_up_kb;
    uint32_t urb_skip;
    uint32_t urb_emit;
    uint32_t lin_kpix;
    uint32_t tile_kpix;
    uint32_t copy_draws;
    uint32_t copy_kpix;
    uint32_t copy_skips;
    char top_ps[48];
    uint32_t top_ps_kpix;
    uint32_t top_ps_draws;
    uint64_t enc_us;
    uint64_t exec_us;
    uint64_t t0_ns;
    uint64_t submit_done_ns;
    bool valid;
};
struct nx_render_batch {
    NXDevice *dev;
    nx_cmd_buf *cb;
    nx_bo *state_bo;
    uint8_t *state_base_map;
    uint64_t state_base_addr;
    uint32_t slot;
    bool slot_held;
    nx_bo *bos[NX_RENDER_BATCH_MAX_BOS];
    uint8_t bo_writable[NX_RENDER_BATCH_MAX_BOS];
    uint8_t bo_read[NX_RENDER_BATCH_MAX_BOS];
    uint8_t bo_up_kind[NX_RENDER_BATCH_MAX_BOS]; /* 0=none, 1=fresh userptr, 2=cached RT userptr */
    uint32_t bo_sid[NX_RENDER_BATCH_MAX_BOS];
    size_t n_bos;
    unsigned slice;
    unsigned pending;
    uint32_t urb_skip;
    uint32_t urb_emit;
    uint32_t lin_kpix;
    uint32_t tile_kpix;
    uint32_t copy_draws;
    uint32_t copy_kpix;
    uint32_t copy_skips;
    const char *ps_names[8];
    uint32_t ps_kpix[8];
    uint32_t ps_draws[8];
    unsigned ps_n;
    uint64_t enc_ns;
    uint64_t instr_base;
    uint32_t instr_pages;
    uint32_t last_vs_urb_size;
    uint32_t state_win;
    bool urb_valid;
    bool sba_valid;
    /* P2.2b: 批内跨 encoder 复用 targetSnapshot 脏瓦片位图（避免每个 encoder 重置全屏 dirtyRow）。 */
    bool snap_valid;
    nx_bo *snap_color_bo;
    uint32_t snap_color_sid;
    NSUInteger snap_color_level;
    nx_bo *snap_tex_bo;
    uint32_t snap_w;
    uint32_t snap_h;
    uint64_t snap_dirty[64];
};
int nx_render_batch_begin(NXDevice *dev, nx_render_batch *b, NSError **err);
void nx_render_batch_reset(nx_render_batch *b);
void nx_render_batch_end(nx_render_batch *b);
int nx_render_batch_flush(nx_render_batch *b, NSError **err);
int nx_render_batch_flush_async(nx_render_batch *b, nx_render_async_wait *outWait, NSError **err);
int nx_render_async_wait_complete(const nx_render_async_wait *w, NSError **err);
@interface NXRenderCommandEncoder (NXBatchExec)
- (int)nx_executeWithBatch:(nx_render_batch *)batch error:(NSError **)err;
@end
#endif

@interface NXBlitCommandEncoder : NSObject <MTLBlitCommandEncoder> {
@public
    NXDevice *_device;
    NSString *_label;
    NSMutableArray *_operations;
    NSMutableSet<NSNumber *> *_writtenSurfaceIDs;
    NSError *_error;
    BOOL _ended;
}
- (int)nx_executeWithError:(NSError **)err;
@end

// compute pipeline：AIR 在该 pipeline 第一次需要时编成 Xe-LPG 机器码并放进 code BO。
@interface NXComputePipelineState : NSObject <MTLComputePipelineState> {
@public
    NXFunction *_function;
    NXDevice *_device;
    nx_shader_bin _bin;
    nx_bo *_code_bo;
    BOOL _compiled;
    uint32_t _local_size[3];
    nx_cmd_sampler _inlineSamplers[NX_MAX_RENDER_SAMPLERS];
    NSString *_label;
}
- (int)nx_ensureCompiledForLocalSize:(const uint32_t *)ls error:(NSError **)err;
@end

// 命令队列（设备级串行队列；command buffer 异步提交）。
@interface NXCommandQueue : NSObject <MTLCommandQueue> {
@public
    NXDevice *_device;
    NSString *_label;
}
@end

// 一个 command buffer 可以带多个 encoder（compute / render），按顺序提交。
// commit 异步返回：encoder 在设备级串行队列上按提交顺序执行，状态经 _cond 保护。
@interface NXCommandBuffer : NSObject <MTLCommandBuffer> {
@public
    NXCommandQueue *_queue;
    NXDevice *_device;
    NSMutableArray *_encoders;
    MTLCommandBufferStatus _status;
    NSError *_error;
    NSString *_label;
    NSMutableDictionary *_userDictionary;
    NSMutableArray *_scheduledHandlers;
    NSMutableArray *_completedHandlers;
    NSCondition *_cond;
    NSTimeInterval _kernelStartTime;
    NSTimeInterval _kernelEndTime;
    NSTimeInterval _gpuStartTime;
    NSTimeInterval _gpuEndTime;
    BOOL _retainedReferences;
    BOOL _wsKernelWaits;
    NSArray<NSNumber *> *_wsMarkedSurfaces;
}
@end

// MTLSharedEvent：CA 用它跨 command buffer 同步（encodeSignalEvent / encodeWaitForEvent）。
@interface NXSharedEvent : NSObject <MTLSharedEvent> {
@public
    NXDevice *_device;
    NSCondition *_cond;
    uint64_t _signaledValue;
    NSString *_label;
    NSMutableArray *_notifications;
}
- (void)nx_setSignaledValue:(uint64_t)value;
@end

// command buffer 内的 event 信号/等待操作（保持与 encoder 的相对顺序）。
@interface NXEventOp : NSObject {
@public
    id<MTLEvent> _event;
    uint64_t _value;
    BOOL _signal;
}
@end

// compute encoder：收集 pipeline、buffer 绑定与 dispatch 参数，commit 时提交。
// 一次 compute dispatch 的状态快照（同一 encoder 可编码多个 dispatch，如 MPS 两趟模糊）。
@interface NXComputeDispatch : NSObject {
@public
    NXComputePipelineState *_pipeline;
    NXBuffer *_buffers[32];
    NSUInteger _offsets[32];
    id<MTLTexture> _textures[NX_MAX_COMPUTE_TEXTURES];
    id<MTLSamplerState> _samplers[NX_MAX_RENDER_SAMPLERS];
    uint8_t _bytesData[8][4096];
    uint32_t _bytesLen[8];
    BOOL _hasBytes[32];
    uint32_t _local_size[3];
    uint32_t _num_groups[3];
    uint32_t _tgMemBytes[32];
}
@end

@interface NXComputeCommandEncoder : NSObject <MTLComputeCommandEncoder> {
@public
    NXDevice *_device;
    NXComputePipelineState *_pipeline;
    NXBuffer *_buffers[32];
    NSUInteger _offsets[32];
    id<MTLTexture> _textures[NX_MAX_COMPUTE_TEXTURES];
    id<MTLSamplerState> _samplers[NX_MAX_RENDER_SAMPLERS];
    uint8_t _bytesData[8][4096];
    uint32_t _bytesLen[8];
    BOOL _hasBytes[32];
    uint32_t _local_size[3];
    uint32_t _num_groups[3];
    uint32_t _tgMemBytes[32];
    BOOL _haveDispatch;
    BOOL _dispatchThreads;
    BOOL _ended;
    MTLDispatchType _dispatchType;
    NSString *_label;
    NSMutableArray *_dispatches;
}
- (int)nx_executeWithError:(NSError **)err;
@end
