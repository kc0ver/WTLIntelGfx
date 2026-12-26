// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — Xe-LPG (GFX 12.7 / 0x7D51) Copy/BLT 引擎命令流（I915_EXEC_BLT）。
//
// 使用 Mesa gen125_pack.h 打包 GFX125_XY_BLOCK_COPY_BLT + GFX125_MI_FLUSH_DW，
// 支持 Linear <-> Tile4 零着色器硬件搬运（供 blit 与 M4 路径使用）。

#include "nx_cmd.h"

#include <errno.h>
#include <stdint.h>
#include <string.h>

struct NxBltGenUserData {
    int unused;
};

#define __gen_user_data struct NxBltGenUserData
#define __gen_address_type uint64_t

static uint64_t nx_blt_combine_address(struct NxBltGenUserData *data, void *location,
                                       uint64_t addr, uint32_t delta)
{
    (void)data;
    (void)location;
    return addr + delta;
}

#define __gen_combine_address nx_blt_combine_address

#include "gen125_pack.h"

namespace {

bool nx_blt_color_depth(uint32_t bpp, uint32_t *out)
{
    switch (bpp) {
    case 1: *out = XY_BPP_8_BIT; return true;
    case 2: *out = XY_BPP_16_BIT; return true;
    case 4: *out = XY_BPP_32_BIT; return true;
    case 8: *out = XY_BPP_64_BIT; return true;
    case 16: *out = XY_BPP_128_BIT; return true;
    default: return false;
    }
}

bool nx_blt_tiling_ok(const nx_cmd_blt_surface *s, uint32_t bpp)
{
    if (!s || !s->addr || !s->width || !s->height || !s->pitch)
        return false;
    if (s->tiled) {
        /* Tile4 pitch 单位为 dword（4B），且 128B 对齐；基址须 4KB 对齐。 */
        if ((s->addr & 4095ull) != 0 || (s->pitch & 127u) != 0)
            return false;
    } else {
        if ((s->pitch % bpp) != 0)
            return false;
    }
    return true;
}

} // namespace

extern "C" int nx_cmd_blt_copy(nx_cmd_buf *c, const nx_cmd_blt_copy_params *p)
{
    if (!c || !p || !p->width || !p->height)
        return -EINVAL;
    uint32_t color_depth = 0;
    if (!nx_blt_color_depth(p->bpp, &color_depth))
        return -ENOTSUP;
    if (!nx_blt_tiling_ok(&p->src, p->bpp) || !nx_blt_tiling_ok(&p->dst, p->bpp))
        return -EINVAL;
    if (p->src_x > p->src.width || p->width > p->src.width - p->src_x ||
        p->src_y > p->src.height || p->height > p->src.height - p->src_y ||
        p->dst_x > p->dst.width || p->width > p->dst.width - p->dst_x ||
        p->dst_y > p->dst.height || p->height > p->dst.height - p->dst_y)
        return -EINVAL;
    if (p->src_x > 32767u || p->src_y > 32767u ||
        p->dst_x > 32767u || p->width > 32767u - p->dst_x ||
        p->dst_y > 32767u || p->height > 32767u - p->dst_y)
        return -EINVAL;

    NxBltGenUserData ud{};
    const uint32_t src_tile = p->src.tiled ? XY_TILE_4 : XY_TILE_LINEAR;
    const uint32_t dst_tile = p->dst.tiled ? XY_TILE_4 : XY_TILE_LINEAR;
    const uint32_t src_unit = p->src.tiled ? 4u : 1u;
    const uint32_t dst_unit = p->dst.tiled ? 4u : 1u;
    const uint32_t src_qpitch = (p->src.tiled ? ((p->src.height + 31u) & ~31u) : ((p->src.height + 3u) & ~3u)) >> 2;
    const uint32_t dst_qpitch = (p->dst.tiled ? ((p->dst.height + 31u) & ~31u) : ((p->dst.height + 3u) & ~3u)) >> 2;
    /* gen125 XY_BLOCK_COPY_BLT MOCS 为 6-bit index 左移 1 位；未指定时默认使用 3<<1（L3 WB/UC）。 */
    const uint32_t mocs = p->mocs ? p->mocs : (3u << 1);

    GFX125_XY_BLOCK_COPY_BLT blt = { GFX125_XY_BLOCK_COPY_BLT_header };
    blt.ColorDepth = color_depth;

    blt.DestinationPitch = (p->dst.pitch / dst_unit) - 1u;
    blt.DestinationMOCS = mocs;
    blt.DestinationTiling = dst_tile;
    blt.DestinationX1 = (int32_t)p->dst_x;
    blt.DestinationY1 = (int32_t)p->dst_y;
    blt.DestinationX2 = (int32_t)(p->dst_x + p->width);
    blt.DestinationY2 = (int32_t)(p->dst_y + p->height);
    blt.DestinationBaseAddress = p->dst.addr;
    blt.DestinationTargetMemory = XY_MEM_SYSTEM;
    blt.DestinationSurfaceType = XY_SURFTYPE_2D;
    blt.DestinationSurfaceWidth = p->dst.width - 1u;
    blt.DestinationSurfaceHeight = p->dst.height - 1u;
    blt.DestinationSurfaceDepth = 0;
    blt.DestinationSurfaceQPitch = dst_qpitch;
    blt.DestinationHorizontalAlign = HALIGN_16;
    blt.DestinationVerticalAlign = VALIGN_4;
    blt.DestinationMipTailStartLOD = 15;

    blt.SourceX1 = (int32_t)p->src_x;
    blt.SourceY1 = (int32_t)p->src_y;
    blt.SourcePitch = (p->src.pitch / src_unit) - 1u;
    blt.SourceMOCS = mocs;
    blt.SourceTiling = src_tile;
    blt.SourceBaseAddress = p->src.addr;
    blt.SourceTargetMemory = XY_MEM_SYSTEM;
    blt.SourceSurfaceType = XY_SURFTYPE_2D;
    blt.SourceSurfaceWidth = p->src.width - 1u;
    blt.SourceSurfaceHeight = p->src.height - 1u;
    blt.SourceSurfaceDepth = 0;
    blt.SourceSurfaceQPitch = src_qpitch;
    blt.SourceHorizontalAlign = HALIGN_16;
    blt.SourceVerticalAlign = VALIGN_4;
    blt.SourceMipTailStartLOD = 15;

    uint32_t dw[GFX125_XY_BLOCK_COPY_BLT_length]{};
    GFX125_XY_BLOCK_COPY_BLT_pack(&ud, dw, &blt);
    return nx_cmd_emit_array(c, dw, GFX125_XY_BLOCK_COPY_BLT_length);
}

extern "C" int nx_cmd_blt_end(nx_cmd_buf *c)
{
    if (!c)
        return -EINVAL;
    NxBltGenUserData ud{};
    GFX125_MI_FLUSH_DW fl = { GFX125_MI_FLUSH_DW_header };
    uint32_t dw[GFX125_MI_FLUSH_DW_length]{};
    GFX125_MI_FLUSH_DW_pack(&ud, dw, &fl);
    int r = nx_cmd_emit_array(c, dw, GFX125_MI_FLUSH_DW_length);
    if (r != 0)
        return r;
    r = nx_cmd_batch_end(c);
    if (r != 0)
        return r;
    /* I915_EXEC_BLT batch 长度需按 8 字节对齐。 */
    if (nx_cmd_len(c) & 1u)
        r = nx_cmd_noop(c, 1);
    return r;
}
