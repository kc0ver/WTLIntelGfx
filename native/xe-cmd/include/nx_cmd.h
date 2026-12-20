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

#ifdef __cplusplus
}
#endif
