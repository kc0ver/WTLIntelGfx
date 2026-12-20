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
void nx_bo_free(nx_device *d, nx_bo *bo);
void *nx_bo_map(nx_bo *bo);              /* CPU 映射；失败 NULL */
uint64_t nx_bo_gpu_addr(const nx_bo *bo);/* GPU 地址（i915 提交时的 offset） */
size_t nx_bo_size(const nx_bo *bo);

typedef struct nx_submit {
    const uint32_t *cmd;
    size_t cmd_dwords;
    nx_bo *const *bos;      /* 命令流引用到的 BO，索引 0..n_bos-1 */
    size_t n_bos;
    nx_ring ring;
} nx_submit;

/* 提交并等待完成（v1 同步）。0 成功；负 -errno。 */
int nx_submit_exec(nx_device *d, const nx_submit *s, char *err, size_t errlen);

#ifdef __cplusplus
}
#endif
