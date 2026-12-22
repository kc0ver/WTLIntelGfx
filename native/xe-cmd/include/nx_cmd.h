/* SPDX-License-Identifier: BSD-2-Clause */
/* NativeXe — genxml 命令流（骨架）。 */
#pragma once

#include <stddef.h>
#include <stdint.h>

#include "nx_compile.h"

#ifdef __cplusplus
extern "C" {
#endif

/* dword 命令缓冲区。opaque。 */
typedef struct nx_cmd_buf nx_cmd_buf;

nx_cmd_buf *nx_cmd_create(size_t initial_dwords);
void nx_cmd_destroy(nx_cmd_buf *c);

size_t nx_cmd_len(const nx_cmd_buf *c);          /* 当前 dword 数 */
const uint32_t *nx_cmd_data(const nx_cmd_buf *c);

int nx_cmd_emit(nx_cmd_buf *c, uint32_t dword);
int nx_cmd_emit_array(nx_cmd_buf *c, const uint32_t *dw, size_t n);

/* Intel MI 命令。3DSTATE_* / MEDIA_* 等由 src/nx_state_*.cpp 用 genxml 打包后 emit。 */
int nx_cmd_noop(nx_cmd_buf *c, unsigned count);
int nx_cmd_batch_end(nx_cmd_buf *c);             /* MI_BATCH_BUFFER_END = 0x05000000 */

/* Xe-LPG（GFX 12.7 / 0x7D51）compute 提交描述。
 * 字段来自 nx_compile 的 nx_shader_bin + 提交侧 BO 地址/调度配置。 */
typedef struct nx_cmd_compute {
    uint64_t code_addr;        /* shader code BO 的 GPU VA（64KB 对齐） */
    size_t code_size;          /* code BO 大小，字节 */
    uint32_t simd;             /* 8 / 16 / 32（写入 SIMDSize/MessageSIMD） */
    uint32_t threads;          /* NumberofThreadsinGPGPUThreadGroup（dispatch.threads） */
    uint32_t right_mask;       /* COMPUTE_WALKER.ExecutionMask */
    uint32_t local_size[3];    /* LocalX/Y/ZMaximum = size - 1 */
    uint32_t num_groups[3];    /* ThreadGroupIDX/Y/ZDimension */
    uint32_t max_threads;      /* CFE_STATE.MaximumNumberofThreads */
    uint32_t generate_local_id;/* EmitLocal 位图（bit0 X / bit1 Y / bit2 Z） */
    uint32_t walk_order;       /* WalkOrder */
    uint32_t inline_data[8];   /* COMPUTE_WALKER_BODY.InlineData[0..7] */
    uint32_t inline_dwords;    /* 实际 inline dword 数（0..8） */
    uint32_t mocs;             /* isl_mocs 给出的非零 MOCS */
} nx_cmd_compute;

/* 追加完整 compute 状态包：
 *   PIPE_CONTROL(pre-flush) -> STATE_BASE_ADDRESS ->
 *   PIPELINE_SELECT(GPGPU) -> CFE_STATE -> COMPUTE_WALKER ->
 *   PIPE_CONTROL(post-flush)。
 * 成功返回 0；失败返回负 errno。 */
int nx_cmd_emit_compute(nx_cmd_buf *c, const nx_cmd_compute *s);

/* ---- M2：3D render pass（单 color attachment、linear、1x MSAA、无深度/混合/纹理）---- */

#define NX_CMD_RT_RGBA8 1u  /* ISL_FORMAT_R8G8B8A8_UNORM */
#define NX_CMD_RT_BGRA8 2u  /* ISL_FORMAT_B8G8R8A8_UNORM */

/* GPU 可见的状态内存（surface state、dynamic state、绑定表）由调用方提供：
 * 一块 16KB、页对齐、WC 映射的 BO；map 与 gpu_addr 指向同一块内存。 */
#define NX_CMD_STATE_MEM_SIZE 16384
typedef struct nx_cmd_state_mem {
    void *map;
    uint64_t gpu_addr;
    uint32_t pci_device;    /* 0x7D51（Arc 130T，供 intel_device_info / ISL） */
} nx_cmd_state_mem;

typedef struct nx_cmd_render_target {
    uint64_t addr;          /* color surface base GPU VA（页对齐） */
    uint32_t width;         /* pixels */
    uint32_t height;
    uint32_t pitch;         /* bytes per row（IOSurface 的 bpr 或 BO 对齐后的行距） */
    uint32_t format;        /* NX_CMD_RT_* */
    uint32_t mocs;
} nx_cmd_render_target;

typedef struct nx_cmd_pipeline_3d {
    uint64_t vs_addr;       /* VS code BO GPU VA */
    size_t vs_size;
    nx_vs_meta vs;
    uint64_t ps_addr;       /* FS code BO GPU VA */
    size_t ps_size;
    nx_ps_meta ps;
} nx_cmd_pipeline_3d;

#define NX_CMD_MAX_VERTEX_ATTRIBUTES 16

typedef struct nx_cmd_vertex_buffer {
    uint64_t addr;
    uint32_t size;           /* bytes accessible starting at addr */
    uint32_t stride;
} nx_cmd_vertex_buffer;

typedef struct nx_cmd_vertex_attribute {
    uint32_t offset;
    uint32_t components;     /* 1–4 float32 components */
} nx_cmd_vertex_attribute;

typedef struct nx_cmd_constant_buffer {
    uint64_t addr;
    uint32_t size;
} nx_cmd_constant_buffer;

typedef enum nx_cmd_blend_factor {
    NX_BLEND_ZERO, NX_BLEND_ONE,
    NX_BLEND_SRC_COLOR, NX_BLEND_INV_SRC_COLOR,
    NX_BLEND_SRC_ALPHA, NX_BLEND_INV_SRC_ALPHA,
    NX_BLEND_DST_COLOR, NX_BLEND_INV_DST_COLOR,
    NX_BLEND_DST_ALPHA, NX_BLEND_INV_DST_ALPHA,
    NX_BLEND_SRC_ALPHA_SATURATE,
    NX_BLEND_CONST_COLOR, NX_BLEND_INV_CONST_COLOR,
    NX_BLEND_CONST_ALPHA, NX_BLEND_INV_CONST_ALPHA,
    NX_BLEND_FACTOR_COUNT
} nx_cmd_blend_factor;

typedef enum nx_cmd_blend_op {
    NX_BLEND_ADD, NX_BLEND_SUBTRACT, NX_BLEND_REVERSE_SUBTRACT,
    NX_BLEND_MIN, NX_BLEND_MAX, NX_BLEND_OP_COUNT
} nx_cmd_blend_op;

typedef struct nx_cmd_blend {
    uint8_t enabled;
    uint8_t disable_mask; /* RGBA bits 0..3 for components with writes disabled. */
    nx_cmd_blend_factor src_rgb, dst_rgb, src_alpha, dst_alpha;
    nx_cmd_blend_op rgb_op, alpha_op;
} nx_cmd_blend;

typedef struct nx_cmd_index_buffer {
    uint64_t addr;
    uint32_t size;
    uint32_t index_size;    /* 2 or 4 bytes; zero for a sequential draw. */
    int32_t base_vertex;
} nx_cmd_index_buffer;

typedef struct nx_cmd_draw_3d {
    const nx_cmd_state_mem *state;
    nx_cmd_render_target rt;
    nx_cmd_pipeline_3d pipe;
    uint32_t x, y, width, height;   /* viewport/scissor（像素），M2 传整张 RT */
    uint32_t vertex_count;          /* 3 */
    uint32_t instance_count;        /* 1 */
    uint32_t base_instance;
    uint32_t first_vertex;          /* 0 */
    uint32_t topology;              /* 0 = triangle list */
    uint32_t flip_y;                /* 1 = Metal NDC（+Y 向上）：viewport m11 取负 */
    nx_cmd_vertex_buffer vertex_buffer;
    nx_cmd_vertex_attribute attributes[NX_CMD_MAX_VERTEX_ATTRIBUTES]; /* packed VS inputs */
    nx_cmd_render_target sampled_texture; /* addr == 0 if FS has no texture */
    uint32_t sampler_min_linear;
    uint32_t sampler_mag_linear;
    float sampler_max_lod;
    nx_cmd_constant_buffer vs_constants[NX_MAX_RENDER_BUFFERS];
    nx_cmd_constant_buffer ps_constants[NX_MAX_RENDER_BUFFERS];
    nx_cmd_index_buffer indices;
    nx_cmd_blend blend;
    float blend_color[4];
} nx_cmd_draw_3d;

/* 发一次完整 3D 绘制（M2 每次全量重发状态）：
 *   PIPE_CONTROL(pre) -> PIPELINE_SELECT(3D) -> PIPE_CONTROL -> STATE_BASE_ADDRESS ->
 *   失效 PIPE_CONTROL -> 3DSTATE_BINDING_TABLE_POOL_ALLOC + 失效 -> L3ALLOC/URB ->
 *   3DSTATE_VS/HS/TE/DS/STREAMOUT/GS/CLIP/SF/RASTER/SBE/WM/PS/PS_EXTRA/BLEND/CC/...
 *   -> 3DSTATE_VERTEX_ELEMENTS/VF -> 绑定表指针 -> 3DPRIMITIVE -> PIPE_CONTROL(post flush)。
 * 同时把 surface state / dynamic state / 绑定表写进 state->map。
 * 成功返回 0；失败返回负 -errno。 */
int nx_cmd_render_draw(nx_cmd_buf *c, const nx_cmd_draw_3d *d);

/* 结束 render pass 的收尾刷新（当前 nx_cmd_render_draw 已在每次 draw 末尾发过，
 * 留作 M3 多 draw 后只发一次 flush 的入口）。 */
int nx_cmd_render_end(nx_cmd_buf *c);

#ifdef __cplusplus
}
#endif
