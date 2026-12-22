// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — Xe-LPG (GFX 12.7 / 0x7D51) 3D render pass 状态包（M2）。
//
// 状态顺序对照 ANV（genX_cmd_buffer.c / genX_gfx_state.c）与 BLORP
// （blorp_genX_exec_brw.h）；所有包用 Mesa 生成的 gen125_pack.h 打包。
// 支持单个 linear color attachment（RGBA8/BGRA8）、1x MSAA、无深度/模板/混合。

#include "nx_cmd.h"

#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <string.h>

#include "compiler/shader_enums.h"
#include "dev/intel_device_info.h"
extern "C" {
#include "intel/common/intel_l3_config.h"
}
#include "isl/isl.h"

/* gen125_pack.h 需要的最小 genxml 钩子；地址已由调用方算好，这里直接返回。 */
struct NxRenderGenUserData {
    int unused;
};

#define __gen_user_data struct NxRenderGenUserData
#define __gen_address_type uint64_t

static uint64_t nx_render_combine_address(struct NxRenderGenUserData *data, void *location,
                                          uint64_t addr, uint32_t delta)
{
    (void)data;
    (void)location;
    return addr + delta;
}

#define __gen_combine_address nx_render_combine_address

#include "gen125_pack.h"

namespace {

/* 状态内存布局（NX_CMD_STATE_MEM_SIZE = 16 KB，页对齐）。 */
constexpr uint32_t kOffSurface  = 0x0000;  /* RENDER_SURFACE_STATE（64B 对齐） */
constexpr uint32_t kOffCCViewport = 0x0040; /* CC_VIEWPORT（32B 对齐） */
constexpr uint32_t kOffBlend    = 0x0080;  /* BLEND_STATE（64B 对齐） */
constexpr uint32_t kOffColorCalc = 0x0100; /* COLOR_CALC_STATE（64B 对齐） */
constexpr uint32_t kOffScissor  = 0x0140;  /* SCISSOR_RECT（64B 对齐） */
constexpr uint32_t kOffSFClip   = 0x0180;  /* SF_CLIP_VIEWPORT（64B 对齐） */
constexpr uint32_t kOffTexture  = 0x01c0;  /* sampled RENDER_SURFACE_STATE */
constexpr uint32_t kOffSampler  = 0x0200;  /* SAMPLER_STATE（32B 对齐） */
constexpr uint32_t kOffBindTable = 0x1000; /* 绑定表（池 base 对齐 4KB，偏移 32B 对齐） */
constexpr uint32_t kOffVSBindTable = 0x1100;
constexpr uint32_t kOffVSConstants = 0x2000;
constexpr uint32_t kOffPSConstants = kOffVSConstants + 64 * NX_MAX_RENDER_BUFFERS;

static_assert(kOffPSConstants + 64 * NX_MAX_RENDER_BUFFERS <= NX_CMD_STATE_MEM_SIZE,
              "state layout overflow");

struct NxRenderDev {
    bool ok;
    uint16_t pci_device;
    struct intel_device_info info;
    struct isl_device isl;
    const struct intel_l3_config *l3;
};

NxRenderDev nx_render_dev(uint32_t pci_device)
{
    static NxRenderDev cache{};
    if (cache.ok && cache.pci_device == (uint16_t)pci_device)
        return cache;

    NxRenderDev dev{};
    dev.pci_device = (uint16_t)pci_device;
    if (!intel_get_device_info_from_pci_id(dev.pci_device, &dev.info))
        return dev;
    isl_device_init(&dev.isl, &dev.info);
    dev.l3 = intel_get_l3_config(&dev.info,
                                 intel_get_default_l3_weights(&dev.info, false, false));
    dev.ok = true;
    cache = dev;
    return dev;
}

template <typename T, typename Pack>
int nx_pack_emit(nx_cmd_buf *c, size_t length, const T &st, Pack pack)
{
    uint32_t dw[64] = {};
    assert(length <= 64);
    pack(nullptr, dw, &st);
    return nx_cmd_emit_array(c, dw, length);
}

int nx_pipe_control(nx_cmd_buf *c, bool cs_stall, bool hdc, bool rt, bool depth,
                    bool untyped, bool state_inv, bool const_inv, bool tex_inv,
                    bool inst_inv)
{
    struct GFX125_PIPE_CONTROL pc = { GFX125_PIPE_CONTROL_header };
    pc.CommandStreamerStallEnable = cs_stall;
    pc.HDCPipelineFlushEnable = hdc;
    pc.RenderTargetCacheFlushEnable = rt;
    pc.DepthCacheFlushEnable = depth;
    pc.UntypedDataPortCacheFlushEnable = untyped;
    pc.StateCacheInvalidationEnable = state_inv;
    pc.ConstantCacheInvalidationEnable = const_inv;
    pc.TextureCacheInvalidationEnable = tex_inv;
    pc.InstructionCacheInvalidateEnable = inst_inv;
    pc.PostSyncOperation = NoWrite;
    return nx_pack_emit(c, GFX125_PIPE_CONTROL_length, pc, GFX125_PIPE_CONTROL_pack);
}

bool nx_fill_surface_state(const NxRenderDev &dev, uint8_t *state,
                           const nx_cmd_render_target *rt, uint32_t mocs, isl_surf_usage_flags_t usage)
{
    if (dev.isl.ss.size > 0x40 || dev.isl.ss.align > 0x40 || !rt->addr ||
        (rt->addr & 4095u) || !rt->width || !rt->height || !rt->pitch ||
        (rt->format != NX_CMD_RT_BGRA8 && rt->format != NX_CMD_RT_RGBA8))
        return false;

    const enum isl_format fmt = rt->format == NX_CMD_RT_BGRA8
        ? ISL_FORMAT_B8G8R8A8_UNORM
        : ISL_FORMAT_R8G8B8A8_UNORM;

    struct isl_surf_init_info init{};
    init.dim = ISL_SURF_DIM_2D;
    init.format = fmt;
    init.width = rt->width;
    init.height = rt->height;
    init.depth = 1;
    init.levels = 1;
    init.array_len = 1;
    init.samples = 1;
    init.row_pitch_B = rt->pitch;
    init.usage = usage;
    init.tiling_flags = ISL_TILING_LINEAR_BIT;

    struct isl_surf surf{};
    if (!isl_surf_init_s(&dev.isl, &surf, &init))
        return false;

    struct isl_view view{};
    view.usage = usage;
    view.format = fmt;
    view.levels = 1;
    view.array_len = 1;
    view.swizzle = ISL_SWIZZLE_IDENTITY;

    struct isl_surf_fill_state_info info{};
    info.surf = &surf;
    info.view = &view;
    info.address = rt->addr;
    info.mocs = mocs;
    info.aux_usage = ISL_AUX_USAGE_NONE;
    dev.isl.surf_fill_state_s(&dev.isl, state, &info);
    return true;
}

int nx_fill_constant_surfaces(const NxRenderDev &dev, uint8_t *state,
                              const nx_cmd_constant_buffer *buffers, uint32_t table_offset,
                              uint32_t surface_offset, unsigned first_bti, unsigned *entries)
{
    uint32_t *table = reinterpret_cast<uint32_t *>(state + table_offset);
    for (unsigned slot = 0; slot < NX_MAX_RENDER_BUFFERS; slot++) {
        const nx_cmd_constant_buffer &buffer = buffers[slot];
        if (!buffer.addr)
            continue;
        if ((buffer.addr & 15u) || !buffer.size || buffer.size > NX_RENDER_CONSTANT_MAX_SIZE)
            return -EINVAL;
        const unsigned bti = first_bti + slot;
        table[bti] = surface_offset + 64 * slot;
        struct isl_buffer_fill_state_info info{};
        info.address = buffer.addr;
        info.size_B = (buffer.size + 15u) & ~15u;
        info.mocs = isl_mocs(&dev.isl, ISL_SURF_USAGE_CONSTANT_BUFFER_BIT, false);
        info.format = ISL_FORMAT_RAW;
        info.swizzle = ISL_SWIZZLE_IDENTITY;
        info.stride_B = 1;
        info.usage = ISL_SURF_USAGE_CONSTANT_BUFFER_BIT;
        dev.isl.buffer_fill_state_s(&dev.isl, state + table[bti], &info);
        *entries = bti + 1;
    }
    return 0;
}

int nx_emit_vertex_elements(nx_cmd_buf *c, const nx_cmd_draw_3d *draw, uint32_t mocs)
{
    const unsigned count = draw->pipe.vs.input_count;
    if (count) {
        const nx_cmd_vertex_buffer &buffer = draw->vertex_buffer;
        if (!buffer.addr || !buffer.stride || buffer.stride > 4095 ||
            count > NX_CMD_MAX_VERTEX_ATTRIBUTES)
            return -EINVAL;
        uint32_t vb_dw[1 + GFX125_VERTEX_BUFFER_STATE_length] = {};
        const struct GFX125_3DSTATE_VERTEX_BUFFERS vb = { GFX125_3DSTATE_VERTEX_BUFFERS_header };
        GFX125_3DSTATE_VERTEX_BUFFERS_pack(nullptr, vb_dw, &vb);
        struct GFX125_VERTEX_BUFFER_STATE st{};
        st.BufferPitch = buffer.stride;
        st.AddressModifyEnable = true;
        st.MOCS = mocs;
        st.BufferStartingAddress = buffer.addr;
        st.BufferSize = buffer.size;
        GFX125_VERTEX_BUFFER_STATE_pack(nullptr, vb_dw + 1, &st);
        int ret = nx_cmd_emit_array(c, vb_dw, sizeof(vb_dw) / sizeof(*vb_dw));
        if (ret)
            return ret;
    }

    const nx_vs_meta &vs = draw->pipe.vs;
    const bool sgvs = vs.uses_vertexid || vs.uses_instanceid ||
                      vs.uses_firstvertex || vs.uses_baseinstance;
    const unsigned elements = count + (sgvs || !count ? 1u : 0u);
    uint32_t ve_dw[1 + 2 * (NX_CMD_MAX_VERTEX_ATTRIBUTES + 1)] = {};
    struct GFX125_3DSTATE_VERTEX_ELEMENTS ve = { GFX125_3DSTATE_VERTEX_ELEMENTS_header };
    ve.DWordLength = 2 * elements - 1;
    GFX125_3DSTATE_VERTEX_ELEMENTS_pack(nullptr, ve_dw, &ve);
    constexpr enum isl_format formats[] = {
        ISL_FORMAT_R32_FLOAT, ISL_FORMAT_R32G32_FLOAT,
        ISL_FORMAT_R32G32B32_FLOAT, ISL_FORMAT_R32G32B32A32_FLOAT,
    };
    for (unsigned i = 0; i < elements; i++) {
        struct GFX125_VERTEX_ELEMENT_STATE elem{};
        elem.Valid = true;
        elem.SourceElementFormat = ISL_FORMAT_R32G32B32A32_FLOAT;
        elem.Component0Control = VFCOMP_STORE_0;
        elem.Component1Control = VFCOMP_STORE_0;
        elem.Component2Control = VFCOMP_STORE_0;
        elem.Component3Control = VFCOMP_STORE_0;
        if (i < count) {
            const nx_cmd_vertex_attribute &attr = draw->attributes[i];
            const uint64_t end = (uint64_t)attr.offset + 4 * attr.components;
            /* Indexed VF uses the actual index plus base vertex and the programmed VB bound. */
            const uint64_t last = draw->indices.index_size ? 0 :
                (uint64_t)draw->first_vertex + draw->vertex_count - 1;
            if (!attr.components || attr.components > 4 || attr.offset > 2047 ||
                end > draw->vertex_buffer.stride ||
                last * draw->vertex_buffer.stride + end > draw->vertex_buffer.size)
                return -EINVAL;
            elem.SourceElementOffset = attr.offset;
            elem.SourceElementFormat = formats[attr.components - 1];
            elem.Component0Control = VFCOMP_STORE_SRC;
            elem.Component1Control = attr.components >= 2 ? VFCOMP_STORE_SRC : VFCOMP_STORE_0;
            elem.Component2Control = attr.components >= 3 ? VFCOMP_STORE_SRC : VFCOMP_STORE_0;
            elem.Component3Control = attr.components >= 4 ? VFCOMP_STORE_SRC : VFCOMP_STORE_1_FP;
        } else if (sgvs) {
            elem.VertexBufferIndex = 31;
            elem.SourceElementFormat = ISL_FORMAT_R32G32_UINT;
        }
        GFX125_VERTEX_ELEMENT_STATE_pack(nullptr, ve_dw + 1 + 2 * i, &elem);
    }
    return nx_cmd_emit_array(c, ve_dw, 1 + 2 * elements);
}

/* MI_LOAD_REGISTER_IMM 写 L3ALLOC：UBR/RO/DC/All 分配来自 intel_get_l3_config，
 * 与随即发出的 3DSTATE_URB_ALLOC_* 一致（同 ANV 的 genX(emit_l3_config)）。 */
int nx_emit_l3_alloc(nx_cmd_buf *c, const NxRenderDev &dev)
{
    struct GFX125_L3ALLOC l3{};
    if (!dev.l3 || dev.l3->n[INTEL_L3P_ALL] > 126) {
        l3.L3FullWayAllocationEnable = true;
    } else {
        l3.URBAllocation = dev.l3->n[INTEL_L3P_URB];
        l3.ROAllocation = dev.l3->n[INTEL_L3P_RO];
        l3.DCAllocation = dev.l3->n[INTEL_L3P_DC];
        l3.AllAllocation = dev.l3->n[INTEL_L3P_ALL];
    }
    uint32_t reg = 0;
    GFX125_L3ALLOC_pack(nullptr, &reg, &l3);

    struct GFX125_MI_LOAD_REGISTER_IMM lri = { GFX125_MI_LOAD_REGISTER_IMM_header };
    lri.RegisterOffset = GFX125_L3ALLOC_num;
    lri.DataDWord = reg;
    return nx_pack_emit(c, GFX125_MI_LOAD_REGISTER_IMM_length, lri,
                        GFX125_MI_LOAD_REGISTER_IMM_pack);
}

/* 3DSTATE_PS 的 KSP/GRF 起始寄存器按 Mesa brw_fs_simd_width_for_ksp（GFX<20）映射，
 * 与 brw_fs_prog_data_prog_offset / dispatch_grf_start_reg 同一套规则。 */
struct NxPsKsp {
    uint32_t width;       /* 8 / 16 / 32 / 0 */
    uint32_t grf_start;
    uint32_t prog_offset;
};

NxPsKsp nx_ps_ksp(const nx_ps_meta &ps, int ksp)
{
    const bool e8 = ps.dispatch_8 || ps.dispatch_multi != 0;
    const bool e16 = ps.dispatch_16 != 0;
    const bool e32 = ps.dispatch_32 != 0;
    uint32_t width = 0;
    if (ksp == 0)
        width = e8 ? 8 : ((e16 && !e32) ? 16 : ((e32 && !e16) ? 32 : 0));
    else if (ksp == 1)
        width = (e32 && (e16 || e8)) ? 32 : 0;
    else
        width = (e16 && (e32 || e8)) ? 16 : 0;

    NxPsKsp out{};
    out.width = width;
    if (width == 8) {
        out.grf_start = ps.grf_start_8;
        out.prog_offset = ps.prog_offset_8;
    } else if (width == 16) {
        out.grf_start = ps.grf_start_16;
        out.prog_offset = ps.prog_offset_16;
    } else if (width == 32) {
        out.grf_start = ps.grf_start_32;
        out.prog_offset = ps.prog_offset_32;
    }
    return out;
}

/* 3DSTATE_SF_CLIP_VIEWPORT（dynamic state）：Metal NDC +Y 向上，而 Intel viewport
 * 变换的 +Y 朝下，所以 flip_y 时 m11 取负。 */
void nx_fill_sf_clip_viewport(uint8_t *dst, const nx_cmd_draw_3d *d)
{
    struct GFX125_SF_CLIP_VIEWPORT vp{};
    const float w = (float)d->width, h = (float)d->height;
    const float x = (float)d->x, y = (float)d->y;
    vp.ViewportMatrixElementm00 = w / 2.0f;
    vp.ViewportMatrixElementm11 = d->flip_y ? -h / 2.0f : h / 2.0f;
    vp.ViewportMatrixElementm22 = 1.0f;
    vp.ViewportMatrixElementm30 = x + w / 2.0f;
    vp.ViewportMatrixElementm31 = y + h / 2.0f;
    vp.ViewportMatrixElementm32 = 0.0f;
    vp.XMinClipGuardband = -1.0f;
    vp.XMaxClipGuardband = 1.0f;
    vp.YMinClipGuardband = -1.0f;
    vp.YMaxClipGuardband = 1.0f;
    vp.XMinViewPort = x;
    vp.XMaxViewPort = x + w - 1.0f;
    vp.YMinViewPort = y < y + h ? y : y + h;
    vp.YMaxViewPort = (y > y + h ? y : y + h) - 1.0f;
    GFX125_SF_CLIP_VIEWPORT_pack(nullptr, dst, &vp);
}

} // namespace

extern "C" int nx_cmd_render_draw(nx_cmd_buf *c, const nx_cmd_draw_3d *d)
{
    if (!c || !d || !d->state || !d->state->map || !d->state->gpu_addr ||
        !d->state->pci_device)
        return -EINVAL;
    if (!d->rt.addr || !d->rt.width || !d->rt.height || !d->rt.pitch ||
        !d->rt.width || !d->rt.height)
        return -EINVAL;
    if (!d->width || !d->height || !d->vertex_count)
        return -EINVAL;
    const nx_cmd_index_buffer &indices = d->indices;
    if (indices.index_size &&
        ((indices.index_size != 2 && indices.index_size != 4) ||
         !indices.addr || (indices.addr % indices.index_size) ||
         (uint64_t)d->vertex_count * indices.index_size > indices.size))
        return -EINVAL;
    const nx_cmd_blend &config = d->blend;
    if (config.disable_mask > 0xf ||
        (config.enabled &&
         ((unsigned)config.rgb_op >= NX_BLEND_OP_COUNT || (unsigned)config.alpha_op >= NX_BLEND_OP_COUNT ||
          (unsigned)config.src_rgb >= NX_BLEND_FACTOR_COUNT || (unsigned)config.dst_rgb >= NX_BLEND_FACTOR_COUNT ||
          (unsigned)config.src_alpha >= NX_BLEND_FACTOR_COUNT || (unsigned)config.dst_alpha >= NX_BLEND_FACTOR_COUNT)))
        return -EINVAL;
    if (d->rt.format != NX_CMD_RT_RGBA8 && d->rt.format != NX_CMD_RT_BGRA8)
        return -ENOTSUP;
    if (!d->pipe.vs_addr || !d->pipe.ps_addr || !d->pipe.vs_size || !d->pipe.ps_size)
        return -EINVAL;
    if ((d->rt.addr & 4095ull) != 0)
        return -EINVAL;
    if (!d->pipe.vs.max_threads_minus1 || !d->pipe.ps.max_threads_per_psd_minus1)
        return -EINVAL;

    NxRenderDev dev = nx_render_dev(d->state->pci_device);
    if (!dev.ok)
        return -ENODEV;

    uint8_t *state = static_cast<uint8_t *>(d->state->map);
    const uint64_t gpu_state = d->state->gpu_addr;
    const uint32_t mocs = d->rt.mocs ? d->rt.mocs : isl_mocs(&dev.isl, 0, false);

    /* 指令基址必须同时覆盖 VS 与 PS 的 code BO（两者都在各自 BO 的偏移 0）。 */
    const uint64_t instr_base = d->pipe.vs_addr < d->pipe.ps_addr
        ? d->pipe.vs_addr : d->pipe.ps_addr;
    const uint64_t vs_end = d->pipe.vs_addr + d->pipe.vs_size;
    const uint64_t ps_end = d->pipe.ps_addr + d->pipe.ps_size;
    const uint64_t instr_end = vs_end > ps_end ? vs_end : ps_end;
    if ((instr_base & 4095ull) != 0 || instr_end <= instr_base)
        return -EINVAL;
    const uint64_t vs_off = d->pipe.vs_addr - instr_base;
    const uint64_t ps_off = d->pipe.ps_addr - instr_base;
    if ((vs_off & 63ull) != 0 || (ps_off & 63ull) != 0)
        return -EINVAL;
    const uint32_t instr_pages = (uint32_t)((instr_end - instr_base + 4095) / 4096);

    const NxPsKsp ksp0 = nx_ps_ksp(d->pipe.ps, 0);
    const NxPsKsp ksp1 = nx_ps_ksp(d->pipe.ps, 1);
    const NxPsKsp ksp2 = nx_ps_ksp(d->pipe.ps, 2);
    if ((ksp0.width == 0 && ksp1.width == 0 && ksp2.width == 0) ||
        ((uint64_t)ksp0.prog_offset & 63ull) != 0 ||
        ((uint64_t)ksp1.prog_offset & 63ull) != 0 ||
        ((uint64_t)ksp2.prog_offset & 63ull) != 0)
        return -EINVAL;

    /* ---- 写状态内存：surface state / dynamic state / 绑定表 ---- */
    memset(state, 0, NX_CMD_STATE_MEM_SIZE);
    if (!nx_fill_surface_state(dev, state + kOffSurface, &d->rt, mocs,
                               ISL_SURF_USAGE_RENDER_TARGET_BIT))
        return -ENOTSUP;
    const bool sampled = d->sampled_texture.addr != 0;
    unsigned vs_entries = 0;
    unsigned ps_entries = sampled ? 2 : 1;
    int const_ret = nx_fill_constant_surfaces(dev, state, d->vs_constants, kOffVSBindTable,
                                              kOffVSConstants, 0, &vs_entries);
    if (const_ret)
        return const_ret;
    const_ret = nx_fill_constant_surfaces(dev, state, d->ps_constants, kOffBindTable,
                                          kOffPSConstants, NX_RENDER_PS_CONSTANT_BTI, &ps_entries);
    if (const_ret)
        return const_ret;
    if (sampled) {
        if (d->sampled_texture.addr == d->rt.addr ||
            !nx_fill_surface_state(dev, state + kOffTexture, &d->sampled_texture, mocs,
                                   ISL_SURF_USAGE_TEXTURE_BIT))
            return -ENOTSUP;
        reinterpret_cast<uint32_t *>(state + kOffBindTable)[1] = kOffTexture;
        struct GFX125_SAMPLER_STATE sampler{};
        sampler.MinModeFilter = d->sampler_min_linear ? MAPFILTER_LINEAR : MAPFILTER_NEAREST;
        sampler.MagModeFilter = d->sampler_mag_linear ? MAPFILTER_LINEAR : MAPFILTER_NEAREST;
        sampler.LODPreClampMode = CLAMP_MODE_OGL;
        sampler.MaxLOD = d->sampler_max_lod < 14.0f ? d->sampler_max_lod : 14.0f;
        sampler.TCXAddressControlMode = TCM_CLAMP;
        sampler.TCYAddressControlMode = TCM_CLAMP;
        sampler.TCZAddressControlMode = TCM_CLAMP;
        sampler.UAddressMinFilterRoundingEnable = d->sampler_min_linear;
        sampler.VAddressMinFilterRoundingEnable = d->sampler_min_linear;
        sampler.UAddressMagFilterRoundingEnable = d->sampler_mag_linear;
        sampler.VAddressMagFilterRoundingEnable = d->sampler_mag_linear;
        GFX125_SAMPLER_STATE_pack(nullptr, state + kOffSampler, &sampler);
    }

    {
        struct GFX125_CC_VIEWPORT vp{};
        vp.MinimumDepth = 0.0f;
        vp.MaximumDepth = 1.0f;
        GFX125_CC_VIEWPORT_pack(nullptr, state + kOffCCViewport, &vp);
    }
    constexpr enum GFX125_3D_Color_Buffer_Blend_Factor factors[] = {
        BLENDFACTOR_ZERO, BLENDFACTOR_ONE, BLENDFACTOR_SRC_COLOR, BLENDFACTOR_INV_SRC_COLOR,
        BLENDFACTOR_SRC_ALPHA, BLENDFACTOR_INV_SRC_ALPHA, BLENDFACTOR_DST_COLOR, BLENDFACTOR_INV_DST_COLOR,
        BLENDFACTOR_DST_ALPHA, BLENDFACTOR_INV_DST_ALPHA, BLENDFACTOR_SRC_ALPHA_SATURATE,
        BLENDFACTOR_CONST_COLOR, BLENDFACTOR_INV_CONST_COLOR, BLENDFACTOR_CONST_ALPHA, BLENDFACTOR_INV_CONST_ALPHA
    };
    constexpr enum GFX125_3D_Color_Buffer_Blend_Function ops[] = {
        BLENDFUNCTION_ADD, BLENDFUNCTION_SUBTRACT, BLENDFUNCTION_REVERSE_SUBTRACT,
        BLENDFUNCTION_MIN, BLENDFUNCTION_MAX
    };
    static_assert(sizeof(factors) / sizeof(*factors) == NX_BLEND_FACTOR_COUNT);
    static_assert(sizeof(ops) / sizeof(*ops) == NX_BLEND_OP_COUNT);
    struct GFX125_BLEND_STATE_ENTRY entry{};
    entry.WriteDisableRed = config.disable_mask & 1;
    entry.WriteDisableGreen = config.disable_mask & 2;
    entry.WriteDisableBlue = config.disable_mask & 4;
    entry.WriteDisableAlpha = config.disable_mask & 8;
    entry.PreBlendColorClampEnable = true;
    entry.PostBlendColorClampEnable = true;
    entry.ColorClampRange = COLORCLAMP_RTFORMAT;
    entry.SourceBlendFactor = BLENDFACTOR_ONE;
    entry.DestinationBlendFactor = BLENDFACTOR_ZERO;
    entry.SourceAlphaBlendFactor = BLENDFACTOR_ONE;
    entry.DestinationAlphaBlendFactor = BLENDFACTOR_ZERO;
    if (config.enabled) {
        entry.ColorBufferBlendEnable = true;
        entry.ColorBlendFunction = ops[config.rgb_op];
        entry.AlphaBlendFunction = ops[config.alpha_op];
        /* The hardware applies factors even for MIN/MAX, which use unfactored operands. */
        if (config.rgb_op >= NX_BLEND_MIN) {
            entry.DestinationBlendFactor = BLENDFACTOR_ONE;
        } else {
            entry.SourceBlendFactor = factors[config.src_rgb];
            entry.DestinationBlendFactor = factors[config.dst_rgb];
        }
        if (config.alpha_op >= NX_BLEND_MIN) {
            entry.DestinationAlphaBlendFactor = BLENDFACTOR_ONE;
        } else {
            entry.SourceAlphaBlendFactor = factors[config.src_alpha];
            entry.DestinationAlphaBlendFactor = factors[config.dst_alpha];
        }
    }
    struct GFX125_BLEND_STATE blend{};
    blend.IndependentAlphaBlendEnable = config.enabled;
    GFX125_BLEND_STATE_pack(nullptr, state + kOffBlend, &blend);
    GFX125_BLEND_STATE_ENTRY_pack(nullptr, state + kOffBlend + 4, &entry);
    {
        struct GFX125_COLOR_CALC_STATE cc{};
        cc.BlendConstantColorRed = d->blend_color[0];
        cc.BlendConstantColorGreen = d->blend_color[1];
        cc.BlendConstantColorBlue = d->blend_color[2];
        cc.BlendConstantColorAlpha = d->blend_color[3];
        GFX125_COLOR_CALC_STATE_pack(nullptr, state + kOffColorCalc, &cc);
    }
    {
        struct GFX125_SCISSOR_RECT sc{};
        sc.ScissorRectangleXMin = d->x;
        sc.ScissorRectangleYMin = d->y;
        sc.ScissorRectangleXMax = d->x + d->width - 1;
        sc.ScissorRectangleYMax = d->y + d->height - 1;
        GFX125_SCISSOR_RECT_pack(nullptr, state + kOffScissor, &sc);
    }
    nx_fill_sf_clip_viewport(state + kOffSFClip, d);
    /* 绑定表 1 项：entry[0] = surface state 相对 SurfaceStateBaseAddress 的偏移换算值。
     * 本文件把 surface state 放在状态内存偏移 0，所以 entry[0] = 0（memset 已清）。 */

    /* ---- URB 配置（VS 用 urb_entry_size；其它几何阶段关闭但给 1 的块大小） ---- */
    struct intel_urb_config urb{};
    urb.size[MESA_SHADER_VERTEX] = d->pipe.vs.urb_entry_size ? d->pipe.vs.urb_entry_size : 1;
    urb.size[MESA_SHADER_TESS_CTRL] = 1;
    urb.size[MESA_SHADER_TESS_EVAL] = 1;
    urb.size[MESA_SHADER_GEOMETRY] = 1;
    bool constrained = false;
    intel_get_urb_config(&dev.info, dev.l3, false, false, &urb, &constrained);
    (void)constrained;

    int ret = 0;

    /* ---- 切 3D pipeline ---- */
    /* 当前 pipeline 来自上次提交（compute 结束时是 GPGPU）：先刷 HDC/untyped + CS stall。 */
    ret = nx_pipe_control(c, true, true, true, true, true, false, false, false, false);
    if (ret) return ret;
    {
        struct GFX125_PIPELINE_SELECT ps = { GFX125_PIPELINE_SELECT_header };
        ps.MaskBits = 0x93;
        ps.MediaSamplerDOPClockGateEnable = true;
        ps.SystolicModeEnable = false;
        ps.PipelineSelection = _3D;
        ret = nx_pack_emit(c, GFX125_PIPELINE_SELECT_length, ps,
                           GFX125_PIPELINE_SELECT_pack);
        if (ret) return ret;
    }

    /* ---- STATE_BASE_ADDRESS（前带 RT/HDC flush + CS stall） ---- */
    ret = nx_pipe_control(c, true, true, true, false, false, false, false, false, false);
    if (ret) return ret;
    {
        struct GFX125_STATE_BASE_ADDRESS sba = { GFX125_STATE_BASE_ADDRESS_header };
        sba.GeneralStateBaseAddressModifyEnable = true;
        sba.GeneralStateMOCS = mocs;
        sba.GeneralStateBaseAddress = 0;
        sba.GeneralStateBufferSizeModifyEnable = true;
        sba.GeneralStateBufferSize = 1;
        sba.StatelessDataPortAccessMOCS = mocs;
        sba.L1CacheControl = L1CC_WB;

        sba.SurfaceStateBaseAddressModifyEnable = true;
        sba.SurfaceStateMOCS = mocs;
        sba.SurfaceStateBaseAddress = gpu_state;

        sba.DynamicStateBaseAddressModifyEnable = true;
        sba.DynamicStateMOCS = mocs;
        sba.DynamicStateBaseAddress = gpu_state;
        sba.DynamicStateBufferSizeModifyEnable = true;
        sba.DynamicStateBufferSize = NX_CMD_STATE_MEM_SIZE / 4096;

        sba.IndirectObjectBaseAddressModifyEnable = true;
        sba.IndirectObjectMOCS = mocs;
        sba.IndirectObjectBaseAddress = 0;
        sba.IndirectObjectBufferSizeModifyEnable = true;
        sba.IndirectObjectBufferSize = 1;

        sba.InstructionBaseAddressModifyEnable = true;
        sba.InstructionMOCS = mocs;
        sba.InstructionBaseAddress = instr_base;
        sba.InstructionBuffersizeModifyEnable = true;
        sba.InstructionBufferSize = instr_pages;

        sba.BindlessSurfaceStateBaseAddressModifyEnable = true;
        sba.BindlessSurfaceStateMOCS = mocs;
        sba.BindlessSurfaceStateBaseAddress = 0;
        sba.BindlessSurfaceStateSize = 0;

        sba.BindlessSamplerStateBaseAddressModifyEnable = true;
        sba.BindlessSamplerStateMOCS = mocs;
        sba.BindlessSamplerStateBaseAddress = 0;
        sba.BindlessSamplerStateBufferSize = 0;

        ret = nx_pack_emit(c, GFX125_STATE_BASE_ADDRESS_length, sba,
                           GFX125_STATE_BASE_ADDRESS_pack);
        if (ret) return ret;
    }
    /* SBA 之后失效 state/constant/texture cache。 */
    ret = nx_pipe_control(c, false, false, false, false, false, true, true, true, false);
    if (ret) return ret;

    /* ---- 3DSTATE_BINDING_TABLE_POOL_ALLOC（SBA 之后单独设绑定表池） ---- */
    ret = nx_pipe_control(c, true, false, false, false, false, false, false, false, false);
    if (ret) return ret;
    {
        struct GFX125_3DSTATE_BINDING_TABLE_POOL_ALLOC btpa = {
            GFX125_3DSTATE_BINDING_TABLE_POOL_ALLOC_header
        };
        btpa.MOCS = mocs;
        btpa.BindingTablePoolBaseAddress = gpu_state;
        btpa.BindingTablePoolBufferSize = NX_CMD_STATE_MEM_SIZE / 4096;
        ret = nx_pack_emit(c, GFX125_3DSTATE_BINDING_TABLE_POOL_ALLOC_length, btpa,
                           GFX125_3DSTATE_BINDING_TABLE_POOL_ALLOC_pack);
        if (ret) return ret;
    }
    ret = nx_pipe_control(c, false, false, false, false, false, true, false, true, false);
    if (ret) return ret;

    /* ---- L3 分配 + URB 分配 ---- */
    ret = nx_emit_l3_alloc(c, dev);
    if (ret) return ret;
    for (int i = 0; i <= MESA_SHADER_GEOMETRY; i++) {
        struct GFX125_3DSTATE_URB_ALLOC_VS u = { GFX125_3DSTATE_URB_ALLOC_VS_header };
        u._3DCommandSubOpcode += (uint32_t)i;
        if (urb.size[i] > 0)
            u.VSURBEntryAllocationSize = urb.size[i] - 1;
        u.VSURBStartingAddressSlice0 = urb.start[i];
        u.VSURBStartingAddressSliceN = urb.start[i];
        u.VSNumberofURBEntriesSlice0 = urb.entries[i];
        u.VSNumberofURBEntriesSliceN = urb.entries[i];
        ret = nx_pack_emit(c, GFX125_3DSTATE_URB_ALLOC_VS_length, u,
                           GFX125_3DSTATE_URB_ALLOC_VS_pack);
        if (ret) return ret;
    }

    /* ---- 固定功能与着色器状态 ---- */
    /* 清掉所有阶段的 push 常量（M2 不用常量缓冲）。 */
    {
        struct GFX125_3DSTATE_CONSTANT_ALL ca = { GFX125_3DSTATE_CONSTANT_ALL_header };
        ca.ShaderUpdateEnable = 0x1f;
        ca.MOCS = mocs;
        ret = nx_pack_emit(c, GFX125_3DSTATE_CONSTANT_ALL_length, ca,
                           GFX125_3DSTATE_CONSTANT_ALL_pack);
        if (ret) return ret;
    }
    {
        struct GFX125_3DSTATE_MULTISAMPLE ms = { GFX125_3DSTATE_MULTISAMPLE_header };
        ms.NumberofMultisamples = 0; /* 1x */
        ms.PixelLocation = CENTER;
        ret = nx_pack_emit(c, GFX125_3DSTATE_MULTISAMPLE_length, ms,
                           GFX125_3DSTATE_MULTISAMPLE_pack);
        if (ret) return ret;
    }
    {
        struct GFX125_3DSTATE_SAMPLE_MASK sm = { GFX125_3DSTATE_SAMPLE_MASK_header };
        sm.SampleMask = 0x1;
        ret = nx_pack_emit(c, GFX125_3DSTATE_SAMPLE_MASK_length, sm,
                           GFX125_3DSTATE_SAMPLE_MASK_pack);
        if (ret) return ret;
    }

    /* VS：只走 vertex_id（SGVS），无采样器/绑定表。 */
    {
        struct GFX125_3DSTATE_VS vs = { GFX125_3DSTATE_VS_header };
        vs.Enable = true;
        vs.KernelStartPointer = vs_off;
        vs.SIMD8DispatchEnable = d->pipe.vs.simd8_dispatch != 0;
        vs.StatisticsEnable = false;
        vs.SamplerCount = Nosamplersused;
        vs.BindingTableEntryCount = vs_entries;
        vs.FloatingPointMode = IEEE754;
        vs.MaximumNumberofThreads = d->pipe.vs.max_threads_minus1;
        vs.VertexURBEntryReadLength = d->pipe.vs.urb_read_length;
        vs.VertexURBEntryReadOffset = 0;
        vs.DispatchGRFStartRegisterForURBData = d->pipe.vs.dispatch_grf_start;
        vs.UserClipDistanceClipTestEnableBitmask = d->pipe.vs.clip_distance_mask;
        vs.UserClipDistanceCullTestEnableBitmask = d->pipe.vs.cull_distance_mask;
        ret = nx_pack_emit(c, GFX125_3DSTATE_VS_length, vs, GFX125_3DSTATE_VS_pack);
        if (ret) return ret;
    }
    /* 关闭 HS/TE/DS/STREAMOUT/GS。 */
    {
        struct GFX125_3DSTATE_HS hs = { GFX125_3DSTATE_HS_header };
        ret = nx_pack_emit(c, GFX125_3DSTATE_HS_length, hs, GFX125_3DSTATE_HS_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_TE te = { GFX125_3DSTATE_TE_header };
        ret = nx_pack_emit(c, GFX125_3DSTATE_TE_length, te, GFX125_3DSTATE_TE_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_DS ds = { GFX125_3DSTATE_DS_header };
        ret = nx_pack_emit(c, GFX125_3DSTATE_DS_length, ds, GFX125_3DSTATE_DS_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_STREAMOUT so = { GFX125_3DSTATE_STREAMOUT_header };
        ret = nx_pack_emit(c, GFX125_3DSTATE_STREAMOUT_length, so,
                           GFX125_3DSTATE_STREAMOUT_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_GS gs = { GFX125_3DSTATE_GS_header };
        ret = nx_pack_emit(c, GFX125_3DSTATE_GS_length, gs, GFX125_3DSTATE_GS_pack);
        if (ret) return ret;
    }
    {
        struct GFX125_3DSTATE_CLIP clip = { GFX125_3DSTATE_CLIP_header };
        clip.StatisticsEnable = true;
        clip.EarlyCullEnable = true;
        clip.GuardbandClipTestEnable = true;
        clip.ViewportXYClipTestEnable = true;
        clip.VertexSubPixelPrecisionSelect = _8Bit;
        clip.ClipMode = CLIPMODE_NORMAL;
        clip.MinimumPointWidth = 0.125f;
        clip.MaximumPointWidth = 255.875f;
        clip.MaximumVPIndex = 0;
        clip.ClipEnable = true;
        ret = nx_pack_emit(c, GFX125_3DSTATE_CLIP_length, clip, GFX125_3DSTATE_CLIP_pack);
        if (ret) return ret;
    }
    {
        struct GFX125_3DSTATE_SF sf = { GFX125_3DSTATE_SF_header };
        sf.ViewportTransformEnable = true;
        sf.StatisticsEnable = true;
        sf.VertexSubPixelPrecisionSelect = _8Bit;
        sf.AALineDistanceMode = 1;
        sf.PointWidth = 1.0f;
        sf.DerefBlockSize = urb.deref_block_size;
        ret = nx_pack_emit(c, GFX125_3DSTATE_SF_length, sf, GFX125_3DSTATE_SF_pack);
        if (ret) return ret;
    }
    {
        struct GFX125_3DSTATE_RASTER r = { GFX125_3DSTATE_RASTER_header };
        r.ScissorRectangleEnable = true;
        r.CullMode = CULLMODE_NONE;
        r.FrontFaceFillMode = FILL_MODE_SOLID;
        r.BackFaceFillMode = FILL_MODE_SOLID;
        r.ForceMultisampling = 0;
        r.ForcedSampleCount = FSC_NUMRASTSAMPLES_0;
        r.APIMode = 0;
        ret = nx_pack_emit(c, GFX125_3DSTATE_RASTER_length, r, GFX125_3DSTATE_RASTER_pack);
        if (ret) return ret;
    }
    {
        struct GFX125_3DSTATE_SBE sbe = { GFX125_3DSTATE_SBE_header };
        const uint32_t varyings = d->pipe.ps.num_varying_inputs;
        sbe.VertexURBEntryReadOffset = 1;
        struct GFX125_3DSTATE_SBE_SWIZ swiz = { GFX125_3DSTATE_SBE_SWIZ_header };
        if (varyings > NX_MAX_VARYING_SOURCES)
            return -ENOTSUP;
        sbe.VertexURBEntryReadLength = 1;
        for (unsigned i = 0; i < varyings; i++) {
            const unsigned location = d->pipe.ps.varying_locations[i];
            if (!location || location > NX_MAX_USER_VARYINGS)
                return -EINVAL;
            const unsigned slot = d->pipe.vs.varying_slots[location - 1];
            if (slot < 3 || slot > 34)
                return -EINVAL;
            const unsigned source = slot - 3; /* remove the two header slots and the +1 bias */
            swiz.Attribute[i].SourceAttribute = source;
            if (sbe.VertexURBEntryReadLength < (source / 2 + 1))
                sbe.VertexURBEntryReadLength = source / 2 + 1;
        }
        sbe.NumberofSFOutputAttributes = varyings;
        sbe.ConstantInterpolationEnable = d->pipe.ps.flat_inputs;
        sbe.ForceVertexURBEntryReadLength = true;
        sbe.ForceVertexURBEntryReadOffset = true;
        sbe.AttributeSwizzleEnable = true;
        for (unsigned i = 0; i < 32; i++)
            sbe.AttributeActiveComponentFormat[i] = ACF_XYZW;
        ret = nx_pack_emit(c, GFX125_3DSTATE_SBE_length, sbe, GFX125_3DSTATE_SBE_pack);
        if (ret) return ret;
        if (varyings) {
            ret = nx_pack_emit(c, GFX125_3DSTATE_SBE_SWIZ_length, swiz, GFX125_3DSTATE_SBE_SWIZ_pack);
            if (ret) return ret;
        }
    }
    {
        struct GFX125_3DSTATE_WM wm = { GFX125_3DSTATE_WM_header };
        wm.StatisticsEnable = true;
        wm.BarycentricInterpolationMode = d->pipe.ps.barycentric_interp_modes;
        ret = nx_pack_emit(c, GFX125_3DSTATE_WM_length, wm, GFX125_3DSTATE_WM_pack);
        if (ret) return ret;
    }
    /* PS */
    {
        struct GFX125_3DSTATE_PS ps = { GFX125_3DSTATE_PS_header };
        ps.SingleProgramFlow = false;
        ps.VectorMaskEnable = d->pipe.ps.uses_vmask != 0;
        ps.SamplerCount = sampled ? _14Samplers : Nosamplersused;
        ps.BindingTableEntryCount = ps_entries;
        ps.PushConstantEnable = false;
        ps.MaximumNumberofThreadsPerPSD = d->pipe.ps.max_threads_per_psd_minus1;
        ps.DualSIMD8DispatchEnable = d->pipe.ps.dispatch_multi != 0;
        ps.OverlappingSubspansEnable = false;
        ps.RenderTargetFastClearEnable = false;
        ps.RenderTargetResolveType = 0; /* RESOLVE_DISABLED */
        ps.PositionXYOffsetSelect = !d->pipe.ps.uses_pos_offset ? POSOFFSET_NONE
            : (d->pipe.ps.persample_dispatch ? POSOFFSET_SAMPLE : POSOFFSET_CENTROID);

        const bool e8 = d->pipe.ps.dispatch_8 || d->pipe.ps.dispatch_multi;
        ps._8PixelDispatchEnable = e8;
        ps._16PixelDispatchEnable = d->pipe.ps.dispatch_16 != 0;
        ps._32PixelDispatchEnable = d->pipe.ps.dispatch_32 != 0;

        ps.KernelStartPointer0 = ksp0.width ? ps_off + ksp0.prog_offset : 0;
        ps.KernelStartPointer1 = ksp1.width ? ps_off + ksp1.prog_offset : 0;
        ps.KernelStartPointer2 = ksp2.width ? ps_off + ksp2.prog_offset : 0;
        ps.DispatchGRFStartRegisterForConstantSetupData0 = ksp0.width ? ksp0.grf_start : 0;
        ps.DispatchGRFStartRegisterForConstantSetupData1 = ksp1.width ? ksp1.grf_start : 0;
        ps.DispatchGRFStartRegisterForConstantSetupData2 = ksp2.width ? ksp2.grf_start : 0;

        ret = nx_pack_emit(c, GFX125_3DSTATE_PS_length, ps, GFX125_3DSTATE_PS_pack);
        if (ret) return ret;
    }
    {
        struct GFX125_3DSTATE_PS_EXTRA pse = { GFX125_3DSTATE_PS_EXTRA_header };
        pse.PixelShaderValid = true;
        pse.AttributeEnable = d->pipe.ps.num_varying_inputs > 0;
        pse.PixelShaderIsPerSample = d->pipe.ps.persample_dispatch != 0;
        pse.PixelShaderIsPerCoarsePixel = false;
        pse.PixelShaderComputedDepthMode = d->pipe.ps.computed_depth_mode;
        pse.PixelShaderComputesStencil = d->pipe.ps.computed_stencil != 0;
        pse.PixelShaderUsesSourceDepth = d->pipe.ps.uses_src_depth != 0;
        pse.PixelShaderUsesSourceW = d->pipe.ps.uses_src_w != 0;
        pse.PixelShaderPullsBary = d->pipe.ps.pulls_bary != 0;
        pse.oMaskPresenttoRenderTarget = d->pipe.ps.uses_omask != 0;
        pse.PixelShaderHasUAV = false;
        pse.PixelShaderKillsPixel = d->pipe.ps.uses_kill != 0;
        pse.InputCoverageMaskState = ICMS_NONE;
        ret = nx_pack_emit(c, GFX125_3DSTATE_PS_EXTRA_length, pse,
                           GFX125_3DSTATE_PS_EXTRA_pack);
        if (ret) return ret;
    }
    {
        struct GFX125_3DSTATE_BLEND_STATE_POINTERS bsp = {
            GFX125_3DSTATE_BLEND_STATE_POINTERS_header
        };
        bsp.BlendStatePointer = kOffBlend;
        bsp.BlendStatePointerValid = true;
        ret = nx_pack_emit(c, GFX125_3DSTATE_BLEND_STATE_POINTERS_length, bsp,
                           GFX125_3DSTATE_BLEND_STATE_POINTERS_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_PS_BLEND pb = { GFX125_3DSTATE_PS_BLEND_header };
        pb.HasWriteableRT = config.disable_mask != 0xf;
        pb.ColorBufferBlendEnable = entry.ColorBufferBlendEnable;
        pb.IndependentAlphaBlendEnable = blend.IndependentAlphaBlendEnable;
        pb.SourceBlendFactor = entry.SourceBlendFactor;
        pb.DestinationBlendFactor = entry.DestinationBlendFactor;
        pb.SourceAlphaBlendFactor = entry.SourceAlphaBlendFactor;
        pb.DestinationAlphaBlendFactor = entry.DestinationAlphaBlendFactor;
        ret = nx_pack_emit(c, GFX125_3DSTATE_PS_BLEND_length, pb,
                           GFX125_3DSTATE_PS_BLEND_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_CC_STATE_POINTERS ccp = {
            GFX125_3DSTATE_CC_STATE_POINTERS_header
        };
        ccp.ColorCalcStatePointer = kOffColorCalc;
        ccp.ColorCalcStatePointerValid = true;
        ret = nx_pack_emit(c, GFX125_3DSTATE_CC_STATE_POINTERS_length, ccp,
                           GFX125_3DSTATE_CC_STATE_POINTERS_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_WM_DEPTH_STENCIL wmds = {
            GFX125_3DSTATE_WM_DEPTH_STENCIL_header
        };
        ret = nx_pack_emit(c, GFX125_3DSTATE_WM_DEPTH_STENCIL_length, wmds,
                           GFX125_3DSTATE_WM_DEPTH_STENCIL_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_DEPTH_BOUNDS db = { GFX125_3DSTATE_DEPTH_BOUNDS_header };
        db.DepthBoundsTestEnable = 0;
        db.DepthBoundsTestMinValue = 0.0f;
        db.DepthBoundsTestMaxValue = 1.0f;
        ret = nx_pack_emit(c, GFX125_3DSTATE_DEPTH_BOUNDS_length, db,
                           GFX125_3DSTATE_DEPTH_BOUNDS_pack);
        if (ret) return ret;
    }
    {
        struct GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_CC vpcc = {
            GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_CC_header
        };
        vpcc.CCViewportPointer = kOffCCViewport;
        ret = nx_pack_emit(c, GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_CC_length, vpcc,
                           GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_CC_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_SF_CLIP vpsf = {
            GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_SF_CLIP_header
        };
        vpsf.SFClipViewportPointer = kOffSFClip;
        ret = nx_pack_emit(c, GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_SF_CLIP_length, vpsf,
                           GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_SF_CLIP_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_SCISSOR_STATE_POINTERS ssp = {
            GFX125_3DSTATE_SCISSOR_STATE_POINTERS_header
        };
        ssp.ScissorRectPointer = kOffScissor;
        ret = nx_pack_emit(c, GFX125_3DSTATE_SCISSOR_STATE_POINTERS_length, ssp,
                           GFX125_3DSTATE_SCISSOR_STATE_POINTERS_pack);
        if (ret) return ret;
    }

    /* ---- VF：vertex_id 走 SGVS 元素槽 ---- */
    {
        const nx_vs_meta &vs = d->pipe.vs;
        const uint32_t id_slot = vs.input_count;
        if (vs.input_count || indices.index_size) {
            struct GFX125_PIPE_CONTROL pc = { GFX125_PIPE_CONTROL_header };
            pc.CommandStreamerStallEnable = true;
            pc.VFCacheInvalidationEnable = true;
            ret = nx_pack_emit(c, GFX125_PIPE_CONTROL_length, pc, GFX125_PIPE_CONTROL_pack);
            if (ret) return ret;
        }
        if (indices.index_size) {
            struct GFX125_3DSTATE_INDEX_BUFFER ib = { GFX125_3DSTATE_INDEX_BUFFER_header };
            ib.MOCS = isl_mocs(&dev.isl, ISL_SURF_USAGE_INDEX_BUFFER_BIT, false);
            ib.L3BypassDisable = true;
            ib.IndexFormat = indices.index_size == 2 ? INDEX_WORD : INDEX_DWORD;
            ib.BufferStartingAddress = indices.addr;
            ib.BufferSize = indices.size;
            ret = nx_pack_emit(c, GFX125_3DSTATE_INDEX_BUFFER_length, ib, GFX125_3DSTATE_INDEX_BUFFER_pack);
            if (ret) return ret;
        }
        ret = nx_emit_vertex_elements(c, d, mocs);
        if (ret) return ret;

        struct GFX125_3DSTATE_VF_STATISTICS vfs = {
            GFX125_3DSTATE_VF_STATISTICS_header
        };
        vfs.StatisticsEnable = false;
        ret = nx_pack_emit(c, GFX125_3DSTATE_VF_STATISTICS_length, vfs,
                           GFX125_3DSTATE_VF_STATISTICS_pack);
        if (ret) return ret;

        struct GFX125_3DSTATE_VF_SGVS sgvs = { GFX125_3DSTATE_VF_SGVS_header };
        sgvs.VertexIDEnable = vs.uses_vertexid != 0;
        sgvs.VertexIDComponentNumber = COMP_2;
        sgvs.VertexIDElementOffset = id_slot;
        sgvs.InstanceIDEnable = vs.uses_instanceid != 0;
        sgvs.InstanceIDComponentNumber = COMP_3;
        sgvs.InstanceIDElementOffset = id_slot;
        ret = nx_pack_emit(c, GFX125_3DSTATE_VF_SGVS_length, sgvs,
                           GFX125_3DSTATE_VF_SGVS_pack);
        if (ret) return ret;

        struct GFX125_3DSTATE_VF_SGVS_2 sgvs2 = { GFX125_3DSTATE_VF_SGVS_2_header };
        sgvs2.XP0Enable = vs.uses_firstvertex;
        sgvs2.XP0SourceSelect = XP0_PARAMETER;
        sgvs2.XP0ComponentNumber = 0;
        sgvs2.XP0ElementOffset = id_slot;
        sgvs2.XP1Enable = vs.uses_baseinstance;
        sgvs2.XP1SourceSelect = XP1_PARAMETER;
        sgvs2.XP1ComponentNumber = 1;
        sgvs2.XP1ElementOffset = id_slot;
        ret = nx_pack_emit(c, GFX125_3DSTATE_VF_SGVS_2_length, sgvs2,
                           GFX125_3DSTATE_VF_SGVS_2_pack);
        if (ret) return ret;

        struct GFX125_3DSTATE_VF_INSTANCING vfi = { GFX125_3DSTATE_VF_INSTANCING_header };
        vfi.InstancingEnable = false;
        vfi.InstanceDataStepRate = 1;
        const bool has_sgvs = vs.uses_vertexid || vs.uses_instanceid ||
                              vs.uses_firstvertex || vs.uses_baseinstance;
        const unsigned elements = vs.input_count + (has_sgvs || !vs.input_count ? 1u : 0u);
        for (unsigned i = 0; i < elements; i++) {
            vfi.VertexElementIndex = i;
            ret = nx_pack_emit(c, GFX125_3DSTATE_VF_INSTANCING_length, vfi,
                               GFX125_3DSTATE_VF_INSTANCING_pack);
            if (ret) return ret;
        }

        struct GFX125_3DSTATE_VF vf = { GFX125_3DSTATE_VF_header };
        vf.GeometryDistributionEnable = false;
        ret = nx_pack_emit(c, GFX125_3DSTATE_VF_length, vf, GFX125_3DSTATE_VF_pack);
        if (ret) return ret;

        struct GFX125_3DSTATE_VF_TOPOLOGY topo = { GFX125_3DSTATE_VF_TOPOLOGY_header };
        topo.PrimitiveTopologyType = (enum GFX125_3D_Prim_Topo_Type)_3DPRIM_TRILIST;
        ret = nx_pack_emit(c, GFX125_3DSTATE_VF_TOPOLOGY_length, topo,
                           GFX125_3DSTATE_VF_TOPOLOGY_pack);
        if (ret) return ret;
    }

    /* ---- 3DSTATE_DRAWING_RECTANGLE（必须设置，否则默认裁剪到 (0,0)..(0,0)） ---- */
    {
        struct GFX125_3DSTATE_DRAWING_RECTANGLE dr = {
            GFX125_3DSTATE_DRAWING_RECTANGLE_header
        };
        dr.ClippedDrawingRectangleXMin = 0;
        dr.ClippedDrawingRectangleYMin = 0;
        dr.ClippedDrawingRectangleXMax = d->rt.width - 1;
        dr.ClippedDrawingRectangleYMax = d->rt.height - 1;
        dr.DrawingRectangleOriginX = 0;
        dr.DrawingRectangleOriginY = 0;
        ret = nx_pack_emit(c, GFX125_3DSTATE_DRAWING_RECTANGLE_length, dr,
                           GFX125_3DSTATE_DRAWING_RECTANGLE_pack);
        if (ret) return ret;
    }

    /* ---- 3DSTATE_PRIMITIVE_REPLICATION（GFX12+ 关闭） ---- */
    {
        struct GFX125_3DSTATE_PRIMITIVE_REPLICATION pr = {
            GFX125_3DSTATE_PRIMITIVE_REPLICATION_header
        };
        ret = nx_pack_emit(c, GFX125_3DSTATE_PRIMITIVE_REPLICATION_length, pr,
                           GFX125_3DSTATE_PRIMITIVE_REPLICATION_pack);
        if (ret) return ret;
    }

    /* 绑定表指针（VS/HS/DS/GS 清零，PS 指向 state 内存 kOffBindTable）。 */
    {
        struct GFX125_3DSTATE_BINDING_TABLE_POINTERS_VS bvs = {
            GFX125_3DSTATE_BINDING_TABLE_POINTERS_VS_header
        };
        if (vs_entries)
            bvs.PointertoVSBindingTable = kOffVSBindTable;
        ret = nx_pack_emit(c, GFX125_3DSTATE_BINDING_TABLE_POINTERS_VS_length, bvs,
                           GFX125_3DSTATE_BINDING_TABLE_POINTERS_VS_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_BINDING_TABLE_POINTERS_HS bhs = {
            GFX125_3DSTATE_BINDING_TABLE_POINTERS_HS_header
        };
        ret = nx_pack_emit(c, GFX125_3DSTATE_BINDING_TABLE_POINTERS_HS_length, bhs,
                           GFX125_3DSTATE_BINDING_TABLE_POINTERS_HS_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_BINDING_TABLE_POINTERS_DS bds = {
            GFX125_3DSTATE_BINDING_TABLE_POINTERS_DS_header
        };
        ret = nx_pack_emit(c, GFX125_3DSTATE_BINDING_TABLE_POINTERS_DS_length, bds,
                           GFX125_3DSTATE_BINDING_TABLE_POINTERS_DS_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_BINDING_TABLE_POINTERS_GS bgs = {
            GFX125_3DSTATE_BINDING_TABLE_POINTERS_GS_header
        };
        ret = nx_pack_emit(c, GFX125_3DSTATE_BINDING_TABLE_POINTERS_GS_length, bgs,
                           GFX125_3DSTATE_BINDING_TABLE_POINTERS_GS_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_BINDING_TABLE_POINTERS_PS btp = {
            GFX125_3DSTATE_BINDING_TABLE_POINTERS_PS_header
        };
        btp.PointertoPSBindingTable = kOffBindTable;
        ret = nx_pack_emit(c, GFX125_3DSTATE_BINDING_TABLE_POINTERS_PS_length, btp,
                           GFX125_3DSTATE_BINDING_TABLE_POINTERS_PS_pack);
        if (ret) return ret;
        if (sampled) {
            struct GFX125_3DSTATE_SAMPLER_STATE_POINTERS_PS sp = {
                GFX125_3DSTATE_SAMPLER_STATE_POINTERS_PS_header
            };
            sp.PointertoPSSamplerState = kOffSampler;
            ret = nx_pack_emit(c, GFX125_3DSTATE_SAMPLER_STATE_POINTERS_PS_length, sp,
                               GFX125_3DSTATE_SAMPLER_STATE_POINTERS_PS_pack);
            if (ret) return ret;
        }
    }

    /* 深度/模板/HiZ 全部关闭。 */
    {
        uint32_t ds_dw[64] = {};
        struct isl_depth_stencil_hiz_emit_info dinfo{};
        dinfo.mocs = mocs;
        dev.isl.emit_depth_stencil_hiz_s(&dev.isl, ds_dw, &dinfo);
        ret = nx_cmd_emit_array(c, ds_dw, dev.isl.ds.size / 4);
        if (ret) return ret;
    }

    /* ---- 3DPRIMITIVE ---- */
    if (indices.index_size || d->base_instance || d->pipe.vs.uses_baseinstance) {
        struct GFX125_3DPRIMITIVE_EXTENDED prim = { GFX125_3DPRIMITIVE_EXTENDED_header };
        prim.ExtendedParametersPresent = true;
        prim.PrimitiveTopologyType = (enum GFX125_3D_Prim_Topo_Type)_3DPRIM_TRILIST;
        prim.VertexAccessType = indices.index_size ? RANDOM : SEQUENTIAL;
        prim.VertexCountPerInstance = d->vertex_count;
        prim.StartVertexLocation = d->first_vertex;
        prim.InstanceCount = d->instance_count ? d->instance_count : 1;
        prim.StartInstanceLocation = d->base_instance;
        prim.BaseVertexLocation = indices.base_vertex;
        prim.ExtendedParameter0 = indices.index_size ? (uint32_t)indices.base_vertex : d->first_vertex;
        prim.ExtendedParameter1 = d->base_instance;
        ret = nx_pack_emit(c, GFX125_3DPRIMITIVE_EXTENDED_length, prim, GFX125_3DPRIMITIVE_EXTENDED_pack);
        if (ret) return ret;
    } else {
        struct GFX125_3DPRIMITIVE prim = { GFX125_3DPRIMITIVE_header };
        prim.PrimitiveTopologyType = (enum GFX125_3D_Prim_Topo_Type)_3DPRIM_TRILIST;
        prim.VertexAccessType = 0; /* SEQUENTIAL */
        prim.VertexCountPerInstance = d->vertex_count;
        prim.StartVertexLocation = d->first_vertex;
        prim.InstanceCount = d->instance_count ? d->instance_count : 1;
        prim.StartInstanceLocation = 0;
        ret = nx_pack_emit(c, GFX125_3DPRIMITIVE_length, prim, GFX125_3DPRIMITIVE_pack);
        if (ret) return ret;
    }

    /* 尾部刷新：RT/深度/HDC/untyped/Tile/LLC 写缓存刷到系统内存（GEM_WAIT 后 CPU/WindowServer 可见）。 */
    {
        struct GFX125_PIPE_CONTROL pc = { GFX125_PIPE_CONTROL_header };
        pc.CommandStreamerStallEnable = true;
        pc.HDCPipelineFlushEnable = true;
        pc.RenderTargetCacheFlushEnable = true;
        pc.DepthCacheFlushEnable = true;
        pc.UntypedDataPortCacheFlushEnable = true;
        pc.DCFlushEnable = true;
        pc.TileCacheFlushEnable = true;
        pc.FlushLLC = true;
        pc.L3FabricFlush = true;
        pc.PostSyncOperation = NoWrite;
        ret = nx_pack_emit(c, GFX125_PIPE_CONTROL_length, pc, GFX125_PIPE_CONTROL_pack);
    }
    return ret;
}

extern "C" int nx_cmd_render_end(nx_cmd_buf *c)
{
    if (!c)
        return -EINVAL;
    return nx_pipe_control(c, true, true, true, true, true, false, false, false, false);
}
