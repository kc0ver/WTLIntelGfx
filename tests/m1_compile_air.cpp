// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M1 CPU 侧检查：把一个 .metallib 里的 compute 入口点走完
// AIR → NIR → Xe-LPG 机器码（不碰 GPU/kext）。
//
//   tests/m1_compile_air <path.metallib> [function_name]
//
// 不带 function_name 时列出所有入口点并编译第一个 compute 函数。
// 适合在加载 XeGfx 内核栈之前验证 air-to-nir / nir-to-xe。

#include "nx_air.h"
#include "nx_compile.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vector>

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s <metallib> [function]\n", argv[0]);
        return 2;
    }
    FILE *f = fopen(argv[1], "rb");
    if (!f) {
        perror("open");
        return 2;
    }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    std::vector<unsigned char> buf((size_t)n);
    if (fread(buf.data(), 1, buf.size(), f) != buf.size()) {
        fclose(f);
        fprintf(stderr, "read failed\n");
        return 2;
    }
    fclose(f);

    char err[512] = {};
    nx_air_module *m = nx_air_parse(buf.data(), buf.size(), err, sizeof(err));
    if (!m) {
        fprintf(stderr, "nx_air_parse: %s\n", err);
        return 1;
    }
    const char *want = argc > 2 ? argv[2] : NULL;
    printf("%s: %zu functions\n", argv[1], nx_air_function_count(m));
    int rc = 1;
    for (size_t i = 0; i < nx_air_function_count(m); i++) {
        const char *name = nx_air_function_name(m, i);
        nx_air_stage st = nx_air_function_stage(m, i);
        if (!want || strcmp(name, want) == 0)
            printf("  [%zu] %s stage=%s\n", i, name,
                   st == NX_AIR_STAGE_VERTEX ? "vertex" :
                   st == NX_AIR_STAGE_FRAGMENT ? "fragment" : "kernel");
        if (st != NX_AIR_STAGE_KERNEL)
            continue;
        if (want && strcmp(name, want) != 0)
            continue;

        const struct nir_shader_compiler_options *opts =
            nx_compile_nir_options(NX_AIR_STAGE_KERNEL);
        if (!opts) {
            fprintf(stderr, "nx_compile_nir_options failed\n");
            break;
        }
        nx_air_options aopts = {};
        aopts.local_size[0] = 64;
        aopts.local_size[1] = 1;
        aopts.local_size[2] = 1;
        struct nir_shader *nir = nx_air_to_nir_ex(m, i, opts, &aopts, err, sizeof(err));
        if (!nir) {
            fprintf(stderr, "%s: AIR->NIR failed: %s\n", name, err);
            if (want)
                break;
            continue;
        }
        nx_devinfo dev;
        nx_devinfo_init_arc130t(&dev);
        nx_shader_bin bin = {};
        int ret = nx_compile(NX_AIR_STAGE_KERNEL, &dev, nir, &bin, err, sizeof(err));
        nx_nir_destroy(nir);
        if (ret != 0) {
            fprintf(stderr, "%s: NIR->Xe failed: %s\n", name, err);
            if (want)
                break;
            continue;
        }
        printf("COMPILED: %s size=%zu simd=%u threads=%u grf=%u slm=%u\n",
               name, bin.size, bin.simd, bin.threads, bin.reg_count, bin.slm_size);
        nx_shader_bin_destroy(&bin);
        rc = 0;
        break;
    }
    nx_air_module_destroy(m);
    return rc;
}
