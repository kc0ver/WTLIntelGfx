// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 (P2.4) — prove I915_EXECBUFFER_EXT_TIMELINE_FENCES + SYNCOBJ_TIMELINE_WAIT
// on 8086:7D51 with a real MI_STORE_DWORD_IMM batch (no GEM_WAIT).

#include "nx_backend.h"
#include "nx_xnu_ioctl.h"
#include "uapi/drm.h"
#include "uapi/i915_drm.h"

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static uint64_t now_mono_ns(void)
{
    struct timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

int main(void)
{
    int fd = nx_xnu_open("/dev/dri/renderD128", O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "m4_timeline_probe: open failed: %s\n", strerror(errno));
        return 1;
    }

    drm_i915_gem_context_create ctx{};
    if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_CONTEXT_CREATE, &ctx) != 0) {
        fprintf(stderr, "m4_timeline_probe: context_create failed: %s\n", strerror(errno));
        return 1;
    }

    /* Create target + batch BOs (4 KiB each). */
    auto make_bo = [&](uint32_t *h_out, void **map_out) -> bool {
        drm_i915_gem_create cr{};
        cr.size = 4096;
        if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_CREATE, &cr) != 0) return false;
        drm_i915_gem_mmap_offset mo{};
        mo.handle = cr.handle;
        mo.flags = I915_MMAP_OFFSET_WC;
        if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_MMAP_OFFSET, &mo) != 0) return false;
        nx_drm_mmap mm{};
        mm.offset = mo.offset;
        mm.size = 4096;
        mm.prot = 3;
        if (nx_xnu_ioctl(fd, NX_DRM_IOCTL_MMAP, &mm) != 0) return false;
        *h_out = cr.handle;
        *map_out = (void *)(uintptr_t)mm.addr;
        return true;
    };

    uint32_t target_h = 0, batch_h = 0;
    void *target_map = nullptr, *batch_map = nullptr;
    if (!make_bo(&target_h, &target_map) || !make_bo(&batch_h, &batch_map)) {
        fprintf(stderr, "m4_timeline_probe: BO alloc/map failed: %s\n", strerror(errno));
        return 1;
    }

    /* Timeline syncobj initialized at 0. */
    drm_syncobj_create sc{};
    if (nx_xnu_ioctl(fd, DRM_IOCTL_SYNCOBJ_CREATE, &sc) != 0 || !sc.handle) {
        fprintf(stderr, "m4_timeline_probe: syncobj_create failed: %s\n", strerror(errno));
        return 1;
    }

    const uint64_t target_va = 0x400000ull;
    const uint64_t batch_va = 0x500000ull;
    volatile uint32_t *target = (volatile uint32_t *)target_map;
    uint32_t *cmd = (uint32_t *)batch_map;

    int fails = 0;
    for (uint64_t pt = 1; pt <= 4; pt++) {
        const uint32_t magic = 0x4e580000u + (uint32_t)pt;
        target[0] = 0xdeadbeefu;
        cmd[0] = 0x10000002u; /* MI_STORE_DWORD_IMM */
        cmd[1] = (uint32_t)target_va;
        cmd[2] = (uint32_t)(target_va >> 32);
        cmd[3] = magic;
        cmd[4] = 0x05000000u; /* MI_BATCH_BUFFER_END */
        cmd[5] = 0x00000000u;
        __sync_synchronize();

        drm_i915_gem_exec_object2 objs[2]{};
        objs[0].handle = target_h;
        objs[0].offset = target_va;
        objs[0].flags = EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS | EXEC_OBJECT_WRITE;
        objs[1].handle = batch_h;
        objs[1].offset = batch_va;
        objs[1].flags = EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS;

        drm_i915_gem_exec_fence fence{};
        fence.handle = sc.handle;
        fence.flags = I915_EXEC_FENCE_SIGNAL;
        uint64_t sig_val = pt;

        drm_i915_gem_execbuffer_ext_timeline_fences tf{};
        tf.base.name = DRM_I915_GEM_EXECBUFFER_EXT_TIMELINE_FENCES;
        tf.fence_count = 1;
        tf.handles_ptr = (uint64_t)(uintptr_t)&fence;
        tf.values_ptr = (uint64_t)(uintptr_t)&sig_val;

        drm_i915_gem_execbuffer2 eb{};
        eb.buffers_ptr = (uint64_t)(uintptr_t)objs;
        eb.buffer_count = 2;
        eb.batch_len = 6 * 4;
        eb.flags = I915_EXEC_RENDER | I915_EXEC_NO_RELOC | I915_EXEC_USE_EXTENSIONS;
        eb.rsvd1 = ctx.ctx_id;
        eb.cliprects_ptr = (uint64_t)(uintptr_t)&tf; /* num_cliprects=0, holds ext chain when USE_EXTENSIONS */

        const uint64_t t0 = now_mono_ns();
        if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_EXECBUFFER2, &eb) != 0) {
            fprintf(stderr, "m4_timeline_probe: exec pt=%llu failed: %s\n",
                    (unsigned long long)pt, strerror(errno));
            fails++;
            break;
        }
        const uint64_t t1 = now_mono_ns();

        /* Wait on timeline point via SYNCOBJ_TIMELINE_WAIT (NO GEM_WAIT!). */
        uint32_t wh = sc.handle;
        uint64_t wpt = pt;
        drm_syncobj_timeline_wait tw{};
        tw.handles = (uint64_t)(uintptr_t)&wh;
        tw.points = (uint64_t)(uintptr_t)&wpt;
        tw.timeout_nsec = (int64_t)(now_mono_ns() + 2000000000ull);
        tw.count_handles = 1;
        tw.flags = DRM_SYNCOBJ_WAIT_FLAGS_WAIT_ALL | DRM_SYNCOBJ_WAIT_FLAGS_WAIT_FOR_SUBMIT;
        if (nx_xnu_ioctl(fd, DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT, &tw) != 0) {
            fprintf(stderr, "m4_timeline_probe: timeline_wait pt=%llu failed: %s\n",
                    (unsigned long long)pt, strerror(errno));
            fails++;
            break;
        }
        const uint64_t t2 = now_mono_ns();
        __sync_synchronize();
        const uint32_t got = target[0];
        printf("  pt=%llu exec=%lluus wait=%lluus readback=0x%08x (%s)\n",
               (unsigned long long)pt,
               (unsigned long long)((t1 - t0) / 1000ull),
               (unsigned long long)((t2 - t1) / 1000ull),
               got, got == magic ? "OK" : "MISMATCH");
        if (got != magic)
            fails++;
    }

    /* Also verify QUERY reports the latest signaled point == 4. */
    uint32_t qh = sc.handle;
    uint64_t qpt = 0;
    drm_syncobj_timeline_array qa{};
    qa.handles = (uint64_t)(uintptr_t)&qh;
    qa.points = (uint64_t)(uintptr_t)&qpt;
    qa.count_handles = 1;
    if (nx_xnu_ioctl(fd, DRM_IOCTL_SYNCOBJ_QUERY, &qa) == 0) {
        printf("  SYNCOBJ_QUERY = %llu (%s)\n", (unsigned long long)qpt, qpt == 4 ? "OK" : "BAD");
        if (qpt != 4) fails++;
    } else {
        printf("  SYNCOBJ_QUERY = ERR (%s)\n", strerror(errno));
    }

    /* Verify in-order fence dependency (batch B waits on batch A's timeline point 5 before writing). */
    {
        /* Use target_h + batch A -> signal 5, batch B -> wait 5 + signal 6. */
        uint32_t b2_h = 0;
        void *b2_map = nullptr;
        if (make_bo(&b2_h, &b2_map)) {
            uint32_t *c2 = (uint32_t *)b2_map;
            cmd[0] = 0x10000002u; cmd[1] = (uint32_t)target_va; cmd[2] = (uint32_t)(target_va >> 32);
            cmd[3] = 0xaaaa0005u; cmd[4] = 0x05000000u; cmd[5] = 0;
            c2[0] = 0x10000002u; c2[1] = (uint32_t)target_va; c2[2] = (uint32_t)(target_va >> 32);
            c2[3] = 0xbbbb0006u; c2[4] = 0x05000000u; c2[5] = 0;
            __sync_synchronize();

            drm_i915_gem_exec_object2 o1[2]{}, o2[2]{};
            o1[0].handle = target_h; o1[0].offset = target_va;
            o1[0].flags = EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS | EXEC_OBJECT_WRITE;
            o1[1].handle = batch_h; o1[1].offset = batch_va;
            o1[1].flags = EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS;
            o2[0].handle = target_h; o2[0].offset = target_va;
            o2[0].flags = EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS | EXEC_OBJECT_WRITE;
            o2[1].handle = b2_h; o2[1].offset = 0x600000ull;
            o2[1].flags = EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS;

            drm_i915_gem_exec_fence f1{ sc.handle, I915_EXEC_FENCE_SIGNAL };
            uint64_t v1 = 5;
            drm_i915_gem_execbuffer_ext_timeline_fences t1e{};
            t1e.base.name = DRM_I915_GEM_EXECBUFFER_EXT_TIMELINE_FENCES;
            t1e.fence_count = 1;
            t1e.handles_ptr = (uint64_t)(uintptr_t)&f1;
            t1e.values_ptr = (uint64_t)(uintptr_t)&v1;

            drm_i915_gem_exec_fence f2[2] = {
                { sc.handle, I915_EXEC_FENCE_WAIT },
                { sc.handle, I915_EXEC_FENCE_SIGNAL },
            };
            uint64_t v2[2] = { 5, 6 };
            drm_i915_gem_execbuffer_ext_timeline_fences t2e{};
            t2e.base.name = DRM_I915_GEM_EXECBUFFER_EXT_TIMELINE_FENCES;
            t2e.fence_count = 2;
            t2e.handles_ptr = (uint64_t)(uintptr_t)f2;
            t2e.values_ptr = (uint64_t)(uintptr_t)v2;

            drm_i915_gem_execbuffer2 eb1{}, eb2{};
            eb1.buffers_ptr = (uint64_t)(uintptr_t)o1; eb1.buffer_count = 2; eb1.batch_len = 24;
            eb1.flags = I915_EXEC_RENDER | I915_EXEC_NO_RELOC | I915_EXEC_USE_EXTENSIONS;
            eb1.rsvd1 = ctx.ctx_id; eb1.cliprects_ptr = (uint64_t)(uintptr_t)&t1e;

            eb2.buffers_ptr = (uint64_t)(uintptr_t)o2; eb2.buffer_count = 2; eb2.batch_len = 24;
            eb2.flags = I915_EXEC_BLT | I915_EXEC_NO_RELOC | I915_EXEC_USE_EXTENSIONS;
            eb2.rsvd1 = ctx.ctx_id; eb2.cliprects_ptr = (uint64_t)(uintptr_t)&t2e;

            int r1 = nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_EXECBUFFER2, &eb1);
            int r2 = nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_EXECBUFFER2, &eb2);
            if (r1 != 0 || r2 != 0) {
                fprintf(stderr, "m4_timeline_probe: cross-engine chain exec failed r1=%d r2=%d (%s)\n",
                        r1, r2, strerror(errno));
                fails++;
            } else {
                uint32_t wh = sc.handle;
                uint64_t wpt = 6;
                drm_syncobj_timeline_wait tw{};
                tw.handles = (uint64_t)(uintptr_t)&wh;
                tw.points = (uint64_t)(uintptr_t)&wpt;
                tw.timeout_nsec = (int64_t)(now_mono_ns() + 2000000000ull);
                tw.count_handles = 1;
                tw.flags = DRM_SYNCOBJ_WAIT_FLAGS_WAIT_ALL | DRM_SYNCOBJ_WAIT_FLAGS_WAIT_FOR_SUBMIT;
                if (nx_xnu_ioctl(fd, DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT, &tw) != 0) {
                    fprintf(stderr, "m4_timeline_probe: cross-engine wait failed: %s\n", strerror(errno));
                    fails++;
                } else {
                    __sync_synchronize();
                    uint32_t got = target[0];
                    printf("  cross-engine RENDER(5)->BLT(wait 5, sig 6) readback=0x%08x (%s)\n",
                           got, got == 0xbbbb0006u ? "OK" : "BAD");
                    if (got != 0xbbbb0006u) fails++;
                }
            }
            nx_drm_munmap m2{ (uint64_t)(uintptr_t)b2_map, 4096 };
            (void)nx_xnu_ioctl(fd, NX_DRM_IOCTL_MUNMAP, &m2);
            drm_gem_close c2g{ b2_h };
            (void)nx_xnu_ioctl(fd, DRM_IOCTL_GEM_CLOSE, &c2g);
        }
    }

    drm_syncobj_destroy sd{ sc.handle };
    (void)nx_xnu_ioctl(fd, DRM_IOCTL_SYNCOBJ_DESTROY, &sd);
    nx_drm_munmap mt{ (uint64_t)(uintptr_t)target_map, 4096 };
    nx_drm_munmap mb{ (uint64_t)(uintptr_t)batch_map, 4096 };
    (void)nx_xnu_ioctl(fd, NX_DRM_IOCTL_MUNMAP, &mt);
    (void)nx_xnu_ioctl(fd, NX_DRM_IOCTL_MUNMAP, &mb);
    drm_gem_close ctg{ target_h }, cbg{ batch_h };
    (void)nx_xnu_ioctl(fd, DRM_IOCTL_GEM_CLOSE, &ctg);
    (void)nx_xnu_ioctl(fd, DRM_IOCTL_GEM_CLOSE, &cbg);
    drm_i915_gem_context_destroy cd{ ctx.ctx_id };
    (void)nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_CONTEXT_DESTROY, &cd);
    close(fd);

    if (fails) {
        fprintf(stderr, "m4_timeline_probe: FAIL (%d)\n", fails);
        return 1;
    }
    puts("m4_timeline_probe: PASS");
    return 0;
}
