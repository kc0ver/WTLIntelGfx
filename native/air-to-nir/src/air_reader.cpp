// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — AIR / .metallib 容器解析（骨架，M1 实现）。
//
// TODO(M1):
//   1. 解析 .metallib 外层容器：魔数、版本、入口点表、每入口的 AIR 段（压缩/未压缩两种形态）。
//   2. 解析 AIR bitcode 模块：函数/全局、入口点、反射信息（stage、buffer/texture 绑定、vertex 属性）。
//   3. 填充 nx_air_module：入口点数组 { name, stage, 指向模块数据的 slice }。

#include "nx_air.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct nx_air_function {
    char *name;
    nx_air_stage stage;
    const uint8_t *data;
    size_t size;
};

struct nx_air_module {
    const uint8_t *data;
    size_t size;
    struct nx_air_function *funcs;
    size_t n_funcs;
};

extern "C" nx_air_module *nx_air_parse(const void *data, size_t size, char *err, size_t errlen)
{
    (void)data;
    (void)size;
    if (err && errlen)
        snprintf(err, errlen, "nx_air_parse: not implemented (M1)");
    return NULL;
}

extern "C" void nx_air_module_destroy(nx_air_module *m)
{
    if (!m)
        return;
    for (size_t i = 0; i < m->n_funcs; i++)
        free(m->funcs[i].name);
    free(m->funcs);
    free(m);
}

extern "C" size_t nx_air_function_count(const nx_air_module *m)
{
    return m ? m->n_funcs : 0;
}

extern "C" const char *nx_air_function_name(const nx_air_module *m, size_t i)
{
    return (m && i < m->n_funcs) ? m->funcs[i].name : NULL;
}

extern "C" nx_air_stage nx_air_function_stage(const nx_air_module *m, size_t i)
{
    return (m && i < m->n_funcs) ? m->funcs[i].stage : NX_AIR_STAGE_KERNEL;
}
