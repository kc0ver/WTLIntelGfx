// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — Metal 设备插件内部声明（M1 compute 子集）。
//
// MTLIOAccelDevice / MTLDeviceSPI 是系统私有接口，这里只声明需要的最小部分；
// 签名以 macOS 26 SDK 编译校验为准，加载方式对照上游 plugin/NVMTLDevice.m（只读参考）。

#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach/mach.h>

#include "nx_air.h"
#include "nx_backend.h"
#include "nx_compile.h"

@interface MTLIOAccelDevice : NSObject
- (instancetype)initWithAcceleratorPort:(mach_port_t)port;
@end

@protocol MTLDeviceSPI <NSObject>
@end

@class NXDevice;
@class NXCommandQueue;
@class NXComputePipelineState;
@class NXComputeCommandEncoder;
@class NXBuffer;

static inline NSError *nx_make_error(NSString *msg)
{
    return [NSError errorWithDomain:@"NXErrorDomain" code:1
                           userInfo:@{ NSLocalizedDescriptionKey : msg ?: @"NativeXe error" }];
}

// 日志：NX_LOG=info / all / plan / cmd 控制；默认静默。
void nx_log_msg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
int nx_log_enabled(void);

// 内部辅助：把 NSError 写回 out 并返回 nil。
id nx_fail(NSError **out, NSString *msg);

// Metal 设备。一个进程一个实例；持有 backend（xnu-i915）的 nx_device。
@interface NXDevice : MTLIOAccelDevice <MTLDevice, MTLDeviceSPI> {
@public
    nx_device *_dev;
    mach_port_t _accelPort;
    nx_devinfo _devinfo;
}
- (id)nx_newLibraryWithData:(NSData *)bytes error:(NSError **)err;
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

// 一个 command buffer 可以带多个 compute encoder（M1 只实现 compute）。
@interface NXCommandBuffer : NSObject <MTLCommandBuffer> {
@public
    NXCommandQueue *_queue;
    NXDevice *_device;
    NSMutableArray<NXComputeCommandEncoder *> *_encoders;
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
    NXCommandBuffer *_commandBuffer;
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
