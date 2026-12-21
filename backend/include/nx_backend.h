/* SPDX-License-Identifier: BSD-2-Clause */
/* NativeXe — 提交后端接口（v1，同步）。 */
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct nx_device nx_device;
typedef struct nx_bo nx_bo;

typedef enum nx_ring {
    NX_RING_RENDER = 0,
    NX_RING_COMPUTE = 1,
    NX_RING_COPY = 2,
} nx_ring;

/* node == NULL 时用默认的 /dev/dri/renderD128。失败返回 NULL。 */
nx_device *nx_device_open(const char *node, char *err, size_t errlen);
void nx_device_close(nx_device *d);

nx_bo *nx_bo_alloc(nx_device *d, size_t size, char *err, size_t errlen);
/* 把调用进程一段页对齐、页大小整数倍的用户内存直接包成 BO（i915 GEM_USERPTR）：
 * 典型用法是 IOSurface 的页，GPU 写入后 CPU/WindowServer 直接可见。 */
nx_bo *nx_bo_import_host(nx_device *d, void *addr, size_t size, char *err, size_t errlen);
void nx_bo_free(nx_device *d, nx_bo *bo);
/* CPU 映射；失败 NULL。i915 后端用 GEM_MMAP_OFFSET(WC) + mmap（XNU 上是 'N' 0x40）。 */
void *nx_bo_map(nx_bo *bo);
/* 分配时固定的 48-bit ppGTT 地址（softpin）：此后不变。
 * 提交时对象带 EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS 与 I915_EXEC_NO_RELOC。 */
uint64_t nx_bo_gpu_addr(const nx_bo *bo);
size_t nx_bo_size(const nx_bo *bo);

typedef struct nx_submit {
    const uint32_t *cmd;    /* batch 命令流；作为对象表最后一项提交 */
    size_t cmd_dwords;
    nx_bo *const *bos;      /* 命令流引用到的 BO，索引 0..n_bos-1；batch 的 BO 必须在其中且排最后 */
    size_t n_bos;
    nx_ring ring;           /* RENDER/COMPUTE → Render 引擎；COPY → BLT */
} nx_submit;

/* 提交并等待完成（v1 同步：execbuffer2(softpin, NO_RELOC) + GEM_WAIT）。
 * 0 成功；负 -errno。 */
int nx_submit_exec(nx_device *d, const nx_submit *s, char *err, size_t errlen);

#ifdef __cplusplus
}
#endif
