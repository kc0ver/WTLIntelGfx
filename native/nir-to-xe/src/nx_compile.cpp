// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NIR -> Xe-LPG ISA（M0：接 Mesa intel/compiler 的 compute 路径）。
//
// 这里只做适配：nx_devinfo -> intel_device_info，调用 brw_compiler_create /
// brw_compile，把 brw_cs_prog_data 的调度元数据抄进 nx_shader_bin。
// 指令选择、寄存器分配、SIMD 选择都在 Mesa intel/compiler 内。

#include "nx_compile.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <algorithm>
#include <condition_variable>
#include <fcntl.h>
#include <mutex>
#include <new>
#include <poll.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#include <CommonCrypto/CommonDigest.h>
#endif

#include "compiler/nir/nir.h"
#include "compiler/nir/nir_builder.h"
#include "compiler/nir/nir_serialize.h"
#include "dev/intel_debug.h"
#include "dev/intel_device_info.h"
#include "intel/compiler/brw/brw_compiler.h"
#include "intel/compiler/brw/brw_nir.h"
#include "isl/isl.h"
#include "util/blob.h"
#include "util/ralloc.h"

namespace {

void nx_mesa_log(void *, unsigned *, const char *fmt, ...)
{
    /* Mesa 的优化/性能日志是可选回调；NativeXe 默认静默（NX_DUMP 由本文件自己写）。 */
    (void)fmt;
}

struct NxCompiler {
    void *mem_ctx = nullptr;
    struct intel_device_info devinfo;
    struct brw_compiler *compiler = nullptr;

    NxCompiler() { memset(&devinfo, 0, sizeof(devinfo)); }
    ~NxCompiler() { ralloc_free(mem_ctx); }
    NxCompiler(const NxCompiler &) = delete;
    NxCompiler &operator=(const NxCompiler &) = delete;

    int init(const nx_devinfo *dev, char *err, size_t errlen)
    {
        if (!dev || dev->pci_vendor != 0x8086) {
            if (err && errlen) snprintf(err, errlen, "nx_compile: unsupported device");
            return -EINVAL;
        }
        if (!intel_get_device_info_from_pci_id(dev->pci_device, &devinfo)) {
            if (err && errlen)
                snprintf(err, errlen, "nx_compile: unknown PCI id 0x%04x", dev->pci_device);
            return -ENODEV;
        }
        static bool debug_once = false;
        if (!debug_once) {
            /* Mesa 的 brw SIMD 选择读取全局 intel_simd；独立进程（非 ANV）要手动初始化。 */
            process_intel_debug_variable();
            glsl_type_singleton_init_or_ref();
            debug_once = true;
        }
        mem_ctx = ralloc_context(NULL);
        if (!mem_ctx) {
            if (err && errlen) snprintf(err, errlen, "nx_compile: out of memory");
            return -ENOMEM;
        }
        compiler = brw_compiler_create(mem_ctx, &devinfo);
        if (compiler) {
            /* brw_compiler_create 把日志回调留给驱动填；独立进程必须补上。 */
            compiler->shader_debug_log = nx_mesa_log;
            compiler->shader_perf_log = nx_mesa_log;
        }
        if (!compiler) {
            if (err && errlen) snprintf(err, errlen, "nx_compile: brw_compiler_create failed");
            return -ENOMEM;
        }
        return 0;
    }
};

bool dump_wants(const char *what)
{
    const char *dump = getenv("NX_DUMP");
    if (!dump || !*dump)
        return false;
    /* 兼容 NX_DUMP=<dir>：路径形式时视为打开全部 dump。 */
    if (strchr(dump, '/'))
        return true;
    const size_t n = strlen(what);
    for (const char *p = dump; (p = strstr(p, what)) != nullptr; p += n) {
        const bool left = (p == dump || p[-1] == ',' || p[-1] == ' ');
        const bool right = (p[n] == '\0' || p[n] == ',' || p[n] == ' ');
        if (left && right)
            return true;
    }
    return false;
}

void dump_full_path(const char *name, char *out, size_t outlen)
{
    const char *dump = getenv("NX_DUMP");
    if (dump && strchr(dump, '/'))
        snprintf(out, outlen, "%s/%s", dump, name);
    else
        snprintf(out, outlen, "%s", name);
}

void dump_nir(struct nir_shader *nir, const char *suffix)
{
    if (!dump_wants("nir"))
        return;
    char base[64], name[512];
    snprintf(base, sizeof(base), "nx_shader%s.nir", suffix);
    dump_full_path(base, name, sizeof(name));
    FILE *fp = fopen(name, "w");
    if (!fp) {
        fprintf(stderr, "nx_compile: cannot write %s: %s\n", name, strerror(errno));
        return;
    }
    nir_print_shader(nir, fp);
    fclose(fp);
    fprintf(stderr, "nx_compile: wrote %s\n", name);
}

void dump_asm(const nx_shader_bin *bin)
{
    if (!dump_wants("asm"))
        return;
    char path[512];
    dump_full_path("nx_shader.asm", path, sizeof(path));
    FILE *fp = fopen(path, "w");
    if (!fp) {
        fprintf(stderr, "nx_compile: cannot write %s: %s\n", path, strerror(errno));
        return;
    }
    fprintf(fp, "; NativeXe raw Xe-LPG machine code (Mesa 26.2.5 does not ship a BRW disassembler)\n");
    fprintf(fp, "; simd=%u threads=%u grf=%u slm=%u size=%zu bytes\n",
            bin->simd, bin->threads, bin->reg_count, bin->slm_size, bin->size);
    for (size_t i = 0; i + 4 <= bin->size; i += 4) {
        uint32_t dw;
        memcpy(&dw, bin->code + i, sizeof(dw));
        fprintf(fp, "%04zx: %08x\n", i, dw);
    }
    fclose(fp);
    fprintf(stderr, "nx_compile: wrote %s\n", path);
}

int nx_lower_render_resources(nir_shader *nir, nx_shader_bin *out, char *err, size_t errlen)
{
    /* The AIR indices are Metal binding slots. Hardware BTI 0 is the render target.
     * FS: sampled textures take BTI 1..T, buffer slots (UBO and SSBO) follow.
     * VS has its own binding table with buffer slots starting at BTI 0. */
    const bool is_frag = nir->info.stage == MESA_SHADER_FRAGMENT;
    const bool is_compute = nir->info.stage == MESA_SHADER_COMPUTE ||
                            nir->info.stage == MESA_SHADER_KERNEL;
    bool tex_used[NX_MAX_RENDER_TEXTURES] = {};
    uint32_t sampler_used = 0;
    uint32_t inline_used = 0;
    uint32_t const_used = 0;
    bool saw_store = false;

    auto buffer_access = [&](nir_intrinsic_instr *intrin, nir_src index, nir_src offset,
                             uint64_t access_size) -> bool {
        const bool is_ubo = intrin->intrinsic == nir_intrinsic_load_ubo;
        const uint64_t required = nir_src_is_const(offset)
            ? (uint64_t)nir_src_as_uint(offset) + access_size
            : (is_ubo ? (uint64_t)nir_intrinsic_range_base(intrin) + nir_intrinsic_range(intrin)
                      : access_size);
        if (!nir_src_is_const(index) || index.ssa->bit_size != 32 ||
            nir_src_as_uint(index) >= NX_MAX_RENDER_BUFFERS ||
            offset.ssa->bit_size != 32 || required < access_size ||
            required > NX_RENDER_CONSTANT_MAX_SIZE) {
            if (err && errlen) {
                const unsigned slot_dbg = (nir_src_is_const(index) && index.ssa->bit_size <= 64)
                    ? (unsigned)nir_src_as_uint(index) : 999u;
                snprintf(err, errlen,
                         "nx_compile: unsupported render buffer access (ubo=%d const=%d idx_bits=%u slot=%u off_bits=%u req=%llu)",
                         is_ubo ? 1 : 0, nir_src_is_const(index) ? 1 : 0,
                         index.ssa->bit_size, slot_dbg, offset.ssa->bit_size,
                         (unsigned long long)required);
            }
            return false;
        }
        const unsigned slot = nir_src_as_uint(index);
        out->constant_min_size[slot] =
            std::max(out->constant_min_size[slot], (uint32_t)required);
        const_used |= 1u << slot;
        return true;
    };

    unsigned max_rt_slot = 0;
    {
        nir_foreach_function_impl(impl, nir) {
            nir_foreach_block(block, impl) {
                nir_foreach_instr(instr, block) {
                    if (instr->type == nir_instr_type_intrinsic) {
                        nir_intrinsic_instr *intrin = nir_instr_as_intrinsic(instr);
                        if (is_frag && intrin->intrinsic == nir_intrinsic_store_output) {
                            const unsigned loc = nir_intrinsic_io_semantics(intrin).location;
                            if (loc >= FRAG_RESULT_DATA0 && loc <= FRAG_RESULT_DATA7) {
                                const unsigned rt_idx = loc - FRAG_RESULT_DATA0;
                                if (rt_idx > max_rt_slot)
                                    max_rt_slot = rt_idx;
                            }
                        }
                        if (intrin->intrinsic == nir_intrinsic_load_input ||
                            intrin->intrinsic == nir_intrinsic_load_interpolated_input) {
                            /* brw_nir_lower_vs_inputs compacts Mesa attribute slots.
                             * brw_interp_reg indexes urb_setup by Mesa varying slot.
                             * AIR's base is the Metal input index in both stages. */
                            nir_intrinsic_set_base(intrin, nir_intrinsic_io_semantics(intrin).location);
                        }
                        if (intrin->intrinsic == nir_intrinsic_load_ubo ||
                            intrin->intrinsic == nir_intrinsic_load_ssbo) {
                            const uint64_t access_size = intrin->def.num_components *
                                                         (intrin->def.bit_size / 8u);
                            if (!buffer_access(intrin, intrin->src[0], intrin->src[1], access_size))
                                return -ENOTSUP;
                        } else if (intrin->intrinsic == nir_intrinsic_store_ssbo) {
                            nir_def *val = intrin->src[0].ssa;
                            const uint64_t access_size = val->num_components *
                                                         (val->bit_size / 8u);
                            if (!buffer_access(intrin, intrin->src[1], intrin->src[2], access_size))
                                return -ENOTSUP;
                            saw_store = true;
                        } else if (intrin->intrinsic == nir_intrinsic_load_ssbo_intel ||
                                   intrin->intrinsic == nir_intrinsic_store_ssbo_intel) {
                            if (err && errlen)
                                snprintf(err, errlen, "nx_compile: unsupported render SSBO opcode");
                            return -ENOTSUP;
                        } else if (intrin->intrinsic == nir_intrinsic_image_store ||
                                   intrin->intrinsic == nir_intrinsic_image_load) {
                            /* AIR write_texture/read_texture：src[0] 是 Metal 纹理槽常量。 */
                            if (!is_compute || !nir_src_is_const(intrin->src[0]) ||
                                nir_src_as_uint(intrin->src[0]) >= NX_MAX_RENDER_TEXTURES ||
                                nir_intrinsic_image_dim(intrin) != GLSL_SAMPLER_DIM_2D ||
                                nir_intrinsic_image_array(intrin)) {
                                if (err && errlen)
                                    snprintf(err, errlen, "nx_compile: unsupported image op");
                                return -ENOTSUP;
                            }
                            const unsigned slot = nir_src_as_uint(intrin->src[0]);
                            if (tex_used[slot] && out->texture_dimension[slot] != 2u) {
                                if (err && errlen)
                                    snprintf(err, errlen, "nx_compile: conflicting texture dimensions at slot %u", slot);
                                return -ENOTSUP;
                            }
                            out->texture_dimension[slot] = 2u;
                            tex_used[slot] = true;
                        }
                    }
                    if (instr->type != nir_instr_type_tex)
                        continue;
                    nir_tex_instr *tex = nir_instr_as_tex(instr);
                    unsigned dimension = 0;
                    if (tex->sampler_dim == GLSL_SAMPLER_DIM_1D && tex->is_array)
                        dimension = 1;
                    else if (tex->sampler_dim == GLSL_SAMPLER_DIM_2D && !tex->is_array)
                        dimension = 2;
                    else if (tex->sampler_dim == GLSL_SAMPLER_DIM_3D && !tex->is_array)
                        dimension = 3;
                    const bool op_ok = tex->op == nir_texop_tex || tex->op == nir_texop_txl ||
                                       tex->op == nir_texop_txd || tex->op == nir_texop_txb ||
                                       tex->op == nir_texop_txf || tex->op == nir_texop_txs ||
                                       tex->op == nir_texop_query_levels;
                    if ((!is_frag && !is_compute) || !dimension || !op_ok ||
                        tex->is_shadow || tex->is_sparse ||
                        tex->texture_index >= NX_MAX_RENDER_TEXTURES ||
                        tex->sampler_index >= NX_AIR_INLINE_SAMPLER_BASE + NX_AIR_MAX_INLINE_SAMPLERS ||
                        nir_tex_instr_src_index(tex, nir_tex_src_texture_offset) >= 0 ||
                        nir_tex_instr_src_index(tex, nir_tex_src_sampler_offset) >= 0 ||
                        nir_tex_instr_src_index(tex, nir_tex_src_texture_handle) >= 0 ||
                        nir_tex_instr_src_index(tex, nir_tex_src_sampler_handle) >= 0) {
                        if (err && errlen)
                            snprintf(err, errlen,
                                     "nx_compile: unsupported %s texture op=%u dim=%u array=%u "
                                     "shadow=%u sparse=%u texture=%u sampler=%u",
                                     is_frag ? "fragment" : is_compute ? "compute" : "vertex",
                                     tex->op, tex->sampler_dim,
                                     tex->is_array, tex->is_shadow, tex->is_sparse,
                                     tex->texture_index, tex->sampler_index);
                        if (dump_wants("nir")) {
                            nir_print_instr(instr, stderr);
                            fputc('\n', stderr);
                        }
                        return -ENOTSUP;
                    }
                    if (tex_used[tex->texture_index] &&
                        out->texture_dimension[tex->texture_index] != dimension) {
                        if (err && errlen)
                            snprintf(err, errlen, "nx_compile: conflicting texture dimensions at slot %u",
                                     tex->texture_index);
                        return -ENOTSUP;
                    }
                    out->texture_dimension[tex->texture_index] = dimension;
                    tex_used[tex->texture_index] = true;
                    /* txf / txs / query_levels 不使用 sampler。 */
                    if (tex->op != nir_texop_txf && tex->op != nir_texop_txs &&
                        tex->op != nir_texop_query_levels) {
                        if (tex->sampler_index >= NX_AIR_INLINE_SAMPLER_BASE)
                            inline_used |= 1u << (tex->sampler_index - NX_AIR_INLINE_SAMPLER_BASE);
                        else
                            sampler_used |= 1u << tex->sampler_index;
                    }
                }
            }
        }
    }

    if (nir->info.num_images) {
        if (err && errlen)
            snprintf(err, errlen, "nx_compile: render storage images unsupported");
        return -ENOTSUP;
    }
    (void)saw_store;

    /* BTI 0..(color_target_count-1) 保留给 color render targets（compute 下 BTI 0 为未使用哨兵）。 */
    unsigned color_target_count = 1u;
    if (is_frag) {
        if (max_rt_slot >= 2u) {
            if (err && errlen)
                snprintf(err, errlen, "nx_compile: >2 color render targets unsupported (got color(%u))",
                         max_rt_slot);
            return -ENOTSUP;
        }
        color_target_count = max_rt_slot + 1u;
        out->ps.color_target_count = color_target_count;
    }
    unsigned next_bti = is_frag ? color_target_count : (is_compute ? 1u : 0u);
    unsigned tex_count = 0;
    for (unsigned slot = 0; slot < NX_MAX_RENDER_TEXTURES; slot++) {
        out->texture_bti[slot] = 0;
        if (!tex_used[slot])
            continue;
        tex_count++;
        if (next_bti >= 31) {
            if (err && errlen)
                snprintf(err, errlen, "nx_compile: too many fragment textures/constants for BTI table");
            return -ENOTSUP;
        }
        out->texture_bti[slot] = (uint8_t)next_bti++;
    }
    for (unsigned slot = 0; slot < NX_MAX_RENDER_BUFFERS; slot++)
        out->constant_bti[slot] = 0xff;
    for (unsigned slot = 0; slot < NX_MAX_RENDER_BUFFERS; slot++) {
        if (!(const_used & (1u << slot)))
            continue;
        if (next_bti >= 31) {
            if (err && errlen)
                snprintf(err, errlen, "nx_compile: too many fragment textures/constants for BTI table");
            return -ENOTSUP;
        }
        out->constant_bti[slot] = (uint8_t)next_bti++;
    }
    memset(out->inline_sampler_slots, 0xff, sizeof(out->inline_sampler_slots));
    for (unsigned i = 0; i < NX_AIR_MAX_INLINE_SAMPLERS; i++) {
        if (!(inline_used & (1u << i)))
            continue;
        const uint32_t free_samplers = ((1u << NX_MAX_RENDER_SAMPLERS) - 1) & ~sampler_used;
        if (!free_samplers) {
            if (err && errlen)
                snprintf(err, errlen, "nx_compile: no hardware slot for inline sampler");
            return -ENOTSUP;
        }
        const unsigned slot = __builtin_ctz(free_samplers);
        out->inline_sampler_slots[i] = slot;
        sampler_used |= 1u << slot;
    }
    out->surface_count = tex_count;
    out->sampler_used_mask = (is_frag || is_compute) ? sampler_used : 0;
    out->sampler_count = (uint32_t)__builtin_popcount(out->sampler_used_mask);

    /* Second pass: rewrite binding slots to hardware BTI / sampler slots. */
    nir_foreach_function_impl(impl, nir) {
        nir_foreach_block(block, impl) {
            nir_foreach_instr_safe(instr, block) {
                if (instr->type == nir_instr_type_intrinsic) {
                    nir_intrinsic_instr *intrin = nir_instr_as_intrinsic(instr);
                    if (intrin->intrinsic == nir_intrinsic_load_ubo ||
                        intrin->intrinsic == nir_intrinsic_load_ssbo) {
                        const unsigned slot = nir_src_as_uint(intrin->src[0]);
                        nir_builder b = nir_builder_at(nir_before_instr(instr));
                        nir_src_rewrite(&intrin->src[0],
                                        nir_imm_int(&b, out->constant_bti[slot]));
                    } else if (intrin->intrinsic == nir_intrinsic_store_ssbo) {
                        const unsigned slot = nir_src_as_uint(intrin->src[1]);
                        nir_builder b = nir_builder_at(nir_before_instr(instr));
                        nir_src_rewrite(&intrin->src[1],
                                        nir_imm_int(&b, out->constant_bti[slot]));
                    } else if (intrin->intrinsic == nir_intrinsic_image_store ||
                               intrin->intrinsic == nir_intrinsic_image_load) {
                        const unsigned slot = nir_src_as_uint(intrin->src[0]);
                        nir_builder b = nir_builder_at(nir_before_instr(instr));
                        nir_src_rewrite(&intrin->src[0],
                                        nir_imm_int(&b, out->texture_bti[slot]));
                    }
                } else if (instr->type == nir_instr_type_tex) {
                    nir_tex_instr *tex = nir_instr_as_tex(instr);
                    const unsigned slot = tex->texture_index;
                    tex->texture_index = out->texture_bti[slot];
                    if (tex->sampler_index >= NX_AIR_INLINE_SAMPLER_BASE) {
                        const uint8_t slot = out->inline_sampler_slots[
                            tex->sampler_index - NX_AIR_INLINE_SAMPLER_BASE];
                        tex->sampler_index = slot == 0xff ? 0 : slot;
                    }
                }
            }
        }
    }
    nir->info.num_ssbos = 0;
    return 0;
}


/* M1：把 AIR 直绑 buffer 产生的 NIR SSBO/UBO 访问改写成 InlineData 里的
 * GPU VA + 全局 load/store。绑定槽 k 对应 InlineData[2k..2k+1]（最多 4 个 buffer），
 * 与 Metal 侧 NXComputeCommandEncoder 填的 inline data 布局一致。
 * TODO(M2)：纹理/采样器和超过 4 个 buffer 走真正的绑定表/描述符。 */
int nx_lower_mem_to_inline(struct nir_shader *nir, nx_shader_bin *out, char *err, size_t errlen)
{
    /* 第一遍：找出最大的 buffer 槽。槽 >= 4 时 InlineData 放不下，改用指针表：
     * InlineData[0..1] = 表的 GPU VA，表项 i = buffer(i) 的 GPU VA。 */
    uint32_t max_slot = 0;
    bool any = false;
    bool uses_nwg = false;
    nir_foreach_function_impl(impl, nir) {
        nir_foreach_block_safe(block, impl) {
            nir_foreach_instr_safe(instr, block) {
                if (instr->type != nir_instr_type_intrinsic)
                    continue;
                nir_intrinsic_instr *ii = nir_instr_as_intrinsic(instr);
                if (ii->intrinsic == nir_intrinsic_load_num_workgroups) {
                    uses_nwg = true;
                    continue;
                }
                const bool is_store_ssbo = ii->intrinsic == nir_intrinsic_store_ssbo;
                const bool is_load = ii->intrinsic == nir_intrinsic_load_ssbo ||
                                     ii->intrinsic == nir_intrinsic_load_ubo;
                if (!is_store_ssbo && !is_load)
                    continue;
                nir_src *desc_src = is_store_ssbo ? &ii->src[1] : &ii->src[0];
                nir_const_value *cv = nir_src_as_const_value(*desc_src);
                if (!cv) {
                    if (err && errlen)
                        snprintf(err, errlen, "nx_compile: non-constant buffer descriptor index");
                    return -ENOTSUP;
                }
                max_slot = std::max(max_slot, cv->u32);
                any = true;
            }
        }
    }
    if (!any && !uses_nwg) {
        out->uses_buffer_table = 0;
        out->uses_num_workgroups = 0;
        return 0;
    }
    /* 使用 num_workgroups 时占 InlineData[2..4]，因此统一让 buffer 走 InlineData[0..1] 指针表。 */
    const bool table = max_slot >= 4 || uses_nwg;
    out->uses_buffer_table = table ? 1 : 0;
    out->uses_num_workgroups = uses_nwg ? 1 : 0;

    nir_foreach_function_impl(impl, nir) {
        nir_foreach_block_safe(block, impl) {
            nir_foreach_instr_safe(instr, block) {
                if (instr->type != nir_instr_type_intrinsic)
                    continue;
                nir_intrinsic_instr *ii = nir_instr_as_intrinsic(instr);
                if (ii->intrinsic == nir_intrinsic_load_num_workgroups) {
                    nir_builder b = nir_builder_at(nir_before_instr(instr));
                    nir_def *gx = nir_load_inline_data_intel(&b, 1, 32, nir_imm_int(&b, 8));
                    nir_def *gy = nir_load_inline_data_intel(&b, 1, 32, nir_imm_int(&b, 12));
                    nir_def *gz = nir_load_inline_data_intel(&b, 1, 32, nir_imm_int(&b, 16));
                    nir_def *v = nir_vec3(&b, gx, gy, gz);
                    if (ii->def.bit_size != 32)
                        v = nir_u2uN(&b, v, ii->def.bit_size);
                    nir_def_replace(&ii->def, v);
                    continue;
                }
                const bool is_load_ssbo = ii->intrinsic == nir_intrinsic_load_ssbo;
                const bool is_store_ssbo = ii->intrinsic == nir_intrinsic_store_ssbo;
                const bool is_load_ubo = ii->intrinsic == nir_intrinsic_load_ubo;
                if (!is_load_ssbo && !is_store_ssbo && !is_load_ubo)
                    continue;

                nir_src *desc_src = is_store_ssbo ? &ii->src[1] : &ii->src[0];
                nir_src *off_src = is_store_ssbo ? &ii->src[2] : &ii->src[1];
                nir_const_value *cv = nir_src_as_const_value(*desc_src);
                if (!cv) {
                    if (err && errlen)
                        snprintf(err, errlen, "nx_compile: non-constant buffer descriptor index");
                    return -ENOTSUP;
                }
                const uint32_t slot = cv->u32;

                nir_builder b = nir_builder_at(nir_before_instr(instr));
                nir_def *base;
                if (table) {
                    nir_def *tbl = nir_load_inline_data_intel(&b, 1, 64, nir_imm_int(&b, 0));
                    nir_def *slot_off = nir_u2u64(&b, nir_imm_int(&b, (int)(slot * 8u)));
                    struct _nir_load_global_indices tidx{};
                    tidx.access = ACCESS_CAN_REORDER;
                    tidx.align_mul = 8;
                    tidx.align_offset = 0;
                    base = _nir_build_load_global(&b, 1, 64, nir_iadd(&b, tbl, slot_off), tidx);
                } else {
                    base = nir_load_inline_data_intel(&b, 1, 64,
                                                      nir_imm_int(&b, (int)(slot * 8u)));
                }
                nir_def *off = off_src->ssa;
                if (!off) {
                    if (err && errlen)
                        snprintf(err, errlen, "nx_compile: buffer access has no offset");
                    return -EINVAL;
                }
                if (off->bit_size < 64u)
                    off = nir_u2u64(&b, off);
                nir_def *addr = nir_iadd(&b, base, off);

                const unsigned align = std::max(4u, nir_intrinsic_align_mul(ii));
                if (is_load_ssbo || is_load_ubo) {
                    struct _nir_load_global_indices idx{};
                    idx.access = nir_intrinsic_access(ii);
                    idx.align_mul = align;
                    idx.align_offset = 0;
                    nir_def *val = _nir_build_load_global(&b, ii->def.num_components,
                                                          ii->def.bit_size, addr, idx);
                    nir_def_replace(&ii->def, val);
                } else {
                    struct _nir_store_global_indices idx{};
                    idx.write_mask = nir_intrinsic_write_mask(ii);
                    idx.access = nir_intrinsic_access(ii);
                    idx.align_mul = align;
                    idx.align_offset = 0;
                    nir_def *val = ii->src[0].ssa;
                    _nir_build_store_global(&b, val, addr, idx);
                    nir_instr_remove(instr);
                }
            }
        }
    }
    nir->info.num_ssbos = 0;
    nir->info.num_ubos = 0;
    return 0;
}

} // namespace

extern "C" void nx_devinfo_init_arc130t(nx_devinfo *d)
{
    memset(d, 0, sizeof(*d));
    d->pci_vendor = 0x8086;
    d->pci_device = 0x7D51;
    d->graphics_ver = 1270;   /* GMD_ID graphics 12.70 */
    d->xe_cores = 7;          /* Arc 130T：7 Xe-core */
    d->eu_count = 112;        /* 7 × 16 EU */
    d->l3_size = 0;
}

extern "C" const struct nir_shader_compiler_options *
nx_compile_nir_options(nx_air_stage stage)
{
    static NxCompiler *g = nullptr;
    if (!g) {
        nx_devinfo dev;
        nx_devinfo_init_arc130t(&dev);
        char err[256] = {};
        NxCompiler *c = new (std::nothrow) NxCompiler();
        if (!c)
            return nullptr;
        if (c->init(&dev, err, sizeof(err)) != 0) {
            delete c;
            return nullptr;
        }
        g = c;
    }
    switch (stage) {
    case NX_AIR_STAGE_VERTEX: return &g->compiler->nir_options[MESA_SHADER_VERTEX];
    case NX_AIR_STAGE_FRAGMENT: return &g->compiler->nir_options[MESA_SHADER_FRAGMENT];
    case NX_AIR_STAGE_KERNEL: return &g->compiler->nir_options[MESA_SHADER_COMPUTE];
    }
    return nullptr;
}

extern "C" uint32_t nx_mocs_default(const nx_devinfo *dev)
{
    if (!dev || dev->pci_vendor != 0x8086)
        return 1;
    struct intel_device_info devinfo;
    memset(&devinfo, 0, sizeof(devinfo));
    if (!intel_get_device_info_from_pci_id(dev->pci_device, &devinfo))
        return 1;
    struct isl_device isl_dev;
    memset(&isl_dev, 0, sizeof(isl_dev));
    isl_device_init(&isl_dev, &devinfo);
    return isl_mocs(&isl_dev, 0, false);
}

extern "C" void nx_shader_bin_destroy(nx_shader_bin *b)
{
    if (!b)
        return;
    free(b->code);
    memset(b, 0, sizeof(*b));
}

extern "C" void nx_nir_destroy(struct nir_shader *nir)
{
    ralloc_free(nir);
}

extern "C" int nx_build_m0_fill_shader(const nx_devinfo *dev, struct nir_shader **out,
                                       char *err, size_t errlen)
{
    if (!dev || !out) {
        if (err && errlen) snprintf(err, errlen, "nx_build_m0_fill_shader: bad argument");
        return -EINVAL;
    }
    *out = nullptr;

    NxCompiler c;
    int ret = c.init(dev, err, errlen);
    if (ret)
        return ret;

    nir_builder b = nir_builder_init_simple_shader(
        MESA_SHADER_COMPUTE, &c.compiler->nir_options[MESA_SHADER_COMPUTE],
        "nx_m0_fill");
    if (!b.shader) {
        if (err && errlen) snprintf(err, errlen, "nx_build_m0_fill_shader: nir_shader_create failed");
        return -ENOMEM;
    }

    /* NIR 的 options 指针必须比 compiler 上下文活得久，拷一份挂到 shader 上。 */
    nir_shader_compiler_options *opts =
        ralloc(b.shader, nir_shader_compiler_options);
    if (!opts) {
        ralloc_free(b.shader);
        if (err && errlen) snprintf(err, errlen, "nx_build_m0_fill_shader: out of memory");
        return -ENOMEM;
    }
    *opts = *b.shader->options;
    b.shader->options = opts;

    b.shader->info.workgroup_size[0] = 64;
    b.shader->info.workgroup_size[1] = 1;
    b.shader->info.workgroup_size[2] = 1;

    /* InlineData[0..1] = 输入 buffer GPU VA，InlineData[2..3] = 输出 buffer GPU VA。 */
    nir_def *in_base =
        nir_load_inline_data_intel(&b, 1, 64, nir_imm_int(&b, 0));
    nir_def *out_base =
        nir_load_inline_data_intel(&b, 1, 64, nir_imm_int(&b, 8));

    nir_def *lid = nir_load_local_invocation_id(&b);
    nir_def *x = nir_channel(&b, lid, 0);
    nir_def *byte_off = nir_u2u64(&b, nir_imul(&b, x, nir_imm_int(&b, 4)));

    nir_def *src = nir_iadd(&b, in_base, byte_off);
    nir_def *val = nir_load_global(&b, 1, 32, src);
    nir_def *dst = nir_iadd(&b, out_base, byte_off);
    nir_store_global(&b, val, dst);

    *out = b.shader;
    return 0;
}

static int nx_compile_inprocess(nx_air_stage stage, const nx_devinfo *dev, struct nir_shader *nir,
                                nx_shader_bin *out, char *err, size_t errlen)
{
    if (!dev || !nir || !out) {
        if (err && errlen) snprintf(err, errlen, "nx_compile: bad argument");
        return -EINVAL;
    }
    memset(out, 0, sizeof(*out));

    mesa_shader_stage want = MESA_SHADER_COMPUTE;
    switch (stage) {
    case NX_AIR_STAGE_VERTEX:   want = MESA_SHADER_VERTEX; break;
    case NX_AIR_STAGE_FRAGMENT: want = MESA_SHADER_FRAGMENT; break;
    case NX_AIR_STAGE_KERNEL:
        if (nir->info.stage != MESA_SHADER_COMPUTE && nir->info.stage != MESA_SHADER_KERNEL) {
            if (err && errlen) snprintf(err, errlen, "nx_compile: stage mismatch for compute");
            return -EINVAL;
        }
        want = nir->info.stage;
        break;
    default:
        if (err && errlen) snprintf(err, errlen, "nx_compile: unknown stage");
        return -ENOTSUP;
    }
    if (stage != NX_AIR_STAGE_KERNEL && nir->info.stage != want) {
        if (err && errlen) snprintf(err, errlen, "nx_compile: stage mismatch");
        return -EINVAL;
    }

    dump_nir(nir, "");

    NxCompiler c;
    int ret = c.init(dev, err, errlen);
    if (ret)
        return ret;

    // AIR emits explicit continue constructs. brw's loop optimizer expects
    // the trivial back edge to come from the loop body, not a continue list.
    nir_lower_continue_constructs(nir);

    if (stage == NX_AIR_STAGE_KERNEL) {
        /* AIR 直绑 buffer（NIR SSBO/UBO）-> InlineData GPU VA 的全局访问。 */
        ret = nx_lower_mem_to_inline(nir, out, err, errlen);
        if (ret)
            return ret;
    }
    nir_shader_gather_info(nir, nir_shader_get_entrypoint(nir));
    struct brw_nir_compiler_opts nir_opts = {};
    brw_preprocess_nir(c.compiler, nir, &nir_opts);
    ret = nx_lower_render_resources(nir, out, err, errlen);
    if (ret)
        return ret;

    struct brw_stage_prog_data *stage_prog_data = nullptr;
    const unsigned *assembly = nullptr;
    struct brw_cs_prog_data cs_data = {};
    struct brw_vs_prog_data vs_data = {};
    struct brw_fs_prog_data fs_data = {};

    if (stage == NX_AIR_STAGE_KERNEL) {
        struct brw_cs_prog_key key;
        memset(&key, 0, sizeof(key));
        auto &prog_data = cs_data;

        /* ANV 前端在 brw_compile 之前做的一步：决定是否让硬件生成 local id，并
         * 把 load_local_invocation_id 换成 hardware local id（Xe-LPG 必须）。 */
        brw_nir_lower_cs_intrinsics(nir, &c.devinfo, &prog_data);

        struct brw_compile_cs_params params;
        memset(&params, 0, sizeof(params));
        params.base.mem_ctx = c.mem_ctx;
        params.base.nir = nir;
        params.base.key = &key.base;
        params.base.prog_data = &prog_data.base;

        assembly = brw_compile(c.compiler, &params.base);
        stage_prog_data = &prog_data.base;
        if (!assembly) {
            if (err && errlen)
                snprintf(err, errlen, "nx_compile: brw_compile(cs) failed: %s",
                       params.base.error_str ? params.base.error_str : "(no message)");
            return -EINVAL;
        }
        dump_nir(nir, ".lowered");

        const struct intel_cs_dispatch_info dispatch =
            brw_cs_get_dispatch_info(&c.devinfo, &prog_data, NULL);
        out->simd = dispatch.simd_size;
        out->dispatch_width = dispatch.simd_size;
        out->threads = dispatch.threads;
        out->right_mask = dispatch.right_mask;
        out->slm_size = prog_data.base.total_shared;
        out->uses_barrier = prog_data.uses_barrier ? 1u : 0u;
        out->sampler_count = prog_data.uses_sampler ? 1 : 0;
        out->push_count = (prog_data.base.push_sizes[0] + prog_data.base.push_sizes[1] +
                           prog_data.base.push_sizes[2] + prog_data.base.push_sizes[3]) / 4;
        for (unsigned i = 0; i < 3; i++)
            out->local_size[i] = prog_data.local_size[i];
        out->max_threads = c.devinfo.max_cs_threads * c.devinfo.subslice_total;
        out->generate_local_id = prog_data.generate_local_id;
        out->walk_order = (uint32_t)prog_data.walk_order;
    } else if (stage == NX_AIR_STAGE_VERTEX) {
        struct brw_vs_prog_key key;
        memset(&key, 0, sizeof(key));
        auto &prog_data = vs_data;

        struct brw_compile_vs_params params;
        memset(&params, 0, sizeof(params));
        params.base.mem_ctx = c.mem_ctx;
        params.base.nir = nir;
        params.base.key = &key.base;
        params.base.prog_data = &prog_data.base.base;

        assembly = brw_compile(c.compiler, &params.base);
        stage_prog_data = &prog_data.base.base;
        if (!assembly) {
            if (err && errlen)
                snprintf(err, errlen, "nx_compile: brw_compile(vs) failed: %s",
                       params.base.error_str ? params.base.error_str : "(no message)");
            return -EINVAL;
        }
        dump_nir(nir, ".lowered");

        out->simd = 8;
        out->dispatch_width = 8;
        out->slm_size = prog_data.base.base.total_shared;
        out->push_count = (prog_data.base.base.push_sizes[0] + prog_data.base.base.push_sizes[1] +
                           prog_data.base.base.push_sizes[2] + prog_data.base.base.push_sizes[3]) / 4;
        nx_vs_meta &vs = out->vs;
        vs.simd8_dispatch = prog_data.base.dispatch_mode == INTEL_DISPATCH_MODE_SIMD8;
        vs.dispatch_grf_start = prog_data.base.base.dispatch_grf_start_reg;
        vs.urb_read_length = prog_data.base.urb_read_length;
        vs.urb_entry_size = prog_data.base.urb_entry_size;
        vs.uses_vertexid = prog_data.uses_vertexid;
        vs.uses_instanceid = prog_data.uses_instanceid;
        vs.uses_firstvertex = prog_data.uses_firstvertex;
        vs.uses_baseinstance = prog_data.uses_baseinstance;
        vs.uses_drawid = prog_data.uses_drawid;
        vs.clip_distance_mask = prog_data.base.clip_distance_mask;
        vs.cull_distance_mask = prog_data.base.cull_distance_mask;
        vs.max_threads_minus1 = c.devinfo.max_vs_threads - 1;
        /* prog_data.inputs_read 可能残留已被 DCE 移除的输入位；VERTEX_ELEMENTS 硬件槽号
         * 必须与最终 NIR 中 load_input.base（压缩后的 URB 输入槽）一致。 */
        constexpr unsigned kMaxVsInputs = sizeof(vs.input_metal_index);
        int slot_metal[kMaxVsInputs];
        for (unsigned i = 0; i < kMaxVsInputs; i++)
            slot_metal[i] = -1;
        unsigned app_slots = 0;
        uint32_t attr_mask = 0;
        nir_foreach_function_impl(impl, nir) {
            nir_foreach_block(block, impl) {
                nir_foreach_instr(instr, block) {
                    if (instr->type != nir_instr_type_intrinsic)
                        continue;
                    nir_intrinsic_instr *intrin = nir_instr_as_intrinsic(instr);
                    if (intrin->intrinsic != nir_intrinsic_load_input)
                        continue;
                    const unsigned base = nir_intrinsic_base(intrin);
                    const unsigned location = nir_intrinsic_io_semantics(intrin).location;
                    if (location < VERT_ATTRIB_GENERIC0 ||
                        location >= VERT_ATTRIB_GENERIC0 + kMaxVsInputs)
                        continue; /* SGVS / vertex_id 等非应用属性槽 */
                    const unsigned metal = location - VERT_ATTRIB_GENERIC0;
                    if (base >= kMaxVsInputs ||
                        (slot_metal[base] != -1 && slot_metal[base] != (int)metal)) {
                        if (err && errlen)
                            snprintf(err, errlen, "nx_compile: conflicting VS input slots");
                        return -ENOTSUP;
                    }
                    slot_metal[base] = (int)metal;
                    attr_mask |= 1u << metal;
                    if (base + 1 > app_slots)
                        app_slots = base + 1;
                }
            }
        }
        vs.input_count = app_slots;
        vs.attribute_mask = attr_mask;
        for (unsigned i = 0; i < app_slots; i++) {
            if (slot_metal[i] < 0) {
                if (err && errlen)
                    snprintf(err, errlen, "nx_compile: non-contiguous VS input slots");
                return -ENOTSUP;
            }
            vs.input_metal_index[i] = (uint8_t)slot_metal[i];
        }
        if (prog_data.double_inputs_read || prog_data.uses_drawid) {
            if (err && errlen)
                snprintf(err, errlen, "nx_compile: unsupported vertex inputs");
            return -ENOTSUP;
        }
        for (unsigned i = 0; i < NX_MAX_USER_VARYINGS; i++)
            vs.varying_slots[i] = prog_data.base.vue_map.varying_to_slot[VARYING_SLOT_VAR0 + i] + 1;
    } else { /* NX_AIR_STAGE_FRAGMENT */
        struct brw_fs_prog_key key;
        memset(&key, 0, sizeof(key));
        /* color_target_count 由 store_output FRAG_RESULT_DATA* 扫描得出（1 或 2）。 */
        key.nr_color_regions = out->ps.color_target_count ? out->ps.color_target_count : 1u;
        auto &prog_data = fs_data;

        struct brw_compile_fs_params params;
        memset(&params, 0, sizeof(params));
        params.base.mem_ctx = c.mem_ctx;
        params.base.nir = nir;
        params.base.key = &key.base;
        params.base.prog_data = &prog_data.base;
        params.max_polygons = 1;
        const uint64_t interpolated = nir->info.linear_varyings | nir->info.perspective_varyings;

        assembly = brw_compile(c.compiler, &params.base);
        stage_prog_data = &prog_data.base;
        if (!assembly) {
            if (err && errlen)
                snprintf(err, errlen, "nx_compile: brw_compile(fs) failed: %s",
                         params.base.error_str ? params.base.error_str : "(no message)");
            return -EINVAL;
        }
        dump_nir(nir, ".lowered");

        out->simd = prog_data.dispatch_16 ? 16 : prog_data.dispatch_32 ? 32 : 8;
        out->dispatch_width = out->simd;
        out->slm_size = prog_data.base.total_shared;
        nx_ps_meta &ps = out->ps;
        ps.dispatch_8 = prog_data.dispatch_8;
        ps.dispatch_16 = prog_data.dispatch_16;
        ps.dispatch_32 = prog_data.dispatch_32;
        ps.dispatch_multi = prog_data.dispatch_multi;
        ps.grf_start_8 = prog_data.base.dispatch_grf_start_reg;
        ps.grf_start_16 = prog_data.dispatch_grf_start_reg_16;
        ps.grf_start_32 = prog_data.dispatch_grf_start_reg_32;
        ps.prog_offset_8 = 0;
        ps.prog_offset_16 = prog_data.prog_offset_16;
        ps.prog_offset_32 = prog_data.prog_offset_32;
        ps.num_varying_inputs = prog_data.num_varying_inputs;
        if (ps.num_varying_inputs > NX_MAX_VARYING_SOURCES) {
            if (err && errlen)
                snprintf(err, errlen, "nx_compile: too many fragment varyings");
            return -ENOTSUP;
        }
        ps.flat_inputs = prog_data.flat_inputs;
        for (unsigned i = 0; i < prog_data.urb_setup_attribs_count; i++) {
            unsigned location = prog_data.urb_setup_attribs[i];
            int input = prog_data.urb_setup[location];
            if (location == VARYING_SLOT_PNTC && input >= 0 && input < NX_MAX_VARYING_SOURCES) {
                ps.point_coord_inputs |= 1u << input;
                continue;
            }
            if (location < VARYING_SLOT_VAR0 || location >= VARYING_SLOT_VAR0 + NX_MAX_USER_VARYINGS ||
                input < 0 || input >= NX_MAX_VARYING_SOURCES) {
                if (err && errlen)
                    snprintf(err, errlen, "nx_compile: unsupported fragment varying location=%u input=%d count=%u",
                             location, input, ps.num_varying_inputs);
                return -ENOTSUP;
            }
            ps.varying_locations[input] = location - VARYING_SLOT_VAR0 + 1;
            if (!(interpolated & (UINT64_C(1) << location)))
                ps.flat_inputs |= 1u << input;
        }
        ps.uses_vmask = prog_data.uses_vmask;
        ps.uses_omask = prog_data.uses_omask;
        ps.computed_depth_mode = prog_data.computed_depth_mode;
        ps.computed_stencil = prog_data.computed_stencil;
        ps.persample_dispatch = prog_data.persample_dispatch;
        ps.uses_pos_offset = prog_data.uses_pos_offset;
        ps.uses_src_depth = prog_data.uses_src_depth;
        ps.uses_src_w = prog_data.uses_src_w;
        ps.uses_kill = prog_data.uses_kill;
        ps.pulls_bary = prog_data.pulls_bary;
        ps.uses_nonperspective_interp_modes = prog_data.uses_nonperspective_interp_modes;
        ps.barycentric_interp_modes = prog_data.barycentric_interp_modes;
        ps.max_threads_per_psd_minus1 = c.devinfo.max_threads_per_psd - 1;
    }

    if (stage != NX_AIR_STAGE_KERNEL && stage_prog_data->total_scratch) {
        if (err && errlen)
            snprintf(err, errlen, "nx_compile: render shader scratch storage unsupported");
        return -ENOTSUP;
    }
    const unsigned program_size = stage_prog_data->program_size;
    if (program_size == 0 || (program_size & 3)) {
        if (err && errlen) snprintf(err, errlen, "nx_compile: invalid program_size %u", program_size);
        return -EIO;
    }
    out->code = (uint8_t *)malloc(program_size);
    if (!out->code) {
        if (err && errlen) snprintf(err, errlen, "nx_compile: out of memory");
        return -ENOMEM;
    }
    memcpy(out->code, assembly, program_size);
    out->size = program_size;
    out->reg_count = stage_prog_data->grf_used;

    dump_asm(out);
    return 0;
}

namespace {

bool nx_write_all(int fd, const void *p, size_t n)
{
    const uint8_t *b = (const uint8_t *)p;
    while (n) {
        ssize_t w = write(fd, b, n);
        if (w < 0 && errno == EINTR)
            continue;
        if (w <= 0)
            return false;
        b += w;
        n -= (size_t)w;
    }
    return true;
}

bool nx_read_all(int fd, void *p, size_t n, int timeout_ms)
{
    uint8_t *b = (uint8_t *)p;
    while (n) {
        struct pollfd pfd = { fd, POLLIN, 0 };
        int pr = poll(&pfd, 1, timeout_ms);
        if (pr < 0 && errno == EINTR)
            continue;
        if (pr <= 0)
            return false;
        ssize_t r = read(fd, b, n);
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0)
            return false;
        b += r;
        n -= (size_t)r;
    }
    return true;
}

#ifdef __APPLE__
constexpr uint32_t kNxShaderCacheMagic = 0x4353584eu; /* "NXSC" */
constexpr uint32_t kNxShaderCacheVersion = 3u;
constexpr uint32_t kNxShaderCacheMaxCode = 4u << 20;

struct NxShaderCacheHeader {
    uint32_t magic;
    uint32_t version;
    uint8_t key[32];
    uint32_t bin_size;
    uint32_t code_size;
};

bool nx_cache_enabled()
{
    static int s_enabled = -1;
    if (s_enabled < 0) {
        const char *no_cache = getenv("NX_NO_SHADER_CACHE");
        const char *dump = getenv("NX_DUMP");
        s_enabled = (!(no_cache && no_cache[0] && no_cache[0] != '0') &&
                     !(dump && dump[0])) ? 1 : 0;
    }
    return s_enabled != 0;
}

bool nx_cache_dir(char *out, size_t outlen)
{
    static char s_dir[512];
    static std::mutex s_dir_mu;
    static bool s_init = false;
    static bool s_ok = false;

    std::lock_guard<std::mutex> lock(s_dir_mu);
    if (s_init) {
        if (!s_ok)
            return false;
        return snprintf(out, outlen, "%s", s_dir) < (int)outlen;
    }
    s_init = true;

    const uid_t euid = geteuid();
    char base[512] = {};
    const char *env_dir = getenv("NX_SHADER_CACHE_DIR");
    if (env_dir && env_dir[0]) {
        snprintf(base, sizeof(base), "%s", env_dir);
    } else if (confstr(_CS_DARWIN_USER_CACHE_DIR, base, sizeof(base)) > 0 && base[0]) {
        const size_t len = strlen(base);
        snprintf(base + len, sizeof(base) - len, "%sorg.nativexe.sc",
                 (len && base[len - 1] == '/') ? "" : "/");
    } else {
        snprintf(base, sizeof(base), "/var/tmp/org.nativexe.sc-%u", (unsigned)euid);
    }

    if (mkdir(base, 0700) != 0 && errno != EEXIST)
        return false;
    struct stat st{};
    if (lstat(base, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != euid)
        return false;
    if ((st.st_mode & 0077) != 0)
        (void)chmod(base, 0700);
    snprintf(s_dir, sizeof(s_dir), "%s", base);
    s_ok = true;
    return snprintf(out, outlen, "%s", s_dir) < (int)outlen;
}

bool nx_cache_compute_key(nx_air_stage stage, const nx_devinfo *dev, const nir_shader *nir,
                          uint8_t out_key[32], char *out_path, size_t pathlen)
{
    char dir[512];
    if (!nx_cache_dir(dir, sizeof(dir)))
        return false;

    struct blob b{};
    blob_init(&b);
    nir_serialize(&b, nir, false);
    if (b.out_of_memory || !b.data || !b.size) {
        blob_finish(&b);
        return false;
    }

    static const char kTag[] = "NXSC-v4|mesa-26.2.5";
    const uint32_t meta[6] = {
        (uint32_t)sizeof(nx_shader_bin),
        (uint32_t)stage,
        dev->pci_vendor,
        dev->pci_device,
        dev->graphics_ver,
        (uint32_t)b.size,
    };
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx, kTag, (CC_LONG)sizeof(kTag));
    CC_SHA256_Update(&ctx, meta, (CC_LONG)sizeof(meta));
    CC_SHA256_Update(&ctx, b.data, (CC_LONG)b.size);
    CC_SHA256_Final(out_key, &ctx);
    blob_finish(&b);

    static const char kHex[] = "0123456789abcdef";
    char hex[65];
    for (int i = 0; i < 32; i++) {
        hex[i * 2] = kHex[out_key[i] >> 4];
        hex[i * 2 + 1] = kHex[out_key[i] & 0x0f];
    }
    hex[64] = '\0';
    return snprintf(out_path, pathlen, "%s/%s.bin", dir, hex) < (int)pathlen;
}

bool nx_cache_load(const char *path, const uint8_t key[32], nx_shader_bin *out)
{
    const int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0)
        return false;
    struct stat st{};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid()) {
        close(fd);
        return false;
    }
    NxShaderCacheHeader hdr{};
    if (!nx_read_all(fd, &hdr, sizeof(hdr), 5000) ||
        hdr.magic != kNxShaderCacheMagic ||
        hdr.version != kNxShaderCacheVersion ||
        hdr.bin_size != sizeof(nx_shader_bin) ||
        hdr.code_size == 0 || (hdr.code_size & 3u) ||
        hdr.code_size > kNxShaderCacheMaxCode ||
        st.st_size != (off_t)(sizeof(hdr) + sizeof(nx_shader_bin) + hdr.code_size) ||
        memcmp(hdr.key, key, 32) != 0) {
        close(fd);
        return false;
    }
    nx_shader_bin bin{};
    if (!nx_read_all(fd, &bin, sizeof(bin), 5000)) {
        close(fd);
        return false;
    }
    uint8_t *code = (uint8_t *)malloc(hdr.code_size);
    if (!code || !nx_read_all(fd, code, hdr.code_size, 5000)) {
        free(code);
        close(fd);
        return false;
    }
    close(fd);
    bin.code = code;
    bin.size = hdr.code_size;
    *out = bin;
    return true;
}

void nx_cache_store(const char *path, const uint8_t key[32], const nx_shader_bin *bin)
{
    if (!bin || !bin->code || !bin->size || (bin->size & 3u) || bin->size > kNxShaderCacheMaxCode)
        return;
    char tmp[640];
    if (snprintf(tmp, sizeof(tmp), "%s.tmp.%d.%p", path, (int)getpid(), (const void *)bin) >= (int)sizeof(tmp))
        return;
    const int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0)
        return;
    NxShaderCacheHeader hdr{};
    hdr.magic = kNxShaderCacheMagic;
    hdr.version = kNxShaderCacheVersion;
    memcpy(hdr.key, key, 32);
    hdr.bin_size = (uint32_t)sizeof(nx_shader_bin);
    hdr.code_size = (uint32_t)bin->size;
    nx_shader_bin stored = *bin;
    stored.code = NULL;
    const bool ok = nx_write_all(fd, &hdr, sizeof(hdr)) &&
                    nx_write_all(fd, &stored, sizeof(stored)) &&
                    nx_write_all(fd, bin->code, bin->size);
    close(fd);
    if (ok)
        (void)rename(tmp, path);
    else
        (void)unlink(tmp);
}
#endif

struct NxCompileSlot {
    static constexpr int kMaxConcurrent = 4;
    static std::mutex &mu() { static std::mutex m; return m; }
    static std::condition_variable &cv() { static std::condition_variable c; return c; }
    static int &active() { static int a = 0; return a; }

    NxCompileSlot()
    {
        std::unique_lock<std::mutex> lock(mu());
        cv().wait(lock, []() { return active() < kMaxConcurrent; });
        active()++;
    }
    ~NxCompileSlot()
    {
        {
            std::lock_guard<std::mutex> lock(mu());
            active()--;
        }
        cv().notify_one();
    }
};

} // namespace

/* Mesa 的 brw 后端对个别着色器会命中 __builtin_trap（SIGILL）。在 WindowServer 里这会
 * 直接打死整个图形服务，所以把编译放进 fork 出来的子进程：子进程崩溃/超时只返回错误。
 * 使用 4 槽并发限流代替单全局锁，避免后台异步编译大型 uber-shader（如 QuartzCore Xgc）
 * 时把 CA::CG::Queue 的轻量着色器阻塞 10–14s 进而拖死主线程。 */
extern "C" int nx_compile(nx_air_stage stage, const nx_devinfo *dev, struct nir_shader *nir,
                          nx_shader_bin *out, char *err, size_t errlen)
{
    if (!dev || !nir || !out) {
        if (err && errlen)
            snprintf(err, errlen, "nx_compile: bad argument");
        return -EINVAL;
    }
    memset(out, 0, sizeof(*out));
#ifdef __APPLE__
    uint8_t cache_key[32] = {};
    char cache_path[640] = {};
    const bool use_cache = nx_cache_enabled() &&
                           nx_cache_compute_key(stage, dev, nir, cache_key, cache_path, sizeof(cache_path));
    if (use_cache && nx_cache_load(cache_path, cache_key, out))
        return 0;
#endif
    if (getenv("NX_COMPILE_INPROCESS")) {
        const int r = nx_compile_inprocess(stage, dev, nir, out, err, errlen);
#ifdef __APPLE__
        if (r == 0 && use_cache)
            nx_cache_store(cache_path, cache_key, out);
#endif
        return r;
    }

    NxCompileSlot slot;

    int fds[2];
    pid_t pid = -1;
    bool fork_failed = false;
    {
        static std::mutex fork_mutex;
        std::lock_guard<std::mutex> lock(fork_mutex);
        if (pipe(fds) != 0) {
            fork_failed = true;
        } else {
            pid = fork();
            if (pid < 0) {
                close(fds[0]);
                close(fds[1]);
                fork_failed = true;
            }
        }
    }
    if (fork_failed) {
        const int r = nx_compile_inprocess(stage, dev, nir, out, err, errlen);
#ifdef __APPLE__
        if (r == 0 && use_cache)
            nx_cache_store(cache_path, cache_key, out);
#endif
        return r;
    }
    if (pid == 0) {
        close(fds[0]);
        alarm(120);
        nx_shader_bin bin{};
        char cerr[512] = {};
        const int ret = nx_compile_inprocess(stage, dev, nir, &bin, cerr, sizeof(cerr));
        const int32_t status = ret;
        bool ok = nx_write_all(fds[1], &status, sizeof(status)) &&
                  nx_write_all(fds[1], cerr, sizeof(cerr));
        if (ok && ret == 0) {
            const uint64_t size = bin.size;
            ok = nx_write_all(fds[1], &bin, sizeof(bin)) &&
                 nx_write_all(fds[1], &size, sizeof(size)) &&
                 (size == 0 || nx_write_all(fds[1], bin.code, (size_t)size));
        }
        close(fds[1]);
        _exit(ok ? 0 : 1);
    }
    close(fds[1]);

    int32_t status = -EFAULT;
    char cerr[512] = {};
    nx_shader_bin bin{};
    uint64_t code_size = 0;
    uint8_t *code = NULL;
    bool ok = nx_read_all(fds[0], &status, sizeof(status), 180000) &&
              nx_read_all(fds[0], cerr, sizeof(cerr), 10000);
    if (ok && status == 0) {
        ok = nx_read_all(fds[0], &bin, sizeof(bin), 10000) &&
             nx_read_all(fds[0], &code_size, sizeof(code_size), 10000);
        if (ok && code_size) {
            code = (uint8_t *)malloc((size_t)code_size);
            ok = code && nx_read_all(fds[0], code, (size_t)code_size, 120000);
        }
    }
    close(fds[0]);
    if (!ok)
        kill(pid, SIGKILL);
    int wstatus = 0;
    waitpid(pid, &wstatus, 0);

    if (!ok || !WIFEXITED(wstatus) || WEXITSTATUS(wstatus) != 0) {
        free(code);
        if (err && errlen) {
            if (WIFSIGNALED(wstatus))
                snprintf(err, errlen, "nx_compile: compiler subprocess killed by signal %d",
                         WTERMSIG(wstatus));
            else
                snprintf(err, errlen, "nx_compile: compiler subprocess failed (%s)",
                         ok ? "non-zero exit" : "timeout or broken pipe");
        }
        return -EFAULT;
    }
    if (status != 0) {
        free(code);
        if (err && errlen)
            snprintf(err, errlen, "%s", cerr[0] ? cerr : "nx_compile: failed");
        return status;
    }
    bin.code = code;
    bin.size = (size_t)code_size;
    *out = bin;
#ifdef __APPLE__
    if (use_cache)
        nx_cache_store(cache_path, cache_key, out);
#endif
    return 0;
}
