// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M0 harness 入口：等价于上游 tools/xgprobe.c 的 Render 路径（额外校验读回值）。
//   1) 打开 render node，打印 CHIPSET_ID / REVISION / HAS_EXEC_SOFTPIN，枚举引擎
//   2) 建 context，两个 BO（target + batch），用 GEM_MMAP_OFFSET(WC) + mmap 映射
//   3) batch = MI_STORE_DWORD_IMM(target, 0x4e580001) + MI_BATCH_BUFFER_END
//   4) EXECBUFFER2：softpin 固定地址 + I915_EXEC_NO_RELOC + ctx；GEM_WAIT；CPU 读回 target
// 退出码 0 仅当读回值一致。M0 后半段在这里接 nx_cmd / nx_compile 的 compute 提交。

#include "i915_device.h"

#include <drm/i915_drm.h>

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <vector>

namespace {

// gen8+ 的 MI_STORE_DWORD_IMM：dw0，dw1/dw2 = 64-bit 地址，dw3 = 值。
constexpr uint32_t kMiStoreDwordImm = (0x20u << 23) | 2;
constexpr uint32_t kMiBatchBufferEnd = 0x0aU << 23;   // 0x05000000

// softpin 的固定虚拟地址（与 xgprobe.c 一致的量级；页对齐、互不重叠）。
constexpr uint64_t kBatchVa = 0x100000ull;
constexpr uint64_t kTargetVa = 0x200000ull;
constexpr size_t kBoSize = 4096;
constexpr uint32_t kWant = 0x4e580001u;   // "NX" + 1

const char *engine_name(uint16_t cls)
{
    switch (cls) {
    case I915_ENGINE_CLASS_RENDER: return "render";
    case I915_ENGINE_CLASS_COPY: return "copy";
    case I915_ENGINE_CLASS_VIDEO: return "video";
    case I915_ENGINE_CLASS_VIDEO_ENHANCE: return "video-enhance";
    default: return "other";
    }
}

} // namespace

int main(int argc, char **argv)
{
    const char *node = (argc > 1) ? argv[1] : "/dev/dri/renderD128";
    nx::I915Device dev;
    if (!dev.open(node)) {
        std::fprintf(stderr, "nx_i915_probe: open %s: %s\n", node, std::strerror(errno));
        return 1;
    }

    uint64_t chipset = 0, rev = 0, softpin = 0;
    if (dev.get_param(I915_PARAM_CHIPSET_ID, &chipset)) {
        std::printf("chipset    : 0x%04llx%s\n", (unsigned long long)chipset,
                    chipset == 0x7D51 ? "  (Arc 130T / Arrow Lake-H)" : "  (期望 0x7D51)");
    }
    if (dev.get_param(I915_PARAM_REVISION, &rev))
        std::printf("revision   : 0x%llx\n", (unsigned long long)rev);
    if (!dev.get_param(I915_PARAM_HAS_EXEC_SOFTPIN, &softpin))
        softpin = 0;
    std::printf("softpin    : %llu\n", (unsigned long long)softpin);

    std::vector<nx::EngineInfo> engines;
    if (!dev.query_engines(&engines)) {
        std::fprintf(stderr, "nx_i915_probe: engine query failed\n");
        return 1;
    }
    bool have_render = false;
    for (const auto &e : engines) {
        std::printf("engine     : class %u (%s) instance %u\n", e.engine_class,
                    engine_name(e.engine_class), e.engine_instance);
        if (e.engine_class == I915_ENGINE_CLASS_RENDER)
            have_render = true;
    }
    if (!have_render) {
        std::fprintf(stderr, "nx_i915_probe: no render engine\n");
        return 1;
    }
    if (!softpin) {
        std::fprintf(stderr, "nx_i915_probe: softpin not supported (I915_PARAM_HAS_EXEC_SOFTPIN=0)\n");
        return 1;
    }

    uint32_t ctx = 0;
    int ret = dev.context_create(&ctx);
    if (ret) {
        std::fprintf(stderr, "nx_i915_probe: context_create: %s\n", std::strerror(-ret));
        return 1;
    }

    uint32_t target = 0, batch = 0;
    ret = dev.bo_create(kBoSize, &target);
    if (ret == 0)
        ret = dev.bo_create(kBoSize, &batch);
    if (ret) {
        std::fprintf(stderr, "nx_i915_probe: GEM_CREATE: %s\n", std::strerror(-ret));
        if (target)
            dev.bo_close(target);
        dev.context_destroy(ctx);
        return 1;
    }

    auto *t = static_cast<volatile uint32_t *>(dev.bo_map(target, kBoSize));
    auto *b = static_cast<volatile uint32_t *>(dev.bo_map(batch, kBoSize));

    int rc = 0;
    if (!t || !b) {
        std::fprintf(stderr, "nx_i915_probe: bo_map failed (GEM_MMAP_OFFSET/WC): %s\n",
                     std::strerror(errno));
        rc = 1;
    } else {
        t[0] = 0;
        b[0] = kMiStoreDwordImm;
        b[1] = (uint32_t)kTargetVa;
        b[2] = (uint32_t)(kTargetVa >> 32);
        b[3] = kWant;
        b[4] = kMiBatchBufferEnd;
        b[5] = 0;

        const nx::ExecBo objs[2] = {
            { target, kTargetVa, true },   // 被写对象：EXEC_OBJECT_WRITE
            { batch, kBatchVa, false },    // i915 约定：batch 必须是对象表最后一个
        };
        ret = dev.exec_softpin(objs, 2, 6 * (uint32_t)sizeof(uint32_t), nx::Engine::Render, ctx);
        if (ret == 0)
            ret = dev.wait(batch, 2'000'000'000LL);

        if (ret) {
            std::fprintf(stderr, "nx_i915_probe: submit/wait: %s (%d)\n", std::strerror(-ret), ret);
            rc = 1;
        } else if (t[0] != kWant) {
            std::fprintf(stderr, "nx_i915_probe: readback 0x%08x, want 0x%08x\n",
                         (unsigned)t[0], kWant);
            rc = 1;
        } else {
            std::printf("readback   : 0x%08x ok\n", (unsigned)t[0]);
            std::printf("submit_wait: ok\n");
        }
    }

    dev.bo_unmap((void *)t, kBoSize);
    dev.bo_unmap((void *)b, kBoSize);
    dev.bo_close(batch);
    dev.bo_close(target);
    dev.context_destroy(ctx);
    return rc;
}