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

/* M2：3D 阶段（VS / FS）给 xe-cmd 打包 3DSTATE_VS / SBE / WM / PS 的元数据，
 * 全部由 nx_compile 从 Mesa brw_vs_prog_data / brw_fs_prog_data 抄出。 */
#define NX_MAX_VARYING_SOURCES 16
#define NX_MAX_USER_VARYINGS 32
#define NX_MAX_RENDER_BUFFERS 31 /* Metal buffer slot space 0..30 (ANGLE/Metal uses 16..30) */
#define NX_MAX_RENDER_TEXTURES 256 /* Metal 纹理槽空间（QuartzCore 用到 192+） */
#define NX_MAX_RENDER_SAMPLERS 16  /* 硬件 sampler 表上限 */
#define NX_RENDER_CONSTANT_MAX_SIZE 65536u
#define NX_RENDER_PS_CONSTANT_BTI 2u /* no longer used; FS BTI 布局由 constant_bti/texture_bti 决定 */

typedef struct nx_vs_meta {
    uint32_t simd8_dispatch;      /* 3DSTATE_VS.SIMD8DispatchEnable */
    uint32_t dispatch_grf_start;  /* DispatchGRFStartRegisterForURBData */
    uint32_t urb_read_length;     /* VertexURBEntryReadLength */
    uint32_t urb_entry_size;      /* 64B 单位，URB 分配用 */
    uint32_t uses_vertexid;
    uint32_t uses_instanceid;
    uint32_t uses_firstvertex;
    uint32_t uses_baseinstance;
    uint32_t uses_drawid;
    uint32_t clip_distance_mask;
    uint32_t cull_distance_mask;
    uint32_t max_threads_minus1;  /* devinfo.max_vs_threads - 1 */
    uint32_t input_count;         /* 实际活跃的 VS URB 顶点输入槽数（连续 0..count-1） */
    uint32_t attribute_mask;      /* 最终 load_input 用到的 Metal attribute(N) 位掩码 */
    uint8_t input_metal_index[16]; /* URB 输入槽 i 对应的 Metal attribute 索引（上限 NX_CMD_MAX_VERTEX_ATTRIBUTES） */
    uint8_t varying_slots[NX_MAX_USER_VARYINGS]; /* VS URB slot + 1, indexed by user varying */
} nx_vs_meta;

typedef struct nx_ps_meta {
    uint32_t dispatch_8;
    uint32_t dispatch_16;
    uint32_t dispatch_32;
    uint32_t dispatch_multi;      /* 3DSTATE_PS.DualSIMD8DispatchEnable（M2 为 0） */
    uint32_t grf_start_8;
    uint32_t grf_start_16;
    uint32_t grf_start_32;
    uint32_t prog_offset_8;
    uint32_t prog_offset_16;
    uint32_t prog_offset_32;
    uint32_t num_varying_inputs;
    uint32_t flat_inputs;
    uint32_t point_coord_inputs;
    uint32_t uses_vmask;
    uint32_t uses_omask;
    uint32_t computed_depth_mode;
    uint32_t computed_stencil;
    uint32_t persample_dispatch;
    uint32_t uses_pos_offset;
    uint32_t uses_src_depth;
    uint32_t uses_src_w;
    uint32_t uses_kill;
    uint32_t pulls_bary;
    uint32_t uses_nonperspective_interp_modes;
    uint32_t barycentric_interp_modes;
    uint32_t max_threads_per_psd_minus1; /* devinfo.max_threads_per_psd - 1 */
    uint32_t color_target_count;         /* 活跃 color render target 数量（0/1 = 单 RT0；2 = RT0+RT1） */
    uint8_t varying_locations[NX_MAX_VARYING_SOURCES]; /* user varying + 1, indexed by FS input */
} nx_ps_meta;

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
    nx_vs_meta vs;           /* M2：仅 vertex stage 有效 */
    nx_ps_meta ps;           /* M2：仅 fragment stage 有效 */
    uint32_t constant_min_size[NX_MAX_RENDER_BUFFERS]; /* bytes required at each Metal buffer slot */
    uint8_t constant_bti[NX_MAX_RENDER_BUFFERS]; /* Metal buffer slot -> stage BTI (0xff unused) */
    uint8_t texture_bti[NX_MAX_RENDER_TEXTURES]; /* Metal texture slot -> BTI (0 unused) */
    uint8_t texture_dimension[NX_MAX_RENDER_TEXTURES]; /* 1 = 1D array, 2 = 2D, 3 = 3D */
    uint8_t uses_buffer_table; /* compute：buffer 槽 >= 4 或使用 num_workgroups 时经 InlineData[0..1] 指向指针表 */
    uint8_t uses_num_workgroups; /* compute：InlineData[2..4] 携带 num_groups[0..2] */
    uint8_t uses_barrier;        /* compute：使用工作组 barrier（NumberOfBarriers） */
    uint32_t sampler_used_mask; /* bit N = hardware sampler slot N referenced */
    uint8_t inline_sampler_slots[NX_AIR_MAX_INLINE_SAMPLERS]; /* hardware slot, 0xff unused */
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

