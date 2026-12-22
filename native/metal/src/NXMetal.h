// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — Metal 设备插件内部声明（M1 compute 子集）。
//
// MTLIOAccelDevice / MTLDeviceSPI 是系统私有接口，这里只声明需要的最小部分；
// 签名以 macOS 26 SDK 编译校验为准，加载方式对照上游 plugin/NVMTLDevice.m（只读参考）。

#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <mach/mach.h>

#include "nx_air.h"
#include "nx_backend.h"
#include "nx_compile.h"
#include "nx_cmd.h"

@interface MTLIOAccelDevice : NSObject
- (instancetype)initWithAcceleratorPort:(mach_port_t)port;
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
struct nx_shader_bin;

static inline NSError *nx_make_error(NSString *msg)
{
    return [NSError errorWithDomain:@"NXErrorDomain" code:1
                           userInfo:@{ NSLocalizedDescriptionKey : msg ?: @"NativeXe error" }];
}

// 日志：NX_LOG=info / all / plan / cmd 控制；默认静默。
void nx_log_msg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
int nx_log_enabled(void);

// M2：MTL* 协议里未实现的选择器兜底（返回类型为 void/id/标量时装 no-op）。
extern "C" BOOL nx_install_protocol_stub(Class cls, Protocol *proto, SEL sel);
// 协议里也没有的私有 SPI（如 WindowServer 的 setCompletionQueue:）的最终兜底：装返回 0 的 no-op。
extern "C" BOOL nx_install_catchall_stub(Class cls, SEL sel);

// 内部辅助：把 NSError 写回 out 并返回 nil。
id nx_fail(NSError **out, NSString *msg);

// Metal 设备。一个进程一个实例；持有 backend（xnu-i915）的 nx_device。
@interface NXDevice : MTLIOAccelDevice <MTLDevice, MTLDeviceSPI> {
@public
    nx_device *_dev;
    mach_port_t _accelPort;
    nx_devinfo _devinfo;
    NSMutableDictionary *_clearPipelineCache;
}
- (id)nx_newLibraryWithData:(NSData *)bytes error:(NSError **)err;
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                 iosurface:(IOSurfaceRef)surface
                                     plane:(NSUInteger)plane;
- (NXRenderPipelineState *)nx_clearPipelineForFormat:(MTLPixelFormat)format
                                               color:(MTLClearColor)color
                                               error:(NSError **)err;
@end

// Metal buffer：一块 GEM BO + WC CPU 映射。
@interface NXBuffer : NSObject <MTLBuffer> {
@public
    NXDevice *_device;
    nx_bo *_bo;
    NSUInteger _length;
    MTLResourceOptions _options;
    NSString *_label;
}
- (instancetype)initWithDevice:(NXDevice *)dev length:(NSUInteger)length
                       options:(MTLResourceOptions)options;
@end

// .metallib 库：持有一个 nx_air_module（含字节副本）。
@interface NXLibrary : NSObject <MTLLibrary> {
@public
    NXDevice *_device;
    nx_air_module *_module;
    NSData *_data;
    NSString *_label;
}
@end

// 入口点。持有所在 library 与入口索引。
@interface NXFunction : NSObject <MTLFunction> {
@public
    NXLibrary *_library;
    NSUInteger _index;
    NSString *_name;
    MTLFunctionType _type;
}
@end

// texture：自有 BO（linear）或直接导入 IOSurface 的页（GEM_USERPTR，GPU 写入后 CPU 直接可见）。
@interface NXTexture : NSObject <MTLTexture> {
@public
    NXDevice *_device;
    nx_bo *_bo;
    void *_cpu;
    IOSurfaceRef _surface;
    NSUInteger _width, _height;
    NSUInteger _bytesPerRow;
    NSUInteger _allocSize;
    MTLPixelFormat _pixelFormat;
    MTLTextureUsage _usage;
    MTLStorageMode _storageMode;
    MTLTextureType _textureType;
    NSInteger _textureTypeRaw;
    NSString *_label;
}
- (instancetype)initWithDevice:(NXDevice *)dev
                    descriptor:(MTLTextureDescriptor *)desc;
- (instancetype)initWithDevice:(NXDevice *)dev
                    descriptor:(MTLTextureDescriptor *)desc
                     iosurface:(IOSurfaceRef)surface
                         plane:(NSUInteger)plane;
@end

@interface NXSamplerState : NSObject <MTLSamplerState> {
@public
    NXDevice *_device;
    NSString *_label;
    BOOL _minLinear;
    BOOL _magLinear;
    float _maxLOD;
}
@end

// MTLRenderPipelineState：VS + FS 两个 AIR 入口点经 nx_compile 编成 Xe-LPG，各占一个 code BO。
@interface NXRenderPipelineState : NSObject <MTLRenderPipelineState> {
@public
    NXDevice *_device;
    NXFunction *_vertexFunction;
    NXFunction *_fragmentFunction;
    nx_shader_bin _vs_bin;
    nx_shader_bin _fs_bin;
    nx_bo *_vs_bo;
    nx_bo *_fs_bo;
    uint32_t _vertexStride;
    nx_cmd_vertex_attribute _vertexAttributes[NX_CMD_MAX_VERTEX_ATTRIBUTES];
    nx_cmd_blend _blend;
    MTLPixelFormat _pixelFormat;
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
    NXTexture *fragmentTexture;
    NXSamplerState *fragmentSampler;
    MTLViewport viewport;
    BOOL haveViewport;
    float blendColor[4];
} nx_mtl_draw;

// render encoder：clear（loadAction=Clear）+ draw 收集，commit 时逐笔发 nx_cmd_render_draw。
@interface NXRenderCommandEncoder : NSObject <MTLRenderCommandEncoder> {
@public
    NXDevice *_device;
    NXRenderPipelineState *_pipeline;
    NXTexture *_colorTexture;
    nx_mtl_buffer_binding _vertexBuffers[NX_MAX_RENDER_BUFFERS];
    nx_mtl_buffer_binding _fragmentBuffers[NX_MAX_RENDER_BUFFERS];
    NXTexture *_fragmentTexture;
    NXSamplerState *_fragmentSampler;
    MTLLoadAction _loadAction;
    MTLStoreAction _storeAction;
    MTLClearColor _clearColor;
    MTLViewport _viewport;
    BOOL _haveViewport;
    float _blendColor[4];
    nx_mtl_draw _draws[64];
    unsigned _numDraws;
    BOOL _ended;
    NSString *_label;
}
- (int)nx_executeWithError:(NSError **)err;
@end

@interface NXBlitCommandEncoder : NSObject <MTLBlitCommandEncoder> {
@public
    NXDevice *_device;
    NSString *_label;
    NSMutableArray *_operations;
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
    NSString *_label;
}
- (int)nx_ensureCompiledForLocalSize:(const uint32_t *)ls error:(NSError **)err;
@end

// 命令队列（第一版单队列，同步提交）。
@interface NXCommandQueue : NSObject <MTLCommandQueue> {
@public
    NXDevice *_device;
    NSString *_label;
}
@end

// 一个 command buffer 可以带多个 encoder（compute / render），按顺序提交。
@interface NXCommandBuffer : NSObject <MTLCommandBuffer> {
@public
    NXCommandQueue *_queue;
    NXDevice *_device;
    NSMutableArray *_encoders;
    MTLCommandBufferStatus _status;
    NSError *_error;
    NSString *_label;
    NSMutableDictionary *_userDictionary;
    MTLCommandBufferHandler _completedHandler;
    NSTimeInterval _kernelStartTime;
    NSTimeInterval _kernelEndTime;
    NSTimeInterval _gpuStartTime;
    NSTimeInterval _gpuEndTime;
    BOOL _retainedReferences;
}
@end

// compute encoder：收集 pipeline、buffer 绑定与 dispatch 参数，commit 时提交。
@interface NXComputeCommandEncoder : NSObject <MTLComputeCommandEncoder> {
@public
    NXDevice *_device;
    NXComputePipelineState *_pipeline;
    NXBuffer *_buffers[8];
    NSUInteger _offsets[8];
    uint8_t _bytesData[8][64];
    uint32_t _bytesLen[8];
    BOOL _hasBytes[8];
    uint32_t _local_size[3];
    uint32_t _num_groups[3];
    BOOL _haveDispatch;
    BOOL _dispatchThreads;
    BOOL _ended;
    MTLDispatchType _dispatchType;
    NSString *_label;
}
- (int)nx_executeWithError:(NSError **)err;
@end
