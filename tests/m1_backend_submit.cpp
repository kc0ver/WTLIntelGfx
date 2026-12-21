// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M1 用例：backend/xnu-i915 的 softpin 提交（MI_STORE_DWORD_IMM 读回）。
//
// 与 M0 的 linux-i915 探针等价，但不依赖 libdrm / Linux 头文件，只走
// backend/include/nx_backend.h。需要 XeGfx 内核栈已加载（/dev/dri/renderD128）。
//
//   tests/m1_backend_submit

#include "nx_backend.h"

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static const uint32_t kMiStoreDwordImm = (0x20u << 23) | 2u;
static const uint32_t kMiBatchEnd = 0x0aU << 23;
static const uint32_t kWant = 0x4e580001u;

int main(void)
{
    char err[512] = {};
    nx_device *d = nx_device_open(NULL, err, sizeof(err));
    if (!d) {
        printf("backend open failed: %s\n", err);
        return 1;
    }
    nx_bo *target = nx_bo_alloc(d, 4096, err, sizeof(err));
    nx_bo *batch = nx_bo_alloc(d, 4096, err, sizeof(err));
    if (!target || !batch) {
        printf("bo alloc failed: %s\n", err);
        nx_device_close(d);
        return 1;
    }
    void *tm = nx_bo_map(target);
    void *bm = nx_bo_map(batch);
    if (!tm || !bm) {
        printf("bo map failed: %s\n", strerror(errno));
        nx_bo_free(d, batch);
        nx_bo_free(d, target);
        nx_device_close(d);
        return 1;
    }
    memset(tm, 0, 4096);
    (void)bm;   /* nx_submit_exec 自己把命令拷进 batch BO 的映射 */
    const uint32_t cmd[] = {
        kMiStoreDwordImm,
        (uint32_t)nx_bo_gpu_addr(target),
        (uint32_t)(nx_bo_gpu_addr(target) >> 32),
        kWant,
        kMiBatchEnd,
        0,
    };
    nx_bo *bos[2] = { target, batch };
    nx_submit sub = {};
    sub.cmd = cmd;
    sub.cmd_dwords = sizeof(cmd) / sizeof(cmd[0]);
    sub.bos = bos;
    sub.n_bos = 2;
    sub.ring = NX_RING_RENDER;

    int ret = nx_submit_exec(d, &sub, err, sizeof(err));
    if (ret != 0) {
        printf("submit failed: %s (%d)\n", err, ret);
    } else {
        __sync_synchronize();
        uint32_t got = *(volatile uint32_t *)tm;
        printf("readback   : 0x%08x%s\n", got, got == kWant ? " ok" : " MISMATCH");
        printf("submit_wait: ok\n");
        if (got != kWant)
            ret = 1;
    }

    nx_bo_free(d, batch);
    nx_bo_free(d, target);
    nx_device_close(d);
    return ret != 0;
}
