// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXDevice：Metal 设备插件入口（骨架，M1 实现）。
//
// 加载方式沿用上游 plugin/ 的做法（只读参考，不照抄 Vulkan 部分）：
//   - 产物是一个 bundle（NXMTLDriver），安装到 /Library/GPUBundles/ 下；
//   - macOS 通过 -initWithAcceleratorPort: 创建 NXDevice；
//   - accelerator port 交给 backend/xnu-i915（经 XeGfxAccel 的 IOKit user client 走 ioctl）。

#import "NXMetal.h"
#import <IOKit/IOKitLib.h>
#import <os/log.h>

#include "nx_backend.h"

@implementation NXDevice {
    nx_device *_dev;   // backend/xnu-i915 的句柄；NULL = 未打开（M1 之前一直是 NULL）
}

+ (void)load {
    os_log(OS_LOG_DEFAULT, "NativeXe: NXDevice +load (pid %d)", getpid());
}

- (instancetype)initWithAcceleratorPort:(mach_port_t)port {
    self = [super initWithAcceleratorPort:port];
    if (!self)
        return nil;

    // TODO(M1): 把 port 交给 backend/xnu-i915，打开 nx_device：
    //   char err[256];
    //   _dev = nx_device_open(NULL, err, sizeof err);
    // 在那之前一切 Metal 操作都因为没有后端而失败。
    _dev = NULL;
    return self;
}

- (NSString *)name {
    return @"Intel Arc 130T (NativeXe)";
}

// TODO(M1): MTLDevice 的其余必需方法。先只做 compute 需要的：
//   -newBufferWithLength:options:
//   -newLibraryWithData:error:
//   -newComputePipelineStateWithFunction:error:
//   -newRenderPipelineStateWithDescriptor:error:      (M2)
//   -newTextureWithDescriptor:                         (M2)
//   -newSamplerStateWithDescriptor:                    (M3)

- (id<MTLCommandQueue>)newCommandQueue {
    NXCommandQueue *q = [NXCommandQueue new];
    q.device = self;
    return q;
}

@end
