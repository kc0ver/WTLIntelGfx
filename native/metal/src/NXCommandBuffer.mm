// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXCommandBuffer（骨架，M1 实现）。

#import "NXMetal.h"

@implementation NXCommandBuffer

// commit 的流程（M1）：
//   1. 本 buffer 里每个 encoder 收集的 nx_plan 交给 xe-cmd，生成命令流（dword 数组 + 引用的 BO）；
//   2. nx_submit_exec(dev, &nx_submit{ .cmd, .cmd_dwords, .bos, .n_bos, .ring }, &fence_fd)；
//   3. waitUntilCompleted → nx_sync_wait(dev, fence_fd, NX_TIMEOUT_INFINITE)；
//   4. 按 Metal 语义设置 status / error（success 或 error）。
//
// 第一版是同步提交：commit 里直接做完 1–3。异步队列放到 M3。

- (void)commit {
    // TODO(M1)
}

- (void)waitUntilCompleted {
    // TODO(M1)
}

// TODO(M1): computeCommandEncoder / renderCommandEncoderWithDescriptor: / blitCommandEncoder 等。

@end
