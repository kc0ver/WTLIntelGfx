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
#include <map>
#include <new>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

namespace {

constexpr uint64_t kNxVaStart = 0x200000ull;      // 2 MiB（1 MiB 对齐）
constexpr uint64_t kNxVaAlign = 0x100000ull;      // 1 MiB（Tile4 深度/模板 surface 要求 1 MiB 对齐）
constexpr uint64_t kNxVaLimit = 1ull << 48;       // 48-bit ppGTT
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
    uint64_t va_size;   // 1 MiB 对齐后的 ppGTT VA 跨度，释放时归还 free_va
    size_t size;        // 页对齐后的实际大小
    void *map;          // nx_bo_map 成功后保持到 nx_bo_free
    bool userptr;       // GEM_USERPTR：map 是调用方的页，不能 munmap
};

struct nx_device {
    int fd;
    uint32_t ctx_id;
    uint64_t next_va;
    std::map<uint64_t, uint64_t> free_va; // [start -> len]，双向合并的空闲 ppGTT VA 段
    uint32_t chipset;
    /* 保护 d->next_va / d->free_va、bo->map 惰性映射与 EXECBUFFER2 提交串行化；
     * GEM_CREATE / GEM_USERPTR / GEM_CLOSE / GEM_WAIT 均在锁外执行，避免阻塞主线程。 */
    pthread_mutex_t lock;
};

namespace {
void nx_dev_lock(nx_device *d) { pthread_mutex_lock(&d->lock); }
void nx_dev_unlock(nx_device *d) { pthread_mutex_unlock(&d->lock); }

uint64_t nx_va_alloc_locked(nx_device *d, uint64_t len)
{
    for (auto it = d->free_va.begin(); it != d->free_va.end(); ++it) {
        if (it->second >= len) {
            const uint64_t base = it->first;
            const uint64_t rem = it->second - len;
            d->free_va.erase(it);
            if (rem > 0)
                d->free_va.emplace(base + len, rem);
            return base;
        }
    }
    if (d->next_va > kNxVaLimit || len > kNxVaLimit - d->next_va)
        return 0;
    const uint64_t base = d->next_va;
    d->next_va += len;
    return base;
}

void nx_va_free_locked(nx_device *d, uint64_t start, uint64_t len)
{
    if (!d || !start || !len)
        return;
    auto it = d->free_va.lower_bound(start);
    if (it != d->free_va.begin()) {
        auto prev = it;
        --prev;
        if (prev->first + prev->second == start) {
            start = prev->first;
            len += prev->second;
            d->free_va.erase(prev);
        }
    }
    if (it != d->free_va.end() && start + len == it->first) {
        len += it->second;
        d->free_va.erase(it);
    }
    if (start + len == d->next_va)
        d->next_va = start;
    else
        d->free_va.emplace(start, len);
}
} // namespace

extern "C" uint32_t nx_device_urb_size_kb(nx_device *d)
{
    if (!d)
        return 0;

    // INTEL_HWCONFIG_URB_SIZE_PER_SLICE_IN_KB in Mesa's GuC HWCONFIG table.
    constexpr uint32_t kUrbSizePerSliceInKb = 68;
    drm_i915_query_item item{};
    item.query_id = DRM_I915_QUERY_HWCONFIG_BLOB;
    drm_i915_query query{};
    query.num_items = 1;
    query.items_ptr = (uint64_t)(uintptr_t)&item;

    nx_dev_lock(d);
    int ret = nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_QUERY, &query);
    const int32_t bytes = item.length;
    if (ret != 0 || bytes < 3 * (int32_t)sizeof(uint32_t) || bytes % sizeof(uint32_t)) {
        nx_dev_unlock(d);
        return 0;
    }
    uint32_t *data = static_cast<uint32_t *>(malloc((size_t)bytes));
    if (!data) {
        nx_dev_unlock(d);
        return 0;
    }
    item.data_ptr = (uint64_t)(uintptr_t)data;
    ret = nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_QUERY, &query);
    nx_dev_unlock(d);

    uint32_t urb_size_kb = 0;
    if (ret == 0 && item.length == bytes) {
        const size_t count = bytes / sizeof(*data);
        for (size_t offset = 0; count - offset >= 2;) {
            const uint32_t key = data[offset++];
            const uint32_t length = data[offset++];
            if (length > count - offset)
                break;
            if (key == kUrbSizePerSliceInKb && length == 1) {
                urb_size_kb = data[offset];
                break;
            }
            offset += length;
        }
    }
    free(data);
    return urb_size_kb;
}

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

    nx_device *d = new (std::nothrow) nx_device{};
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
    delete d;
}

extern "C" nx_bo *nx_bo_alloc(nx_device *d, size_t size, char *err, size_t errlen)
{
    if (!d || size == 0) {
        nx_err(err, errlen, "nx_bo_alloc: bad argument");
        return NULL;
    }
    const size_t alloc_size = (size_t)nx_align_up(size, 4096ull);

    drm_i915_gem_create create{};
    create.size = alloc_size;
    if (nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_GEM_CREATE, &create) != 0) {
        nx_err(err, errlen, "nx_bo_alloc: GEM_CREATE(%zu): %s", alloc_size, strerror(errno));
        return NULL;
    }

    nx_bo *bo = static_cast<nx_bo *>(calloc(1, sizeof(*bo)));
    if (!bo) {
        drm_gem_close cls{};
        cls.handle = create.handle;
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        nx_err(err, errlen, "nx_bo_alloc: out of memory");
        return NULL;
    }
    const uint64_t va_size = nx_align_up(alloc_size, kNxVaAlign);
    nx_dev_lock(d);
    const uint64_t va = nx_va_alloc_locked(d, va_size);
    nx_dev_unlock(d);
    if (!va) {
        drm_gem_close cls{};
        cls.handle = create.handle;
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        free(bo);
        nx_err(err, errlen, "nx_bo_alloc: ppGTT VA space exhausted");
        return NULL;
    }
    bo->dev = d;
    bo->handle = create.handle;
    bo->size = alloc_size;
    bo->gpu_va = va;
    bo->va_size = va_size;
    return bo;
}

extern "C" nx_bo *nx_bo_import_host(nx_device *d, void *addr, size_t size, char *err, size_t errlen)
{
    if (!d || !addr || size == 0 ||
        ((uintptr_t)addr & 4095ull) != 0 || (size & 4095ull) != 0) {
        nx_err(err, errlen, "nx_bo_import_host: addr/size must be page aligned");
        return NULL;
    }
    drm_i915_gem_userptr up{};
    up.user_ptr = (uint64_t)(uintptr_t)addr;
    up.user_size = size;
    up.flags = 0;   /* 同步 userptr；XNU shim 只支持 flags=0（UNSYNCHRONIZED 返回 ENOTSUPP） */
    if (nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_GEM_USERPTR, &up) != 0) {
        nx_err(err, errlen, "nx_bo_import_host: GEM_USERPTR(%zu): %s", size, strerror(errno));
        return NULL;
    }
    nx_bo *bo = static_cast<nx_bo *>(calloc(1, sizeof(*bo)));
    if (!bo) {
        drm_gem_close cls{};
        cls.handle = up.handle;
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        nx_err(err, errlen, "nx_bo_import_host: out of memory");
        return NULL;
    }
    const uint64_t va_size = nx_align_up(size, kNxVaAlign);
    nx_dev_lock(d);
    const uint64_t va = nx_va_alloc_locked(d, va_size);
    nx_dev_unlock(d);
    if (!va) {
        drm_gem_close cls{};
        cls.handle = up.handle;
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        free(bo);
        nx_err(err, errlen, "nx_bo_import_host: ppGTT VA space exhausted");
        return NULL;
    }
    bo->dev = d;
    bo->handle = up.handle;
    bo->size = size;
    bo->map = addr;
    bo->userptr = true;
    bo->gpu_va = va;
    bo->va_size = va_size;
    return bo;
}

extern "C" void nx_bo_free(nx_device *d, nx_bo *bo)
{
    if (!bo)
        return;
    void *map = NULL;
    bool userptr = bo->userptr;
    size_t size = bo->size;
    uint32_t handle = bo->handle;
    uint64_t gpu_va = bo->gpu_va;
    uint64_t va_size = bo->va_size;
    int fd = d ? d->fd : -1;
    if (d) {
        nx_dev_lock(d);
        map = bo->map;
        bo->map = NULL;
        nx_dev_unlock(d);
    }
    if (map && !userptr && fd >= 0) {
        nx_drm_munmap mun{};
        mun.addr = (uint64_t)(uintptr_t)map;
        mun.size = size;
        (void)nx_xnu_ioctl(fd, NX_DRM_IOCTL_MUNMAP, &mun);
    }
    int close_ret = -1;
    if (fd >= 0) {
        drm_gem_close cls{};
        cls.handle = handle;
        close_ret = nx_xnu_ioctl(fd, DRM_IOCTL_GEM_CLOSE, &cls);
    }
    if (d && close_ret == 0 && gpu_va && va_size) {
        nx_dev_lock(d);
        nx_va_free_locked(d, gpu_va, va_size);
        nx_dev_unlock(d);
    }
    free(bo);
}

static void *nx_bo_map_flag(nx_bo *bo, uint64_t mmap_flag)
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
    mo.flags = mmap_flag;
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

extern "C" void *nx_bo_map(nx_bo *bo)
{
    return nx_bo_map_flag(bo, I915_MMAP_OFFSET_WC);
}

extern "C" void *nx_bo_map_wb(nx_bo *bo)
{
    return nx_bo_map_flag(bo, I915_MMAP_OFFSET_WB);
}

extern "C" uint64_t nx_bo_gpu_addr(const nx_bo *bo)
{
    return bo ? bo->gpu_va : 0;
}

extern "C" size_t nx_bo_size(const nx_bo *bo)
{
    return bo ? bo->size : 0;
}

extern "C" int nx_submit_async(nx_device *d, const nx_submit *s, uint32_t *out_batch_handle,
                               char *err, size_t errlen)
{
    if (!d || !s || !s->cmd || s->cmd_dwords == 0 || !s->bos || s->n_bos == 0 || !out_batch_handle) {
        nx_err(err, errlen, "nx_submit_async: bad argument");
        return -EINVAL;
    }
    if (s->n_bos > 512) {
        nx_err(err, errlen, "nx_submit_async: too many BOs (%zu)", s->n_bos);
        return -EINVAL;
    }
    nx_dev_lock(d);

    const size_t batch_bytes = s->cmd_dwords * sizeof(uint32_t);
    nx_bo *batch = s->bos[s->n_bos - 1];
    if (!batch || batch->size < batch_bytes) {
        nx_err(err, errlen, "nx_submit_async: batch BO too small (%zu < %zu)",
               batch ? batch->size : 0, batch_bytes);
        nx_dev_unlock(d);
        return -EINVAL;
    }
    void *batch_map = nx_bo_map(batch);
    if (!batch_map) {
        nx_err(err, errlen, "nx_submit_async: batch map failed");
        nx_dev_unlock(d);
        return -EIO;
    }
    memcpy(batch_map, s->cmd, batch_bytes);
    __sync_synchronize();

    drm_i915_gem_exec_object2 objs_stack[128]{};
    drm_i915_gem_exec_object2 *objs_heap = nullptr;
    drm_i915_gem_exec_object2 *objs = objs_stack;
    if (s->n_bos > 128) {
        objs_heap = static_cast<drm_i915_gem_exec_object2 *>(
            calloc(s->n_bos, sizeof(drm_i915_gem_exec_object2)));
        if (!objs_heap) {
            nx_err(err, errlen, "nx_submit_async: out of memory for %zu BOs", s->n_bos);
            nx_dev_unlock(d);
            return -ENOMEM;
        }
        objs = objs_heap;
    }
    for (size_t i = 0; i < s->n_bos; i++) {
        if (!s->bos[i]) {
            nx_err(err, errlen, "nx_submit_async: NULL BO at index %zu", i);
            free(objs_heap);
            nx_dev_unlock(d);
            return -EINVAL;
        }
        objs[i].handle = s->bos[i]->handle;
        objs[i].offset = s->bos[i]->gpu_va;
        objs[i].flags = EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS;
        /* 仅对实际写入的 BO 标记 EXEC_OBJECT_WRITE（未指定 mask/数组时兼容旧行为：除末尾 batch 外全写）。 */
        const bool writable = s->bo_writable
            ? (s->bo_writable[i] != 0)
            : (!s->has_write_mask || (i < 64 && ((s->bo_write_mask >> i) & 1ull)));
        if (i + 1 < s->n_bos && writable)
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

    const uint32_t batch_handle = batch->handle;
    const int fd = d->fd;
    const uint64_t t_exec0 = s->exec_us ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    const int eb_ret = nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_EXECBUFFER2, &eb);
    const int eb_err = eb_ret != 0 ? errno : 0;
    free(objs_heap);
    if (eb_ret != 0) {
        nx_err(err, errlen, "nx_submit_async: EXECBUFFER2: %s", strerror(eb_err));
        nx_dev_unlock(d);
        return -eb_err;
    }
    if (s->exec_us)
        *s->exec_us = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t_exec0) / 1000ull;
    nx_dev_unlock(d);
    *out_batch_handle = batch_handle;
    return 0;
}

extern "C" int nx_wait_handle(nx_device *d, uint32_t bo_handle, uint64_t *wait_us,
                              char *err, size_t errlen)
{
    if (!d || !bo_handle) {
        nx_err(err, errlen, "nx_wait_handle: bad argument");
        return -EINVAL;
    }
    drm_i915_gem_wait w{};
    w.bo_handle = bo_handle;
    w.timeout_ns = kNxWaitTimeoutNs;
    const uint64_t t_wait0 = wait_us ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    if (nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_GEM_WAIT, &w) != 0) {
        int e = errno;
        nx_err(err, errlen, "nx_wait_handle: GEM_WAIT: %s", strerror(e));
        return -e;
    }
    if (wait_us)
        *wait_us = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t_wait0) / 1000ull;
    __sync_synchronize();
    return 0;
}

extern "C" int nx_submit_exec(nx_device *d, const nx_submit *s, char *err, size_t errlen)
{
    uint32_t handle = 0;
    int r = nx_submit_async(d, s, &handle, err, errlen);
    if (r != 0)
        return r;
    return nx_wait_handle(d, handle, s ? s->wait_us : NULL, err, errlen);
}

extern "C" int nx_ws_surface_mark(uint32_t surface_id, int pending)
{
    return nx_xnu_ws_surface_mark(surface_id, pending);
}
