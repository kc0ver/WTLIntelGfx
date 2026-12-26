// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 — capability probe for XeGfx / i915 timeline fences & SET_PAT.

#include "nx_xnu_ioctl.h"
#include "uapi/drm.h"
#include "uapi/i915_drm.h"

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static void print_param(int fd, const char *name, int param)
{
    int val = -1;
    drm_i915_getparam gp{};
    gp.param = param;
    gp.value = &val;
    if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GETPARAM, &gp) == 0)
        printf("  GETPARAM %-36s = %d\n", name, val);
    else
        printf("  GETPARAM %-36s = ERR (%s)\n", name, strerror(errno));
}

static void print_cap(int fd, const char *name, uint64_t cap)
{
    drm_get_cap c{};
    c.capability = cap;
    if (nx_xnu_ioctl(fd, DRM_IOCTL_GET_CAP, &c) == 0)
        printf("  GET_CAP  %-36s = %llu\n", name, (unsigned long long)c.value);
    else
        printf("  GET_CAP  %-36s = ERR (%s)\n", name, strerror(errno));
}

int main(void)
{
    int fd = nx_xnu_open("/dev/dri/renderD128", O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "m4_caps_probe: cannot open /dev/dri/renderD128: %s\n", strerror(errno));
        return 1;
    }
    printf("m4_caps_probe: opened /dev/dri/renderD128 (fd=%d)\n", fd);

    print_param(fd, "I915_PARAM_CHIPSET_ID", I915_PARAM_CHIPSET_ID);
    print_param(fd, "I915_PARAM_HAS_EXEC_SOFTPIN", I915_PARAM_HAS_EXEC_SOFTPIN);
    print_param(fd, "I915_PARAM_HAS_EXEC_FENCE", I915_PARAM_HAS_EXEC_FENCE);
    print_param(fd, "I915_PARAM_HAS_EXEC_TIMELINE_FENCES", I915_PARAM_HAS_EXEC_TIMELINE_FENCES);

    print_cap(fd, "DRM_CAP_SYNCOBJ", DRM_CAP_SYNCOBJ);
    print_cap(fd, "DRM_CAP_SYNCOBJ_TIMELINE", DRM_CAP_SYNCOBJ_TIMELINE);

    /* Smoke test syncobj create + timeline wait on signaled handle + destroy. */
    {
        drm_syncobj_create sc{};
        sc.flags = DRM_SYNCOBJ_CREATE_SIGNALED;
        if (nx_xnu_ioctl(fd, DRM_IOCTL_SYNCOBJ_CREATE, &sc) == 0 && sc.handle) {
            uint32_t h = sc.handle;
            uint64_t pt = 0;
            drm_syncobj_timeline_wait tw{};
            tw.handles = (uint64_t)(uintptr_t)&h;
            tw.points = (uint64_t)(uintptr_t)&pt;
            tw.timeout_nsec = 0;
            tw.count_handles = 1;
            tw.flags = DRM_SYNCOBJ_WAIT_FLAGS_WAIT_ALL;
            int wr = nx_xnu_ioctl(fd, DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT, &tw);
            printf("  SYNCOBJ_TIMELINE_WAIT(signaled)      = %s\n",
                   wr == 0 ? "OK" : strerror(errno));
            drm_syncobj_destroy sd{};
            sd.handle = sc.handle;
            (void)nx_xnu_ioctl(fd, DRM_IOCTL_SYNCOBJ_DESTROY, &sd);
        } else {
            printf("  SYNCOBJ_CREATE(signaled)             = ERR (%s)\n", strerror(errno));
        }
    }

    /* Smoke test I915_GEM_CREATE_EXT_SET_PAT(3) matching nx_backend_xnu.cpp. */
    {
        struct drm_i915_gem_create_ext_set_pat sp{};
        sp.base.name = I915_GEM_CREATE_EXT_SET_PAT;
        sp.pat_index = 3;
        struct drm_i915_gem_create_ext ce{};
        ce.size = 4096;
        ce.extensions = (uint64_t)(uintptr_t)&sp;
        if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_CREATE_EXT, &ce) == 0 && ce.handle) {
            printf("  GEM_CREATE_EXT_SET_PAT(3)            = OK (handle=%u)\n", ce.handle);
            drm_gem_close cls{};
            cls.handle = ce.handle;
            (void)nx_xnu_ioctl(fd, DRM_IOCTL_GEM_CLOSE, &cls);
        } else {
            printf("  GEM_CREATE_EXT_SET_PAT(3)            = ERR (%s)\n", strerror(errno));
        }
    }

    /* Smoke test XNU flink/open extension ('N' 0x44/0x45). */
    {
        drm_i915_gem_create cr{};
        cr.size = 4096;
        if (nx_xnu_ioctl(fd, DRM_IOCTL_I915_GEM_CREATE, &cr) == 0 && cr.handle) {
            drm_gem_flink fl{};
            fl.handle = cr.handle;
            int fr = nx_xnu_ioctl(fd, NX_DRM_IOCTL_GEM_FLINK, &fl);
            printf("  NX_DRM_IOCTL_GEM_FLINK('N',0x44)     = %s (name=%u)\n",
                   fr == 0 ? "OK" : strerror(errno), fl.name);
            drm_gem_close cls{};
            cls.handle = cr.handle;
            (void)nx_xnu_ioctl(fd, DRM_IOCTL_GEM_CLOSE, &cls);
        }
    }

    close(fd);
    return 0;
}
