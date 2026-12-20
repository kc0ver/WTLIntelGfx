/* SPDX-License-Identifier: BSD-2-Clause */
/* NativeXe — Metal 状态 -> 计划（骨架）。 */
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* 一个 nx_plan 对应一个 encoder 的一段工作。opaque。 */
typedef struct nx_plan nx_plan;

typedef enum nx_plan_op_kind {
    NX_PLAN_OP_CLEAR = 1,   /* render pass clear（load action = Clear） */
    NX_PLAN_OP_DISPATCH,    /* compute dispatch */
    NX_PLAN_OP_DRAW,        /* 3D draw */
    NX_PLAN_OP_COPY,        /* blit / copy / fill */
    NX_PLAN_OP_BARRIER,     /* fence / 资源 hazard */
} nx_plan_op_kind;

nx_plan *nx_plan_create(void);
void nx_plan_destroy(nx_plan *p);

/* TODO(M1/M2): 具体的 op 构造函数与字段（管线、绑定表、BO 列表、绘制参数）。
 * 签名等接 Metal 编码器时再定：
 *   int nx_plan_dispatch(nx_plan *p, ...);
 *   int nx_plan_clear(nx_plan *p, ...);
 *   int nx_plan_draw(nx_plan *p, ...);
 * 然后由 xe-cmd 的 nx_plan_emit(...) 消费。 */

#ifdef __cplusplus
}
#endif
