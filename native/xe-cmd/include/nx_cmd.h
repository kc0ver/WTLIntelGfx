/* SPDX-License-Identifier: BSD-2-Clause */
/* NativeXe — genxml 命令流（骨架）。 */
#pragma once

#include <stddef.h>
#include <stdint.h>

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

#ifdef __cplusplus
}
#endif
