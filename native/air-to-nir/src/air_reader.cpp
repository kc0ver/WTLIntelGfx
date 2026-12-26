// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — AIR / .metallib 容器与入口点（基于 UniXNU/NativeMetal 的
// mtlb_parser / bitcode_reader / air_metadata，BSD-2-Clause-Patent）。
//
// M1 只验证了 compute 路径；M2 打开 vertex / fragment（AIR lowering 代码随
// NativeMetal 一起移植，Xe-LPG 3D 路径从 M2 开始验证）。

#include "nx_air.h"

#include "air_to_nir/air_module.hpp"
#include "air_to_nir/bitcode_reader.hpp"
#include "air_to_nir/mtlb_parser.hpp"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <algorithm>
#include <memory>
#include <new>
#include <string>
#include <vector>

#define NM_AIR_HAS_MESA 1
#include "air_to_nir_internal.hpp"

struct nx_air_function {
    std::string name;
    uint8_t type;
    bool fc_loaded = false;
    std::vector<nx_air_func_constant_info> fc;
};

struct nx_air_module {
    std::vector<uint8_t> data;       // 拥有 metallib 字节，MtlbArchive 指针指向这里
    nm::air::MtlbArchive arc;
    std::vector<nx_air_function> funcs;
};

namespace {

nx_air_stage nx_stage_of_type(uint8_t type)
{
    switch (type) {
    case 0: return NX_AIR_STAGE_VERTEX;
    case 1: return NX_AIR_STAGE_FRAGMENT;
    default: return NX_AIR_STAGE_KERNEL;
    }
}

void nx_set_err(char *err, size_t errlen, const char *msg)
{
    if (err && errlen)
        snprintf(err, errlen, "%s", msg);
}

} // namespace

extern "C" nx_air_module *nx_air_parse(const void *data, size_t size, char *err, size_t errlen)
{
    if (!data || size == 0) {
        nx_set_err(err, errlen, "nx_air_parse: empty container");
        return NULL;
    }

    nx_air_module *m = new (std::nothrow) nx_air_module();
    if (!m) {
        nx_set_err(err, errlen, "nx_air_parse: out of memory");
        return NULL;
    }
    m->data.assign(static_cast<const uint8_t *>(data),
                   static_cast<const uint8_t *>(data) + size);

    std::string perr;
    if (!nm::air::parse_mtlb(m->data.data(), m->data.size(), false, m->arc, perr)) {
        if (err && errlen)
            snprintf(err, errlen, "nx_air_parse: %s", perr.c_str());
        delete m;
        return NULL;
    }

    m->funcs.reserve(m->arc.functions.size());
    for (const auto &fe : m->arc.functions)
        m->funcs.push_back(nx_air_function{fe.name, fe.type});
    return m;
}

extern "C" void nx_air_module_destroy(nx_air_module *m)
{
    delete m;
}

extern "C" size_t nx_air_function_count(const nx_air_module *m)
{
    return m ? m->funcs.size() : 0;
}

extern "C" const char *nx_air_function_name(const nx_air_module *m, size_t i)
{
    return (m && i < m->funcs.size()) ? m->funcs[i].name.c_str() : NULL;
}

extern "C" nx_air_stage nx_air_function_stage(const nx_air_module *m, size_t i)
{
    return (m && i < m->funcs.size()) ? nx_stage_of_type(m->funcs[i].type)
                                      : NX_AIR_STAGE_KERNEL;
}

extern "C" size_t nx_air_function_constant_list(nx_air_module *m, size_t i,
                                                nx_air_func_constant_info *out, size_t max)
{
    if (!m || i >= m->arc.functions.size())
        return 0;
    nx_air_function &f = m->funcs[i];
    if (!f.fc_loaded) {
        f.fc_loaded = true;
        const nm::air::MtlbFunctionEntry &fe = m->arc.functions[i];
        if (fe.has_bitcode && fe.bitcode_ptr && fe.bitcode_size) {
            nm::air::AirModule mod;
            std::string perr;
            if (nm::air::parse_air_bitcode(fe.bitcode_ptr, fe.bitcode_size, mod, perr) &&
                nm::air::parse_air_metadata(mod, perr)) {
                for (const auto &fc : mod.func_constants) {
                    nx_air_func_constant_info info{};
                    info.index = fc.index;
                    info.type = nm::air::encode_air_fc_type_str(fc.type_name);
                    info.required = fc.required ? 1u : 0u;
                    snprintf(info.name, sizeof(info.name), "%s", fc.user_name.c_str());
                    f.fc.push_back(info);
                }
            }
        }
    }
    if (out && max) {
        const size_t n = f.fc.size() < max ? f.fc.size() : max;
        for (size_t k = 0; k < n; k++)
            out[k] = f.fc[k];
    }
    return f.fc.size();
}

extern "C" struct nir_shader *
nx_air_to_nir_ex(nx_air_module *m, size_t i,
                 const struct nir_shader_compiler_options *nir_options,
                 const nx_air_options *opts, char *err, size_t errlen)
{
    /* Mesa 26.2 的 glsl_type 缓存需要进程级初始化（array/struct 类型在这里分配）。 */
    static const bool glsl_types_ready = [] {
        glsl_type_singleton_init_or_ref();
        return true;
    }();
    (void)glsl_types_ready;
    if (!m || i >= m->arc.functions.size()) {
        nx_set_err(err, errlen, "nx_air_to_nir: invalid function index");
        return NULL;
    }
    if (!nir_options) {
        nx_set_err(err, errlen, "nx_air_to_nir: NULL nir compiler options");
        return NULL;
    }

    const nm::air::MtlbFunctionEntry &fe = m->arc.functions[i];
    if (!fe.has_bitcode || !fe.bitcode_ptr || fe.bitcode_size == 0) {
        nx_set_err(err, errlen, "nx_air_to_nir: function has no AIR bitcode");
        return NULL;
    }

    nm::air::AirModule mod;
    std::string perr;
    if (!nm::air::parse_air_bitcode(fe.bitcode_ptr, fe.bitcode_size, mod, perr)) {
        if (err && errlen)
            snprintf(err, errlen, "nx_air_to_nir: bitcode: %s", perr.c_str());
        return NULL;
    }
    if (!nm::air::parse_air_metadata(mod, perr)) {
        if (err && errlen)
            snprintf(err, errlen, "nx_air_to_nir: metadata: %s", perr.c_str());
        return NULL;
    }

    const nm::air::AirEntryPointMeta *entry = NULL;
    for (const auto &ep : mod.entries) {
        if (ep.func_name == fe.name) {
            entry = &ep;
            break;
        }
    }
    if (!entry && mod.entries.size() == 1)
        entry = &mod.entries[0];
    if (!entry) {
        nx_set_err(err, errlen, "nx_air_to_nir: AIR entry point not found");
        return NULL;
    }
    if (entry->stage != nm::air::AirStage::Compute &&
        entry->stage != nm::air::AirStage::Vertex &&
        entry->stage != nm::air::AirStage::Fragment) {
        nx_set_err(err, errlen, "nx_air_to_nir: unsupported AIR stage");
        return NULL;
    }

    nm::air::LoweringOptions lopts;
    lopts.allow_fp16 = false;     // M1：fp16 降成 fp32，先保证整数 compute 链路
    lopts.bindless = false;       // 直绑 buffer 走 NIR SSBO/UBO；绑定描述符留给 M2
    lopts.fs_desc_set_1 = false;
    lopts.single_sample = true;
    lopts.tier2_argbuf = false;
    lopts.binning_pass = false;
    lopts.capture_nir = false;
    lopts.capture_disasm = false;
    if (opts && (opts->local_size[0] || opts->local_size[1] || opts->local_size[2])) {
        for (int d = 0; d < 3; d++)
            lopts.local_size_override[d] = opts->local_size[d] ? opts->local_size[d] : 1u;
    }
    if (opts && opts->func_constants && opts->func_constant_count) {
        for (uint32_t i = 0; i < opts->func_constant_count; i++) {
            const nx_air_func_constant &in = opts->func_constants[i];
            nm::air::FuncConstBinding b{};
            b.index = in.index;
            b.type = in.type;
            b.size = in.size > sizeof(b.data) ? (uint32_t)sizeof(b.data) : in.size;
            if (b.size)
                memcpy(b.data, in.data, b.size);
            lopts.func_constants[in.index] = b;
        }
    }

    if (opts && opts->linked && opts->linked_count) {
        for (uint32_t k = 0; k < opts->linked_count; k++) {
            const nx_air_linked_fn &lf = opts->linked[k];
            if (!lf.module || lf.index >= lf.module->arc.functions.size())
                continue;
            const nm::air::MtlbFunctionEntry &lfe = lf.module->arc.functions[lf.index];
            if (!lfe.has_bitcode || !lfe.bitcode_ptr || !lfe.bitcode_size)
                continue;
            auto lmod = std::make_shared<nm::air::AirModule>();
            std::string lerr;
            if (!nm::air::parse_air_bitcode(lfe.bitcode_ptr, lfe.bitcode_size, *lmod, lerr) ||
                !nm::air::parse_air_metadata(*lmod, lerr)) {
                if (err && errlen)
                    snprintf(err, errlen, "nx_air_to_nir: linked '%s' bitcode: %s",
                             lfe.name.c_str(), lerr.c_str());
                return NULL;
            }
            nm::air::LinkedFunctionTarget t;
            t.module = lmod;
            t.entry_name = lfe.name;
            for (uint32_t c = 0; lf.func_constants && c < lf.func_constant_count; c++) {
                const nx_air_func_constant &in = lf.func_constants[c];
                nm::air::FuncConstBinding b{};
                b.index = in.index;
                b.type = in.type;
                b.size = in.size > sizeof(b.data) ? (uint32_t)sizeof(b.data) : in.size;
                if (b.size)
                    memcpy(b.data, in.data, b.size);
                t.func_constants[in.index] = b;
            }
            if (lf.symbol && *lf.symbol)
                lopts.linked_functions[lf.symbol] = t;
            lopts.linked_functions[lfe.name] = t;
        }
    }

    nm::air::NirBuildOutput res = nm::air::lower_air_to_nir(nir_options, mod, *entry, lopts);
    if (!res.nir || res.status != NM_AIR_OK) {
        if (err && errlen) {
            snprintf(err, errlen, "nx_air_to_nir: AIR lowering failed (%d): %s",
                     (int)res.status, res.error_detail.c_str());
        }
        if (res.nir)
            ralloc_free(res.nir);
        return NULL;
    }
    if (opts && opts->inline_samplers) {
        memset(opts->inline_samplers, 0, sizeof(NmAirInlineSamplerInfo) * NX_AIR_MAX_INLINE_SAMPLERS);
        std::copy(res.meta.inline_samplers.begin(), res.meta.inline_samplers.end(), opts->inline_samplers);
    }

    /* nir_builder 借用了传入的 options 指针；shader 生命周期比调用方的
     * compiler 长，拷一份挂到 shader 上（同 M0 的 nx_build_m0_fill_shader）。 */
    struct nir_shader_compiler_options *owned =
        ralloc(res.nir, struct nir_shader_compiler_options);
    if (!owned) {
        ralloc_free(res.nir);
        nx_set_err(err, errlen, "nx_air_to_nir: out of memory");
        return NULL;
    }
    *owned = *nir_options;
    res.nir->options = owned;
    return res.nir;
}

extern "C" struct nir_shader *nx_air_to_nir(nx_air_module *m, size_t i,
                                            char *err, size_t errlen)
{
    static const struct nir_shader_compiler_options defaults = {};
    return nx_air_to_nir_ex(m, i, &defaults, NULL, err, errlen);
}
