/* SPDX-License-Identifier: BSD-2-Clause */
/* NativeXe — AIR -> NIR 对外接口（骨架）。 */
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct nir_shader;   /* Mesa NIR；本头文件不引入 Mesa 头，调用方自己包含 nir/nir.h */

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

/* 把第 i 个入口点翻译成 NIR。调用方负责销毁返回的 nir_shader（nar_free）。失败返回 NULL。 */
struct nir_shader *nx_air_to_nir(nx_air_module *m, size_t i, char *err, size_t errlen);

#ifdef __cplusplus
}
#endif
