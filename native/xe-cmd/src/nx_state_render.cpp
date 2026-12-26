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

#include <algorithm>

#include "compiler/shader_enums.h"
#include "dev/intel_device_info.h"
extern "C" {
#include "intel/common/intel_l3_config.h"
}
#include "isl/isl.h"
#include "util/u_math.h"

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

/* 状态内存布局（NX_CMD_STATE_MEM_SIZE，页对齐）。 */
constexpr uint32_t kOffSurface  = 0x0000;  /* RENDER_SURFACE_STATE（64B 对齐） */
constexpr uint32_t kOffCCViewport = 0x0040; /* CC_VIEWPORT（32B 对齐） */
constexpr uint32_t kOffBlend    = 0x0080;  /* BLEND_STATE（64B 对齐） */
constexpr uint32_t kOffColorCalc = 0x0100; /* COLOR_CALC_STATE（64B 对齐） */
constexpr uint32_t kOffScissor  = 0x0140;  /* SCISSOR_RECT（64B 对齐） */
constexpr uint32_t kOffSFClip   = 0x0180;  /* SF_CLIP_VIEWPORT（64B 对齐） */
constexpr uint32_t kOffTextures = 0x0200;  /* 最多 32 × 64B sampled RENDER_SURFACE_STATE */
constexpr uint32_t kOffSamplers = 0x0a00;  /* SAMPLER_STATE 表基址（32B 对齐） */
constexpr uint32_t kSamplerEntryBytes = GFX125_SAMPLER_STATE_length * sizeof(uint32_t);
constexpr uint32_t kOffBorderColors = 0x0c00; /* 16 × 64B border color state */
constexpr uint32_t kOffVSConstants = 0x1000;  /* 16 × 64B VS constant surface state */
constexpr uint32_t kOffPSConstants = 0x1400;  /* 16 × 64B PS constant surface state */
constexpr uint32_t kOffBindTable = 0x1800;    /* PS 绑定表（池 base 对齐 4KB，偏移 32B 对齐） */
constexpr uint32_t kOffVSBindTable = 0x1900;  /* VS 绑定表 */
constexpr uint32_t kOffScratch = 0x1A00;      /* reserved (WM_HZ_OP 需要的 PostSync 目标) */
constexpr uint32_t kOffSurface1 = 0x1A40;     /* RT1 RENDER_SURFACE_STATE（64B 对齐） */

static_assert(kOffTextures + 64 * 32 <= kOffSamplers, "texture surface table overflow");
static_assert(kOffSamplers + kSamplerEntryBytes * NX_MAX_RENDER_SAMPLERS <= kOffBorderColors,
              "sampler table overflow");

static_assert(kOffSamplers % 32 == 0, "sampler state table not 32B aligned");
static_assert(kOffBorderColors % 64 == 0, "border color table not 64B aligned");
static_assert(kOffBindTable == NX_CMD_OFF_BIND_TABLE, "bind table offset mismatch");
static_assert(kOffBindTable % 32 == 0 && kOffVSBindTable % 32 == 0, "binding table misaligned");
static_assert(kOffPSConstants + 64 * 16 <= NX_CMD_STATE_MEM_SIZE,
              "state layout overflow");
static_assert(kOffSurface1 + 64 <= NX_CMD_RENDER_SLICE_STRIDE,
              "RT1 surface state overflows render slice stride");
static_assert(kOffScratch <= NX_CMD_RENDER_SLICE_STRIDE,
              "render slice stride smaller than used state layout");

struct NxRenderDev {
    bool ok;
    uint16_t pci_device;
    struct intel_device_info info;
    struct isl_device isl;
    const struct intel_l3_config *l3;
};

/* 返回静态缓存引用：isl_device.info 指向 cache.info，不能按值拷贝（否则悬空）。 */
const NxRenderDev &nx_render_dev(uint32_t pci_device)
{
    static NxRenderDev cache{};
    if (cache.ok && cache.pci_device == (uint16_t)pci_device)
        return cache;

    memset(&cache, 0, sizeof(cache));
    cache.pci_device = (uint16_t)pci_device;
    if (!intel_get_device_info_from_pci_id(cache.pci_device, &cache.info))
        return cache;
    isl_device_init(&cache.isl, &cache.info);
    cache.l3 = intel_get_l3_config(&cache.info,
                                   intel_get_default_l3_weights(&cache.info, false, false));
    cache.ok = true;
    return cache;
}

/* 深度/模板 surface（GFX12.5 要求 Tile4/64；这里固定 Tile4，ISL 给出 1 MiB 对齐）。 */
struct NxDsSurfs {
    struct isl_surf depth{};
    struct isl_surf stencil{};
    bool has_depth = false;
    bool has_stencil = false;
};

bool nx_ds_format_valid(uint32_t format)
{
    switch (format) {
    case NX_CMD_DS_DEPTH32_FLOAT:
    case NX_CMD_DS_DEPTH16_UNORM:
    case NX_CMD_DS_STENCIL8:
    case NX_CMD_DS_DEPTH32_FLOAT_STENCIL8:
    case NX_CMD_DS_DEPTH24_UNORM_STENCIL8:
    case NX_CMD_DS_DEPTH16_UNORM_STENCIL8:
        return true;
    default:
        return false;
    }
}

bool nx_init_ds_surfs(const NxRenderDev &dev, uint32_t format, uint32_t width, uint32_t height,
                      NxDsSurfs *out)
{
    enum isl_format depth_fmt = ISL_FORMAT_UNSUPPORTED;
    bool has_depth = false, has_stencil = false;
    switch (format) {
    case NX_CMD_DS_DEPTH32_FLOAT:
        depth_fmt = ISL_FORMAT_R32_FLOAT; has_depth = true; break;
    case NX_CMD_DS_DEPTH16_UNORM:
        depth_fmt = ISL_FORMAT_R16_UNORM; has_depth = true; break;
    case NX_CMD_DS_STENCIL8:
        has_stencil = true; break;
    case NX_CMD_DS_DEPTH32_FLOAT_STENCIL8:
        depth_fmt = ISL_FORMAT_R32_FLOAT; has_depth = has_stencil = true; break;
    case NX_CMD_DS_DEPTH24_UNORM_STENCIL8:
        depth_fmt = ISL_FORMAT_R24_UNORM_X8_TYPELESS; has_depth = has_stencil = true; break;
    case NX_CMD_DS_DEPTH16_UNORM_STENCIL8:
        depth_fmt = ISL_FORMAT_R16_UNORM; has_depth = has_stencil = true; break;
    default:
        return false;
    }
    if (!width || !height)
        return false;
    auto init_one = [&](struct isl_surf *surf, enum isl_format fmt,
                        isl_surf_usage_flags_t usage) {
        struct isl_surf_init_info init{};
        init.dim = ISL_SURF_DIM_2D;
        init.format = fmt;
        init.width = width;
        init.height = height;
        init.depth = 1;
        init.levels = 1;
        init.array_len = 1;
        init.samples = 1;
        init.usage = usage;
        init.tiling_flags = ISL_TILING_4_BIT;
        return isl_surf_init_s(&dev.isl, surf, &init);
    };
    NxDsSurfs result{};
    if (has_depth &&
        !init_one(&result.depth, depth_fmt, ISL_SURF_USAGE_DEPTH_BIT))
        return false;
    if (has_stencil &&
        !init_one(&result.stencil, ISL_FORMAT_R8_UINT, ISL_SURF_USAGE_STENCIL_BIT))
        return false;
    result.has_depth = has_depth;
    result.has_stencil = has_stencil;
    *out = result;
    return true;
}

extern "C" int nx_cmd_depth_surface_size(uint32_t pci_device, uint32_t format,
                                         uint32_t width, uint32_t height,
                                         size_t *depth_size, size_t *stencil_size)
{
    if (!pci_device || !format || !depth_size || !stencil_size)
        return -EINVAL;
    const NxRenderDev &dev = nx_render_dev(pci_device);
    if (!dev.ok)
        return -ENODEV;
    NxDsSurfs surfs{};
    if (!nx_init_ds_surfs(dev, format, width, height, &surfs))
        return -EINVAL;
    *depth_size = surfs.has_depth ? surfs.depth.size_B : 0;
    *stencil_size = surfs.has_stencil ? surfs.stencil.size_B : 0;
    return 0;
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
    const bool any_flush = hdc || rt || depth || untyped;
    const bool any_inv = state_inv || const_inv || tex_inv || inst_inv;
    if (any_flush && any_inv) {
        /* Intel PRM / Mesa ANV: flush 是流水化的，invalidate 立刻在 Top-of-Pipe 生效；
         * 两者放在同一条 PIPE_CONTROL 里会提前失效 texture/state cache。先发 CS stall +
         * 写缓存 flush（含 Tile/DC），再单独发 invalidate。不改动 PostSync/DepthStall。 */
        struct GFX125_PIPE_CONTROL fl = { GFX125_PIPE_CONTROL_header };
        fl.CommandStreamerStallEnable = true;
        fl.HDCPipelineFlushEnable = hdc;
        fl.RenderTargetCacheFlushEnable = rt;
        fl.DepthCacheFlushEnable = depth;
        fl.UntypedDataPortCacheFlushEnable = untyped;
        fl.DCFlushEnable = true;
        fl.TileCacheFlushEnable = (rt || depth);
        fl.PostSyncOperation = NoWrite;
        int ret = nx_pack_emit(c, GFX125_PIPE_CONTROL_length, fl, GFX125_PIPE_CONTROL_pack);
        if (ret) return ret;

        struct GFX125_PIPE_CONTROL inv = { GFX125_PIPE_CONTROL_header };
        inv.StateCacheInvalidationEnable = state_inv;
        inv.ConstantCacheInvalidationEnable = const_inv;
        inv.TextureCacheInvalidationEnable = tex_inv;
        inv.InstructionCacheInvalidateEnable = inst_inv;
        inv.PostSyncOperation = NoWrite;
        return nx_pack_emit(c, GFX125_PIPE_CONTROL_length, inv, GFX125_PIPE_CONTROL_pack);
    }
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

enum isl_format nx_render_isl_format(uint32_t format)
{
    switch (format) {
    case NX_CMD_RT_RGBA8: return ISL_FORMAT_R8G8B8A8_UNORM;
    case NX_CMD_RT_BGRA8: return ISL_FORMAT_B8G8R8A8_UNORM;
    case NX_CMD_RT_BGR10A2: return ISL_FORMAT_B10G10R10A2_UNORM;
    case NX_CMD_TEX_R32F: return ISL_FORMAT_R32_FLOAT;
    case NX_CMD_FMT_RGBA8_SRGB: return ISL_FORMAT_R8G8B8A8_UNORM_SRGB;
    case NX_CMD_FMT_BGRA8_SRGB: return ISL_FORMAT_B8G8R8A8_UNORM_SRGB;
    case NX_CMD_FMT_R8_UNORM: return ISL_FORMAT_R8_UNORM;
    case NX_CMD_FMT_R8_UINT: return ISL_FORMAT_R8_UINT;
    case NX_CMD_FMT_R8_SINT: return ISL_FORMAT_R8_SINT;
    case NX_CMD_FMT_RG8_UNORM: return ISL_FORMAT_R8G8_UNORM;
    case NX_CMD_FMT_RG8_UINT: return ISL_FORMAT_R8G8_UINT;
    case NX_CMD_FMT_R16_UNORM: return ISL_FORMAT_R16_UNORM;
    case NX_CMD_FMT_R16_FLOAT: return ISL_FORMAT_R16_FLOAT;
    case NX_CMD_FMT_R16_UINT: return ISL_FORMAT_R16_UINT;
    case NX_CMD_FMT_RG16_UNORM: return ISL_FORMAT_R16G16_UNORM;
    case NX_CMD_FMT_RG16_FLOAT: return ISL_FORMAT_R16G16_FLOAT;
    case NX_CMD_FMT_RG16_UINT: return ISL_FORMAT_R16G16_UINT;
    case NX_CMD_FMT_RGBA16_FLOAT: return ISL_FORMAT_R16G16B16A16_FLOAT;
    case NX_CMD_FMT_RGBA16_UINT: return ISL_FORMAT_R16G16B16A16_UINT;
    case NX_CMD_FMT_RGBA8_UINT: return ISL_FORMAT_R8G8B8A8_UINT;
    case NX_CMD_FMT_R32_UINT: return ISL_FORMAT_R32_UINT;
    case NX_CMD_FMT_RG32_FLOAT: return ISL_FORMAT_R32G32_FLOAT;
    case NX_CMD_FMT_RGBA32_FLOAT: return ISL_FORMAT_R32G32B32A32_FLOAT;
    case NX_CMD_FMT_A8_UNORM: return ISL_FORMAT_A8_UNORM;
    case NX_CMD_FMT_RGBA16_UNORM: return ISL_FORMAT_R16G16B16A16_UNORM;
    case NX_CMD_FMT_RGB10A2: return ISL_FORMAT_R10G10B10A2_UNORM;
    default: return ISL_FORMAT_UNSUPPORTED;
    }
}

extern "C" int nx_cmd_texture_layout(uint32_t pci_device, uint32_t format,
                                     uint32_t width, uint32_t height, uint32_t levels,
                                     size_t *total_size, nx_cmd_texture_level *levels_out,
                                     uint32_t max_levels)
{
    if (!pci_device || !width || !height || !levels || !total_size || !levels_out ||
        levels > max_levels)
        return -EINVAL;
    const NxRenderDev &dev = nx_render_dev(pci_device);
    if (!dev.ok)
        return -ENODEV;
    enum isl_format fmt = nx_render_isl_format(format);
    if (fmt == ISL_FORMAT_UNSUPPORTED)
        return -ENOTSUP;
    struct isl_surf_init_info init{};
    init.dim = ISL_SURF_DIM_2D;
    init.format = fmt;
    init.width = width;
    init.height = height;
    init.depth = 1;
    init.levels = levels;
    init.array_len = 1;
    init.samples = 1;
    init.usage = ISL_SURF_USAGE_TEXTURE_BIT;
    init.tiling_flags = ISL_TILING_LINEAR_BIT;
    struct isl_surf surf{};
    if (!isl_surf_init_s(&dev.isl, &surf, &init))
        return -ENOTSUP;
    const struct isl_format_layout *fmtl = isl_format_get_layout(fmt);
    const uint32_t bpp = fmtl->bpb / 8;
    if (!bpp)
        return -ENOTSUP;
    for (uint32_t level = 0; level < levels; level++) {
        uint32_t x = 0, y = 0, z = 0, a = 0;
        isl_surf_get_image_offset_sa(&surf, level, 0, 0, &x, &y, &z, &a);
        nx_cmd_texture_level &lv = levels_out[level];
        lv.offset = (uint64_t)y * surf.row_pitch_B + (uint64_t)x * bpp;
        lv.width = u_minify(width, level);
        lv.height = u_minify(height, level);
        lv.pitch = surf.row_pitch_B;
    }
    *total_size = (size_t)surf.size_B;
    return 0;
}

extern "C" int nx_cmd_volume_layout(uint32_t pci_device, uint32_t format,
                                     uint32_t width, uint32_t height, uint32_t depth,
                                     size_t *total_size, uint32_t *pitch, size_t *slice_pitch)
{
    if (!width || !height || !depth || !total_size || !pitch || !slice_pitch)
        return -EINVAL;
    const NxRenderDev &dev = nx_render_dev(pci_device);
    if (!dev.ok)
        return -ENODEV;
    struct isl_surf_init_info init{};
    init.dim = ISL_SURF_DIM_3D;
    init.format = nx_render_isl_format(format);
    init.width = width;
    init.height = height;
    init.depth = depth;
    init.levels = init.array_len = init.samples = 1;
    init.usage = ISL_SURF_USAGE_TEXTURE_BIT;
    init.tiling_flags = ISL_TILING_LINEAR_BIT;
    struct isl_surf surf{};
    if (init.format == ISL_FORMAT_UNSUPPORTED || !isl_surf_init_s(&dev.isl, &surf, &init))
        return -ENOTSUP;
    *total_size = (size_t)surf.size_B;
    *pitch = surf.row_pitch_B;
    *slice_pitch = (size_t)isl_surf_get_array_pitch_sa_rows(&surf) * surf.row_pitch_B;
    return 0;
}

extern "C" int nx_cmd_tile4_layout(uint32_t pci_device, uint32_t format,
                                   uint32_t width, uint32_t height,
                                   size_t *total_size, uint32_t *pitch)
{
    if (!pci_device || !width || !height || !total_size || !pitch)
        return -EINVAL;
    const NxRenderDev &dev = nx_render_dev(pci_device);
    if (!dev.ok)
        return -ENODEV;
    enum isl_format fmt = nx_render_isl_format(format);
    if (fmt == ISL_FORMAT_UNSUPPORTED)
        return -ENOTSUP;
    struct isl_surf_init_info init{};
    init.dim = ISL_SURF_DIM_2D;
    init.format = fmt;
    init.width = width;
    init.height = height;
    init.depth = 1;
    init.levels = 1;
    init.array_len = 1;
    init.samples = 1;
    init.usage = ISL_SURF_USAGE_RENDER_TARGET_BIT | ISL_SURF_USAGE_TEXTURE_BIT;
    init.tiling_flags = ISL_TILING_4_BIT;
    struct isl_surf surf{};
    if (!isl_surf_init_s(&dev.isl, &surf, &init))
        return -ENOTSUP;
    *total_size = (size_t)surf.size_B;
    *pitch = surf.row_pitch_B;
    return 0;
}

bool nx_fill_surface_state(const NxRenderDev &dev, uint8_t *state,
                           const nx_cmd_render_target *rt, uint32_t mocs, isl_surf_usage_flags_t usage)
{
    if (dev.isl.ss.size > 0x40 || dev.isl.ss.align > 0x40 || !rt->addr ||
        (rt->addr & 4095u) || !rt->width || !rt->height || !rt->pitch)
        return false;

    enum isl_format fmt = nx_render_isl_format(rt->format);
    if (fmt == ISL_FORMAT_UNSUPPORTED)
        return false;
    const bool is_rt = (usage & ISL_SURF_USAGE_RENDER_TARGET_BIT) != 0;
    if (is_rt) {
        /* 整数格式一般不做 RT；RG16_UINT 是 WindowServer 登录特效（brim 管线）的目标格式。 */
        switch (rt->format) {
        case NX_CMD_FMT_R8_UINT: case NX_CMD_FMT_R8_SINT: case NX_CMD_FMT_RG8_UINT:
        case NX_CMD_FMT_R16_UINT: case NX_CMD_FMT_RGBA16_UINT:
        case NX_CMD_FMT_RGBA8_UINT: case NX_CMD_FMT_R32_UINT:
            return false;
        default:
            break;
        }
        if (rt->dim_1d || rt->array_len > 1 || rt->volume_depth)
            return false;
    }
    const bool is_1d = rt->dim_1d != 0;
    if (is_1d && rt->height != 1)
        return false;
    const uint32_t array_len = rt->array_len ? rt->array_len : 1u;
    const uint32_t levels = rt->levels ? rt->levels : 1u;
    if (is_rt && levels > 1 && (rt->dim_1d || array_len > 1))
        return false;

    if (rt->tiled && (is_1d || rt->volume_depth || levels > 1 || array_len > 1))
        return false;
    struct isl_surf_init_info init{};
    init.dim = rt->volume_depth ? ISL_SURF_DIM_3D : (is_1d ? ISL_SURF_DIM_1D : ISL_SURF_DIM_2D);
    init.format = fmt;
    init.width = rt->width;
    init.height = is_1d ? 1u : rt->height;
    init.depth = rt->volume_depth ? rt->volume_depth : 1u;
    init.levels = levels;
    init.array_len = array_len;
    init.samples = 1;
    /* ISL 的 GFX9_1D 布局自行计算行距（128B 对齐），SurfacePitch 被忽略。 */
    if (!is_1d)
        init.row_pitch_B = rt->pitch;
    init.usage = usage;
    init.tiling_flags = rt->tiled ? ISL_TILING_4_BIT : ISL_TILING_LINEAR_BIT;

    struct isl_surf surf{};
    if (!isl_surf_init_s(&dev.isl, &surf, &init))
        return false;
    uint64_t address;
    if (__builtin_add_overflow(rt->addr, rt->offset, &address) ||
        address % surf.alignment_B ||
        ((rt->offset || rt->buffer_size) &&
         (rt->offset > rt->buffer_size || surf.size_B > rt->buffer_size - rt->offset)))
        return false;

    struct isl_view view{};
    view.usage = usage;
    view.format = fmt;
    /* RT 只渲染 level 0（MIPCountLOD = base_level）；采样视图可访问全部 mip 级。 */
    view.base_level = 0;
    view.levels = is_rt ? 1u : levels;
    view.array_len = array_len;
    if (!is_rt && rt->has_swizzle) {
        auto map_ch = [](uint8_t s) -> enum isl_channel_select {
            switch (s) {
            case 0: return ISL_CHANNEL_SELECT_ZERO;
            case 1: return ISL_CHANNEL_SELECT_ONE;
            case 2: return ISL_CHANNEL_SELECT_RED;
            case 3: return ISL_CHANNEL_SELECT_GREEN;
            case 4: return ISL_CHANNEL_SELECT_BLUE;
            case 5: return ISL_CHANNEL_SELECT_ALPHA;
            default: return ISL_CHANNEL_SELECT_ZERO;
            }
        };
        view.swizzle = { map_ch(rt->swizzle[0]), map_ch(rt->swizzle[1]),
                         map_ch(rt->swizzle[2]), map_ch(rt->swizzle[3]) };
    } else {
        view.swizzle = ISL_SWIZZLE_IDENTITY;
    }

    struct isl_surf_fill_state_info info{};
    info.surf = &surf;
    info.view = &view;
    info.address = address;
    info.mocs = mocs;
    info.aux_usage = ISL_AUX_USAGE_NONE;
    dev.isl.surf_fill_state_s(&dev.isl, state, &info);
    return true;
}

static thread_local char g_nx_render_err[160] = {};

static int nx_render_einval(int line, const char *why)
{
    snprintf(g_nx_render_err, sizeof(g_nx_render_err), "line %d: %s", line, why);
    return -EINVAL;
}

extern "C" int nx_cmd_render_last_error(char *buf, size_t len)
{
    if (!buf || !len)
        return -EINVAL;
    snprintf(buf, len, "%s", g_nx_render_err);
    return 0;
}

int nx_fill_constant_surfaces(const NxRenderDev &dev, uint8_t *state, uint32_t slice_off,
                              const nx_cmd_constant_buffer *buffers, uint32_t table_offset,
                              uint32_t surface_offset, unsigned *entries)
{
    uint32_t *table = reinterpret_cast<uint32_t *>(state + table_offset);
    unsigned packed = 0;
    for (unsigned slot = 0; slot < NX_MAX_RENDER_BUFFERS; slot++) {
        const nx_cmd_constant_buffer &buffer = buffers[slot];
        if (!buffer.addr)
            continue;
        if (packed >= 16 || (buffer.addr & 3u) || !buffer.size ||
            buffer.size > NX_RENDER_CONSTANT_MAX_SIZE ||
            buffer.bti >= 31 || table[buffer.bti] != 0 ||
            (table_offset == kOffBindTable && buffer.bti == 0))
            return nx_render_einval(__LINE__, "const_surface");
        const uint32_t surface = surface_offset + 64 * packed++;
        table[buffer.bti] = slice_off + surface;
        struct isl_buffer_fill_state_info info{};
        info.address = buffer.addr;
        info.size_B = (buffer.size + 15u) & ~15u;
        info.mocs = isl_mocs(&dev.isl, ISL_SURF_USAGE_CONSTANT_BUFFER_BIT, false);
        info.format = ISL_FORMAT_RAW;
        info.swizzle = ISL_SWIZZLE_IDENTITY;
        info.stride_B = 1;
        info.usage = ISL_SURF_USAGE_CONSTANT_BUFFER_BIT;
        dev.isl.buffer_fill_state_s(&dev.isl, state + surface, &info);
        if (*entries < (unsigned)buffer.bti + 1)
            *entries = (unsigned)buffer.bti + 1;
    }
    return 0;
}

int nx_fill_sampler_states(uint8_t *state, uint32_t slice_off,
                           const nx_cmd_sampler *samplers, unsigned *sampler_slots)
{
    unsigned max_slot = 0;
    bool any = false;
    for (unsigned slot = 0; slot < NX_MAX_RENDER_SAMPLERS; slot++) {
        const nx_cmd_sampler &cfg = samplers[slot];
        if (!cfg.present)
            continue;
        if (cfg.address_u >= NX_ADDR_COUNT || cfg.address_v >= NX_ADDR_COUNT ||
            cfg.address_w >= NX_ADDR_COUNT || cfg.mip_filter > 2 ||
            cfg.border_color > NX_BORDER_OPAQUE_WHITE ||
            cfg.max_anisotropy < 1 || cfg.max_anisotropy > 16 ||
            !(cfg.lod_min >= 0.0f) || !(cfg.lod_max >= cfg.lod_min) ||
            !(cfg.lod_bias >= -16.0f) || !(cfg.lod_bias <= 15.996f))
            return nx_render_einval(__LINE__, "sampler_cfg");
        bool border = false;
        const nx_cmd_address_mode modes[3] = {
            (nx_cmd_address_mode)cfg.address_u,
            (nx_cmd_address_mode)cfg.address_v,
            (nx_cmd_address_mode)cfg.address_w,
        };
        enum GFX125_TextureCoordinateMode hw_modes[3];
        for (unsigned i = 0; i < 3; i++) {
            switch (modes[i]) {
            case NX_ADDR_CLAMP_TO_EDGE: hw_modes[i] = TCM_CLAMP; break;
            case NX_ADDR_MIRROR_CLAMP_TO_EDGE: hw_modes[i] = TCM_MIRROR_ONCE; break;
            case NX_ADDR_REPEAT: hw_modes[i] = TCM_WRAP; break;
            case NX_ADDR_MIRROR_REPEAT: hw_modes[i] = TCM_MIRROR; break;
            case NX_ADDR_CLAMP_TO_ZERO:
            case NX_ADDR_CLAMP_TO_BORDER:
                hw_modes[i] = TCM_CLAMP_BORDER;
                border = true;
                break;
            default:
                return nx_render_einval(__LINE__, "sampler_addr");
            }
        }
        const bool aniso = cfg.max_anisotropy > 1;
        struct GFX125_SAMPLER_STATE s{};
        s.SamplerDisable = false;
        s.TextureBorderColorMode = DX10OGL;
        s.CPSLODCompensationEnable = true;
        s.LODPreClampMode = CLAMP_MODE_OGL;
        s.MipModeFilter = cfg.mip_filter == 0 ? MIPFILTER_NONE
                        : cfg.mip_filter == 1 ? MIPFILTER_NEAREST : MIPFILTER_LINEAR;
        s.MagModeFilter = aniso ? MAPFILTER_ANISOTROPIC
                                : (cfg.mag_linear ? MAPFILTER_LINEAR : MAPFILTER_NEAREST);
        s.MinModeFilter = aniso ? MAPFILTER_ANISOTROPIC
                                : (cfg.min_linear ? MAPFILTER_LINEAR : MAPFILTER_NEAREST);
        s.AnisotropicAlgorithm = aniso ? 1u : 0u;
        s.MaximumAnisotropy = aniso
            ? (uint32_t)((std::min<unsigned>(cfg.max_anisotropy, 16) - 2) / 2) : 0u;
        s.TextureLODBias = std::min(std::max(cfg.lod_bias, -16.0f), 15.996f);
        s.MinLOD = std::min(std::max(cfg.lod_min, 0.0f), 14.0f);
        s.MaxLOD = std::min(std::max(cfg.lod_max, 0.0f), 14.0f);
        s.LODClampMagnificationMode = MIPNONE;
        s.CubeSurfaceControlMode = OVERRIDE;
        s.ShadowFunction = PREFILTEROP_ALWAYS;
        s.ReductionTypeEnable = false;
        s.ReductionType = STD_FILTER;
        s.NonnormalizedCoordinateEnable = cfg.normalized ? 0u : 1u;
        s.TCXAddressControlMode = hw_modes[0];
        s.TCYAddressControlMode = hw_modes[1];
        s.TCZAddressControlMode = hw_modes[2];
        s.UAddressMinFilterRoundingEnable = cfg.min_linear != 0;
        s.VAddressMinFilterRoundingEnable = cfg.min_linear != 0;
        s.UAddressMagFilterRoundingEnable = cfg.mag_linear != 0;
        s.VAddressMagFilterRoundingEnable = cfg.mag_linear != 0;
        if (border) {
            const uint32_t border_off = kOffBorderColors + 64 * slot;
            float border_rgba[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
            if (cfg.address_u == NX_ADDR_CLAMP_TO_BORDER ||
                cfg.address_v == NX_ADDR_CLAMP_TO_BORDER ||
                cfg.address_w == NX_ADDR_CLAMP_TO_BORDER) {
                if (cfg.border_color == NX_BORDER_OPAQUE_BLACK)
                    border_rgba[3] = 1.0f;
                else if (cfg.border_color == NX_BORDER_OPAQUE_WHITE)
                    border_rgba[0] = border_rgba[1] = border_rgba[2] = border_rgba[3] = 1.0f;
            }
            memcpy(state + border_off, border_rgba, sizeof(border_rgba));
            memset(state + border_off + sizeof(border_rgba), 0, 64 - sizeof(border_rgba));
            s.BorderColorPointer = slice_off + border_off;
        }
        GFX125_SAMPLER_STATE_pack(nullptr, state + kOffSamplers + kSamplerEntryBytes * slot, &s);
        if (!any || slot > max_slot)
            max_slot = slot;
        any = true;
    }
    *sampler_slots = any ? max_slot + 1 : 0;
    return 0;
}



int nx_emit_vertex_elements(nx_cmd_buf *c, const nx_cmd_draw_3d *draw, uint32_t mocs)
{
    const unsigned count = draw->pipe.vs.input_count;
    const unsigned vb_count = draw->vertex_buffer_count ? draw->vertex_buffer_count : (count ? 1u : 0u);
    const nx_cmd_vertex_buffer *buffers = draw->vertex_buffer_count
        ? draw->vertex_buffers : &draw->vertex_buffer;
    if (count) {
        if (!vb_count || vb_count > NX_CMD_MAX_VERTEX_BUFFERS ||
            count > NX_CMD_MAX_VERTEX_ATTRIBUTES)
            return nx_render_einval(__LINE__, "vb_count");
        uint32_t vb_dw[1 + GFX125_VERTEX_BUFFER_STATE_length * NX_CMD_MAX_VERTEX_BUFFERS] = {};
        struct GFX125_3DSTATE_VERTEX_BUFFERS vb = { GFX125_3DSTATE_VERTEX_BUFFERS_header };
        vb.DWordLength = GFX125_VERTEX_BUFFER_STATE_length * vb_count - 1;
        GFX125_3DSTATE_VERTEX_BUFFERS_pack(nullptr, vb_dw, &vb);
        for (unsigned bi = 0; bi < vb_count; bi++) {
            const nx_cmd_vertex_buffer &buffer = buffers[bi];
            if (!buffer.addr || !buffer.stride || buffer.stride > 4095)
                return nx_render_einval(__LINE__, "vb_desc");
            struct GFX125_VERTEX_BUFFER_STATE st{};
            st.BufferPitch = buffer.stride;
            st.AddressModifyEnable = true;
            st.MOCS = mocs;
            st.VertexBufferIndex = bi;
            st.BufferStartingAddress = buffer.addr;
            st.BufferSize = buffer.size;
            GFX125_VERTEX_BUFFER_STATE_pack(nullptr,
                vb_dw + 1 + GFX125_VERTEX_BUFFER_STATE_length * bi, &st);
        }
        int ret = nx_cmd_emit_array(c, vb_dw, 1 + GFX125_VERTEX_BUFFER_STATE_length * vb_count);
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
    constexpr struct { enum isl_format format; unsigned size, components; bool is_int; } formats[] = {
        { ISL_FORMAT_R32_FLOAT, 4, 1, false },
        { ISL_FORMAT_R32G32_FLOAT, 8, 2, false },
        { ISL_FORMAT_R32G32B32_FLOAT, 12, 3, false },
        { ISL_FORMAT_R32G32B32A32_FLOAT, 16, 4, false },
        { ISL_FORMAT_R8G8B8A8_UNORM, 4, 4, false },
        { ISL_FORMAT_R16G16_UINT, 4, 2, true },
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
            if (attr.format < NX_VERTEX_FLOAT1 || attr.format > NX_VERTEX_USHORT2 ||
                attr.vb_index >= vb_count)
                return nx_render_einval(__LINE__, "ve_fmt_or_vb");
            const nx_cmd_vertex_buffer &buffer = buffers[attr.vb_index];
            const auto &format = formats[attr.format - NX_VERTEX_FLOAT1];
            const uint64_t end = (uint64_t)attr.offset + format.size;
            /* Indexed VF uses the actual index plus base vertex and the programmed VB bound. */
            const uint64_t last = buffer.step_rate > 0
                ? (draw->instance_count
                    ? ((uint64_t)draw->base_instance + draw->instance_count - 1) / buffer.step_rate
                    : 0)
                : (draw->indices.index_size ? 0 :
                    (draw->vertex_count ? (uint64_t)draw->first_vertex + draw->vertex_count - 1 : 0));
            if (attr.offset > 2047 || end > buffer.stride ||
                last * buffer.stride + end > buffer.size)
                return nx_render_einval(__LINE__, "ve_bounds");
            elem.VertexBufferIndex = attr.vb_index;
            elem.SourceElementOffset = attr.offset;
            elem.SourceElementFormat = format.format;
            elem.Component0Control = VFCOMP_STORE_SRC;
            elem.Component1Control = format.components >= 2 ? VFCOMP_STORE_SRC : VFCOMP_STORE_0;
            elem.Component2Control = format.components >= 3 ? VFCOMP_STORE_SRC : VFCOMP_STORE_0;
            elem.Component3Control = format.components >= 4 ? VFCOMP_STORE_SRC
                                   : (format.is_int ? VFCOMP_STORE_1_INT : VFCOMP_STORE_1_FP);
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

extern "C" int nx_cmd_compute_fill_state(uint32_t pci_device, void *state_map, uint64_t state_addr,
                                         const nx_cmd_render_target *textures,
                                         const uint8_t *texture_bti,
                                         const nx_cmd_sampler *samplers,
                                         unsigned *binding_entries, unsigned *sampler_slots,
                                         uint32_t *mocs)
{
    if (!state_map || !state_addr || !textures || !texture_bti || !samplers ||
        !binding_entries || !sampler_slots || !mocs)
        return -EINVAL;
    const NxRenderDev &dev = nx_render_dev(pci_device);
    if (!dev.ok)
        return -ENODEV;
    uint8_t *state = static_cast<uint8_t *>(state_map);
    memset(state, 0, NX_CMD_STATE_MEM_SIZE);
    const uint32_t m = isl_mocs(&dev.isl, 0, false);
    uint32_t *table = reinterpret_cast<uint32_t *>(state + kOffBindTable);
    unsigned entries = 0, surfaces = 0;
    for (unsigned slot = 0; slot < NX_MAX_COMPUTE_TEXTURES; slot++) {
        const uint8_t bti = texture_bti[slot];
        if (!bti)
            continue;
        const nx_cmd_render_target &tex = textures[slot];
        if (!tex.addr || bti >= 31 || entries > 30 || surfaces >= 32 || table[bti])
            return -EINVAL;
        const uint32_t surface = kOffTextures + 64 * surfaces++;
        if (!nx_fill_surface_state(dev, state + surface, &tex, m, ISL_SURF_USAGE_TEXTURE_BIT))
            return -ENOTSUP;
        table[bti] = surface;
        if (bti >= entries)
            entries = bti + 1;
    }
    unsigned slots = 0;
    const int sr = nx_fill_sampler_states(state, 0, samplers, &slots);
    if (sr)
        return sr;
    *binding_entries = entries;
    *sampler_slots = slots;
    *mocs = m;
    return 0;
}

static enum GFX125_3D_Compare_Function nx_hw_compare(enum nx_cmd_compare c)
{
    static constexpr enum GFX125_3D_Compare_Function map[NX_CMP_COUNT] = {
        COMPAREFUNCTION_NEVER, COMPAREFUNCTION_LESS, COMPAREFUNCTION_EQUAL,
        COMPAREFUNCTION_LEQUAL, COMPAREFUNCTION_GREATER, COMPAREFUNCTION_NOTEQUAL,
        COMPAREFUNCTION_GEQUAL, COMPAREFUNCTION_ALWAYS,
    };
    return (unsigned)c < NX_CMP_COUNT ? map[c] : COMPAREFUNCTION_ALWAYS;
}

static enum GFX125_3D_Stencil_Operation nx_hw_stencil_op(enum nx_cmd_stencil_op op)
{
    static constexpr enum GFX125_3D_Stencil_Operation map[NX_STENCIL_OP_COUNT] = {
        STENCILOP_KEEP, STENCILOP_ZERO, STENCILOP_REPLACE, STENCILOP_INCRSAT,
        STENCILOP_DECRSAT, STENCILOP_INVERT, STENCILOP_INCR, STENCILOP_DECR,
    };
    return (unsigned)op < NX_STENCIL_OP_COUNT ? map[op] : STENCILOP_KEEP;
}

extern "C" int nx_cmd_render_draw(nx_cmd_buf *c, const nx_cmd_draw_3d *d)
{
    g_nx_render_err[0] = '\0';
    if (!c || !d || !d->state || !d->state->map || !d->state->gpu_addr ||
        !d->state->pci_device || !d->state->urb_size_kb)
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
    /* 渲染目标格式支持所有 nx_render_isl_format 映射到的非整数格式（BGRA8/RGBA8/BGR10A2、
     * sRGB、R8/RG8/R16F/RGBA16F 等）；整数格式仍由 nx_fill_surface_state 拒绝。 */
    if (nx_render_isl_format(d->rt.format) == ISL_FORMAT_UNSUPPORTED)
        return -ENOTSUP;
    if (!d->pipe.vs_addr || !d->pipe.ps_addr || !d->pipe.vs_size || !d->pipe.ps_size)
        return -EINVAL;
    if ((d->rt.addr & 4095ull) != 0)
        return nx_render_einval(__LINE__, "rt_align");
    if (!d->pipe.vs.max_threads_minus1 || !d->pipe.ps.max_threads_per_psd_minus1)
        return nx_render_einval(__LINE__, "max_threads");
    const nx_cmd_depth_stencil &ds = d->ds;
    if (ds.format) {
        if (!nx_ds_format_valid(ds.format) || ds.width != d->rt.width ||
            ds.height != d->rt.height || ds.depth_compare >= NX_CMP_COUNT)
            return -EINVAL;
    }

    const NxRenderDev &dev = nx_render_dev(d->state->pci_device);
    if (!dev.ok)
        return -ENODEV;

    NxDsSurfs dsurfs{};
    if (ds.format) {
        if (!nx_init_ds_surfs(dev, ds.format, ds.width, ds.height, &dsurfs))
            return -ENOTSUP;
        if (dsurfs.has_depth != (ds.depth_addr != 0) ||
            dsurfs.has_stencil != (ds.stencil_addr != 0))
            return -EINVAL;
        if (dsurfs.has_depth && (ds.depth_addr % dsurfs.depth.alignment_B) != 0)
            return -EINVAL;
        if (dsurfs.has_stencil && (ds.stencil_addr % dsurfs.stencil.alignment_B) != 0)
            return -EINVAL;
        const nx_cmd_stencil_face faces[2] = { ds.front, ds.back };
        for (const nx_cmd_stencil_face &face : faces) {
            if (face.compare >= NX_CMP_COUNT || face.fail >= NX_STENCIL_OP_COUNT ||
                face.depth_fail >= NX_STENCIL_OP_COUNT || face.pass >= NX_STENCIL_OP_COUNT)
                return -EINVAL;
        }
        if (ds.bounds_enable &&
            (!dsurfs.has_depth || !(ds.bounds_min >= 0.0f) || !(ds.bounds_max <= 1.0f) ||
             !(ds.bounds_min <= ds.bounds_max)))
            return -EINVAL;
    }

    uint8_t *state = static_cast<uint8_t *>(d->state->map);
    const bool use_pool = d->state->pool_gpu_addr != 0;
    const uint64_t pool_base = use_pool ? d->state->pool_gpu_addr : d->state->gpu_addr;
    const uint32_t pool_size = use_pool ? d->state->pool_size : NX_CMD_STATE_MEM_SIZE;
    const uint32_t slice_off = use_pool ? d->state->pool_offset : 0;
    if (use_pool && ((pool_base & 4095ull) != 0 || (pool_size & 4095u) != 0 ||
                     (slice_off & 4095u) != 0 || pool_size > (2u << 20) ||
                     slice_off + NX_CMD_RENDER_SLICE_STRIDE > pool_size))
        return -EINVAL;
    const uint32_t mocs = d->rt.mocs ? d->rt.mocs : isl_mocs(&dev.isl, 0, false);

    /* 指令基址必须同时覆盖 VS 与 PS 的 code BO（两者都在各自 BO 的偏移 0）。 */
    const uint64_t vs_end = d->pipe.vs_addr + d->pipe.vs_size;
    const uint64_t ps_end = d->pipe.ps_addr + d->pipe.ps_size;
    uint64_t instr_base = d->pipe.vs_addr < d->pipe.ps_addr
        ? d->pipe.vs_addr : d->pipe.ps_addr;
    uint64_t instr_end = vs_end > ps_end ? vs_end : ps_end;
    uint32_t instr_pages = 0;
    if (d->state->instr_base && d->state->instr_pages) {
        const uint64_t pbase = d->state->instr_base;
        const uint64_t pend = pbase + (uint64_t)d->state->instr_pages * 4096ull;
        if (d->pipe.vs_addr >= pbase && vs_end <= pend &&
            d->pipe.ps_addr >= pbase && ps_end <= pend) {
            instr_base = pbase;
            instr_pages = d->state->instr_pages;
        } else {
            return -EINVAL;
        }
    } else {
        instr_pages = (uint32_t)((instr_end - instr_base + 4095) / 4096);
    }
    if ((instr_base & 4095ull) != 0 || instr_end <= instr_base)
        return -EINVAL;
    const uint64_t vs_off = d->pipe.vs_addr - instr_base;
    const uint64_t ps_off = d->pipe.ps_addr - instr_base;
    if ((vs_off & 63ull) != 0 || (ps_off & 63ull) != 0)
        return -EINVAL;

    const NxPsKsp ksp0 = nx_ps_ksp(d->pipe.ps, 0);
    const NxPsKsp ksp1 = nx_ps_ksp(d->pipe.ps, 1);
    const NxPsKsp ksp2 = nx_ps_ksp(d->pipe.ps, 2);
    if ((ksp0.width == 0 && ksp1.width == 0 && ksp2.width == 0) ||
        ((uint64_t)ksp0.prog_offset & 63ull) != 0 ||
        ((uint64_t)ksp1.prog_offset & 63ull) != 0 ||
        ((uint64_t)ksp2.prog_offset & 63ull) != 0)
        return -EINVAL;

    const uint32_t rt_count = d->pipe.ps.color_target_count >= 2 ? 2u : 1u;
    const nx_cmd_blend &config1 = d->blend1;
    if (d->has_rt1) {
        if (config1.disable_mask > 0xf ||
            (config1.enabled &&
             ((unsigned)config1.rgb_op >= NX_BLEND_OP_COUNT || (unsigned)config1.alpha_op >= NX_BLEND_OP_COUNT ||
              (unsigned)config1.src_rgb >= NX_BLEND_FACTOR_COUNT || (unsigned)config1.dst_rgb >= NX_BLEND_FACTOR_COUNT ||
              (unsigned)config1.src_alpha >= NX_BLEND_FACTOR_COUNT || (unsigned)config1.dst_alpha >= NX_BLEND_FACTOR_COUNT)))
            return -EINVAL;
        if (d->rt1.addr && (nx_render_isl_format(d->rt1.format) == ISL_FORMAT_UNSUPPORTED ||
                            (d->rt1.addr & 4095ull) != 0 ||
                            !d->rt1.width || !d->rt1.height || !d->rt1.pitch))
            return -ENOTSUP;
    }
    /* ---- 写状态内存：surface state / dynamic state / 绑定表（仅清实际使用的前 kOffScratch 字节） ---- */
    memset(state, 0, kOffScratch);
    if (!nx_fill_surface_state(dev, state + kOffSurface, &d->rt, mocs,
                               ISL_SURF_USAGE_RENDER_TARGET_BIT))
        return -ENOTSUP;
    unsigned vs_entries = 0;
    unsigned ps_entries = rt_count; /* BTI 0..(rt_count-1) = color render targets */
    uint32_t *ps_table = reinterpret_cast<uint32_t *>(state + kOffBindTable);
    ps_table[0] = slice_off + kOffSurface;
    if (rt_count == 2) {
        memset(state + kOffSurface1, 0, 64);
        if (d->has_rt1 && d->rt1.addr) {
            if (!nx_fill_surface_state(dev, state + kOffSurface1, &d->rt1, mocs,
                                       ISL_SURF_USAGE_RENDER_TARGET_BIT))
                return -ENOTSUP;
        } else {
            struct GFX125_RENDER_SURFACE_STATE null_ss{};
            null_ss.SurfaceType = (enum GFX125_STATE_SURFACE_TYPE)SURFTYPE_NULL;
            GFX125_RENDER_SURFACE_STATE_pack(nullptr, state + kOffSurface1, &null_ss);
        }
        ps_table[1] = slice_off + kOffSurface1;
    }
    int const_ret = nx_fill_constant_surfaces(dev, state, slice_off, d->vs_constants,
                                              kOffVSBindTable, kOffVSConstants, &vs_entries);
    if (const_ret)
        return const_ret;
    const_ret = nx_fill_constant_surfaces(dev, state, slice_off, d->ps_constants,
                                          kOffBindTable, kOffPSConstants, &ps_entries);
    if (const_ret)
        return const_ret;
    unsigned tex_surfaces = 0;
    for (unsigned slot = 0; slot < NX_MAX_RENDER_TEXTURES; slot++) {
        const nx_cmd_render_target &tex = d->sampled_textures[slot];
        const uint8_t bti = d->texture_bti[slot];
        if (!tex.addr) {
            if (bti)
                return -EINVAL;
            continue;
        }
        if (!bti || bti >= 31 || ps_table[bti] != 0 ||
            (tex.addr == d->rt.addr && tex.offset == d->rt.offset) ||
            tex_surfaces >= 32)
            return -ENOTSUP;
        const uint32_t surface = kOffTextures + 64 * tex_surfaces++;
        if (!nx_fill_surface_state(dev, state + surface, &tex, mocs, ISL_SURF_USAGE_TEXTURE_BIT))
            return -ENOTSUP;
        ps_table[bti] = slice_off + surface;
        if (ps_entries < (unsigned)bti + 1)
            ps_entries = (unsigned)bti + 1;
    }
    if (ps_entries > 31 || vs_entries > 31)
        return nx_render_einval(__LINE__, "bti_entries");
    unsigned sampler_slots = 0;
    int sampler_ret = nx_fill_sampler_states(state, slice_off, d->samplers, &sampler_slots);
    if (sampler_ret)
        return sampler_ret;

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
    struct GFX125_BLEND_STATE_ENTRY entry1{};
    entry1.WriteDisableRed = 1;
    entry1.WriteDisableGreen = 1;
    entry1.WriteDisableBlue = 1;
    entry1.WriteDisableAlpha = 1;
    if (rt_count == 2 && d->has_rt1 && d->rt1.addr) {
        entry1.WriteDisableRed = config1.disable_mask & 1;
        entry1.WriteDisableGreen = config1.disable_mask & 2;
        entry1.WriteDisableBlue = config1.disable_mask & 4;
        entry1.WriteDisableAlpha = config1.disable_mask & 8;
        entry1.PreBlendColorClampEnable = true;
        entry1.PostBlendColorClampEnable = true;
        entry1.ColorClampRange = COLORCLAMP_RTFORMAT;
        entry1.SourceBlendFactor = BLENDFACTOR_ONE;
        entry1.DestinationBlendFactor = BLENDFACTOR_ZERO;
        entry1.SourceAlphaBlendFactor = BLENDFACTOR_ONE;
        entry1.DestinationAlphaBlendFactor = BLENDFACTOR_ZERO;
        if (config1.enabled) {
            entry1.ColorBufferBlendEnable = true;
            entry1.ColorBlendFunction = ops[config1.rgb_op];
            entry1.AlphaBlendFunction = ops[config1.alpha_op];
            if (config1.rgb_op >= NX_BLEND_MIN) {
                entry1.DestinationBlendFactor = BLENDFACTOR_ONE;
            } else {
                entry1.SourceBlendFactor = factors[config1.src_rgb];
                entry1.DestinationBlendFactor = factors[config1.dst_rgb];
            }
            if (config1.alpha_op >= NX_BLEND_MIN) {
                entry1.DestinationAlphaBlendFactor = BLENDFACTOR_ONE;
            } else {
                entry1.SourceAlphaBlendFactor = factors[config1.src_alpha];
                entry1.DestinationAlphaBlendFactor = factors[config1.dst_alpha];
            }
        }
    }
    struct GFX125_BLEND_STATE blend{};
    blend.IndependentAlphaBlendEnable = config.enabled || (rt_count == 2 && d->has_rt1 && config1.enabled);
    GFX125_BLEND_STATE_pack(nullptr, state + kOffBlend, &blend);
    GFX125_BLEND_STATE_ENTRY_pack(nullptr, state + kOffBlend + 4, &entry);
    if (rt_count == 2)
        GFX125_BLEND_STATE_ENTRY_pack(nullptr, state + kOffBlend + 4 + GFX125_BLEND_STATE_ENTRY_length * 4, &entry1);
    {
        struct GFX125_COLOR_CALC_STATE cc{};
        cc.BlendConstantColorRed = d->blend_color[0];
        cc.BlendConstantColorGreen = d->blend_color[1];
        cc.BlendConstantColorBlue = d->blend_color[2];
        cc.BlendConstantColorAlpha = d->blend_color[3];
        GFX125_COLOR_CALC_STATE_pack(nullptr, state + kOffColorCalc, &cc);
    }
    {
        uint32_t sx = d->x, sy = d->y, sw = d->width, sh = d->height;
        if (d->have_scissor) {
            if (!d->scissor_width || !d->scissor_height ||
                d->scissor_x >= d->rt.width || d->scissor_y >= d->rt.height)
                return nx_render_einval(__LINE__, "scissor_oob");
            sx = d->scissor_x;
            sy = d->scissor_y;
            sw = d->scissor_width;
            sh = d->scissor_height;
            if (sw > d->rt.width - sx) sw = d->rt.width - sx;
            if (sh > d->rt.height - sy) sh = d->rt.height - sy;
            if (!sw || !sh)
                return nx_render_einval(__LINE__, "scissor_empty");
        }
        struct GFX125_SCISSOR_RECT sc{};
        sc.ScissorRectangleXMin = sx;
        sc.ScissorRectangleYMin = sy;
        sc.ScissorRectangleXMax = sx + sw - 1;
        sc.ScissorRectangleYMax = sy + sh - 1;
        GFX125_SCISSOR_RECT_pack(nullptr, state + kOffScissor, &sc);
    }
    nx_fill_sf_clip_viewport(state + kOffSFClip, d);
    /* 绑定表 1 项：entry[0] = surface state 相对 SurfaceStateBaseAddress 的偏移换算值。
     * 本文件把 surface state 放在状态内存偏移 0，所以 entry[0] = 0（memset 已清）。 */

    const bool skip_ps = (d->batch_flags & NX_CMD_DRAW_NO_PIPELINE_SELECT) != 0;
    const bool skip_sba = (d->batch_flags & NX_CMD_DRAW_SKIP_SBA_BTPA) != 0;
    const bool skip_urb = skip_ps && ((d->batch_flags & NX_CMD_DRAW_SKIP_URB_ALLOC) != 0);

    /* ---- URB 配置（VS 用 urb_entry_size；其它几何阶段关闭但给 1 的块大小） ---- */
    struct intel_urb_config urb{};
    if (!skip_urb) {
        urb.size[MESA_SHADER_VERTEX] = d->pipe.vs.urb_entry_size ? d->pipe.vs.urb_entry_size : 1;
        urb.size[MESA_SHADER_TESS_CTRL] = 1;
        urb.size[MESA_SHADER_TESS_EVAL] = 1;
        urb.size[MESA_SHADER_GEOMETRY] = 1;
        bool constrained = false;
        struct intel_device_info urb_devinfo = dev.info;
        urb_devinfo.urb.size = d->state->urb_size_kb;
        intel_get_urb_config(&urb_devinfo, dev.l3, false, false, &urb, &constrained);
        (void)constrained;
    }

    int ret = 0;
    /* ---- 切 3D pipeline ---- */
    if (!skip_ps) {
        /* 当前 pipeline 来自上次提交（compute 结束时是 GPGPU）：先刷 HDC/untyped + CS stall。 */
        ret = nx_pipe_control(c, true, true, true, true, true, false, false, false, false);
        if (ret) return ret;
        struct GFX125_PIPELINE_SELECT ps = { GFX125_PIPELINE_SELECT_header };
        ps.MaskBits = 0x93;
        ps.MediaSamplerDOPClockGateEnable = true;
        ps.SystolicModeEnable = false;
        ps.PipelineSelection = _3D;
        ret = nx_pack_emit(c, GFX125_PIPELINE_SELECT_length, ps,
                           GFX125_PIPELINE_SELECT_pack);
        if (ret) return ret;
    }

    if (!skip_sba) {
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
            sba.SurfaceStateBaseAddress = pool_base;

            sba.DynamicStateBaseAddressModifyEnable = true;
            sba.DynamicStateMOCS = mocs;
            sba.DynamicStateBaseAddress = pool_base;
            sba.DynamicStateBufferSizeModifyEnable = true;
            sba.DynamicStateBufferSize = pool_size / 4096;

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
            btpa.BindingTablePoolBaseAddress = pool_base;
            btpa.BindingTablePoolBufferSize = pool_size / 4096;
            ret = nx_pack_emit(c, GFX125_3DSTATE_BINDING_TABLE_POOL_ALLOC_length, btpa,
                               GFX125_3DSTATE_BINDING_TABLE_POOL_ALLOC_pack);
            if (ret) return ret;
        }
        ret = nx_pipe_control(c, false, false, false, false, false, true, false, true, false);
        if (ret) return ret;
    }

    /* ---- L3 分配（同一 3D 批内配置不变，仅在批首/切换 pipeline 时发射） ---- */
    if (!skip_ps) {
        ret = nx_emit_l3_alloc(c, dev);
        if (ret) return ret;
    }

    /* ---- URB 分配（VS urb_entry_size 与上一笔相同时可跳过；变化时必须重发，否则会溢出 URB） ---- */
    if (!(d->batch_flags & NX_CMD_DRAW_SKIP_URB_ALLOC)) {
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
    }

    /* ---- 固定功能与着色器状态 ---- */
    /* 清掉所有阶段的 push 常量（M2 不用常量缓冲）。 */
    if (!skip_ps || d->rt.mocs != 0) {
        struct GFX125_3DSTATE_CONSTANT_ALL ca = { GFX125_3DSTATE_CONSTANT_ALL_header };
        ca.ShaderUpdateEnable = 0x1f;
        ca.MOCS = mocs;
        ret = nx_pack_emit(c, GFX125_3DSTATE_CONSTANT_ALL_length, ca,
                           GFX125_3DSTATE_CONSTANT_ALL_pack);
        if (ret) return ret;
    }
    /* m4-fix68 真机二分确认（8086:7D51）：批内跳过 3DSTATE_MULTISAMPLE / SAMPLE_MASK
     * 会立刻触发随机闪烁的黑色/彩色矩形块（开即现、关即消），保留每笔发射（仅 4 DW）。 */
    {
        struct GFX125_3DSTATE_MULTISAMPLE ms = { GFX125_3DSTATE_MULTISAMPLE_header };
        ms.NumberofMultisamples = 0; /* 1x */
        ms.PixelLocation = CENTER;
        ret = nx_pack_emit(c, GFX125_3DSTATE_MULTISAMPLE_length, ms,
                           GFX125_3DSTATE_MULTISAMPLE_pack);
        if (ret) return ret;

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
    if (!skip_ps) {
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
        clip.NonPerspectiveBarycentricEnable =
            d->pipe.ps.uses_nonperspective_interp_modes != 0 ||
            (d->pipe.ps.barycentric_interp_modes & 0x38u) != 0;
        ret = nx_pack_emit(c, GFX125_3DSTATE_CLIP_length, clip, GFX125_3DSTATE_CLIP_pack);
        if (ret) return ret;
    }
    if (!skip_urb) {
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
    if (!skip_ps) {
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
        sbe.PointSpriteTextureCoordinateOrigin = UPPERLEFT;
        sbe.PointSpriteTextureCoordinateEnable = d->pipe.ps.point_coord_inputs;
        for (unsigned i = 0; i < varyings; i++) {
            if (d->pipe.ps.point_coord_inputs & (1u << i))
                continue;
            const unsigned location = d->pipe.ps.varying_locations[i];
            if (!location || location > NX_MAX_USER_VARYINGS)
                return nx_render_einval(__LINE__, "sbe_loc");
            const unsigned slot = d->pipe.vs.varying_slots[location - 1];
            if (slot < 3 || slot > 34)
                return nx_render_einval(__LINE__, "sbe_slot");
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
        ps.SamplerCount = sampler_slots == 0 ? NoSamplers
                        : sampler_slots <= 4 ? _14Samplers
                        : sampler_slots <= 8 ? _58Samplers
                        : sampler_slots <= 12 ? _912Samplers : _1316Samplers;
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
        bsp.BlendStatePointer = slice_off + kOffBlend;
        bsp.BlendStatePointerValid = true;
        ret = nx_pack_emit(c, GFX125_3DSTATE_BLEND_STATE_POINTERS_length, bsp,
                           GFX125_3DSTATE_BLEND_STATE_POINTERS_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_PS_BLEND pb = { GFX125_3DSTATE_PS_BLEND_header };
        const bool rt1_writeable = rt_count == 2 && d->has_rt1 && d->rt1.addr && config1.disable_mask != 0xf;
        pb.HasWriteableRT = config.disable_mask != 0xf || rt1_writeable;
        pb.ColorBufferBlendEnable = entry.ColorBufferBlendEnable || (rt_count == 2 && entry1.ColorBufferBlendEnable);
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
        ccp.ColorCalcStatePointer = slice_off + kOffColorCalc;
        ccp.ColorCalcStatePointerValid = true;
        ret = nx_pack_emit(c, GFX125_3DSTATE_CC_STATE_POINTERS_length, ccp,
                           GFX125_3DSTATE_CC_STATE_POINTERS_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_WM_DEPTH_STENCIL wmds = {
            GFX125_3DSTATE_WM_DEPTH_STENCIL_header
        };
        if (ds.format) {
            if (dsurfs.has_depth) {
                wmds.DepthTestEnable = ds.depth_test != 0;
                wmds.DepthBufferWriteEnable = ds.depth_write != 0;
                wmds.DepthTestFunction = nx_hw_compare((enum nx_cmd_compare)ds.depth_compare);
            }
            if (dsurfs.has_stencil) {
                const bool double_sided = ds.double_sided != 0;
                const nx_cmd_stencil_face &front = ds.front;
                const nx_cmd_stencil_face &back = double_sided ? ds.back : ds.front;
                wmds.StencilTestEnable = ds.stencil_test != 0;
                wmds.StencilBufferWriteEnable = ds.stencil_write != 0;
                wmds.DoubleSidedStencilEnable = double_sided;
                wmds.StencilTestFunction = nx_hw_compare((enum nx_cmd_compare)front.compare);
                wmds.StencilFailOp = nx_hw_stencil_op((enum nx_cmd_stencil_op)front.fail);
                wmds.StencilPassDepthFailOp = nx_hw_stencil_op((enum nx_cmd_stencil_op)front.depth_fail);
                wmds.StencilPassDepthPassOp = nx_hw_stencil_op((enum nx_cmd_stencil_op)front.pass);
                wmds.StencilTestMask = front.read_mask & 0xff;
                wmds.StencilWriteMask = front.write_mask & 0xff;
                wmds.StencilReferenceValue = ds.ref_front & 0xff;
                wmds.BackfaceStencilTestFunction = nx_hw_compare((enum nx_cmd_compare)back.compare);
                wmds.BackfaceStencilFailOp = nx_hw_stencil_op((enum nx_cmd_stencil_op)back.fail);
                wmds.BackfaceStencilPassDepthFailOp =
                    nx_hw_stencil_op((enum nx_cmd_stencil_op)back.depth_fail);
                wmds.BackfaceStencilPassDepthPassOp =
                    nx_hw_stencil_op((enum nx_cmd_stencil_op)back.pass);
                wmds.BackfaceStencilTestMask = back.read_mask & 0xff;
                wmds.BackfaceStencilWriteMask = back.write_mask & 0xff;
                wmds.BackfaceStencilReferenceValue = ds.ref_back & 0xff;
            }
        }
        ret = nx_pack_emit(c, GFX125_3DSTATE_WM_DEPTH_STENCIL_length, wmds,
                           GFX125_3DSTATE_WM_DEPTH_STENCIL_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_DEPTH_BOUNDS db = { GFX125_3DSTATE_DEPTH_BOUNDS_header };
        const bool bounds = ds.format && dsurfs.has_depth && ds.bounds_enable;
        db.DepthBoundsTestEnable = bounds;
        db.DepthBoundsTestMinValue = bounds ? ds.bounds_min : 0.0f;
        db.DepthBoundsTestMaxValue = bounds ? ds.bounds_max : 1.0f;
        ret = nx_pack_emit(c, GFX125_3DSTATE_DEPTH_BOUNDS_length, db,
                           GFX125_3DSTATE_DEPTH_BOUNDS_pack);
        if (ret) return ret;
    }
    {
        struct GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_CC vpcc = {
            GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_CC_header
        };
        vpcc.CCViewportPointer = slice_off + kOffCCViewport;
        ret = nx_pack_emit(c, GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_CC_length, vpcc,
                           GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_CC_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_SF_CLIP vpsf = {
            GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_SF_CLIP_header
        };
        vpsf.SFClipViewportPointer = slice_off + kOffSFClip;
        ret = nx_pack_emit(c, GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_SF_CLIP_length, vpsf,
                           GFX125_3DSTATE_VIEWPORT_STATE_POINTERS_SF_CLIP_pack);
        if (ret) return ret;
        struct GFX125_3DSTATE_SCISSOR_STATE_POINTERS ssp = {
            GFX125_3DSTATE_SCISSOR_STATE_POINTERS_header
        };
        ssp.ScissorRectPointer = slice_off + kOffScissor;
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
        const bool has_sgvs = vs.uses_vertexid || vs.uses_instanceid ||
                              vs.uses_firstvertex || vs.uses_baseinstance;
        const unsigned elements = vs.input_count + (has_sgvs || !vs.input_count ? 1u : 0u);
        const unsigned vfi_vb_count = d->vertex_buffer_count ? d->vertex_buffer_count : 1u;
        const nx_cmd_vertex_buffer *vfi_vbs = d->vertex_buffer_count
            ? d->vertex_buffers : &d->vertex_buffer;
        for (unsigned i = 0; i < elements; i++) {
            vfi.VertexElementIndex = i;
            unsigned sr = 0;
            if (i < vs.input_count) {
                const unsigned bi = d->attributes[i].vb_index;
                if (bi < vfi_vb_count)
                    sr = vfi_vbs[bi].step_rate;
            }
            vfi.InstancingEnable = sr > 0;
            vfi.InstanceDataStepRate = sr > 0 ? sr : 1u;
            ret = nx_pack_emit(c, GFX125_3DSTATE_VF_INSTANCING_length, vfi,
                               GFX125_3DSTATE_VF_INSTANCING_pack);
            if (ret) return ret;
        }

        struct GFX125_3DSTATE_VF vf = { GFX125_3DSTATE_VF_header };
        vf.GeometryDistributionEnable = false;
        /* Metal 规范中索引绘制始终开启 primitive restart（UInt16: 0xFFFF, UInt32: 0xFFFFFFFF）。 */
        if (indices.index_size) {
            vf.IndexedDrawCutIndexEnable = true;
            vf.CutIndex = (indices.index_size == 2) ? 0xffffu : 0xffffffffu;
        }
        ret = nx_pack_emit(c, GFX125_3DSTATE_VF_length, vf, GFX125_3DSTATE_VF_pack);
        if (ret) return ret;

        struct GFX125_3DSTATE_VF_TOPOLOGY topo = { GFX125_3DSTATE_VF_TOPOLOGY_header };
        topo.PrimitiveTopologyType = d->topology
            ? (enum GFX125_3D_Prim_Topo_Type)d->topology
            : (enum GFX125_3D_Prim_Topo_Type)_3DPRIM_TRILIST;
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
            bvs.PointertoVSBindingTable = slice_off + kOffVSBindTable;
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
        btp.PointertoPSBindingTable = slice_off + kOffBindTable;
        ret = nx_pack_emit(c, GFX125_3DSTATE_BINDING_TABLE_POINTERS_PS_length, btp,
                           GFX125_3DSTATE_BINDING_TABLE_POINTERS_PS_pack);
        if (ret) return ret;
        if (sampler_slots) {
            struct GFX125_3DSTATE_SAMPLER_STATE_POINTERS_PS sp = {
                GFX125_3DSTATE_SAMPLER_STATE_POINTERS_PS_header
            };
            sp.PointertoPSSamplerState = slice_off + kOffSamplers;
            ret = nx_pack_emit(c, GFX125_3DSTATE_SAMPLER_STATE_POINTERS_PS_length, sp,
                               GFX125_3DSTATE_SAMPLER_STATE_POINTERS_PS_pack);
            if (ret) return ret;
        }
    }

    /* 深度/模板：有附件时启用对应 Tile4 surface；无附件时全部关闭（HiZ 暂不启用）。 */
    {
        uint32_t ds_dw[64] = {};
        struct isl_depth_stencil_hiz_emit_info dinfo{};
        dinfo.mocs = mocs;
        struct isl_view dview{};
        if (ds.format) {
            dview.usage = ISL_SURF_USAGE_DEPTH_BIT | ISL_SURF_USAGE_STENCIL_BIT;
            dview.format = dsurfs.has_depth ? dsurfs.depth.format : dsurfs.stencil.format;
            dview.levels = 1;
            dview.array_len = 1;
            dview.swizzle = ISL_SWIZZLE_IDENTITY;
            dinfo.view = &dview;
            if (dsurfs.has_depth) {
                dinfo.depth_surf = &dsurfs.depth;
                dinfo.depth_address = ds.depth_addr;
            }
            if (dsurfs.has_stencil) {
                dinfo.stencil_surf = &dsurfs.stencil;
                dinfo.stencil_address = ds.stencil_addr;
            }
            dinfo.hiz_usage = ISL_AUX_USAGE_NONE;
            dinfo.stencil_aux_usage = ISL_AUX_USAGE_NONE;
        }
        dev.isl.emit_depth_stencil_hiz_s(&dev.isl, ds_dw, &dinfo);
        ret = nx_cmd_emit_array(c, ds_dw, dev.isl.ds.size / 4);
        if (ret) return ret;
    }

    /* ---- 3DPRIMITIVE ---- */
    if (indices.index_size || d->base_instance || d->pipe.vs.uses_baseinstance) {
        struct GFX125_3DPRIMITIVE_EXTENDED prim = { GFX125_3DPRIMITIVE_EXTENDED_header };
        prim.ExtendedParametersPresent = true;
        prim.PrimitiveTopologyType = d->topology
            ? (enum GFX125_3D_Prim_Topo_Type)d->topology
            : (enum GFX125_3D_Prim_Topo_Type)_3DPRIM_TRILIST;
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
        prim.PrimitiveTopologyType = d->topology
            ? (enum GFX125_3D_Prim_Topo_Type)d->topology
            : (enum GFX125_3D_Prim_Topo_Type)_3DPRIM_TRILIST;
        prim.VertexAccessType = 0; /* SEQUENTIAL */
        prim.VertexCountPerInstance = d->vertex_count;
        prim.StartVertexLocation = d->first_vertex;
        prim.InstanceCount = d->instance_count ? d->instance_count : 1;
        prim.StartInstanceLocation = 0;
        ret = nx_pack_emit(c, GFX125_3DPRIMITIVE_length, prim, GFX125_3DPRIMITIVE_pack);
        if (ret) return ret;
    }

    /* 尾部刷新：批内非末尾 draw 且下一笔不采样本目标时跳过 stall；
     * 下一笔需要采样目标时仅刷 RT/depth/HDC/untyped 并失效 texture cache；
     * 完整 DC/Tile/LLC/L3Fabric flush 由批末尾 nx_cmd_render_end 统一发出。 */
    if (d->batch_flags & NX_CMD_DRAW_NO_END_STALL) {
        ret = 0;
    } else if (d->batch_flags & NX_CMD_DRAW_NO_FABRIC_FLUSH) {
        ret = nx_pipe_control(c, true, true, true, true, true, false, false, true, false);
    } else {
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

extern "C" int nx_cmd_render_barrier(nx_cmd_buf *c)
{
    if (!c)
        return -EINVAL;
    return nx_pipe_control(c, true, true, true, true, true, false, false, true, false);
}

extern "C" int nx_cmd_render_end(nx_cmd_buf *c)
{
    if (!c)
        return -EINVAL;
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
    return nx_pack_emit(c, GFX125_PIPE_CONTROL_length, pc, GFX125_PIPE_CONTROL_pack);
}
