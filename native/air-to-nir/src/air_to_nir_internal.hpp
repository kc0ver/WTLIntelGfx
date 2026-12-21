// SPDX-License-Identifier: BSD-2-Clause-Patent
// NativeXe — AIR -> NIR 内部接口（移植自 UniXNU/NativeMetal cpp/air-to-nir）。
// 与上游的差别：去掉 freedreno/ir3 依赖，NIR compiler options 由调用方
// （native/nir-to-xe 的 Intel brw 后端）提供。
#pragma once

#include "air_to_nir/air_to_nir.hpp"

#ifdef NM_AIR_HAS_MESA
/* 与 Mesa libnir.a 的 ABI 保持一致，见 docs/native/findings.md §1。 */
#ifndef HAVE_FUNC_ATTRIBUTE_PACKED
#define HAVE_FUNC_ATTRIBUTE_PACKED 1
#endif
#ifndef MESA_DEBUG
#define MESA_DEBUG 0
#endif
#ifndef UTIL_ARCH_LITTLE_ENDIAN
#define UTIL_ARCH_LITTLE_ENDIAN 1
#endif
#ifndef UTIL_ARCH_BIG_ENDIAN
#define UTIL_ARCH_BIG_ENDIAN 0
#endif
#ifndef HAVE_PTHREAD
#define HAVE_PTHREAD 1
#endif
#ifndef HAVE_TIMESPEC_GET
#define HAVE_TIMESPEC_GET 1
#endif
#ifndef HAVE_STRUCT_TIMESPEC
#define HAVE_STRUCT_TIMESPEC 1
#endif
#include "compiler/glsl_types.h"
#include "compiler/nir/nir.h"
#include "compiler/nir/nir_builder.h"
#include "compiler/nir/nir_control_flow.h"
#include "util/ralloc.h"
static_assert(sizeof(nir_instr_type) == 1, "ENUM_PACKED mismatch with Mesa libnir.a!");
#endif

namespace nm::air {

#ifdef NM_AIR_HAS_MESA
struct NirBuildOutput {
    NmAirStatus status = NM_AIR_OK;
    std::string error_detail;
    nir_shader *nir = nullptr;
    LoweredReflectionMeta meta;
};

NirBuildOutput lower_air_to_nir(const struct nir_shader_compiler_options *nir_options,
                                const AirModule &mod,
                                const AirEntryPointMeta &entry,
                                const LoweringOptions &opts);
#endif

} // namespace nm::air
