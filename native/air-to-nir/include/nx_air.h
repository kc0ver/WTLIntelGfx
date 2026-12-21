/* SPDX-License-Identifier: BSD-2-Clause */
/* NativeXe — AIR -> NIR 对外接口。 */
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct nir_shader;                    /* Mesa NIR；本头文件不引入 Mesa 头 */
struct nir_shader_compiler_options;   /* 由 native/nir-to-xe 提供 */

typedef enum nx_air_stage {
    NX_AIR_STAGE_VERTEX = 0,
    NX_AIR_STAGE_FRAGMENT = 1,
    NX_AIR_STAGE_KERNEL = 2,
} nx_air_stage;

/* 一个 .metallib 解析后的模块。opaque。 */
typedef struct nx_air_module nx_air_module;

/* 解析 .metallib / AIR 容器。失败返回 NULL 并在 err 写入原因。 */
nx_air_module *nx_air_parse(const void *data, size_t size, char *err, size_t errlen);
void nx_air_module_destroy(nx_air_module *m);

size_t nx_air_function_count(const nx_air_module *m);
const char *nx_air_function_name(const nx_air_module *m, size_t i);
nx_air_stage nx_air_function_stage(const nx_air_module *m, size_t i);

/* 翻译选项。local_size[0] == 0 时沿用 AIR 的 reqd_workgroup_size；再缺省则
 * 标成动态，由后端按 dispatch 覆盖。M1 的 Metal 管线在第一次 dispatch 时
 * 传入 threadsPerThreadgroup。 */
typedef struct nx_air_options {
    uint32_t local_size[3];
} nx_air_options;

/* 把第 i 个入口点翻译成 NIR。
 * nir_options 由 nx_compile_nir_options() 提供（Intel brw 后端的 NIR 选项）；
 * 函数内部会拷一份挂到返回的 nir_shader 上。调用方负责销毁返回值（nx_nir_destroy）。
 * 失败返回 NULL。 */
struct nir_shader *nx_air_to_nir_ex(nx_air_module *m, size_t i,
                                    const struct nir_shader_compiler_options *nir_options,
                                    const nx_air_options *opts, char *err, size_t errlen);

/* 兼容包装：使用内置的最小 NIR 选项（不针对特定后端；插件请用 _ex）。 */
struct nir_shader *nx_air_to_nir(nx_air_module *m, size_t i, char *err, size_t errlen);

#ifdef __cplusplus
}
#endif
