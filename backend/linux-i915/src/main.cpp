// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M0 harness 入口。
//   nx_i915_probe [probe] [render_node]   M0 提交探针（MI_STORE_DWORD_IMM 读回）
//   nx_i915_probe m0_compile_cs           NIR -> Xe-LPG 机器码（CPU 上跑 Mesa 编译器）
//   nx_i915_probe m0_compute_fill [node]  compute shader 真机复制 256B 并读回校验
//
// 环境变量 NX_DUMP=nir,asm,cmd 控制落盘：
//   nir -> nx_shader.nir（nx_compile）
//   asm -> nx_shader.asm（原始 dword 十六进制；Mesa 26.2.5 不再带 BRW 反汇编器）
//   cmd -> m0_compute_fill.cmd（提交的整个 dword 命令流）

#include "i915_device.h"
#include "nx_compile.h"
#include "nx_cmd.h"

#include <drm/i915_drm.h>

#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

namespace {

// gen8+ 的 MI_STORE_DWORD_IMM：dw0，dw1/dw2 = 64-bit 地址，dw3 = 值。
constexpr uint32_t kMiStoreDwordImm = (0x20u << 23) | 2;
constexpr uint32_t kMiBatchBufferEnd = 0x0aU << 23;   // 0x05000000

// compute 测试的 softpin 固定虚拟地址（页对齐、互不重叠；code 64KB 对齐）。
constexpr uint64_t kBatchVa = 0x100000ull;   // probe 与 fill 共用
constexpr uint64_t kTargetVa = 0x200000ull;  // probe target / fill input
constexpr uint64_t kOutputVa = 0x300000ull;  // fill output
constexpr uint64_t kCodeVa = 0x400000ull;    // fill shader code（64KB 对齐）
constexpr size_t kBoSize = 4096;
constexpr uint32_t kWant = 0x4e580001u;      // "NX" + 1
constexpr size_t kFillBytes = 256;           // 64 个 dword，workgroup 64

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

bool env_has_token(const char *name)
{
    const char *v = std::getenv("NX_DUMP");
    if (!v || !*v)
        return false;
    if (std::strchr(v, '/'))
        return true;
    const size_t n = std::strlen(name);
    for (const char *p = v; (p = std::strstr(p, name)) != nullptr; p += n) {
        const bool left = (p == v || p[-1] == ',' || p[-1] == ' ');
        const bool right = (p[n] == '\0' || p[n] == ',' || p[n] == ' ');
        if (left && right)
            return true;
    }
    return false;
}

void dump_cmd_file(const nx_cmd_buf *cb)
{
    if (!env_has_token("cmd"))
        return;
    const char *dump = std::getenv("NX_DUMP");
    char path[512];
    if (dump && std::strchr(dump, '/'))
        std::snprintf(path, sizeof(path), "%s/m0_compute_fill.cmd", dump);
    else
        std::snprintf(path, sizeof(path), "m0_compute_fill.cmd");
    FILE *fp = std::fopen(path, "w");
    if (!fp) {
        std::fprintf(stderr, "m0_compute_fill: cannot write %s: %s\n",
                     path, std::strerror(errno));
        return;
    }
    const size_t n = nx_cmd_len(cb);
    const uint32_t *dw = nx_cmd_data(cb);
    std::fprintf(fp, "; NativeXe m0_compute_fill command stream (%zu dwords)\n", n);
    for (size_t i = 0; i < n; i++)
        std::fprintf(fp, "%04zx: %08x\n", i * 4, dw[i]);
    std::fclose(fp);
    std::fprintf(stderr, "m0_compute_fill: wrote %s\n", path);
}

int run_probe(const char *node)
{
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

int run_m0_compile_cs()
{
    nx_devinfo dev;
    nx_devinfo_init_arc130t(&dev);

    struct nir_shader *nir = nullptr;
    char err[512] = {};
    int ret = nx_build_m0_fill_shader(&dev, &nir, err, sizeof(err));
    if (ret) {
        std::fprintf(stderr, "m0_compile_cs: build NIR failed: %s\n", err);
        return 1;
    }

    nx_shader_bin bin{};
    ret = nx_compile(NX_AIR_STAGE_KERNEL, &dev, nir, &bin, err, sizeof(err));
    nx_nir_destroy(nir);
    if (ret) {
        std::fprintf(stderr, "m0_compile_cs: compile failed: %s\n", err);
        return 1;
    }

    std::printf("m0_compile_cs: ok\n");
    std::printf("code_size  : %zu bytes\n", bin.size);
    std::printf("simd       : %u (dispatch width %u, threads %u, mask 0x%x)\n",
                bin.simd, bin.dispatch_width, bin.threads, bin.right_mask);
    std::printf("grf        : %u\n", bin.reg_count);
    std::printf("slm        : %u bytes\n", bin.slm_size);
    std::printf("local_size : %u x %u x %u (glid mask 0x%x, max_threads %u)\n",
                bin.local_size[0], bin.local_size[1], bin.local_size[2],
                bin.generate_local_id, bin.max_threads);
    nx_shader_bin_destroy(&bin);
    return 0;
}

int run_m0_compute_fill(const char *node)
{
    nx_devinfo devinfo;
    nx_devinfo_init_arc130t(&devinfo);

    struct nir_shader *nir = nullptr;
    char err[512] = {};
    int ret = nx_build_m0_fill_shader(&devinfo, &nir, err, sizeof(err));
    if (ret) {
        std::fprintf(stderr, "m0_compute_fill: build NIR failed: %s\n", err);
        return 1;
    }

    nx_shader_bin bin{};
    ret = nx_compile(NX_AIR_STAGE_KERNEL, &devinfo, nir, &bin, err, sizeof(err));
    nx_nir_destroy(nir);
    if (ret) {
        std::fprintf(stderr, "m0_compute_fill: compile failed: %s\n", err);
        return 1;
    }
    if (bin.size > kBoSize) {
        std::fprintf(stderr, "m0_compute_fill: shader too large (%zu > %zu)\n", bin.size, kBoSize);
        nx_shader_bin_destroy(&bin);
        return 1;
    }

    // 1) 先把 compute 命令流拼好（纯 CPU，不碰设备）。
    nx_cmd_buf *cb = nx_cmd_create(128);
    if (!cb) {
        std::fprintf(stderr, "m0_compute_fill: nx_cmd_create failed\n");
        nx_shader_bin_destroy(&bin);
        return 1;
    }
    nx_cmd_compute cs{};
    cs.code_addr = kCodeVa;
    cs.code_size = bin.size;
    cs.simd = bin.simd;
    cs.threads = bin.threads;
    cs.right_mask = bin.right_mask;
    for (int i = 0; i < 3; i++)
        cs.local_size[i] = bin.local_size[i];
    cs.num_groups[0] = 1;
    cs.num_groups[1] = 1;
    cs.num_groups[2] = 1;
    cs.max_threads = bin.max_threads;
    cs.generate_local_id = bin.generate_local_id;
    cs.walk_order = bin.walk_order;
    cs.mocs = nx_mocs_default(&devinfo);
    cs.inline_data[0] = (uint32_t)kTargetVa;
    cs.inline_data[1] = (uint32_t)(kTargetVa >> 32);
    cs.inline_data[2] = (uint32_t)kOutputVa;
    cs.inline_data[3] = (uint32_t)(kOutputVa >> 32);
    cs.inline_dwords = 4;

    ret = nx_cmd_emit_compute(cb, &cs);
    /* i915 要求 batch 长度按 8 字节对齐（含 MI_BATCH_BUFFER_END）。 */
    if (!ret && ((nx_cmd_len(cb) + 1) & 1))
        ret = nx_cmd_noop(cb, 1);
    if (!ret)
        ret = nx_cmd_batch_end(cb);
    if (ret) {
        std::fprintf(stderr, "m0_compute_fill: emit commands failed: %d\n", ret);
        nx_cmd_destroy(cb);
        nx_shader_bin_destroy(&bin);
        return 1;
    }
    if (nx_cmd_len(cb) * sizeof(uint32_t) > kBoSize) {
        std::fprintf(stderr, "m0_compute_fill: command stream too large (%zu bytes)\n",
                     nx_cmd_len(cb) * sizeof(uint32_t));
        nx_cmd_destroy(cb);
        nx_shader_bin_destroy(&bin);
        return 1;
    }
    dump_cmd_file(cb);

    // 2) 打开设备，建 BO 并提交。
    nx::I915Device dev;
    if (!dev.open(node)) {
        std::fprintf(stderr, "m0_compute_fill: open %s: %s\n", node, std::strerror(errno));
        nx_cmd_destroy(cb);
        nx_shader_bin_destroy(&bin);
        return 1;
    }
    uint64_t chipset = 0;
    if (dev.get_param(I915_PARAM_CHIPSET_ID, &chipset))
        std::printf("chipset    : 0x%04llx\n", (unsigned long long)chipset);

    uint32_t ctx = 0;
    ret = dev.context_create(&ctx);
    if (ret) {
        std::fprintf(stderr, "m0_compute_fill: context_create: %s\n", std::strerror(-ret));
        nx_cmd_destroy(cb);
        nx_shader_bin_destroy(&bin);
        return 1;
    }

    uint32_t code_bo = 0, in_bo = 0, out_bo = 0, batch_bo = 0;
    if (!dev.bo_create(kBoSize, &code_bo) &&
        !dev.bo_create(kBoSize, &in_bo) &&
        !dev.bo_create(kBoSize, &out_bo) &&
        !dev.bo_create(kBoSize, &batch_bo)) {
        ret = 0;
    } else {
        ret = -errno;
    }
    if (ret) {
        std::fprintf(stderr, "m0_compute_fill: GEM_CREATE: %s\n", std::strerror(-ret));
        if (batch_bo) dev.bo_close(batch_bo);
        if (out_bo) dev.bo_close(out_bo);
        if (in_bo) dev.bo_close(in_bo);
        if (code_bo) dev.bo_close(code_bo);
        dev.context_destroy(ctx);
        nx_cmd_destroy(cb);
        nx_shader_bin_destroy(&bin);
        return 1;
    }

    auto *code = static_cast<uint8_t *>(dev.bo_map(code_bo, kBoSize));
    auto *in = static_cast<volatile uint8_t *>(dev.bo_map(in_bo, kBoSize));
    auto *out = static_cast<volatile uint8_t *>(dev.bo_map(out_bo, kBoSize));
    auto *batch = static_cast<volatile uint32_t *>(dev.bo_map(batch_bo, kBoSize));

    int rc = 0;
    if (!code || !in || !out || !batch) {
        std::fprintf(stderr, "m0_compute_fill: bo_map failed (GEM_MMAP_OFFSET/WC): %s\n",
                     std::strerror(errno));
        rc = 1;
    } else {
        std::vector<uint8_t> pattern(kFillBytes), zero(kFillBytes, 0);
        for (size_t i = 0; i < kFillBytes; i++)
            pattern[i] = (uint8_t)(i * 7u + 0x31u);

        std::memcpy(code, bin.code, bin.size);
        for (size_t i = 0; i < kFillBytes; i++) {
            in[i] = pattern[i];
            out[i] = 0;
        }
        const size_t n_dw = nx_cmd_len(cb);
        const uint32_t *cmd = nx_cmd_data(cb);
        for (size_t i = 0; i < n_dw; i++)
            batch[i] = cmd[i];
        __sync_synchronize();

        const nx::ExecBo objs[4] = {
            { code_bo, kCodeVa, false },
            { in_bo, kTargetVa, false },
            { out_bo, kOutputVa, true },     // 被写对象
            { batch_bo, kBatchVa, false },   // batch 必须在最后
        };
        ret = dev.exec_softpin(objs, 4, (uint32_t)(n_dw * sizeof(uint32_t)),
                               nx::Engine::Render, ctx);
        if (ret == 0)
            ret = dev.wait(batch_bo, 2'000'000'000LL);
        __sync_synchronize();

        if (ret) {
            std::fprintf(stderr, "m0_compute_fill: submit/wait: %s (%d)\n",
                         std::strerror(-ret), ret);
            rc = 1;
        } else {
            size_t bad = 0;
            for (size_t i = 0; i < kFillBytes; i++) {
                if (out[i] != pattern[i]) {
                    if (bad < 8) {
                        std::fprintf(stderr,
                                     "m0_compute_fill: mismatch at byte %zu: got 0x%02x want 0x%02x\n",
                                     i, (unsigned)out[i], (unsigned)pattern[i]);
                    }
                    bad++;
                }
            }
            if (bad) {
                std::fprintf(stderr, "m0_compute_fill: %zu/%zu bytes mismatch\n", bad, kFillBytes);
                rc = 1;
            } else {
                std::printf("compute    : code_live=%zu bytes, output 0x%02x..0x%02x readback ok\n",
                            bin.size, (unsigned)out[0], (unsigned)out[kFillBytes - 1]);
                std::printf("m0_compute_fill: ok\n");
            }
        }
    }

    dev.bo_unmap((void *)batch, kBoSize);
    dev.bo_unmap((void *)out, kBoSize);
    dev.bo_unmap((void *)in, kBoSize);
    dev.bo_unmap((void *)code, kBoSize);
    dev.bo_close(batch_bo);
    dev.bo_close(out_bo);
    dev.bo_close(in_bo);
    dev.bo_close(code_bo);
    dev.context_destroy(ctx);
    nx_cmd_destroy(cb);
    nx_shader_bin_destroy(&bin);
    return rc;
}

} // namespace

int main(int argc, char **argv)
{
    if (argc > 1 && std::strcmp(argv[1], "m0_compile_cs") == 0)
        return run_m0_compile_cs();
    if (argc > 1 && std::strcmp(argv[1], "m0_compute_fill") == 0)
        return run_m0_compute_fill(argc > 2 ? argv[2] : "/dev/dri/renderD128");
    if (argc > 1 && std::strcmp(argv[1], "probe") == 0)
        return run_probe(argc > 2 ? argv[2] : "/dev/dri/renderD128");
    return run_probe(argc > 1 ? argv[1] : "/dev/dri/renderD128");
}
