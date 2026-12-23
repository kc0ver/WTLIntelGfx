// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M3: command-buffer scheduling and CoreDisplay SPI without a GPU.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdio.h>

@interface NXObservedCondition : NSCondition
@property dispatch_semaphore_t didWait;
@end
@implementation NXObservedCondition
- (void)wait
{
    dispatch_semaphore_signal(self.didWait);
    [super wait];
}
@end

static int nx_wait(dispatch_semaphore_t signal)
{
    return dispatch_semaphore_wait(signal, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
}

int main(void)
{
    @autoreleasepool {
        const char *plugin = getenv("NX_TEST_PLUGIN");
        if (!plugin || !dlopen(plugin, RTLD_NOW | RTLD_LOCAL)) {
            fprintf(stderr, "m3_submit_state: %s\n",
                    plugin ? dlerror() : "set NX_TEST_PLUGIN to the built plugin");
            return 1;
        }
        // An unattached queue runs encoder work on the thread calling commit.
        id<MTLCommandQueue> queue = [NSClassFromString(@"NXCommandQueue") new];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        if (!cb) {
            fprintf(stderr, "m3_submit_state: could not create command buffer\n");
            return 1;
        }
        NXObservedCondition *condition = [NXObservedCondition new];
        condition.didWait = dispatch_semaphore_create(0);
        Ivar slot = class_getInstanceVariable(object_getClass(cb), "_cond");
        if (!slot) {
            fprintf(stderr, "m3_submit_state: command buffer condition not found\n");
            return 1;
        }
        // Observe the actual condition wait before allowing commit to run.
        object_setIvar(cb, slot, condition);
        dispatch_semaphore_t returned = dispatch_semaphore_create(0);
        dispatch_semaphore_t release = dispatch_semaphore_create(0);
        dispatch_semaphore_t committed = dispatch_semaphore_create(0);
        [cb addScheduledHandler:^(id<MTLCommandBuffer> buffer) {
            (void)buffer;
            dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
        }];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            [cb waitUntilScheduled];
            dispatch_semaphore_signal(returned);
        });
        if (nx_wait(condition.didWait)) {
            fprintf(stderr, "waitUntilScheduled did not start waiting\n");
            return 1;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            [cb commit];
            dispatch_semaphore_signal(committed);
        });
        int timeout = nx_wait(returned);
        MTLCommandBufferStatus observed = cb.status;
        dispatch_semaphore_signal(release);
        if (nx_wait(committed) || timeout || observed != MTLCommandBufferStatusScheduled) {
            fprintf(stderr, "waitUntilScheduled did not wake at Scheduled, status=%lu\n",
                    (unsigned long)observed);
            return 1;
        }

        SEL submit = NSSelectorFromString(@"commitAndWaitUntilSubmitted");
        BOOL (*send)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
        id<MTLCommandBuffer> good = [queue commandBuffer];
        if (!send(good, submit) || good.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m3_submit_state: SPI did not complete the command buffer\n");
            return 1;
        }
        id<MTLCommandBuffer> bad = [queue commandBuffer];
        [[bad computeCommandEncoder] endEncoding];
        if (send(bad, submit) || bad.status != MTLCommandBufferStatusError || !bad.error) {
            fprintf(stderr, "m3_submit_state: SPI did not report the encoder error\n");
            return 1;
        }

        SEL unknown = NSSelectorFromString(@"nxProbeUnimplementedSPI");
        if (send(good, unknown) || send(good, unknown)) {
            fprintf(stderr, "m3_submit_state: unexpected catch-all return value\n");
            return 1;
        }
        puts("m3_submit_state: PASS");
        return 0;
    }
}
