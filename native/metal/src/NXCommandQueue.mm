// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXCommandQueue（骨架）。

#import "NXMetal.h"

@interface NXCommandQueue ()
@property (readwrite, strong) id<MTLDevice> device;
@end

@implementation NXCommandQueue

- (id<MTLCommandBuffer>)commandBuffer {
    // TODO(M1): 把 device 与后端句柄传进 NXCommandBuffer。
    return [NXCommandBuffer new];
}

- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences {
    return [self commandBuffer];
}

- (void)insertDebugCaptureBoundary {
}

// TODO(M1): MTLCommandQueue 其余必需方法。

@end
