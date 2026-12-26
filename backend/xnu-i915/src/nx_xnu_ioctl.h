// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — XNU i915-on-XNU 用户态 ioctl 薄层。
// 与上游 libdrm-xegfx.patch 的 drmXeGfxOpen / drmXeGfxRawIoctl 同语义：
//   - O_RDWR 被沙盒拒绝（WindowServer）时退回 O_RDONLY clone 节点；
//   - 只读 clone fd（rdev 带 0x800000 instance 位）的 ioctl 转给 NMXAccel 的
//     'XGDR' user client（method 0，in = { minor, request, arg }，out = errno）；
//   - 其它 fd 直接 ioctl(2)。
#pragma once

#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

struct nx_drm_mmap {
    uint64_t offset;   /* DRM_IOCTL_I915_GEM_MMAP_OFFSET 返回的 fake offset */
    uint64_t size;
    uint32_t prot;
    uint32_t flags;
    uint64_t addr;     /* out：映射后的用户态地址 */
};

struct nx_drm_munmap {
    uint64_t addr;
    uint64_t size;
};

#define NX_DRM_IOCTL_MMAP      _IOWR('N', 0x40, struct nx_drm_mmap)
#define NX_DRM_IOCTL_MUNMAP    _IOW('N', 0x41, struct nx_drm_munmap)
#define NX_DRM_IOCTL_GEM_FLINK _IOWR('N', 0x44, struct drm_gem_flink)
#define NX_DRM_IOCTL_GEM_OPEN  _IOWR('N', 0x45, struct drm_gem_open)

int nx_xnu_open(const char *path, int flags);
int nx_xnu_ioctl(int fd, unsigned long request, void *arg);

/* 尝试走 'XGDR' 通道；不是 clone 节点返回 -1（调用方走本地 ioctl）。 */
int nx_xnu_is_remote(int fd);

/* 'XGDR' selector 1：WindowServer IOSurface 完成标记（surface_id=0 为探测）。
 * 返回 0 表示内核接受标记；返回 -ENOTSUP 表示未启用或非 WindowServer。 */
int nx_xnu_ws_surface_mark(uint32_t surface_id, int pending);

#ifdef __cplusplus
}
#endif
