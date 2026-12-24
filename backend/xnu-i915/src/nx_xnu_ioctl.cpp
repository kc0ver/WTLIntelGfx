// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — XNU i915-on-XNU 用户态 ioctl 薄层（见 nx_xnu_ioctl.h）。

#include "nx_xnu_ioctl.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <IOKit/IOKitLib.h>

#define NX_FD_INST_FLAG 0x800000u
#define NX_XGDR_USER_CLIENT_TYPE 0x58474452u   /* 'XGDR' */

static io_connect_t nx_conn;
static pthread_once_t nx_conn_once = PTHREAD_ONCE_INIT;

static void nx_conn_open(void)
{
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                   IOServiceMatching("NMXAccel"));
    if (svc) {
        if (IOServiceOpen(svc, mach_task_self(), NX_XGDR_USER_CLIENT_TYPE, &nx_conn) != KERN_SUCCESS)
            nx_conn = 0;
        IOObjectRelease(svc);
    }
}

extern "C" int nx_xnu_is_remote(int fd)
{
    struct stat st;
    int fl = fcntl(fd, F_GETFL);

    if (fl == -1 || (fl & O_ACCMODE) != O_RDONLY)
        return -1;
    if (fstat(fd, &st) != 0 || !S_ISCHR(st.st_mode))
        return -1;
    if ((st.st_rdev & NX_FD_INST_FLAG) == 0)
        return -1;
    return (int)(st.st_rdev & 0xffffff);
}

static int nx_remote_ioctl(int minor, unsigned long request, void *arg)
{
    uint64_t in[3] = { (uint64_t)minor, (uint64_t)request, (uint64_t)(uintptr_t)arg };
    uint64_t out = 0;
    uint32_t n = 1;

    pthread_once(&nx_conn_once, nx_conn_open);
    if (!nx_conn) {
        errno = ENOTTY;
        return -1;
    }
    do {
        if (IOConnectCallScalarMethod(nx_conn, 0, in, 3, &out, &n) != KERN_SUCCESS) {
            errno = EIO;
            return -1;
        }
    } while (out == EINTR || out == EAGAIN);
    if (out != 0) {
        errno = (int)out;
        return -1;
    }
    return 0;
}

extern "C" int nx_xnu_open(const char *path, int flags)
{
    int fd = open(path, flags);
    if (fd < 0 && (errno == EPERM || errno == EACCES) && (flags & O_ACCMODE) == O_RDWR) {
        int rflags = (flags & ~O_ACCMODE) | O_RDONLY;
        fd = open(path, rflags);
    }
    return fd;
}

extern "C" int nx_xnu_ioctl(int fd, unsigned long request, void *arg)
{
    int ret, minor = nx_xnu_is_remote(fd);

    if (minor >= 0)
        return nx_remote_ioctl(minor, request, arg);
    do {
        ret = ioctl(fd, request, arg);
    } while (ret == -1 && (errno == EINTR || errno == EAGAIN));
    return ret;
}

extern "C" int nx_xnu_ws_surface_mark(uint32_t surface_id, int pending)
{
    pthread_once(&nx_conn_once, nx_conn_open);
    if (!nx_conn)
        return -ENOTSUP;
    uint64_t in[2] = { (uint64_t)surface_id, pending ? 1ull : 0ull };
    kern_return_t kr = IOConnectCallScalarMethod(nx_conn, 1, in, 2, NULL, NULL);
    return kr == KERN_SUCCESS ? 0 : -ENOTSUP;
}
