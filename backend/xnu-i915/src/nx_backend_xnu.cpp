// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — backend/xnu-i915：在 macOS 上对接 WTLIntelGfx 的 i915-on-XNU。
//
// 提交路径与 M0（backend/linux-i915）和上游 tools/xgprobe.c 完全一致：
//   GEM_CREATE -> GEM_CONTEXT_CREATE -> GEM_MMAP_OFFSET(WC) + 'N' 0x40 映射 ->
//   EXECBUFFER2(softpin + NO_RELOC) -> GEM_WAIT。
// 所有 ioctl 走 nx_xnu_ioctl()：WindowServer 沙盒里的只读 clone 节点会自动转到
// NMXAccel 的 'XGDR' user client（见 nx_xnu_ioctl.cpp）。

#include "nx_backend.h"
#include "nx_xnu_ioctl.h"

#include "i915_drm.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

namespace {

constexpr uint64_t kNxVaStart = 0x200000ull;      // 2 MiB（1 MiB 对齐）
constexpr uint64_t kNxVaAlign = 0x100000ull;      // 1 MiB（Tile4 深度/模板 surface 要求 1 MiB 对齐）
constexpr int64_t kNxWaitTimeoutNs = 5'000'000'000ll;

uint64_t nx_align_up(uint64_t v, uint64_t a)
{
    return (v + a - 1) & ~(a - 1);
}

void nx_err(char *err, size_t errlen, const char *fmt, ...)
{
    if (!err || !errlen)
        return;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(err, errlen, fmt, ap);
    va_end(ap);
}

} // namespace

struct nx_bo {
    nx_device *dev;
    uint32_t handle;
    uint64_t gpu_va;
    size_t size;        // 页对齐后的实际大小
    void *map;          // nx_bo_map 成功后保持到 nx_bo_free
    bool userptr;       // GEM_USERPTR：map 是调用方的页，不能 munmap
};

struct nx_device {
    int fd;
    uint32_t ctx_id;
    uint64_t next_va;
    uint32_t chipset;
    /* Metal 侧 command buffer 在后台队列执行，资源分配/映射/提交都可能并发到达后端：
     * 一把设备级递归锁串行化全部 ioctl 与 VA 池（GEM_WAIT 期间也会持有）。 */
    pthread_mutex_t lock;
};

namespace {
void nx_dev_lock(nx_device *d) { pthread_mutex_lock(&d->lock); }
void nx_dev_unlock(nx_device *d) { pthread_mutex_unlock(&d->lock); }
} // namespace

extern "C" nx_device *nx_device_open(const char *node, char *err, size_t errlen)
{
    const char *path = (node && *node) ? node : "/dev/dri/renderD128";
    int fd = nx_xnu_open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        nx_err(err, errlen, "nx_device_open: open %s: %s", path, strerror(errno));
        return NULL;
    }

    drm_i915_getparam_t gp{};
    int chipset = 0;
    gp.param = I915_PARAM_CHIPSET_ID;
    gp.value = &chipset;
    if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GETPARAM, &gp) != 0) {
        nx_err(err, errlen, "nx_device_open: I915_GETPARAM(CHIPSET_ID): %s", strerror(errno));
        close(fd);
        return NULL;
    }
    int softpin = 0;
    gp.param = I915_PARAM_HAS_EXEC_SOFTPIN;
    gp.value = &softpin;
    if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GETPARAM, &gp) != 0 || softpin == 0) {
        nx_err(err, errlen, "nx_device_open: i915 softpin not available");
        close(fd);
        return NULL;
    }

    drm_i915_gem_context_create cc{};
    if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_CONTEXT_CREATE, &cc) != 0) {
        nx_err(err, errlen, "nx_device_open: GEM_CONTEXT_CREATE: %s", strerror(errno));
        close(fd);
        return NULL;
    }

    nx_device *d = static_cast<nx_device *>(calloc(1, sizeof(*d)));
    if (!d) {
        drm_i915_gem_context_destroy cd{};
        cd.ctx_id = cc.ctx_id;
        (void)nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_CONTEXT_DESTROY, &cd);
        close(fd);
        nx_err(err, errlen, "nx_device_open: out of memory");
        return NULL;
    }
    d->fd = fd;
    d->ctx_id = cc.ctx_id;
    d->next_va = kNxVaStart;
    d->chipset = (uint32_t)chipset;
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&d->lock, &attr);
    pthread_mutexattr_destroy(&attr);
    return d;
}

extern "C" void nx_device_close(nx_device *d)
{
    if (!d)
        return;
    if (d->fd >= 0) {
        drm_i915_gem_context_destroy cd{};
        cd.ctx_id = d->ctx_id;
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_GEM_CONTEXT_DESTROY, &cd);
        close(d->fd);
    }
    pthread_mutex_destroy(&d->lock);
    free(d);
}

extern "C" nx_bo *nx_bo_alloc(nx_device *d, size_t size, char *err, size_t errlen)
{
    if (!d || size == 0) {
        nx_err(err, errlen, "nx_bo_alloc: bad argument");
        return NULL;
    }
    const size_t alloc_size = (size_t)nx_align_up(size, 4096ull);
    nx_dev_lock(d);

    drm_i915_gem_create create{};
    create.size = alloc_size;
    if (nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_GEM_CREATE, &create) != 0) {
        nx_err(err, errlen, "nx_bo_alloc: GEM_CREATE(%zu): %s", alloc_size, strerror(errno));
        nx_dev_unlock(d);
        return NULL;
    }

    nx_bo *bo = static_cast<nx_bo *>(calloc(1, sizeof(*bo)));
    if (!bo) {
        drm_gem_close cls{};
        cls.handle = create.handle;
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        nx_err(err, errlen, "nx_bo_alloc: out of memory");
        nx_dev_unlock(d);
        return NULL;
    }
    bo->dev = d;
    bo->handle = create.handle;
    bo->size = alloc_size;
    bo->gpu_va = d->next_va;
    d->next_va += nx_align_up(alloc_size, kNxVaAlign);
    nx_dev_unlock(d);
    return bo;
}

extern "C" nx_bo *nx_bo_import_host(nx_device *d, void *addr, size_t size, char *err, size_t errlen)
{
    if (!d || !addr || size == 0 ||
        ((uintptr_t)addr & 4095ull) != 0 || (size & 4095ull) != 0) {
        nx_err(err, errlen, "nx_bo_import_host: addr/size must be page aligned");
        return NULL;
    }
    nx_dev_lock(d);
    drm_i915_gem_userptr up{};
    up.user_ptr = (uint64_t)(uintptr_t)addr;
    up.user_size = size;
    up.flags = 0;   /* 同步 userptr；XNU shim 只支持 flags=0（UNSYNCHRONIZED 返回 ENOTSUPP） */
    if (nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_GEM_USERPTR, &up) != 0) {
        nx_err(err, errlen, "nx_bo_import_host: GEM_USERPTR(%zu): %s", size, strerror(errno));
        nx_dev_unlock(d);
        return NULL;
    }
    nx_bo *bo = static_cast<nx_bo *>(calloc(1, sizeof(*bo)));
    if (!bo) {
        drm_gem_close cls{};
        cls.handle = up.handle;
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        nx_err(err, errlen, "nx_bo_import_host: out of memory");
        nx_dev_unlock(d);
        return NULL;
    }
    bo->dev = d;
    bo->handle = up.handle;
    bo->size = size;
    bo->gpu_va = d->next_va;
    bo->map = addr;
    bo->userptr = true;
    d->next_va += nx_align_up(size, kNxVaAlign);
    nx_dev_unlock(d);
    return bo;
}

extern "C" void nx_bo_free(nx_device *d, nx_bo *bo)
{
    if (!bo)
        return;
    if (d)
        nx_dev_lock(d);
    if (bo->map && !bo->userptr && d && d->fd >= 0) {
        nx_drm_munmap mun{};
        mun.addr = (uint64_t)(uintptr_t)bo->map;
        mun.size = bo->size;
        (void)nx_xnu_ioctl(d->fd, NX_DRM_IOCTL_MUNMAP, &mun);
        bo->map = NULL;
    }
    if (d && d->fd >= 0) {
        drm_gem_close cls{};
        cls.handle = bo->handle;
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
    }
    if (d)
        nx_dev_unlock(d);
    free(bo);
}

extern "C" void *nx_bo_map(nx_bo *bo)
{
    if (!bo || !bo->dev)
        return NULL;
    nx_dev_lock(bo->dev);
    if (bo->map) {
        void *m = bo->map;
        nx_dev_unlock(bo->dev);
        return m;
    }

    drm_i915_gem_mmap_offset mo{};
    mo.handle = bo->handle;
    mo.flags = I915_MMAP_OFFSET_WC;
    if (nx_xnu_ioctl(bo->dev->fd, DRM_IOCTL_I915_GEM_MMAP_OFFSET, &mo) != 0) {
        nx_dev_unlock(bo->dev);
        return NULL;
    }

    nx_drm_mmap mm{};
    mm.offset = mo.offset;
    mm.size = bo->size;
    mm.prot = 0x1u | 0x2u;   // PROT_READ | PROT_WRITE
    mm.flags = 0;
    mm.addr = 0;
    if (nx_xnu_ioctl(bo->dev->fd, NX_DRM_IOCTL_MMAP, &mm) != 0) {
        nx_dev_unlock(bo->dev);
        return NULL;
    }
    bo->map = (void *)(uintptr_t)mm.addr;
    void *m = bo->map;
    nx_dev_unlock(bo->dev);
    return m;
}

extern "C" uint64_t nx_bo_gpu_addr(const nx_bo *bo)
{
    return bo ? bo->gpu_va : 0;
}

extern "C" size_t nx_bo_size(const nx_bo *bo)
{
    return bo ? bo->size : 0;
}

extern "C" int nx_submit_exec(nx_device *d, const nx_submit *s, char *err, size_t errlen)
{
    if (!d || !s || !s->cmd || s->cmd_dwords == 0 || !s->bos || s->n_bos == 0) {
        nx_err(err, errlen, "nx_submit_exec: bad argument");
        return -EINVAL;
    }
    if (s->n_bos > 64) {
        nx_err(err, errlen, "nx_submit_exec: too many BOs (%zu)", s->n_bos);
        return -EINVAL;
    }
    nx_dev_lock(d);

    const size_t batch_bytes = s->cmd_dwords * sizeof(uint32_t);
    nx_bo *batch = s->bos[s->n_bos - 1];
    if (!batch || batch->size < batch_bytes) {
        nx_err(err, errlen, "nx_submit_exec: batch BO too small (%zu < %zu)",
               batch ? batch->size : 0, batch_bytes);
        nx_dev_unlock(d);
        return -EINVAL;
    }
    void *batch_map = nx_bo_map(batch);
    if (!batch_map) {
        nx_err(err, errlen, "nx_submit_exec: batch map failed");
        nx_dev_unlock(d);
        return -EIO;
    }
    memcpy(batch_map, s->cmd, batch_bytes);
    __sync_synchronize();

    drm_i915_gem_exec_object2 objs[64]{};
    for (size_t i = 0; i < s->n_bos; i++) {
        if (!s->bos[i]) {
            nx_err(err, errlen, "nx_submit_exec: NULL BO at index %zu", i);
            nx_dev_unlock(d);
            return -EINVAL;
        }
        objs[i].handle = s->bos[i]->handle;
        objs[i].offset = s->bos[i]->gpu_va;
        objs[i].flags = EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS;
        /* 除末尾 batch 外都按可写上报：GPU 写入要刷新到 LLC/系统内存（IOSurface 零拷贝读回）。 */
        if (i + 1 < s->n_bos)
            objs[i].flags |= EXEC_OBJECT_WRITE;
    }

    uint64_t engine;
    switch (s->ring) {
    case NX_RING_COPY: engine = I915_EXEC_BLT; break;
    case NX_RING_COMPUTE:
    case NX_RING_RENDER:
    default: engine = I915_EXEC_RENDER; break;
    }

    drm_i915_gem_execbuffer2 eb{};
    eb.buffers_ptr = (uint64_t)(uintptr_t)objs;
    eb.buffer_count = (uint32_t)s->n_bos;
    eb.batch_start_offset = 0;
    eb.batch_len = (uint32_t)batch_bytes;
    eb.flags = engine | I915_EXEC_NO_RELOC;
    eb.rsvd1 = d->ctx_id;

    if (nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_GEM_EXECBUFFER2, &eb) != 0) {
        int e = errno;
        nx_err(err, errlen, "nx_submit_exec: EXECBUFFER2: %s", strerror(e));
        nx_dev_unlock(d);
        return -e;
    }

    drm_i915_gem_wait w{};
    w.bo_handle = batch->handle;
    w.timeout_ns = kNxWaitTimeoutNs;
    if (nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_GEM_WAIT, &w) != 0) {
        int e = errno;
        nx_err(err, errlen, "nx_submit_exec: GEM_WAIT: %s", strerror(e));
        nx_dev_unlock(d);
        return -e;
    }
    __sync_synchronize();
    nx_dev_unlock(d);
    return 0;
}
