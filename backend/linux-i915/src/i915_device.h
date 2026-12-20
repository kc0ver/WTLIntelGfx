// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M0 harness — i915 设备的最小封装（裸 ioctl，不依赖 libdrm）。
//
// 提交只走一条路：i915 softpin + I915_EXEC_NO_RELOC。
// 这是上游 tools/xgprobe.c 在 XeGfx（i915-on-XNU）上验证过的配方：
// Tiger Lake 之后的 i915 不再接受 relocations，XNU 上也没有 mmap(2) 可用。
#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

namespace nx {

// execbuffer2 flags 里的引擎选择位（数值与 i915_drm.h 的 I915_EXEC_* 一致）。
// Render 引擎（RCS）同时承担 GPGPU compute（GPGPU_WALKER）。
enum class Engine : uint64_t {
    Render = 1ull << 0,        // I915_EXEC_RENDER
    Video = 2ull << 0,         // I915_EXEC_BSD（instance 0）
    Copy = 3ull << 0,          // I915_EXEC_BLT
    VideoEnhance = 4ull << 0,  // I915_EXEC_VEBOX
};

struct EngineInfo {
    uint16_t engine_class;     // I915_ENGINE_CLASS_*
    uint16_t engine_instance;
};

// 参与 execbuffer 的一个 BO。gpu_va 是调用方选定的 ppGTT 虚拟地址（softpin 的固定地址）。
struct ExecBo {
    uint32_t handle;
    uint64_t gpu_va;
    bool write;
};

class I915Device {
public:
    I915Device() = default;
    ~I915Device();
    I915Device(const I915Device &) = delete;
    I915Device &operator=(const I915Device &) = delete;

    // 打开 render node；默认 /dev/dri/renderD128。
    bool open(const char *node = "/dev/dri/renderD128");
    int fd() const { return fd_; }

    // DRM_IOCTL_I915_GETPARAM（如 I915_PARAM_CHIPSET_ID、I915_PARAM_REVISION、I915_PARAM_HAS_EXEC_SOFTPIN）。
    bool get_param(uint32_t param, uint64_t *value) const;

    // GEM 对象：创建、CPU 映射（GEM_MMAP_OFFSET + WC + mmap(2)）、解除映射、关闭句柄。
    int bo_create(size_t size, uint32_t *handle);
    void *bo_map(uint32_t handle, size_t size);
    void bo_unmap(void *ptr, size_t size);
    void bo_close(uint32_t handle);

    // 引擎枚举（DRM_IOCTL_I915_QUERY / DRM_I915_QUERY_ENGINE_INFO）。
    bool query_engines(std::vector<EngineInfo> *out) const;

    // i915 上下文（execbuffer2 的 rsvd1 = ctx_id）。
    int context_create(uint32_t *ctx_id);
    int context_destroy(uint32_t ctx_id);

    // 软固定提交：bos[0..n-1] 各自 pin 在 gpu_va 上（EXEC_OBJECT_PINNED | 48B 地址）。
    // 按 i915 约定，bos 的最后一个必须是 batch；batch_len_bytes 是 batch 的实际字节数。
    // flags = engine | I915_EXEC_NO_RELOC，rsvd1 = ctx_id。
    int exec_softpin(const ExecBo *bos, size_t n_bos, uint32_t batch_len_bytes,
                     Engine engine, uint32_t ctx_id);

    // 等某个 BO 上的 GPU 工作完成（DRM_IOCTL_I915_GEM_WAIT）。
    int wait(uint32_t handle, int64_t timeout_ns);

private:
    int fd_ = -1;
};

} // namespace nx