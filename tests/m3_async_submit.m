// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M3: asynchronous command buffer submission — commit returns before GPU completion,
// status transitions, scheduled/completed handlers, waitUntilScheduled/Completed, ordering
// across queued command buffers, and error propagation.

#import "include/nx_test_device.h"
#include <dispatch/dispatch.h>
#include <string.h>

static NSString *const nx_source =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void bump(device uint *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
     "    out[i] = out[i] + 1u;\n"
     "}\n";

static void nx_encode_bump(id<MTLCommandBuffer> cb, id<MTLComputePipelineState> ps,
                           id<MTLBuffer> buf, NSUInteger n)
{
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:ps];
    [enc setBuffer:buf offset:0 atIndex:0];
    [enc dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [enc endEncoding];
}

static unsigned nx_check_value(id<MTLBuffer> buf, NSUInteger n, uint32_t expected, const char *what)
{
    const uint32_t *v = (const uint32_t *)buf.contents;
    for (NSUInteger i = 0; i < n; i++) {
        if (v[i] != expected) {
            fprintf(stderr, "m3_async_submit: %s: value[%lu]=%u, expected %u\n",
                    what, (unsigned long)i, v[i], expected);
            return 1;
        }
    }
    return 0;
}

int main(void)
{
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        id<MTLDevice> device = nx_test_device();
        if (!device) {
            fprintf(stderr, "m3_async_submit: no NativeXe device\n");
            return 2;
        }
        NSError *error = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:nx_source options:nil error:&error];
        id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"bump"] : nil;
        id<MTLComputePipelineState> ps = fn ? [device newComputePipelineStateWithFunction:fn error:&error] : nil;
        const NSUInteger n = 1024;
        id<MTLBuffer> buf = [device newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!ps || !buf || !buf.contents || !queue) {
            fprintf(stderr, "m3_async_submit: setup failed: %s\n",
                    error.localizedDescription.UTF8String ?: "");
            return 1;
        }
        memset(buf.contents, 0, n * 4);
        unsigned failures = 0;

        /* 1) commit must return while the completed handler is still blocked on allow_handler. */
        __block int handler_timed_out = 0;
        __block long scheduled_status = -1;
        __block long completed_status = -1;
        __block int scheduled_called = 0;
        dispatch_semaphore_t handler_started = dispatch_semaphore_create(0);
        dispatch_semaphore_t allow_handler = dispatch_semaphore_create(0);
        dispatch_semaphore_t handler_done = dispatch_semaphore_create(0);

        id<MTLCommandBuffer> cb1 = [queue commandBuffer];
        nx_encode_bump(cb1, ps, buf, n);
        [cb1 addScheduledHandler:^(id<MTLCommandBuffer> b) {
            scheduled_called = 1;
            scheduled_status = (long)b.status;
        }];
        [cb1 addCompletedHandler:^(id<MTLCommandBuffer> b) {
            completed_status = (long)b.status;
            dispatch_semaphore_signal(handler_started);
            if (dispatch_semaphore_wait(allow_handler,
                    dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0)
                handler_timed_out = 1;
            dispatch_semaphore_signal(handler_done);
        }];
        [cb1 commit];
        const long after_commit = (long)cb1.status;
        if (after_commit < (long)MTLCommandBufferStatusCommitted) {
            fprintf(stderr, "m3_async_submit: status after commit is %ld\n", after_commit);
            failures++;
        }
        if (dispatch_semaphore_wait(handler_started,
                dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0) {
            fprintf(stderr, "m3_async_submit: completed handler never started\n");
            failures++;
        }
        dispatch_semaphore_signal(allow_handler);
        if (dispatch_semaphore_wait(handler_done,
                dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0) {
            fprintf(stderr, "m3_async_submit: completed handler did not finish\n");
            failures++;
        }
        if (handler_timed_out) {
            fprintf(stderr, "m3_async_submit: commit blocked on the completed handler\n");
            failures++;
        }
        [cb1 waitUntilCompleted];
        if (cb1.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m3_async_submit: cb1 status %ld\n", (long)cb1.status);
            failures++;
        }
        if (!scheduled_called || scheduled_status != (long)MTLCommandBufferStatusScheduled) {
            fprintf(stderr, "m3_async_submit: scheduled handler called=%d status=%ld\n",
                    scheduled_called, scheduled_status);
            failures++;
        }
        if (completed_status != (long)MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m3_async_submit: completed handler saw status %ld\n", completed_status);
            failures++;
        }
        failures += nx_check_value(buf, n, 1, "after cb1");

        /* 2) two command buffers queued without waiting execute in order; waitUntilScheduled works. */
        id<MTLCommandBuffer> cb2 = [queue commandBuffer];
        nx_encode_bump(cb2, ps, buf, n);
        id<MTLCommandBuffer> cb3 = [queue commandBuffer];
        nx_encode_bump(cb3, ps, buf, n);
        [cb2 commit];
        [cb3 commit];
        [cb3 waitUntilScheduled];
        [cb3 waitUntilCompleted];
        [cb2 waitUntilCompleted];
        if (cb2.status != MTLCommandBufferStatusCompleted ||
            cb3.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m3_async_submit: queued status cb2=%ld cb3=%ld\n",
                    (long)cb2.status, (long)cb3.status);
            failures++;
        }
        failures += nx_check_value(buf, n, 3, "after cb2+cb3");

        /* 3) enqueue + commit; addCompletedHandler after completion fires immediately. */
        id<MTLCommandBuffer> cb4 = [queue commandBuffer];
        nx_encode_bump(cb4, ps, buf, n);
        [cb4 enqueue];
        if (cb4.status != MTLCommandBufferStatusEnqueued) {
            fprintf(stderr, "m3_async_submit: status after enqueue is %ld\n", (long)cb4.status);
            failures++;
        }
        [cb4 commit];
        [cb4 waitUntilCompleted];
        __block int late_handler_called = 0;
        [cb4 addCompletedHandler:^(id<MTLCommandBuffer> b) { (void)b; late_handler_called = 1; }];
        if (!late_handler_called) {
            fprintf(stderr, "m3_async_submit: late completed handler was not called\n");
            failures++;
        }
        failures += nx_check_value(buf, n, 4, "after cb4");

        /* 4) execution error: Error status, non-nil error, handler still called, queue still works. */
        id<MTLCommandBuffer> bad = [queue commandBuffer];
        id<MTLComputeCommandEncoder> bad_enc = [bad computeCommandEncoder];
        [bad_enc endEncoding];
        __block int bad_handler_called = 0;
        [bad addCompletedHandler:^(id<MTLCommandBuffer> b) { (void)b; bad_handler_called = 1; }];
        [bad commit];
        [bad waitUntilCompleted];
        if (bad.status != MTLCommandBufferStatusError || bad.error == nil) {
            fprintf(stderr, "m3_async_submit: bad command buffer status=%ld error=%s\n",
                    (long)bad.status, bad.error ? "set" : "nil");
            failures++;
        }
        if (!bad_handler_called) {
            fprintf(stderr, "m3_async_submit: error command buffer handler not called\n");
            failures++;
        }
        id<MTLCommandBuffer> cb5 = [queue commandBuffer];
        nx_encode_bump(cb5, ps, buf, n);
        /* CoreDisplay uses this SPI to submit and then hand off the output. */
        SEL submit = NSSelectorFromString(@"commitAndWaitUntilSubmitted");
        if (!((BOOL (*)(id, SEL))objc_msgSend)(cb5, submit) ||
            cb5.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m3_async_submit: SPI failed to complete cb5, status %ld\n",
                    (long)cb5.status);
            failures++;
        } else {
            failures += nx_check_value(buf, n, 5, "after SPI returned");
        }

        id<MTLCommandBuffer> bad_spi = [queue commandBuffer];
        [[bad_spi computeCommandEncoder] endEncoding];
        if (((BOOL (*)(id, SEL))objc_msgSend)(bad_spi, submit) ||
            bad_spi.status != MTLCommandBufferStatusError || bad_spi.error == nil) {
            fprintf(stderr, "m3_async_submit: SPI failed to report the encoder error\n");
            failures++;
        }

        printf("m3_async_submit: %s (%u failures)\n", failures ? "FAIL" : "PASS", failures);
        return failures != 0;
    }
}
