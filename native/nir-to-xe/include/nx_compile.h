/* SPDX-License-Identifier: BSD-2-Clause */
/* NativeXe — NIR -> Xe-LPG ISA 接口（骨架）。 */
#pragma once

#include <stddef.h>
#include <stdint.h>

#include "nx_air.h"

struct nir_shader;   /* Mesa NIR；调用方自己包含 Mesa 的 nir/nir.h */
struct nir_shader_compiler_options;

#ifdef __cplusplus
extern "C" {
#endif

/* 目标设备。先只支持 Arc 130T（8086:7D51）。 */
typedef struct nx_devinfo {
    uint16_t pci_vendor;     /* 0x8086 */
    uint16_t pci_device;     /* 0x7D51 */
    uint16_t graphics_ver;   /* GMD_ID graphics，×100：12.70 -> 1270 */
    uint16_t xe_cores;       /* 7 */
    uint16_t eu_count;       /* 112 */
    uint16_t reserved;
    uint32_t l3_size;        /* 字节；0 = 未知（需要时从 i915 查） */
} nx_devinfo;

/* 编译产物。nx_compile 负责分配，nx_shader_bin_destroy 释放。 */
typedef struct nx_shader_bin {
    uint8_t *code;           /* Xe 机器码 */
    size_t size;
    uint32_t simd;           /* 8 / 16 / 32 */
    uint32_t dispatch_width;
    uint32_t reg_count;      /* GRF 寄存器数 */
    uint32_t slm_size;       /* shared local memory，字节 */
    uint32_t surface_count;  /* 绑定表：surface 槽数 */
    uint32_t sampler_count;  /* 绑定表：sampler 槽数 */
    uint32_t push_count;     /* push 常量 dword 数 */
    uint32_t threads;        /* 每个 thread group 的实际线程数（dispatch.threads） */
    uint32_t right_mask;     /* COMPUTE_WALKER.ExecutionMask */
    uint32_t local_size[3];  /* workgroup size */
    uint32_t max_threads;    /* CFE_STATE.MaximumNumberofThreads */
    uint32_t generate_local_id; /* brw_cs_prog_data.generate_local_id 位图 */
    uint32_t walk_order;     /* brw_cs_prog_data.walk_order */
} nx_shader_bin;

void nx_devinfo_init_arc130t(nx_devinfo *d);
void nx_shader_bin_destroy(nx_shader_bin *b);

/* 取 Intel brw 后端给指定 stage 的 NIR compiler options（供 air-to-nir 生成 NIR 用）。
 * 指针在进程生命周期内有效；不支持/初始化失败返回 NULL。 */
const struct nir_shader_compiler_options *nx_compile_nir_options(nx_air_stage stage);

/* NIR -> Xe-LPG ISA。成功返回 0。失败返回 -errno，并在 err 写原因。 */
int nx_compile(nx_air_stage stage, const nx_devinfo *dev, struct nir_shader *nir,
               nx_shader_bin *out, char *err, size_t errlen);

/* M0 自测 shader：每个 invocation 从 InlineData 读入/输出指针，把 64 个 dword
 * 从输入 buffer 复制到输出 buffer。调用方用 nx_nir_destroy 释放。 */
int nx_build_m0_fill_shader(const nx_devinfo *dev, struct nir_shader **out,
                            char *err, size_t errlen);
void nx_nir_destroy(struct nir_shader *nir);

/* 取 Xe-LPG 默认 MOCS（ISL isl_mocs(..., 0, false)），给 SBA/COMPUTE_WALKER 用。 */
uint32_t nx_mocs_default(const nx_devinfo *dev);

#ifdef __cplusplus
}
#endif

