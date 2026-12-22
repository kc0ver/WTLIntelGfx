// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXCommandQueue（M1：单队列、同步提交）。

#import "NXMetal.h"

@implementation NXCommandQueue

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLCommandQueue), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }

- (id<MTLCommandBuffer>)commandBuffer
{
    NXCommandBuffer *cb = [NXCommandBuffer new];
    cb->_queue = self;
    cb->_device = _device;
    cb->_encoders = [NSMutableArray new];
    cb->_status = MTLCommandBufferStatusNotEnqueued;
    cb->_retainedReferences = YES;
    return cb;
}

- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)descriptor
{
    NXCommandBuffer *cb = (NXCommandBuffer *)[self commandBuffer];
    if (descriptor) {
        cb->_retainedReferences = descriptor.retainedReferences;
    }
    return cb;
}

- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences
{
    NXCommandBuffer *cb = (NXCommandBuffer *)[self commandBuffer];
    cb->_retainedReferences = NO;
    return cb;
}

- (void)insertDebugCaptureBoundary
{
}

@end
