// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M0 harness — i915 设备的最小封装（裸 ioctl，不依赖 libdrm）。
#pragma once

#include <cstddef>
#include <cstdint>

namespace nx {

class I915Device {
public:
    I915Device() = default;
    ~I915Device();
    I915Device(const I915Device &) = delete;
    I915Device &operator=(const I915Device &) = delete;

    // 打开 render node；默认 /dev/dri/renderD128。
    bool open(const char *node = "/dev/dri/renderD128");
    int fd() const { return fd_; }

    // DRM_IOCTL_I915_GETPARAM（如 I915_PARAM_REVISION、I915_PARAM_CHIPSET_ID）。
    bool get_param(uint32_t param, uint64_t *value) const;

    // GEM 对象：创建、CPU 映射、解除映射、关闭句柄。
    int bo_create(size_t size, uint32_t *handle);
    void *bo_map(uint32_t handle, size_t size);
    void bo_unmap(void *ptr, size_t size);
    void bo_close(uint32_t handle);

    // 把一块 batch（dword 数组）提交到 ring 并等待完成。返回 0 或负 errno。
    // ring: 0 = render（M0 只有这一条；compute / blt 在 M0 后半段按引擎补）。
    int submit_wait(const uint32_t *cmd, size_t cmd_dwords, int ring = 0);

private:
    int fd_ = -1;
};

} // namespace nx
