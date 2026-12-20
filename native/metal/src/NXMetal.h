// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — Metal 设备插件公开声明（骨架）。
//
// 说明：MTLIOAccelDevice 与 MTLDeviceSPI 是系统私有接口，这里只声明骨架需要的最小部分。
// 真实签名以 macOS 26 SDK 为准，M1 时对照上游 plugin/NVMTLDevice.m（legacy，只读参考）校正。

#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach/mach.h>

@interface MTLIOAccelDevice : NSObject
- (instancetype)initWithAcceleratorPort:(mach_port_t)port;
@end

@protocol MTLDeviceSPI <NSObject>
@end

NS_ASSUME_NONNULL_BEGIN

// Metal 设备。一个进程一个实例；持有 backend（xnu-i915）的 nx_device。
@interface NXDevice : MTLIOAccelDevice <MTLDevice, MTLDeviceSPI>
@end

// 命令队列。第一版只有单队列。
@interface NXCommandQueue : NSObject <MTLCommandQueue>
@property (readonly) id<MTLDevice> device;
@end

// 一个 command buffer 对应一份 nx_plan，commit = 一次 nx_submit_exec。
@interface NXCommandBuffer : NSObject <MTLCommandBuffer>
@end

NS_ASSUME_NONNULL_END
