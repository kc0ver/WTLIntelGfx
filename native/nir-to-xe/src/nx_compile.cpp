// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NIR -> Xe-LPG ISA（骨架，M0 实现）。
//
// 这里只做“适配”：把 nx_devinfo 变成 Mesa intel/compiler 需要的设备描述，
// 按 stage 调 brw_compile_*，把 prog_data 里的元数据抄进 nx_shader_bin。
// 真正的指令选择、寄存器分配都在 Mesa 的 intel/compiler 里。
//
// 以锁定的 Mesa 提交为准（见 docs/native/dependencies.md），不要凭记忆写函数签名：
//   - struct brw_compiler *brw_compiler_create(void *mem_ctx, const struct intel_device_info *devinfo);
//   - brw_compile_cs / brw_compile_vs / brw_compile_fs(...) -> const unsigned *bin
//   - 元数据在 struct brw_stage_prog_data（如 dispatch_width、total_grf、slm_size ...）

#include "nx_compile.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern "C" void nx_devinfo_init_arc130t(nx_devinfo *d)
{
    memset(d, 0, sizeof(*d));
    d->pci_vendor = 0x8086;
    d->pci_device = 0x7D51;
    d->graphics_ver = 1270;   /* GMD_ID graphics 12.70 */
    d->xe_cores = 7;          /* Arc 130T：7 Xe-core */
    d->eu_count = 112;        /* 7 × 16 EU */
    d->l3_size = 0;
}

extern "C" void nx_shader_bin_destroy(nx_shader_bin *b)
{
    if (!b)
        return;
    free(b->code);
    memset(b, 0, sizeof(*b));
}

extern "C" int nx_compile(nx_air_stage stage, const nx_devinfo *dev, struct nir_shader *nir,
                          nx_shader_bin *out, char *err, size_t errlen)
{
    (void)stage;
    (void)dev;
    (void)nir;
    (void)out;
    if (err && errlen)
        snprintf(err, errlen, "nx_compile: not implemented (M0)");
    return -ENOSYS;
}
