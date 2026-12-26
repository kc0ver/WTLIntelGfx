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
typedef struct nx_timeline nx_timeline;

typedef enum nx_ring {
    NX_RING_RENDER = 0,
    NX_RING_COMPUTE = 1,
    NX_RING_COPY = 2,
} nx_ring;

/* node == NULL 时用默认的 /dev/dri/renderD128。失败返回 NULL。 */
nx_device *nx_device_open(const char *node, char *err, size_t errlen);
void nx_device_close(nx_device *d);
/* 每个 slice 的 URB 容量（KiB），取自 GuC HWCONFIG。查询失败时返回 0。 */
uint32_t nx_device_urb_size_kb(nx_device *d);

nx_bo *nx_bo_alloc(nx_device *d, size_t size, char *err, size_t errlen);
/* 把调用进程一段页对齐、页大小整数倍的用户内存直接包成 BO（i915 GEM_USERPTR）：
 * 典型用法是 IOSurface 的页，GPU 写入后 CPU/WindowServer 直接可见。 */
nx_bo *nx_bo_import_host(nx_device *d, void *addr, size_t size, char *err, size_t errlen);
/* 跨进程共享 GEM BO（需内核支持 XG_DRM_IOCTL_GEM_FLINK / OPEN，XNU 'N' 0x44/0x45）：
 * nx_bo_flink 导出全局名（结果缓存于 bo）；nx_bo_open_flink 按名打开为只读/共享外来的 BO（释放时仅 GEM_CLOSE）。 */
int nx_bo_flink(nx_device *d, nx_bo *bo, uint32_t *out_name, char *err, size_t errlen);
nx_bo *nx_bo_open_flink(nx_device *d, uint32_t name, size_t min_size, char *err, size_t errlen);
void nx_bo_free(nx_device *d, nx_bo *bo);
/* CPU 映射；失败 NULL。i915 后端用 GEM_MMAP_OFFSET(WC) + mmap（XNU 上是 'N' 0x40）。 */
void *nx_bo_map(nx_bo *bo);
/* CPU 写回缓存映射（I915_MMAP_OFFSET_WB）；用于仅 CPU 写入、GPU 只读的 shmem staging BO。
 * 失败返回 NULL。若 BO 已以其它模式映射，则返回既有映射。 */
void *nx_bo_map_wb(nx_bo *bo);
/* 分配时固定的 48-bit ppGTT 地址（softpin）：此后不变。
 * 提交时对象带 EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS 与 I915_EXEC_NO_RELOC。 */
uint64_t nx_bo_gpu_addr(const nx_bo *bo);
size_t nx_bo_size(const nx_bo *bo);

/* 查询后端是否支持 GPU timeline syncobj（I915_PARAM_HAS_EXEC_TIMELINE_FENCES + DRM_CAP_SYNCOBJ_TIMELINE）。 */
int nx_device_has_timeline(const nx_device *d);
nx_timeline *nx_timeline_create(nx_device *d, uint64_t initial_value, char *err, size_t errlen);
void nx_timeline_destroy(nx_device *d, nx_timeline *t);
/* 等待 timeline 到达 >= value（timeout_ns == UINT64_MAX 表示无限等待，0 表示轮询）。不持设备锁。 */
int nx_timeline_wait(nx_device *d, nx_timeline *t, uint64_t value, uint64_t timeout_ns,
                     uint64_t *wait_us, char *err, size_t errlen);
int nx_timeline_query(nx_device *d, nx_timeline *t, uint64_t *out_value, char *err, size_t errlen);

typedef struct nx_submit {
    const uint32_t *cmd;    /* batch 命令流；作为对象表最后一项提交 */
    size_t cmd_dwords;
    nx_bo *const *bos;      /* 命令流引用到的 BO，索引 0..n_bos-1；batch 的 BO 必须在其中且排最后 */
    size_t n_bos;
    nx_ring ring;           /* RENDER/COMPUTE → Render 引擎；COPY → BLT */
    uint32_t has_write_mask;/* 1 = 按 bo_write_mask 或 bo_writable 标记 EXEC_OBJECT_WRITE；0 = 兼容旧行为（除 batch 外全写） */
    uint64_t bo_write_mask; /* 位 i 对应 bos[i]（n_bos <= 64 且 bo_writable == NULL） */
    const uint8_t *bo_writable; /* 可选：n_bos 任意（<= 512）时按字节标记 bos[i] 是否可写；非 NULL 时优先 */
    uint64_t *exec_us;      /* 可选：输出 EXECBUFFER2 耗时（微秒） */
    uint64_t *wait_us;      /* 可选：输出 GEM_WAIT 耗时（微秒） */
    const nx_timeline *wait_timeline; /* 可选：GPU 执行前等待的 timeline（zero-init 安全） */
    uint64_t wait_value;
    nx_timeline *signal_timeline;     /* 可选：GPU 完成后触发的 timeline */
    uint64_t signal_value;
} nx_submit;

/* 提交并等待完成（v1 同步：execbuffer2(softpin, NO_RELOC) + GEM_WAIT；GEM_WAIT 不持设备锁）。
 * 0 成功；负 -errno。 */
int nx_submit_exec(nx_device *d, const nx_submit *s, char *err, size_t errlen);

/* 仅执行 EXECBUFFER2 提交而不等待 GPU 完成，通过 *out_batch_handle 返回可供 nx_wait_handle 等待的句柄。
 * 调用方须保证 s->bos 中的 BO 与 batch BO 在 nx_wait_handle 返回前不被释放或覆写。 */
int nx_submit_async(nx_device *d, const nx_submit *s, uint32_t *out_batch_handle,
                    char *err, size_t errlen);

/* 等待先前 nx_submit_async 返回的 batch BO 句柄完成（GEM_WAIT，不持设备锁）。 */
int nx_wait_handle(nx_device *d, uint32_t bo_handle, uint64_t *wait_us,
                   char *err, size_t errlen);

/* 向 XeGfxAccel（'XGDR' selector 1）报告 WindowServer 正在写/已写完某个 IOSurface：
 * surface_id == 0 为探测（不改内核状态），返回 0 表示内核接受完成标记（debug.nvaccel_surface_gpu_on=1）；
 * 返回负 -errno 表示不可用或已关闭。非 XNU 后端返回 -ENOTSUP。 */
int nx_ws_surface_mark(uint32_t surface_id, int pending);

#ifdef __cplusplus
}
#endif
