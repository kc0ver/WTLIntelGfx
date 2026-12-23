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

/* ---- M2/M3：3D render pass（单 color attachment、linear、1x MSAA；支持顶点/索引/混合/常量/
 * 多纹理与采样器/深度与模板附件）---- */

#define NX_CMD_RT_RGBA8 1u  /* ISL_FORMAT_R8G8B8A8_UNORM */
#define NX_CMD_RT_BGRA8 2u  /* ISL_FORMAT_B8G8R8A8_UNORM */
#define NX_CMD_RT_BGR10A2 3u /* ISL_FORMAT_B10G10R10A2_UNORM */
#define NX_CMD_TEX_R32F 4u   /* ISL_FORMAT_R32_FLOAT */
#define NX_CMD_FMT_RGBA8_SRGB 5u
#define NX_CMD_FMT_BGRA8_SRGB 6u
#define NX_CMD_FMT_R8_UNORM 7u
#define NX_CMD_FMT_R8_UINT 8u
#define NX_CMD_FMT_R8_SINT 9u
#define NX_CMD_FMT_RG8_UNORM 10u
#define NX_CMD_FMT_RG8_UINT 11u
#define NX_CMD_FMT_R16_UNORM 12u
#define NX_CMD_FMT_R16_FLOAT 13u
#define NX_CMD_FMT_R16_UINT 14u
#define NX_CMD_FMT_RG16_UNORM 15u
#define NX_CMD_FMT_RG16_FLOAT 16u
#define NX_CMD_FMT_RG16_UINT 17u
#define NX_CMD_FMT_RGBA16_FLOAT 18u
#define NX_CMD_FMT_RGBA16_UINT 19u
#define NX_CMD_FMT_RGBA8_UINT 20u
#define NX_CMD_FMT_R32_UINT 21u
#define NX_CMD_FMT_RG32_FLOAT 22u
#define NX_CMD_FMT_RGBA32_FLOAT 23u

/* 深度/模板附件格式（Tile4，1x MSAA）。 */
typedef enum nx_cmd_depth_format {
    NX_CMD_DS_DEPTH32_FLOAT = 1,           /* R32_FLOAT */
    NX_CMD_DS_DEPTH16_UNORM = 2,           /* R16_UNORM */
    NX_CMD_DS_STENCIL8 = 3,                /* R8_UINT，仅模板 */
    NX_CMD_DS_DEPTH32_FLOAT_STENCIL8 = 4,  /* R32_FLOAT + R8_UINT */
    NX_CMD_DS_DEPTH24_UNORM_STENCIL8 = 5,  /* R24_UNORM_X8_TYPELESS + R8_UINT */
    NX_CMD_DS_DEPTH16_UNORM_STENCIL8 = 6,  /* R16_UNORM + R8_UINT */
} nx_cmd_depth_format;

/* 比较函数与 Metal MTLCompareFunction 同序。 */
typedef enum nx_cmd_compare {
    NX_CMP_NEVER = 0,
    NX_CMP_LESS = 1,
    NX_CMP_EQUAL = 2,
    NX_CMP_LEQUAL = 3,
    NX_CMP_GREATER = 4,
    NX_CMP_NOTEQUAL = 5,
    NX_CMP_GEQUAL = 6,
    NX_CMP_ALWAYS = 7,
    NX_CMP_COUNT
} nx_cmd_compare;

/* 模板操作与 Metal MTLStencilOperation 同序。 */
typedef enum nx_cmd_stencil_op {
    NX_STENCIL_KEEP = 0,
    NX_STENCIL_ZERO = 1,
    NX_STENCIL_REPLACE = 2,
    NX_STENCIL_INCR_CLAMP = 3,
    NX_STENCIL_DECR_CLAMP = 4,
    NX_STENCIL_INVERT = 5,
    NX_STENCIL_INCR_WRAP = 6,
    NX_STENCIL_DECR_WRAP = 7,
    NX_STENCIL_OP_COUNT
} nx_cmd_stencil_op;

typedef struct nx_cmd_stencil_face {
    uint8_t compare;        /* nx_cmd_compare */
    uint8_t fail;           /* nx_cmd_stencil_op */
    uint8_t depth_fail;     /* nx_cmd_stencil_op */
    uint8_t pass;           /* nx_cmd_stencil_op */
    uint8_t read_mask;
    uint8_t write_mask;
} nx_cmd_stencil_face;

typedef struct nx_cmd_depth_stencil {
    uint32_t format;        /* nx_cmd_depth_format；0 = 无深度/模板附件 */
    uint32_t has_depth;     /* format 是否含深度 */
    uint32_t has_stencil;   /* format 是否含模板 */
    uint64_t depth_addr;    /* 深度 surface 基址（1 MiB 对齐） */
    uint64_t stencil_addr;  /* 独立模板 surface 基址（1 MiB 对齐） */
    uint32_t width;
    uint32_t height;
    uint32_t depth_test;    /* DepthTestEnable */
    uint32_t depth_write;   /* DepthBufferWriteEnable */
    uint32_t depth_compare; /* nx_cmd_compare */
    uint32_t stencil_test;  /* StencilTestEnable */
    uint32_t stencil_write; /* StencilBufferWriteEnable */
    uint32_t double_sided;
    uint32_t ref_front;
    uint32_t ref_back;
    nx_cmd_stencil_face front;
    nx_cmd_stencil_face back;
    uint32_t bounds_enable;
    float bounds_min;
    float bounds_max;
} nx_cmd_depth_stencil;

/* 查询深度/模板附件在目标设备上的 BO 需求（字节，0 表示不含该平面）。 */
int nx_cmd_depth_surface_size(uint32_t pci_device, uint32_t format,
                              uint32_t width, uint32_t height,
                              size_t *depth_size, size_t *stencil_size);

/* GPU 可见的状态内存（surface state、dynamic state、绑定表）由调用方提供：
 * 一块 16KB、页对齐、WC 映射的 BO；map 与 gpu_addr 指向同一块内存。 */
#define NX_CMD_STATE_MEM_SIZE 65536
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
    uint32_t format;        /* NX_CMD_RT_* / NX_CMD_TEX_* */
    uint32_t mocs;
    uint32_t dim_1d;        /* 1 = 1D surface (1D / 1D array texture) */
    uint32_t array_len;     /* 1 for 2D; >1 for 1D array */
    uint32_t levels;        /* mip 级数（0/1 = 单级）；RT 只渲染 level 0，采样可访问全部级 */
    uint64_t offset;        /* texture byte offset within a linear buffer BO */
    uint64_t buffer_size;   /* backing BO bytes when using a buffer view */
    uint32_t volume_depth;  /* nonzero for a 3D sampling surface */
} nx_cmd_render_target;

/* 线性 2D 纹理（含 mip 链）的 ISL 布局。offset/pitch 都是字节；
 * 行距对各级相同，每级有效像素为 width×height。 */
typedef struct nx_cmd_texture_level {
    uint64_t offset;        /* 相对纹理基址的字节偏移 */
    uint32_t width;
    uint32_t height;
    uint32_t pitch;         /* bytes per row */
} nx_cmd_texture_level;

/* 查询线性 2D 纹理（width×height，levels 级 mip）在目标设备上的 BO 需求
 * 与各级布局（与 RENDER_SURFACE_STATE 使用的 ISL 布局一致）。
 * levels_out 至少能放 max_levels 项；成功返回 0。 */
int nx_cmd_texture_layout(uint32_t pci_device, uint32_t format,
                          uint32_t width, uint32_t height, uint32_t levels,
                          size_t *total_size, nx_cmd_texture_level *levels_out,
                          uint32_t max_levels);
int nx_cmd_volume_layout(uint32_t pci_device, uint32_t format,
                         uint32_t width, uint32_t height, uint32_t depth,
                         size_t *total_size, uint32_t *pitch, size_t *slice_pitch);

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

typedef enum nx_cmd_vertex_format {
    NX_VERTEX_FLOAT1 = 1,
    NX_VERTEX_FLOAT2,
    NX_VERTEX_FLOAT3,
    NX_VERTEX_FLOAT4,
    NX_VERTEX_UCHAR4_NORMALIZED,
} nx_cmd_vertex_format;

typedef struct nx_cmd_vertex_attribute {
    uint32_t offset;
    nx_cmd_vertex_format format;
} nx_cmd_vertex_attribute;

typedef struct nx_cmd_constant_buffer {
    uint64_t addr;
    uint32_t size;
    uint8_t bti;             /* stage binding table index（>0 for PS，0 起 for VS） */
} nx_cmd_constant_buffer;

/* 采样器坐标模式（与 Metal MTLSamplerAddressMode 同序）。 */
typedef enum nx_cmd_address_mode {
    NX_ADDR_CLAMP_TO_EDGE = 0,
    NX_ADDR_MIRROR_CLAMP_TO_EDGE = 1,
    NX_ADDR_REPEAT = 2,
    NX_ADDR_MIRROR_REPEAT = 3,
    NX_ADDR_CLAMP_TO_ZERO = 4,
    NX_ADDR_CLAMP_TO_BORDER = 5,
    NX_ADDR_COUNT
} nx_cmd_address_mode;

typedef enum nx_cmd_border_color {
    NX_BORDER_TRANSPARENT_BLACK = 0,
    NX_BORDER_OPAQUE_BLACK = 1,
    NX_BORDER_OPAQUE_WHITE = 2,
} nx_cmd_border_color;

typedef struct nx_cmd_sampler {
    uint8_t present;
    uint8_t normalized;
    uint8_t min_linear;
    uint8_t mag_linear;
    uint8_t mip_filter;      /* 0 = none, 1 = nearest, 2 = linear */
    uint8_t address_u;       /* nx_cmd_address_mode */
    uint8_t address_v;
    uint8_t address_w;
    uint8_t border_color;    /* nx_cmd_border_color */
    uint8_t max_anisotropy;  /* 1..16 */
    float lod_min;
    float lod_max;
    float lod_bias;
} nx_cmd_sampler;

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
    uint32_t have_scissor;          /* 1 = 使用下面的 scissor 矩形，否则 scissor = viewport */
    uint32_t scissor_x, scissor_y, scissor_width, scissor_height;
    nx_cmd_vertex_buffer vertex_buffer;
    nx_cmd_vertex_attribute attributes[NX_CMD_MAX_VERTEX_ATTRIBUTES]; /* packed VS inputs */
    nx_cmd_render_target sampled_textures[NX_MAX_RENDER_TEXTURES]; /* indexed by Metal texture slot */
    uint8_t texture_bti[NX_MAX_RENDER_TEXTURES]; /* BTI per texture slot; 0 = unused */
    nx_cmd_sampler samplers[NX_MAX_RENDER_SAMPLERS]; /* indexed by sampler slot */
    nx_cmd_depth_stencil ds;              /* format == 0 表示无深度/模板附件 */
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
