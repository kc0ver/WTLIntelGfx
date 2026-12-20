// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M0 harness — i915 设备的最小封装（裸 ioctl）。

#include "i915_device.h"

#include <drm/i915_drm.h>

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

namespace nx {

I915Device::~I915Device()
{
    if (fd_ >= 0)
        ::close(fd_);
}

bool I915Device::open(const char *node)
{
    fd_ = ::open(node, O_RDWR | O_CLOEXEC);
    return fd_ >= 0;
}

bool I915Device::get_param(uint32_t param, uint64_t *value) const
{
    drm_i915_getparam_t gp{};
    int v = 0;
    gp.param = (int)param;
    gp.value = &v;
    if (ioctl(fd_, DRM_IOCTL_I915_GETPARAM, &gp) != 0)
        return false;
    *value = (uint64_t)(uint32_t)v;
    return true;
}

int I915Device::bo_create(size_t size, uint32_t *handle)
{
    drm_i915_gem_create create{};
    create.size = size;
    if (ioctl(fd_, DRM_IOCTL_I915_GEM_CREATE, &create) != 0)
        return -errno;
    *handle = create.handle;
    return 0;
}

void *I915Device::bo_map(uint32_t handle, size_t size)
{
    drm_i915_gem_mmap mmap_arg{};
    mmap_arg.handle = handle;
    mmap_arg.size = size;
    if (ioctl(fd_, DRM_IOCTL_I915_GEM_MMAP, &mmap_arg) != 0)
        return nullptr;
    return reinterpret_cast<void *>(mmap_arg.addr_ptr);
}

void I915Device::bo_unmap(void *ptr, size_t size)
{
    if (ptr)
        munmap(ptr, size);
}

void I915Device::bo_close(uint32_t handle)
{
    drm_gem_close close_arg{};
    close_arg.handle = handle;
    (void)ioctl(fd_, DRM_IOCTL_GEM_CLOSE, &close_arg);
}

int I915Device::submit_wait(const uint32_t *cmd, size_t cmd_dwords, int ring)
{
    if (!cmd || cmd_dwords == 0)
        return -EINVAL;

    const size_t bytes = cmd_dwords * sizeof(uint32_t);
    uint32_t batch = 0;
    int ret = bo_create(bytes, &batch);
    if (ret)
        return ret;

    void *map = bo_map(batch, bytes);
    if (!map) {
        ret = -errno;
        bo_close(batch);
        return ret;
    }
    memcpy(map, cmd, bytes);
    bo_unmap(map, bytes);

    drm_i915_gem_exec_object2 obj{};
    obj.handle = batch;

    drm_i915_gem_execbuffer2 eb{};
    eb.buffers_ptr = reinterpret_cast<uintptr_t>(&obj);
    eb.buffer_count = 1;
    eb.batch_start_offset = 0;
    eb.batch_len = (uint32_t)bytes;
    // TODO(M0): ring 1/2 → compute / blt 引擎（用 i915 的 engine class，别写死）。
    (void)ring;
    eb.flags = I915_EXEC_RENDER;

    if (ioctl(fd_, DRM_IOCTL_I915_GEM_EXECBUFFER2, &eb) != 0) {
        ret = -errno;
        bo_close(batch);
        return ret;
    }

    // 等这个 batch 完成（同步；第一版不建 fence）。
    drm_i915_gem_wait wait{};
    wait.bo_handle = batch;
    wait.timeout_ns = 2'000'000'000LL;   // 2 s
    if (ioctl(fd_, DRM_IOCTL_I915_GEM_WAIT, &wait) != 0)
        ret = -errno;

    bo_close(batch);
    return ret;
}

} // namespace nx
