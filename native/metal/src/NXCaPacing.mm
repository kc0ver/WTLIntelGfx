// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — WindowServer CoreAnimation 三重缓冲与帧周期轻量打点。
//
// 仅在 WindowServer 进程内生效：
//   1. 通过 QuartzCore 私有调试选项打开 CA_FORCE_TRIPLE_BUFFERED_LATENCY（支持
//      /Library/XeGfx/notriplebuf 1 秒热关，便于 A/B 对比）；
//   2. Swizzle CAWindowServerDisplay 的 beginExternalUpdate / finishExternalUpdate
//      仅统计帧周期与更新耗时（不加 dispatch_sync，零死锁风险）。

#import "NXMetal.h"

#include <dlfcn.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <algorithm>
#include <atomic>

namespace {

typedef const char *(*CAGetDebugOptNameFn)(uint32_t);
typedef void (*CASetDebugOptFn)(uint32_t, bool);

typedef void (*BeginExtUpdateIMP)(id, SEL, void *, signed char);
typedef signed char (*FinishExtUpdateIMP)(id, SEL, void *, uint32_t, uint64_t);

CAGetDebugOptNameFn g_get_opt_name = nullptr;
CASetDebugOptFn g_set_opt = nullptr;
int32_t g_triple_idx = -1;
std::atomic<int> g_triple_state{-1};
std::atomic<uint64_t> g_triple_last_chk{0};

BeginExtUpdateIMP g_orig_begin = nullptr;
FinishExtUpdateIMP g_orig_finish = nullptr;

os_unfair_lock g_frame_lock = OS_UNFAIR_LOCK_INIT;
uint64_t g_last_begin_ns = 0;
uint64_t g_cur_begin_ns = 0;
uint64_t g_periods_us[120];
uint64_t g_upd_sum_us = 0;
uint64_t g_upd_max_us = 0;
uint32_t g_frame_n = 0;

void nx_sync_triple_option(uint64_t now_ns, bool force)
{
    if (g_triple_idx < 0 || !g_set_opt)
        return;
    uint64_t prev_t = g_triple_last_chk.load(std::memory_order_relaxed);
    if (!force && now_ns - prev_t < 1000000000ull)
        return;
    if (!force && !g_triple_last_chk.compare_exchange_strong(prev_t, now_ns, std::memory_order_relaxed))
        return;
    if (force)
        g_triple_last_chk.store(now_ns, std::memory_order_relaxed);

    const int want = (access("/Library/XeGfx/notriplebuf", F_OK) != 0) ? 1 : 0;
    const int cur = g_triple_state.exchange(want, std::memory_order_relaxed);
    if (cur != want) {
        g_set_opt((uint32_t)g_triple_idx, want != 0);
        nx_oslog_msg("ca-pacing: CA_FORCE_TRIPLE_BUFFERED_LATENCY (idx=%d) -> %s",
                     g_triple_idx, want ? "ON" : "OFF (notriplebuf)");
    }
}

void nx_swiz_begin(id self, SEL _cmd, void *ctx, signed char sw)
{
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    nx_sync_triple_option(now, false);
    os_unfair_lock_lock(&g_frame_lock);
    if (g_last_begin_ns && now > g_last_begin_ns) {
        const uint64_t p_us = (now - g_last_begin_ns) / 1000ull;
        if (g_frame_n < 120)
            g_periods_us[g_frame_n] = p_us;
    }
    g_last_begin_ns = now;
    g_cur_begin_ns = now;
    os_unfair_lock_unlock(&g_frame_lock);
    g_orig_begin(self, _cmd, ctx, sw);
}

signed char nx_swiz_finish(id self, SEL _cmd, void *ctx, uint32_t flags, uint64_t debugInfo)
{
    signed char ret = g_orig_finish(self, _cmd, ctx, flags, debugInfo);
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t snap[120];
    uint64_t upd_sum = 0, upd_max = 0;
    bool emit = false;
    int triple = g_triple_state.load(std::memory_order_relaxed);
    os_unfair_lock_lock(&g_frame_lock);
    if (g_cur_begin_ns && now >= g_cur_begin_ns) {
        const uint64_t u_us = (now - g_cur_begin_ns) / 1000ull;
        upd_sum = (g_upd_sum_us += u_us);
        if (u_us > g_upd_max_us)
            g_upd_max_us = u_us;
        upd_max = g_upd_max_us;
    }
    g_frame_n++;
    if (g_frame_n >= 120) {
        memcpy(snap, g_periods_us, sizeof(snap));
        memset(g_periods_us, 0, sizeof(g_periods_us));
        g_upd_sum_us = 0;
        g_upd_max_us = 0;
        g_frame_n = 0;
        emit = true;
    }
    os_unfair_lock_unlock(&g_frame_lock);
    if (emit) {
        std::sort(snap, snap + 120);
        nx_oslog_msg("frame-stat: n=120 period(p50=%llu p95=%llu max=%llu)us upd(avg=%llu max=%llu)us triple=%d",
                     (unsigned long long)snap[60],
                     (unsigned long long)snap[114],
                     (unsigned long long)snap[119],
                     (unsigned long long)(upd_sum / 120ull),
                     (unsigned long long)upd_max,
                     triple);
    }
    return ret;
}

__attribute__((constructor))
static void nx_ca_pacing_init(void)
{
    const char *me = getprogname();
    if (!me || strcmp(me, "WindowServer") != 0)
        return;

    g_get_opt_name = (CAGetDebugOptNameFn)dlsym(RTLD_DEFAULT, "CAGetDebugOptionEnvVariableName");
    g_set_opt = (CASetDebugOptFn)dlsym(RTLD_DEFAULT, "CASetDebugOption");
    if (g_get_opt_name && g_set_opt) {
        for (uint32_t i = 0; i <= 0x101u; i++) {
            const char *name = g_get_opt_name(i);
            if (name && strcmp(name, "CA_FORCE_TRIPLE_BUFFERED_LATENCY") == 0) {
                g_triple_idx = (int32_t)i;
                break;
            }
        }
    }
    if (g_triple_idx >= 0) {
        nx_sync_triple_option(clock_gettime_nsec_np(CLOCK_UPTIME_RAW), true);
    } else {
        nx_oslog_msg("ca-pacing: CA_FORCE_TRIPLE_BUFFERED_LATENCY not found (get=%p set=%p)",
                     (void *)g_get_opt_name, (void *)g_set_opt);
    }

    Class cls = NSClassFromString(@"CAWindowServerDisplay");
    if (!cls) {
        nx_oslog_msg("ca-pacing: CAWindowServerDisplay class not found");
        return;
    }
    Method mBegin = class_getInstanceMethod(cls, sel_registerName("beginExternalUpdate:usingSoftwareRenderer:"));
    Method mFinish = class_getInstanceMethod(cls, sel_registerName("finishExternalUpdate:withFlags:debugInfo:"));
    if (mBegin && mFinish) {
        g_orig_begin = (BeginExtUpdateIMP)method_setImplementation(mBegin, (IMP)nx_swiz_begin);
        g_orig_finish = (FinishExtUpdateIMP)method_setImplementation(mFinish, (IMP)nx_swiz_finish);
        nx_oslog_msg("ca-pacing: hooked CAWindowServerDisplay external update frame-stat (triple_idx=%d)",
                     g_triple_idx);
    } else {
        nx_oslog_msg("ca-pacing: CAWindowServerDisplay selectors missing (begin=%p finish=%p)",
                     (void *)mBegin, (void *)mFinish);
    }
}

} // namespace
