// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 — CPU-only offline command-stream & dirty-tile regression suite.
// Does NOT open /dev/dri or require XeGfx.kext.

#include "nx_cmd.h"

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <algorithm>
#include <vector>

struct NxTestGenUserData { int unused; };
#define __gen_user_data struct NxTestGenUserData
#define __gen_address_type uint64_t
static uint64_t nx_test_combine_address(struct NxTestGenUserData *, void *, uint64_t a, uint32_t d)
{
    return a + d;
}
#define __gen_combine_address nx_test_combine_address
#include "gen125_pack.h"

namespace {

int g_fails = 0;

void check(bool cond, const char *name)
{
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", name);
        g_fails++;
    }
}

struct CmdWalk {
    uint32_t pipeline_select = 0;
    uint32_t sba = 0;
    uint32_t btpa = 0;
    uint32_t urb_vs = 0;
    uint32_t const_all = 0;
    uint32_t multisample = 0;
    uint32_t sample_mask = 0;
    uint32_t hs = 0;
    uint32_t te = 0;
    uint32_t ds = 0;
    uint32_t streamout = 0;
    uint32_t gs = 0;
    uint32_t clip = 0;
    uint32_t clip_nonpersp = 0;
    uint32_t sf = 0;
    uint32_t raster = 0;
    uint32_t vf = 0;
    uint32_t vf_cut_enabled = 0;
    uint32_t vf_cut_index = 0;
    uint32_t prim = 0;
    uint32_t cfe_state = 0;
    uint32_t compute_walker = 0;
    uint32_t walker_slm = 0;
    uint32_t walker_barriers = 0;
    uint32_t blt_copy = 0;
    uint32_t mi_flush_dw = 0;
    uint32_t bb_end = 0;
    bool unknown = false;
};

#define NX_HDR_DW0(NAME) ([]() { struct NAME s = { NAME##_header }; uint32_t d[64]{}; NAME##_pack(nullptr, d, &s); return d[0]; }())

uint32_t hdr_of(uint32_t dw) { return dw & 0xffff0000u; }

uint32_t cmd_id_of(uint32_t dw)
{
    /* Type 3 3D/GPGPU: match CommandType (31:29), SubType (28:27), Opcode (26:24), SubOpcode (23:16). */
    return dw & 0xffff0000u;
}

uint32_t pkt_len(const uint32_t *dw, size_t remain)
{
    const uint32_t h = dw[0];
    const uint32_t type = h >> 29;
    if (type == 0) {
        const uint32_t op = (h >> 23) & 0x3fu;
        if (op == 0x00 || op == 0x0a) /* MI_NOOP / MI_BATCH_BUFFER_END */
            return 1;
        return (h & 0xffu) + 2u;
    }
    if (type == 2) {
        return (h & 0xffu) + 2u;
    }
    if (type == 3) {
        if (hdr_of(h) == hdr_of(NX_HDR_DW0(GFX125_PIPELINE_SELECT)))
            return GFX125_PIPELINE_SELECT_length;
        if (hdr_of(h) == hdr_of(NX_HDR_DW0(GFX125_3DSTATE_VF_STATISTICS)))
            return GFX125_3DSTATE_VF_STATISTICS_length;
        return (h & 0xffu) + 2u;
    }
    (void)remain;
    return 0;
}

CmdWalk walk_cmd(const nx_cmd_buf *c, bool expect_blt)
{
    static const uint32_t h_ps = hdr_of(NX_HDR_DW0(GFX125_PIPELINE_SELECT));
    static const uint32_t h_sba = hdr_of(NX_HDR_DW0(GFX125_STATE_BASE_ADDRESS));
    static const uint32_t h_btpa = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_BINDING_TABLE_POOL_ALLOC));
    static const uint32_t h_urb_vs = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_URB_ALLOC_VS));
    static const uint32_t h_const_all = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_CONSTANT_ALL));
    static const uint32_t h_ms = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_MULTISAMPLE));
    static const uint32_t h_sm = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_SAMPLE_MASK));
    static const uint32_t h_hs = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_HS));
    static const uint32_t h_te = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_TE));
    static const uint32_t h_ds = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_DS));
    static const uint32_t h_so = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_STREAMOUT));
    static const uint32_t h_gs = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_GS));
    static const uint32_t h_clip = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_CLIP));
    static const uint32_t h_sf = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_SF));
    static const uint32_t h_raster = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_RASTER));
    static const uint32_t h_vf = hdr_of(NX_HDR_DW0(GFX125_3DSTATE_VF));
    static const uint32_t h_prim = hdr_of(NX_HDR_DW0(GFX125_3DPRIMITIVE));
    static const uint32_t h_prim_ext = hdr_of(NX_HDR_DW0(GFX125_3DPRIMITIVE_EXTENDED));
    static const uint32_t h_cfe = hdr_of(NX_HDR_DW0(GFX125_CFE_STATE));
    static const uint32_t h_walker = hdr_of(NX_HDR_DW0(GFX125_COMPUTE_WALKER));
    static const uint32_t h_blt = NX_HDR_DW0(GFX125_XY_BLOCK_COPY_BLT) & 0xffc00000u;
    static const uint32_t h_mi_flush = NX_HDR_DW0(GFX125_MI_FLUSH_DW) & 0xff800000u;

    /* Extract exact bit positions via genxml packer (no hand-coded bit positions). */
    static const struct { uint32_t dw, mask; } clip_np = []() {
        struct GFX125_3DSTATE_CLIP a = { GFX125_3DSTATE_CLIP_header };
        struct GFX125_3DSTATE_CLIP b = a;
        b.NonPerspectiveBarycentricEnable = true;
        uint32_t da[GFX125_3DSTATE_CLIP_length]{}, db[GFX125_3DSTATE_CLIP_length]{};
        GFX125_3DSTATE_CLIP_pack(nullptr, da, &a);
        GFX125_3DSTATE_CLIP_pack(nullptr, db, &b);
        for (uint32_t k = 0; k < GFX125_3DSTATE_CLIP_length; k++)
            if (da[k] ^ db[k]) return decltype(clip_np){ k, da[k] ^ db[k] };
        return decltype(clip_np){ 0u, 0u };
    }();
    static const uint32_t vf_cut_mask = []() {
        struct GFX125_3DSTATE_VF a = { GFX125_3DSTATE_VF_header };
        struct GFX125_3DSTATE_VF b = a;
        b.IndexedDrawCutIndexEnable = true;
        uint32_t da[GFX125_3DSTATE_VF_length]{}, db[GFX125_3DSTATE_VF_length]{};
        GFX125_3DSTATE_VF_pack(nullptr, da, &a);
        GFX125_3DSTATE_VF_pack(nullptr, db, &b);
        return da[0] ^ db[0];
    }();

    CmdWalk w{};
    const uint32_t *dw = nx_cmd_data(c);
    const size_t n = nx_cmd_len(c);
    size_t i = 0;
    while (i < n) {
        const uint32_t h = dw[i];
        const uint32_t len = pkt_len(dw + i, n - i);
        if (!len || i + len > n) {
            w.unknown = true;
            break;
        }
        const uint32_t cmd_id = cmd_id_of(h);
        if (cmd_id == h_ps)
            w.pipeline_select++;
        else if (cmd_id == h_sba)
            w.sba++;
        else if (cmd_id == h_btpa)
            w.btpa++;
        else if (cmd_id == h_urb_vs)
            w.urb_vs++;
        else if (cmd_id == h_const_all)
            w.const_all++;
        else if (cmd_id == h_ms)
            w.multisample++;
        else if (cmd_id == h_sm)
            w.sample_mask++;
        else if (cmd_id == h_hs)
            w.hs++;
        else if (cmd_id == h_te)
            w.te++;
        else if (cmd_id == h_ds)
            w.ds++;
        else if (cmd_id == h_so)
            w.streamout++;
        else if (cmd_id == h_gs)
            w.gs++;
        else if (cmd_id == h_clip) {
            w.clip++;
            if (clip_np.mask && len > clip_np.dw && (dw[i + clip_np.dw] & clip_np.mask))
                w.clip_nonpersp++;
        } else if (cmd_id == h_sf)
            w.sf++;
        else if (cmd_id == h_raster)
            w.raster++;
        else if (cmd_id == h_vf) {
            w.vf++;
            if (len >= 2 && (dw[i + 0] & vf_cut_mask))
                w.vf_cut_enabled++;
            if (len >= 2)
                w.vf_cut_index = dw[i + 1];
        } else if (cmd_id == h_prim || cmd_id == h_prim_ext)
            w.prim++;
        else if (cmd_id == h_cfe)
            w.cfe_state++;
        else if (cmd_id == h_walker)
            w.compute_walker++;
        else if (expect_blt && (h & 0xffc00000u) == h_blt)
            w.blt_copy++;
        else if ((h & 0xff800000u) == h_mi_flush)
            w.mi_flush_dw++;
        else if (h == 0x05000000u)
            w.bb_end++;
        i += len;
    }
    return w;
}

nx_cmd_draw_3d make_base_draw(nx_cmd_state_mem *state)
{
    nx_cmd_draw_3d d{};
    d.state = state;
    d.rt.addr = 0x400000ull;
    d.rt.width = 256;
    d.rt.height = 256;
    d.rt.pitch = 1024;
    d.rt.format = NX_CMD_RT_BGRA8;
    d.rt.levels = 1;
    d.pipe.vs_addr = 0x500000ull;
    d.pipe.vs_size = 4096;
    d.pipe.vs.max_threads_minus1 = 63;
    d.pipe.vs.urb_entry_size = 2;
    d.pipe.vs.urb_read_length = 1;
    d.pipe.vs.uses_vertexid = 1;
    d.pipe.ps_addr = 0x501000ull;
    d.pipe.ps_size = 4096;
    d.pipe.ps.max_threads_per_psd_minus1 = 63;
    d.pipe.ps.dispatch_16 = 1;
    d.pipe.ps.color_target_count = 1;
    d.width = 256;
    d.height = 256;
    d.vertex_count = 3;
    d.instance_count = 1;
    d.flip_y = 1;
    return d;
}

void test_render_invariants()
{
    std::vector<uint8_t> mem(2u << 20, 0);
    nx_cmd_state_mem st{};
    st.map = mem.data();
    st.gpu_addr = 0x1000000ull;
    st.pool_gpu_addr = 0x1000000ull;
    st.pool_size = 2u << 20;
    st.pool_offset = 0;
    st.pci_device = 0x7d51;
    st.urb_size_kb = 480;
    st.instr_base = 0x500000ull;
    st.instr_pages = 2;

    nx_cmd_buf *cb = nx_cmd_create(512);
    check(cb != nullptr, "nx_cmd_create");

    /* 1) Full draw (batch_flags = 0) */
    nx_cmd_draw_3d d = make_base_draw(&st);
    check(nx_cmd_render_draw(cb, &d) == 0, "full render draw returns 0");
    const size_t full_len = nx_cmd_len(cb);
    CmdWalk w_full = walk_cmd(cb, false);
    check(!w_full.unknown, "full draw packet walk valid");
    check(w_full.pipeline_select == 1, "full draw emits PIPELINE_SELECT");
    check(w_full.sba == 1 && w_full.btpa == 1, "full draw emits SBA + BTPA");
    check(w_full.urb_vs == 1, "full draw emits URB_ALLOC_VS");
    check(w_full.const_all == 1, "full draw emits CONSTANT_ALL");
    check(w_full.multisample == 1 && w_full.sample_mask == 1, "full draw emits MULTISAMPLE + SAMPLE_MASK");
    check(w_full.hs == 1 && w_full.te == 1 && w_full.ds == 1 && w_full.streamout == 1 && w_full.gs == 1,
          "full draw emits HS/TE/DS/STREAMOUT/GS");
    check(w_full.sf == 1 && w_full.raster == 1, "full draw emits SF + RASTER");
    check(w_full.prim == 1, "full draw emits 3DPRIMITIVE");
    check(w_full.clip == 1 && w_full.clip_nonpersp == 0, "full draw clip nonpersp=0");

    /* 2) m4-fix68/69 guard: ALL skip flags must still emit MULTISAMPLE + SAMPLE_MASK,
     * while skipping verified-safe invariant packets. */
    nx_cmd_reset(cb);
    d.batch_flags = NX_CMD_DRAW_NO_FABRIC_FLUSH | NX_CMD_DRAW_NO_PIPELINE_SELECT |
                    NX_CMD_DRAW_SKIP_SBA_BTPA | NX_CMD_DRAW_NO_END_STALL |
                    NX_CMD_DRAW_SKIP_URB_ALLOC;
    check(nx_cmd_render_draw(cb, &d) == 0, "skipped render draw returns 0");
    const size_t skip_len = nx_cmd_len(cb);
    CmdWalk w_skip = walk_cmd(cb, false);
    check(!w_skip.unknown, "skipped draw packet walk valid");
    check(skip_len < full_len, "batch skip flags shrink command stream");
    check(w_skip.multisample == 1 && w_skip.sample_mask == 1,
          "m4-fix68 guard: MULTISAMPLE + SAMPLE_MASK always emitted");
    check(w_skip.pipeline_select == 0 && w_skip.sba == 0 && w_skip.btpa == 0,
          "m4-fix69: skips PIPELINE_SELECT/SBA/BTPA");
    check(w_skip.urb_vs == 0 && w_skip.sf == 0 && w_skip.raster == 0 && w_skip.const_all == 0,
          "m4-fix69: skips URB_ALLOC_VS/SF/RASTER/CONSTANT_ALL");
    check(w_skip.hs == 0 && w_skip.te == 0 && w_skip.ds == 0 && w_skip.streamout == 0 && w_skip.gs == 0,
          "m4-fix69: skips HS/TE/DS/STREAMOUT/GS");

    /* 3) m3-fix20 guard: NonPerspectiveBarycentricEnable */
    nx_cmd_reset(cb);
    d.batch_flags = 0;
    d.pipe.ps.uses_nonperspective_interp_modes = 1;
    check(nx_cmd_render_draw(cb, &d) == 0, "nonpersp draw returns 0");
    CmdWalk w_np = walk_cmd(cb, false);
    check(w_np.clip == 1 && w_np.clip_nonpersp == 1,
          "m3-fix20 guard: 3DSTATE_CLIP.NonPerspectiveBarycentricEnable set");

    /* 4) m4-fix80 guard: CutIndex primitive restart for UInt16 & UInt32 */
    nx_cmd_reset(cb);
    d.pipe.ps.uses_nonperspective_interp_modes = 0;
    d.indices = { 0x600000ull, 64, 2, 0 };
    d.vertex_count = 6;
    check(nx_cmd_render_draw(cb, &d) == 0, "indexed16 draw returns 0");
    CmdWalk w_i16 = walk_cmd(cb, false);
    check(w_i16.vf == 1 && w_i16.vf_cut_enabled == 1 && w_i16.vf_cut_index == 0xffffu,
          "m4-fix80 guard: CutIndex=0xffff for UInt16");

    nx_cmd_reset(cb);
    d.indices = { 0x600000ull, 64, 4, 0 };
    check(nx_cmd_render_draw(cb, &d) == 0, "indexed32 draw returns 0");
    CmdWalk w_i32 = walk_cmd(cb, false);
    check(w_i32.vf == 1 && w_i32.vf_cut_enabled == 1 && w_i32.vf_cut_index == 0xffffffffu,
          "m4-fix80 guard: CutIndex=0xffffffff for UInt32");

    /* 5) m4-fix74 guard: 2-RT MRT binding table + blend state entries + null RT1 */
    nx_cmd_reset(cb);
    d.indices = {};
    d.vertex_count = 3;
    d.pipe.ps.color_target_count = 2;
    d.has_rt1 = 1;
    d.rt1.addr = 0x700000ull;
    d.rt1.width = 256;
    d.rt1.height = 256;
    d.rt1.pitch = 1024;
    d.rt1.format = NX_CMD_RT_BGRA8;
    d.rt1.levels = 1;
    d.blend1.enabled = 1;
    d.blend1.src_rgb = NX_BLEND_ONE;
    d.blend1.dst_rgb = NX_BLEND_INV_SRC_ALPHA;
    d.blend1.src_alpha = NX_BLEND_ONE;
    d.blend1.dst_alpha = NX_BLEND_INV_SRC_ALPHA;
    check(nx_cmd_render_draw(cb, &d) == 0, "2-RT MRT draw returns 0");
    const uint32_t *ps_bt = reinterpret_cast<const uint32_t *>(mem.data() + NX_CMD_OFF_BIND_TABLE);
    check(ps_bt[0] == 0x0000u && ps_bt[1] == 0x1a40u, "m4-fix74 guard: PS BT[0]=0 BT[1]=0x1a40");
    const uint32_t blend_hdr = *reinterpret_cast<const uint32_t *>(mem.data() + 0x0080u);
    const uint32_t iab_mask = []() {
        struct GFX125_BLEND_STATE a{}, b{};
        b.IndependentAlphaBlendEnable = true;
        uint32_t da = 0, db = 0;
        GFX125_BLEND_STATE_pack(nullptr, &da, &a);
        GFX125_BLEND_STATE_pack(nullptr, &db, &b);
        return da ^ db;
    }();
    check(iab_mask && (blend_hdr & iab_mask) != 0, "m4-fix74 guard: IndependentAlphaBlendEnable set for RT1");

    /* Null RT1 fallback */
    nx_cmd_reset(cb);
    d.rt1.addr = 0;
    check(nx_cmd_render_draw(cb, &d) == 0, "2-RT null RT1 draw returns 0");
    const uint32_t rt1_dw0 = *reinterpret_cast<const uint32_t *>(mem.data() + 0x1a40u);
    check(((rt1_dw0 >> 29) & 0x7u) == SURFTYPE_NULL, "m4-fix74 guard: null RT1 writes SURFTYPE_NULL");

    /* 6) Invalid inputs rejected */
    nx_cmd_reset(cb);
    d.rt.addr = 0x400004ull; /* misaligned */
    check(nx_cmd_render_draw(cb, &d) == -EINVAL, "misaligned rt.addr rejected");
    d.rt.addr = 0x400000ull;
    st.pool_size = (3u << 20); /* > 2 MiB */
    check(nx_cmd_render_draw(cb, &d) == -EINVAL, "pool_size > 2 MiB rejected");
    st.pool_size = (2u << 20);
    d.indices = { 0x600000ull, 64, 3, 0 }; /* bad index size */
    check(nx_cmd_render_draw(cb, &d) == -EINVAL, "bad index_size rejected");

    nx_cmd_destroy(cb);
    printf("render invariants: ok (full=%zu dw, skipped=%zu dw, -%.0f%%)\n",
           full_len, skip_len, full_len ? 100.0 * (double)(full_len - skip_len) / (double)full_len : 0.0);
}

void test_blt_invariants()
{
    nx_cmd_buf *cb = nx_cmd_create(64);
    nx_cmd_blt_copy_params p{};
    p.src = { 0x100000ull, 2880, 1800, 11520, 0 };
    p.dst = { 0x2000000ull, 2880, 1800, 11520, 1 };
    p.width = 2880;
    p.height = 1800;
    p.bpp = 4;
    check(nx_cmd_blt_copy(cb, &p) == 0 && nx_cmd_blt_end(cb) == 0, "valid BLT LIN->Tile4 succeeds");
    check((nx_cmd_len(cb) & 1u) == 0, "I915_EXEC_BLT batch is 8-byte aligned");
    CmdWalk w = walk_cmd(cb, true);
    check(!w.unknown && w.blt_copy == 1 && w.mi_flush_dw == 1 && w.bb_end == 1,
          "BLT batch emits XY_BLOCK_COPY_BLT + MI_FLUSH_DW + BB_END");

    /* Rejection tests incl. uint32 overflow */
    p.bpp = 3;
    check(nx_cmd_blt_copy(cb, &p) == -ENOTSUP, "BLT rejects bpp=3");
    p.bpp = 4;
    p.src_x = 0xffffffffu;
    p.width = 2;
    check(nx_cmd_blt_copy(cb, &p) == -EINVAL, "BLT rejects uint32 overflow in src_x+width");
    p.src_x = 0;
    p.dst_x = 0xffffffffu;
    check(nx_cmd_blt_copy(cb, &p) == -EINVAL, "BLT rejects uint32 overflow in dst_x+width");
    p.dst_x = 0;
    p.dst.addr = 0x2000080ull; /* not 4KB aligned for Tile4 */
    check(nx_cmd_blt_copy(cb, &p) == -EINVAL, "BLT rejects misaligned Tile4 addr");

    nx_cmd_destroy(cb);
    printf("blt invariants: ok\n");
}

void test_compute_invariants()
{
    nx_cmd_buf *cb = nx_cmd_create(128);
    nx_cmd_compute cs{};
    cs.code_addr = 0x800000ull;
    cs.code_size = 4096;
    cs.simd = 16;
    cs.threads = 4;
    cs.right_mask = 0xffffu;
    cs.local_size[0] = 64; cs.local_size[1] = 1; cs.local_size[2] = 1;
    cs.num_groups[0] = 16; cs.num_groups[1] = 1; cs.num_groups[2] = 1;
    cs.max_threads = 64;
    cs.generate_local_id = 1;
    cs.inline_data[0] = 0x12345678u;
    cs.inline_data[1] = 0u;
    cs.inline_dwords = 2;
    cs.slm_bytes = 4096;
    cs.uses_barrier = 1;
    check(nx_cmd_emit_compute(cb, &cs) == 0 && nx_cmd_batch_end(cb) == 0, "emit_compute succeeds");
    CmdWalk w = walk_cmd(cb, false);
    check(!w.unknown && w.pipeline_select == 1 && w.sba == 1 && w.cfe_state == 1 &&
          w.compute_walker == 1 && w.bb_end == 1,
          "compute emits PIPELINE_SELECT + SBA + CFE_STATE + COMPUTE_WALKER + BB_END");
    nx_cmd_destroy(cb);
    printf("compute invariants: ok\n");
}

struct NxTileRect { uint32_t tx0, ty0, tx1, ty1; };

static void pack_dirty_runs(const uint64_t dirtyRow[64], uint32_t nty0, uint32_t nty1,
                            uint64_t xMask, NxTileRect *copyTiles, unsigned *outN)
{
    constexpr unsigned kMaxDirtyRects = 8;
    unsigned nCopy = 0;
    for (uint32_t ty = nty0; ty <= nty1; ty++) {
        uint64_t rem = dirtyRow[ty] & xMask;
        while (rem) {
            const uint32_t rtx0 = (uint32_t)__builtin_ctzll(rem);
            const uint64_t shifted = rem >> rtx0;
            const uint32_t runLen = (shifted == ~0ull) ? (64u - rtx0) : (uint32_t)__builtin_ctzll(~shifted);
            const uint32_t rtx1 = rtx0 + runLen - 1u;
            rem &= (runLen >= 64u) ? 0ull : ~(((1ull << runLen) - 1ull) << rtx0);

            bool merged = false;
            for (int ci = (int)nCopy - 1; ci >= 0; ci--) {
                NxTileRect &prev = copyTiles[ci];
                if (prev.ty1 + 1u != ty)
                    continue;
                const bool same = (prev.tx0 == rtx0 && prev.tx1 == rtx1);
                const bool close = (rtx0 <= prev.tx1 + 1u && prev.tx0 <= rtx1 + 1u);
                const uint32_t ux0 = std::min(prev.tx0, rtx0);
                const uint32_t ux1 = std::max(prev.tx1, rtx1);
                const uint32_t newSpan = ux1 - ux0 + 1u;
                const uint32_t prevSpan = prev.tx1 - prev.tx0 + 1u;
                if (same || (close && newSpan <= prevSpan + 2u)) {
                    prev.tx0 = ux0;
                    prev.tx1 = ux1;
                    prev.ty1 = ty;
                    merged = true;
                    break;
                }
            }
            if (merged)
                continue;
            if (nCopy < kMaxDirtyRects) {
                copyTiles[nCopy++] = { rtx0, ty, rtx1, ty };
            } else {
                unsigned best = kMaxDirtyRects - 1u;
                uint32_t bestDelta = UINT32_MAX;
                for (unsigned ci = 0; ci < kMaxDirtyRects; ci++) {
                    const NxTileRect &cand = copyTiles[ci];
                    const uint32_t ux0 = std::min(cand.tx0, rtx0);
                    const uint32_t ux1 = std::max(cand.tx1, rtx1);
                    const uint32_t oldA = (cand.tx1 - cand.tx0 + 1u) * (cand.ty1 - cand.ty0 + 1u);
                    const uint32_t newA = (ux1 - ux0 + 1u) * (ty - cand.ty0 + 1u);
                    const uint32_t delta = newA > oldA ? (newA - oldA) : 0u;
                    if (delta < bestDelta) {
                        bestDelta = delta;
                        best = ci;
                    }
                }
                NxTileRect &dst = copyTiles[best];
                dst.tx0 = std::min(dst.tx0, rtx0);
                dst.tx1 = std::max(dst.tx1, rtx1);
                dst.ty1 = ty;
            }
        }
    }
    *outN = nCopy;
}

void test_dirty_runs()
{
    uint64_t dirty[64]{};
    NxTileRect out[8]{};
    unsigned n = 0;

    /* 1) Disjoint left & right runs on two adjacent rows must stay separate (no full-row band). */
    dirty[2] = (0x3ull << 1) | (0x3ull << 40);
    dirty[3] = (0x3ull << 1) | (0x3ull << 40);
    pack_dirty_runs(dirty, 0, 10, ~0ull, out, &n);
    check(n == 2, "disjoint runs produce 2 rects");
    check(out[0].tx0 == 1 && out[0].tx1 == 2 && out[0].ty0 == 2 && out[0].ty1 == 3, "left run merged vertically");
    check(out[1].tx0 == 40 && out[1].tx1 == 41 && out[1].ty0 == 2 && out[1].ty1 == 3, "right run merged vertically");

    /* 2) Full 64-bit row run must terminate cleanly with tx0=0, tx1=63. */
    memset(dirty, 0, sizeof(dirty));
    dirty[5] = ~0ull;
    pack_dirty_runs(dirty, 0, 10, ~0ull, out, &n);
    check(n == 1 && out[0].tx0 == 0 && out[0].tx1 == 63 && out[0].ty0 == 5 && out[0].ty1 == 5,
          "full 64-bit row run handled cleanly");

    /* 3) Overflow (> 8 rects) must cover every dirty tile bit. */
    memset(dirty, 0, sizeof(dirty));
    for (int r = 0; r < 12; r += 2) {
        dirty[r] = (1ull << 0) | (1ull << 30);
    }
    pack_dirty_runs(dirty, 0, 15, ~0ull, out, &n);
    check(n == 8, "overflow caps at 8 rects");
    for (uint32_t ty = 0; ty < 16; ty++) {
        for (uint32_t tx = 0; tx < 64; tx++) {
            if (!((dirty[ty] >> tx) & 1ull))
                continue;
            bool covered = false;
            for (unsigned i = 0; i < n; i++) {
                if (tx >= out[i].tx0 && tx <= out[i].tx1 && ty >= out[i].ty0 && ty <= out[i].ty1)
                    covered = true;
            }
            check(covered, "overflow merge covers all dirty tiles");
        }
    }
    printf("dirty runs: ok\n");
}

} // namespace

int main()
{
    test_render_invariants();
    test_blt_invariants();
    test_compute_invariants();
    test_dirty_runs();
    if (g_fails) {
        fprintf(stderr, "m4_offline_checks: %d FAILURE(S)\n", g_fails);
        return 1;
    }
    puts("m4_offline_checks: PASS");
    return 0;
}
