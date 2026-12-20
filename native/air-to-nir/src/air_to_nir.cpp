// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — AIR -> NIR 翻译（骨架，M1 实现）。
//
// 实现要点（见 README 的映射表）：
//   - 用 Mesa 的 NIR 构造接口搭 nir_shader（nir_builder / nir_variable_create / nir_tex ...）；
//   - 每次翻译完可以先跑 nir_print 落盘对照（NX_LOG 控制）；
//   - 不在这里调用 Intel 后端；编译在 native/nir-to-xe。

#include "nx_air.h"

#include <stdio.h>

extern "C" struct nir_shader *nx_air_to_nir(nx_air_module *m, size_t i, char *err, size_t errlen)
{
    (void)m;
    (void)i;
    if (err && errlen)
        snprintf(err, errlen, "nx_air_to_nir: not implemented (M1)");
    return NULL;
}
