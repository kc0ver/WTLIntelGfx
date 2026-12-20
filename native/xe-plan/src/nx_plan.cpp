// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — Metal 状态 -> 计划（骨架，M1 实现）。

#include "nx_plan.h"

#include <stdlib.h>

struct nx_plan {
    int reserved;   /* 占位；op 列表在 M1 里加 */
};

extern "C" nx_plan *nx_plan_create(void)
{
    return (nx_plan *)calloc(1, sizeof(nx_plan));
}

extern "C" void nx_plan_destroy(nx_plan *p)
{
    free(p);
}
