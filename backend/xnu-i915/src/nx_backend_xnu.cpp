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
#include <os/log.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <vector>

namespace {

constexpr uint64_t kNxVaStart = 0x200000ull;      // 2 MiB（1 MiB 对齐）
constexpr uint64_t kNxVaAlign = 0x100000ull;      // 1 MiB（Tile4 深度/模板 surface 要求 1 MiB 对齐）
constexpr uint64_t kNxVaLimit = 1ull << 48;       // 48-bit ppGTT
constexpr int64_t kNxWaitTimeoutNs = 5'000'000'000ll;
constexpr size_t kNxBoPoolMaxCount = 128;
constexpr size_t kNxBoPoolMaxBytes = 192ull << 20;
constexpr size_t kNxBoPoolMaxItem = 16ull << 20;

/* 进程级 vm_map 变更锁：严格位于 d->lock 内层（绝不在持 g_nx_vm_lock 时拿 d->lock）。
 * 防止 XeGfx 0.0.48 的 xg_map_ioctl / xg_vm_map_ranges 与并发 MUNMAP / GEM_CLOSE
 * 竞争触发 Kernel-2026-12-25-204605.panic (VM map nodes use-after-free)。 */
pthread_mutex_t g_nx_vm_lock = PTHREAD_MUTEX_INITIALIZER;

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
    uint64_t map_flag;  // I915_MMAP_OFFSET_WC / I915_MMAP_OFFSET_WB（0 = 未映射）
    bool userptr;       // GEM_USERPTR：map 是调用方的页，不能 munmap
    bool foreign;       // GEM_OPEN：外部共享 BO，不进 bo_pool、不 munmap
    uint32_t flink_name;// 缓存的 GEM_FLINK 全局名（0 = 未导出）
};

struct nx_timeline {
    nx_device *dev;
    uint32_t handle;
};

struct nx_device {
    int fd;
    uint32_t ctx_id;
    uint64_t next_va;
    std::map<uint64_t, uint64_t> free_va; // [start -> len]，双向合并的空闲 ppGTT VA 段
    std::vector<nx_bo *> bo_pool;         // 复用已映射 WC BO，减少 MMAP/MUNMAP 抖动
    size_t bo_pool_bytes;
    uint64_t stat_pool_hit;
    uint64_t stat_pool_miss;
    uint64_t stat_mmap;
    uint64_t stat_munmap;
    uint64_t stat_remap;
    uint64_t stat_evict;
    bool closing;
    bool has_timeline;
    uint32_t chipset;
    /* 保护 d->next_va / d->free_va / d->bo_pool、bo->map 惰性映射与 EXECBUFFER2 提交串行化；
     * 锁顺序严格为 d->lock -> g_nx_vm_lock。 */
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
    {
        int has_tf = 0;
        drm_i915_getparam gp_tf{};
        gp_tf.param = I915_PARAM_HAS_EXEC_TIMELINE_FENCES;
        gp_tf.value = &has_tf;
        drm_get_cap cap_tl{};
        cap_tl.capability = DRM_CAP_SYNCOBJ_TIMELINE;
        if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GETPARAM, &gp_tf) == 0 && has_tf &&
            nx_xnu_ioctl(fd, DRM_IOCTL_GET_CAP, &cap_tl) == 0 && cap_tl.value) {
            d->has_timeline = true;
        }
    }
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
    std::vector<nx_bo *> drain;
    nx_dev_lock(d);
    d->closing = true;
    drain.swap(d->bo_pool);
    d->bo_pool_bytes = 0;
    nx_dev_unlock(d);
    for (nx_bo *bo : drain)
        nx_bo_free(d, bo);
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
    size_t alloc_size = (size_t)nx_align_up(size, 4096ull);
    if (alloc_size <= (64u << 10)) {
        size_t pow2 = 4096u;
        while (pow2 < alloc_size)
            pow2 <<= 1;
        alloc_size = pow2;
    }
    const size_t max_ok = alloc_size <= (64u << 10)
        ? (alloc_size * 2u)
        : (alloc_size + (alloc_size >> 2) + (256u << 10));

    nx_bo *reused = NULL;
    nx_dev_lock(d);
    if (!d->closing && !d->bo_pool.empty()) {
        size_t best_idx = d->bo_pool.size();
        size_t best_sz = SIZE_MAX;
        for (size_t i = 0; i < d->bo_pool.size(); i++) {
            nx_bo *cand = d->bo_pool[i];
            if (cand && cand->size >= alloc_size && cand->size <= max_ok && cand->size < best_sz) {
                best_sz = cand->size;
                best_idx = i;
                if (cand->size == alloc_size)
                    break;
            }
        }
        if (best_idx < d->bo_pool.size()) {
            reused = d->bo_pool[best_idx];
            d->bo_pool.erase(d->bo_pool.begin() + (ptrdiff_t)best_idx);
            d->bo_pool_bytes -= reused->size;
            d->stat_pool_hit++;
        } else {
            d->stat_pool_miss++;
        }
    } else if (!d->closing) {
        d->stat_pool_miss++;
    }
    nx_dev_unlock(d);
    if (reused)
        return reused;

    uint32_t create_handle = 0;
    int create_ret = -1;
    int create_err = 0;
    /* Arrow Lake-H (8086:7D51, IP_VER 12.70, HAS_LLC == 0):
     * i915_gem_shmem 默认给 I915_CACHE_NONE (PAT 2, 非一致)，而 i915_gem_userptr 用 I915_CACHE_LLC (PAT 3, 1-way 一致)。
     * IP_VER >= 12.70 上 GEM_SET_CACHING 返回 -EOPNOTSUPP，须在创建时用 CREATE_EXT_SET_PAT(pat_index = 3) 与 userptr 对齐。 */
    static int s_use_set_pat = 1;
    pthread_mutex_lock(&g_nx_vm_lock);
    if (s_use_set_pat) {
        struct drm_i915_gem_create_ext_set_pat set_pat{};
        set_pat.base.name = I915_GEM_CREATE_EXT_SET_PAT;
        set_pat.pat_index = 3;
        struct drm_i915_gem_create_ext create_ext{};
        create_ext.size = alloc_size;
        create_ext.extensions = (uint64_t)(uintptr_t)&set_pat;
        create_ret = nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_GEM_CREATE_EXT, &create_ext);
        if (create_ret == 0) {
            create_handle = create_ext.handle;
        } else {
            create_err = errno;
            if (create_err == ENOTTY || create_err == EOPNOTSUPP ||
                create_err == ENODEV || create_err == EINVAL) {
                s_use_set_pat = 0;
                os_log(OS_LOG_DEFAULT, "NativeXe: CREATE_EXT_SET_PAT(3) unsupported (%s), falling back to GEM_CREATE",
                       strerror(create_err));
            }
        }
    }
    if (!create_handle && (create_ret != 0 && !s_use_set_pat)) {
        drm_i915_gem_create create{};
        create.size = alloc_size;
        create_ret = nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_GEM_CREATE, &create);
        create_err = create_ret != 0 ? errno : 0;
        if (create_ret == 0)
            create_handle = create.handle;
    }
    pthread_mutex_unlock(&g_nx_vm_lock);
    if (create_ret != 0) {
        nx_err(err, errlen, "nx_bo_alloc: GEM_CREATE(%zu): %s", alloc_size, strerror(create_err));
        return NULL;
    }

    nx_bo *bo = static_cast<nx_bo *>(calloc(1, sizeof(*bo)));
    if (!bo) {
        drm_gem_close cls{};
        cls.handle = create_handle;
        pthread_mutex_lock(&g_nx_vm_lock);
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        pthread_mutex_unlock(&g_nx_vm_lock);
        nx_err(err, errlen, "nx_bo_alloc: out of memory");
        return NULL;
    }
    const uint64_t va_size = nx_align_up(alloc_size, kNxVaAlign);
    nx_dev_lock(d);
    const uint64_t va = nx_va_alloc_locked(d, va_size);
    nx_dev_unlock(d);
    if (!va) {
        drm_gem_close cls{};
        cls.handle = create_handle;
        pthread_mutex_lock(&g_nx_vm_lock);
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        pthread_mutex_unlock(&g_nx_vm_lock);
        free(bo);
        nx_err(err, errlen, "nx_bo_alloc: ppGTT VA space exhausted");
        return NULL;
    }
    bo->dev = d;
    bo->handle = create_handle;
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
    pthread_mutex_lock(&g_nx_vm_lock);
    const int up_ret = nx_xnu_ioctl(d->fd, DRM_IOCTL_I915_GEM_USERPTR, &up);
    const int up_err = up_ret != 0 ? errno : 0;
    pthread_mutex_unlock(&g_nx_vm_lock);
    if (up_ret != 0) {
        nx_err(err, errlen, "nx_bo_import_host: GEM_USERPTR(%zu): %s", size, strerror(up_err));
        return NULL;
    }
    nx_bo *bo = static_cast<nx_bo *>(calloc(1, sizeof(*bo)));
    if (!bo) {
        drm_gem_close cls{};
        cls.handle = up.handle;
        pthread_mutex_lock(&g_nx_vm_lock);
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        pthread_mutex_unlock(&g_nx_vm_lock);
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
        pthread_mutex_lock(&g_nx_vm_lock);
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        pthread_mutex_unlock(&g_nx_vm_lock);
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

extern "C" int nx_bo_flink(nx_device *d, nx_bo *bo, uint32_t *out_name, char *err, size_t errlen)
{
    if (!d || d->fd < 0 || !bo || !out_name) {
        nx_err(err, errlen, "nx_bo_flink: bad argument");
        return -EINVAL;
    }
    if (bo->flink_name != 0) {
        *out_name = bo->flink_name;
        return 0;
    }
    drm_gem_flink fl{};
    fl.handle = bo->handle;
    pthread_mutex_lock(&g_nx_vm_lock);
    const int ret = nx_xnu_ioctl(d->fd, NX_DRM_IOCTL_GEM_FLINK, &fl);
    const int fl_err = ret < 0 ? errno : 0;
    pthread_mutex_unlock(&g_nx_vm_lock);
    if (ret < 0 || fl.name == 0) {
        nx_err(err, errlen, "nx_bo_flink: %s", fl_err ? strerror(fl_err) : "zero name");
        return fl_err ? -fl_err : -EIO;
    }
    bo->flink_name = fl.name;
    *out_name = fl.name;
    return 0;
}

extern "C" nx_bo *nx_bo_open_flink(nx_device *d, uint32_t name, size_t min_size, char *err, size_t errlen)
{
    if (!d || d->fd < 0 || name == 0) {
        nx_err(err, errlen, "nx_bo_open_flink: bad argument");
        return NULL;
    }
    drm_gem_open op{};
    op.name = name;
    pthread_mutex_lock(&g_nx_vm_lock);
    const int ret = nx_xnu_ioctl(d->fd, NX_DRM_IOCTL_GEM_OPEN, &op);
    const int op_err = ret < 0 ? errno : 0;
    pthread_mutex_unlock(&g_nx_vm_lock);
    if (ret < 0 || op.handle == 0) {
        nx_err(err, errlen, "nx_bo_open_flink(%u): %s", name, op_err ? strerror(op_err) : "bad handle");
        return NULL;
    }
    if (min_size > 0 && op.size < min_size) {
        drm_gem_close cls{};
        cls.handle = op.handle;
        pthread_mutex_lock(&g_nx_vm_lock);
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        pthread_mutex_unlock(&g_nx_vm_lock);
        nx_err(err, errlen, "nx_bo_open_flink(%u): size %llu < %zu", name, (unsigned long long)op.size, min_size);
        return NULL;
    }
    nx_bo *bo = (nx_bo *)calloc(1, sizeof(*bo));
    if (!bo) {
        drm_gem_close cls{};
        cls.handle = op.handle;
        pthread_mutex_lock(&g_nx_vm_lock);
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        pthread_mutex_unlock(&g_nx_vm_lock);
        nx_err(err, errlen, "nx_bo_open_flink: out of memory");
        return NULL;
    }
    const uint64_t va_size = nx_align_up((size_t)op.size, kNxVaAlign);
    nx_dev_lock(d);
    const uint64_t va = nx_va_alloc_locked(d, va_size);
    nx_dev_unlock(d);
    if (!va) {
        drm_gem_close cls{};
        cls.handle = op.handle;
        pthread_mutex_lock(&g_nx_vm_lock);
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_GEM_CLOSE, &cls);
        pthread_mutex_unlock(&g_nx_vm_lock);
        free(bo);
        nx_err(err, errlen, "nx_bo_open_flink: ppGTT VA space exhausted");
        return NULL;
    }
    bo->dev = d;
    bo->handle = op.handle;
    bo->size = (size_t)op.size;
    bo->map = NULL;
    bo->foreign = true;
    bo->flink_name = name;
    bo->gpu_va = va;
    bo->va_size = va_size;
    return bo;
}

static void nx_bo_destroy_real(nx_device *d, nx_bo *bo)
{
    void *map = bo->map;
    const bool userptr = bo->userptr;
    const bool foreign = bo->foreign;
    const size_t size = bo->size;
    const uint32_t handle = bo->handle;
    const uint64_t gpu_va = bo->gpu_va;
    const uint64_t va_size = bo->va_size;
    const int fd = d ? d->fd : -1;
    bo->map = NULL;
    bo->map_flag = 0;

    int close_ret = -1;
    bool did_munmap = false;
    pthread_mutex_lock(&g_nx_vm_lock);
    if (map && !userptr && !foreign && fd >= 0) {
        nx_drm_munmap mun{};
        mun.addr = (uint64_t)(uintptr_t)map;
        mun.size = size;
        (void)nx_xnu_ioctl(fd, NX_DRM_IOCTL_MUNMAP, &mun);
        did_munmap = true;
    }
    if (fd >= 0) {
        drm_gem_close cls{};
        cls.handle = handle;
        close_ret = nx_xnu_ioctl(fd, DRM_IOCTL_GEM_CLOSE, &cls);
    }
    pthread_mutex_unlock(&g_nx_vm_lock);

    if (d) {
        nx_dev_lock(d);
        if (did_munmap)
            d->stat_munmap++;
        if (close_ret == 0 && gpu_va && va_size)
            nx_va_free_locked(d, gpu_va, va_size);
        nx_dev_unlock(d);
    }
    free(bo);
}

extern "C" void nx_bo_free(nx_device *d, nx_bo *bo)
{
    if (!bo)
        return;
    std::vector<nx_bo *> evicted;
    bool pooled = false;
    if (d && !bo->userptr && !bo->foreign && bo->map && bo->map_flag == I915_MMAP_OFFSET_WC &&
        bo->size <= kNxBoPoolMaxItem) {
        nx_dev_lock(d);
        if (!d->closing) {
            d->bo_pool.push_back(bo);
            d->bo_pool_bytes += bo->size;
            pooled = true;
            while (d->bo_pool.size() > kNxBoPoolMaxCount || d->bo_pool_bytes > kNxBoPoolMaxBytes) {
                nx_bo *old = d->bo_pool.front();
                d->bo_pool.erase(d->bo_pool.begin());
                d->bo_pool_bytes -= old->size;
                d->stat_evict++;
                evicted.push_back(old);
            }
        }
        nx_dev_unlock(d);
    }
    for (nx_bo *old : evicted)
        nx_bo_destroy_real(d, old);
    if (!pooled)
        nx_bo_destroy_real(d, bo);
}

static void *nx_bo_map_flag(nx_bo *bo, uint64_t mmap_flag)
{
    if (!bo || !bo->dev)
        return NULL;
    nx_dev_lock(bo->dev);
    if (bo->map && (bo->userptr || bo->map_flag == mmap_flag)) {
        void *m = bo->map;
        nx_dev_unlock(bo->dev);
        return m;
    }

    const int fd = bo->dev->fd;
    void *old_map = bo->map;
    const size_t size = bo->size;
    const uint32_t handle = bo->handle;
    bool remapped = false;
    bool did_munmap = false;

    pthread_mutex_lock(&g_nx_vm_lock);
    if (old_map && !bo->userptr) {
        nx_drm_munmap mun{};
        mun.addr = (uint64_t)(uintptr_t)old_map;
        mun.size = size;
        (void)nx_xnu_ioctl(fd, NX_DRM_IOCTL_MUNMAP, &mun);
        did_munmap = true;
        remapped = true;
        bo->map = NULL;
        bo->map_flag = 0;
    }

    drm_i915_gem_mmap_offset mo{};
    mo.handle = handle;
    mo.flags = mmap_flag;
    if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_MMAP_OFFSET, &mo) != 0) {
        pthread_mutex_unlock(&g_nx_vm_lock);
        if (did_munmap) {
            bo->dev->stat_munmap++;
            bo->dev->stat_remap++;
        }
        nx_dev_unlock(bo->dev);
        return NULL;
    }

    nx_drm_mmap mm{};
    mm.offset = mo.offset;
    mm.size = size;
    mm.prot = 0x1u | 0x2u;   // PROT_READ | PROT_WRITE
    mm.flags = 0;
    mm.addr = 0;
    if (nx_xnu_ioctl(fd, NX_DRM_IOCTL_MMAP, &mm) != 0) {
        pthread_mutex_unlock(&g_nx_vm_lock);
        if (did_munmap) {
            bo->dev->stat_munmap++;
            bo->dev->stat_remap++;
        }
        nx_dev_unlock(bo->dev);
        return NULL;
    }
    pthread_mutex_unlock(&g_nx_vm_lock);

    bo->map = (void *)(uintptr_t)mm.addr;
    bo->map_flag = mmap_flag;
    bo->dev->stat_mmap++;
    if (did_munmap)
        bo->dev->stat_munmap++;
    if (remapped)
        bo->dev->stat_remap++;
    if (bo->dev->stat_mmap == 50 || bo->dev->stat_mmap == 200 || (bo->dev->stat_mmap % 500 == 0)) {
        os_log(OS_LOG_DEFAULT,
               "NativeXe: vm-stat: mmap=%llu munmap=%llu remap=%llu pool_hit=%llu pool_miss=%llu evict=%llu held=%zu bytes=%zuMB",
               (unsigned long long)bo->dev->stat_mmap,
               (unsigned long long)bo->dev->stat_munmap,
               (unsigned long long)bo->dev->stat_remap,
               (unsigned long long)bo->dev->stat_pool_hit,
               (unsigned long long)bo->dev->stat_pool_miss,
               (unsigned long long)bo->dev->stat_evict,
               bo->dev->bo_pool.size(),
               bo->dev->bo_pool_bytes >> 20);
    }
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

extern "C" int nx_device_has_timeline(const nx_device *d)
{
    return (d && d->has_timeline) ? 1 : 0;
}

extern "C" nx_timeline *nx_timeline_create(nx_device *d, uint64_t initial_value, char *err, size_t errlen)
{
    if (!d || d->fd < 0) {
        nx_err(err, errlen, "nx_timeline_create: bad device");
        return NULL;
    }
    if (!d->has_timeline) {
        nx_err(err, errlen, "nx_timeline_create: timeline syncobj unsupported");
        return NULL;
    }
    drm_syncobj_create sc{};
    if (nx_xnu_ioctl(d->fd, DRM_IOCTL_SYNCOBJ_CREATE, &sc) != 0 || !sc.handle) {
        nx_err(err, errlen, "nx_timeline_create: SYNCOBJ_CREATE: %s", strerror(errno));
        return NULL;
    }
    if (initial_value > 0) {
        uint32_t h = sc.handle;
        uint64_t pt = initial_value;
        drm_syncobj_timeline_array sig{};
        sig.handles = (uint64_t)(uintptr_t)&h;
        sig.points = (uint64_t)(uintptr_t)&pt;
        sig.count_handles = 1;
        if (nx_xnu_ioctl(d->fd, DRM_IOCTL_SYNCOBJ_TIMELINE_SIGNAL, &sig) != 0) {
            int e = errno;
            drm_syncobj_destroy sd{};
            sd.handle = sc.handle;
            (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_SYNCOBJ_DESTROY, &sd);
            nx_err(err, errlen, "nx_timeline_create: initial signal: %s", strerror(e));
            return NULL;
        }
    }
    nx_timeline *t = static_cast<nx_timeline *>(calloc(1, sizeof(*t)));
    if (!t) {
        drm_syncobj_destroy sd{};
        sd.handle = sc.handle;
        (void)nx_xnu_ioctl(d->fd, DRM_IOCTL_SYNCOBJ_DESTROY, &sd);
        nx_err(err, errlen, "nx_timeline_create: out of memory");
        return NULL;
    }
    t->dev = d;
    t->handle = sc.handle;
    return t;
}

extern "C" void nx_timeline_destroy(nx_device *d, nx_timeline *t)
{
    if (!t)
        return;
    const int fd = (d && d->fd >= 0) ? d->fd : (t->dev ? t->dev->fd : -1);
    if (fd >= 0 && t->handle) {
        drm_syncobj_destroy sd{};
        sd.handle = t->handle;
        (void)nx_xnu_ioctl(fd, DRM_IOCTL_SYNCOBJ_DESTROY, &sd);
    }
    free(t);
}

extern "C" int nx_timeline_wait(nx_device *d, nx_timeline *t, uint64_t value, uint64_t timeout_ns,
                                uint64_t *wait_us, char *err, size_t errlen)
{
    if (!d || d->fd < 0 || !t || !t->handle) {
        nx_err(err, errlen, "nx_timeline_wait: bad argument");
        return -EINVAL;
    }
    if (!d->has_timeline) {
        nx_err(err, errlen, "nx_timeline_wait: unsupported");
        return -ENOTSUP;
    }
    int64_t deadline = 0;
    if (timeout_ns == UINT64_MAX) {
        deadline = INT64_MAX;
    } else if (timeout_ns > 0) {
        struct timespec ts{};
        clock_gettime(CLOCK_MONOTONIC, &ts);
        const uint64_t now_ns = (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
        deadline = (timeout_ns > (uint64_t)INT64_MAX - now_ns)
            ? INT64_MAX : (int64_t)(now_ns + timeout_ns);
    }
    uint32_t h = t->handle;
    uint64_t pt = value;
    drm_syncobj_timeline_wait tw{};
    tw.handles = (uint64_t)(uintptr_t)&h;
    tw.points = (uint64_t)(uintptr_t)&pt;
    tw.timeout_nsec = deadline;
    tw.count_handles = 1;
    tw.flags = DRM_SYNCOBJ_WAIT_FLAGS_WAIT_ALL | DRM_SYNCOBJ_WAIT_FLAGS_WAIT_FOR_SUBMIT;
    const uint64_t t0 = wait_us ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    if (nx_xnu_ioctl(d->fd, DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT, &tw) != 0) {
        int e = errno;
        nx_err(err, errlen, "nx_timeline_wait(%llu): %s",
               (unsigned long long)value, strerror(e));
        return -e;
    }
    if (wait_us)
        *wait_us = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1000ull;
    __sync_synchronize();
    return 0;
}

extern "C" int nx_timeline_query(nx_device *d, nx_timeline *t, uint64_t *out_value, char *err, size_t errlen)
{
    if (!d || d->fd < 0 || !t || !t->handle || !out_value) {
        nx_err(err, errlen, "nx_timeline_query: bad argument");
        return -EINVAL;
    }
    if (!d->has_timeline)
        return -ENOTSUP;
    uint32_t h = t->handle;
    uint64_t pt = 0;
    drm_syncobj_timeline_array qa{};
    qa.handles = (uint64_t)(uintptr_t)&h;
    qa.points = (uint64_t)(uintptr_t)&pt;
    qa.count_handles = 1;
    if (nx_xnu_ioctl(d->fd, DRM_IOCTL_SYNCOBJ_QUERY, &qa) != 0) {
        int e = errno;
        nx_err(err, errlen, "nx_timeline_query: %s", strerror(e));
        return -e;
    }
    *out_value = pt;
    return 0;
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

    drm_i915_gem_exec_fence fences[2]{};
    uint64_t fence_vals[2]{};
    drm_i915_gem_execbuffer_ext_timeline_fences tf{};
    uint32_t n_fences = 0;
    if (s->wait_timeline || s->signal_timeline) {
        if (!d->has_timeline) {
            free(objs_heap);
            nx_err(err, errlen, "nx_submit_async: timeline fences unsupported");
            nx_dev_unlock(d);
            return -ENOTSUP;
        }
        if (s->wait_timeline) {
            if (!s->wait_timeline->handle) {
                free(objs_heap);
                nx_err(err, errlen, "nx_submit_async: invalid wait_timeline");
                nx_dev_unlock(d);
                return -EINVAL;
            }
            fences[n_fences].handle = s->wait_timeline->handle;
            fences[n_fences].flags = I915_EXEC_FENCE_WAIT;
            fence_vals[n_fences] = s->wait_value;
            n_fences++;
        }
        if (s->signal_timeline) {
            if (!s->signal_timeline->handle) {
                free(objs_heap);
                nx_err(err, errlen, "nx_submit_async: invalid signal_timeline");
                nx_dev_unlock(d);
                return -EINVAL;
            }
            fences[n_fences].handle = s->signal_timeline->handle;
            fences[n_fences].flags = I915_EXEC_FENCE_SIGNAL;
            fence_vals[n_fences] = s->signal_value;
            n_fences++;
        }
        tf.base.name = DRM_I915_GEM_EXECBUFFER_EXT_TIMELINE_FENCES;
        tf.fence_count = n_fences;
        tf.handles_ptr = (uint64_t)(uintptr_t)fences;
        tf.values_ptr = (uint64_t)(uintptr_t)fence_vals;
    }

    drm_i915_gem_execbuffer2 eb{};
    eb.buffers_ptr = (uint64_t)(uintptr_t)objs;
    eb.buffer_count = (uint32_t)s->n_bos;
    eb.batch_start_offset = 0;
    eb.batch_len = (uint32_t)batch_bytes;
    eb.flags = engine | I915_EXEC_NO_RELOC | (n_fences ? I915_EXEC_USE_EXTENSIONS : 0u);
    eb.rsvd1 = d->ctx_id;
    if (n_fences)
        eb.cliprects_ptr = (uint64_t)(uintptr_t)&tf;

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
