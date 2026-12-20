// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M0 harness — i915 设备的最小封装（裸 ioctl）。
//
// 与上游 tools/xgprobe.c（XeGfx 在 i915-on-XNU 上跑通的第一个用户态客户端）同一条路径：
//   GEM_CREATE → GEM_MMAP_OFFSET(WC) + mmap → 写 batch → GEM_CONTEXT_CREATE
//   → EXECBUFFER2（softpin + NO_RELOC）→ GEM_WAIT → 读回。
// Linux 上 mmap(2) 直接可用；XNU 上同一步换成 'N' 0x40 ioctl（见 backend/xnu-i915/README.md）。

#include "i915_device.h"

#include <drm/i915_drm.h>

#include <cerrno>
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
    drm_i915_gem_mmap_offset mo{};
    mo.handle = handle;
    mo.flags = I915_MMAP_OFFSET_WC;
    if (ioctl(fd_, DRM_IOCTL_I915_GEM_MMAP_OFFSET, &mo) != 0)
        return nullptr;
    void *p = ::mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd_, (off_t)mo.offset);
    return p == MAP_FAILED ? nullptr : p;
}

void I915Device::bo_unmap(void *ptr, size_t size)
{
    if (ptr)
        ::munmap(ptr, size);
}

void I915Device::bo_close(uint32_t handle)
{
    drm_gem_close close_arg{};
    close_arg.handle = handle;
    (void)ioctl(fd_, DRM_IOCTL_GEM_CLOSE, &close_arg);
}

bool I915Device::query_engines(std::vector<EngineInfo> *out) const
{
    drm_i915_query_item item{};
    item.query_id = DRM_I915_QUERY_ENGINE_INFO;
    drm_i915_query q{};
    q.num_items = 1;
    q.items_ptr = reinterpret_cast<uintptr_t>(&item);

    // 第一遍只问长度，第二遍带 buffer。
    if (ioctl(fd_, DRM_IOCTL_I915_QUERY, &q) != 0 || item.length <= 0)
        return false;
    std::vector<uint8_t> blob((size_t)item.length);
    item.data_ptr = reinterpret_cast<uintptr_t>(blob.data());
    if (ioctl(fd_, DRM_IOCTL_I915_QUERY, &q) != 0 || item.length <= 0)
        return false;

    const auto *info = reinterpret_cast<const drm_i915_query_engine_info *>(blob.data());
    out->clear();
    for (uint32_t i = 0; i < info->num_engines; i++) {
        out->push_back({ info->engines[i].engine.engine_class,
                         info->engines[i].engine.engine_instance });
    }
    return true;
}

int I915Device::context_create(uint32_t *ctx_id)
{
    drm_i915_gem_context_create cc{};
    if (ioctl(fd_, DRM_IOCTL_I915_GEM_CONTEXT_CREATE, &cc) != 0)
        return -errno;
    *ctx_id = cc.ctx_id;
    return 0;
}

int I915Device::context_destroy(uint32_t ctx_id)
{
    drm_i915_gem_context_destroy cd{};
    cd.ctx_id = ctx_id;
    if (ioctl(fd_, DRM_IOCTL_I915_GEM_CONTEXT_DESTROY, &cd) != 0)
        return -errno;
    return 0;
}

int I915Device::exec_softpin(const ExecBo *bos, size_t n_bos, uint32_t batch_len_bytes,
                             Engine engine, uint32_t ctx_id)
{
    constexpr size_t kMaxBos = 64;
    if (!bos || n_bos == 0 || n_bos > kMaxBos || batch_len_bytes == 0)
        return -EINVAL;

    drm_i915_gem_exec_object2 objs[kMaxBos]{};
    for (size_t i = 0; i < n_bos; i++) {
        objs[i].handle = bos[i].handle;
        objs[i].offset = bos[i].gpu_va;   // softpin：用户态选定的固定地址
        objs[i].flags = EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS;
        if (bos[i].write)
            objs[i].flags |= EXEC_OBJECT_WRITE;
    }

    drm_i915_gem_execbuffer2 eb{};
    eb.buffers_ptr = reinterpret_cast<uintptr_t>(objs);
    eb.buffer_count = (uint32_t)n_bos;
    eb.batch_start_offset = 0;
    eb.batch_len = batch_len_bytes;
    eb.flags = (uint64_t)engine | I915_EXEC_NO_RELOC;
    eb.rsvd1 = ctx_id;

    if (ioctl(fd_, DRM_IOCTL_I915_GEM_EXECBUFFER2, &eb) != 0)
        return -errno;
    return 0;
}

int I915Device::wait(uint32_t handle, int64_t timeout_ns)
{
    drm_i915_gem_wait w{};
    w.bo_handle = handle;
    w.timeout_ns = timeout_ns;
    if (ioctl(fd_, DRM_IOCTL_I915_GEM_WAIT, &w) != 0)
        return -errno;
    return 0;
}

} // namespace nx