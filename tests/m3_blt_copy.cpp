// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — Copy/BLT 引擎（I915_EXEC_BLT / GFX125_XY_BLOCK_COPY_BLT）真机验收。

#include "nx_backend.h"
#include "nx_cmd.h"

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

namespace {

int submit_blt(nx_device *d, nx_cmd_buf *cb, nx_bo *src, nx_bo *dst, nx_bo *batch,
               uint64_t *exec_us = nullptr, uint64_t *wait_us = nullptr)
{
    char err[256] = {};
    if (nx_cmd_blt_end(cb) != 0)
        return -EIO;
    nx_bo *bos[3] = { src, dst, batch };
    uint8_t wr[3] = { 0, 1, 0 };
    nx_submit s{};
    s.ring = NX_RING_COPY;
    s.cmd = nx_cmd_data(cb);
    s.cmd_dwords = nx_cmd_len(cb);
    s.bos = bos;
    s.n_bos = 3;
    s.bo_writable = wr;
    s.exec_us = exec_us;
    s.wait_us = wait_us;
    int r = nx_submit_exec(d, &s, err, sizeof(err));
    if (r != 0)
        fprintf(stderr, "m3_blt_copy: submit failed: %s (%d)\n", err, r);
    return r;
}

uint32_t pat(uint32_t x, uint32_t y)
{
    return 0xff000000u ^ ((y * 2880u + x) * 2654435761u);
}

} // namespace

int main()
{
    char err[256] = {};
    nx_device *d = nx_device_open(nullptr, err, sizeof(err));
    if (!d) {
        fprintf(stderr, "m3_blt_copy: open failed: %s\n", err);
        return 1;
    }

    const uint32_t w = 2880, h = 1800, pitch = w * 4;
    const size_t sz_t4 = (size_t)pitch * ((h + 31u) & ~31u);
    nx_bo *lin_src = nx_bo_alloc(d, sz_t4, err, sizeof(err));
    nx_bo *lin_dst = nx_bo_alloc(d, sz_t4, err, sizeof(err));
    nx_bo *t4_a = nx_bo_alloc(d, sz_t4, err, sizeof(err));
    nx_bo *t4_b = nx_bo_alloc(d, sz_t4, err, sizeof(err));
    nx_bo *batch = nx_bo_alloc(d, 4096, err, sizeof(err));
    nx_cmd_buf *cb = nx_cmd_create(64);
    if (!lin_src || !lin_dst || !t4_a || !t4_b || !batch || !cb) {
        fprintf(stderr, "m3_blt_copy: alloc failed: %s\n", err);
        return 1;
    }

    auto *sp = static_cast<uint32_t *>(nx_bo_map_wb(lin_src));
    auto *dp = static_cast<uint32_t *>(nx_bo_map_wb(lin_dst));
    for (uint32_t y = 0; y < h; y++)
        for (uint32_t x = 0; x < w; x++)
            sp[(size_t)y * w + x] = pat(x, y);
    memset(dp, 0, sz_t4);
    memset(nx_bo_map_wb(t4_a), 0, sz_t4);
    memset(nx_bo_map_wb(t4_b), 0, sz_t4);

    auto make_surf = [&](nx_bo *bo, uint32_t tiled) {
        return nx_cmd_blt_surface{ nx_bo_gpu_addr(bo), w, h, pitch, tiled };
    };

    int fails = 0;

    // 1. LIN -> LIN full copy
    nx_cmd_reset(cb);
    nx_cmd_blt_copy_params p{};
    p.src = make_surf(lin_src, 0);
    p.dst = make_surf(lin_dst, 0);
    p.width = w; p.height = h; p.bpp = 4;
    uint64_t ex = 0, wt = 0;
    if (nx_cmd_blt_copy(cb, &p) != 0 || submit_blt(d, cb, lin_src, lin_dst, batch, &ex, &wt) != 0) {
        fails++;
    } else {
        size_t bad = 0;
        for (size_t i = 0; i < (size_t)w * h; i++)
            if (dp[i] != sp[i]) bad++;
        printf("LIN->LIN full: exec=%lluus wait=%lluus bad=%zu\n",
               (unsigned long long)ex, (unsigned long long)wt, bad);
        if (bad) fails++;
    }

    // 2. LIN -> Tile4 -> LIN round-trip
    nx_cmd_reset(cb);
    p.src = make_surf(lin_src, 0);
    p.dst = make_surf(t4_a, 1);
    if (nx_cmd_blt_copy(cb, &p) != 0 || submit_blt(d, cb, lin_src, t4_a, batch, &ex, &wt) != 0)
        fails++;
    printf("LIN->Tile4 full: exec=%lluus wait=%lluus\n",
           (unsigned long long)ex, (unsigned long long)wt);

    memset(dp, 0x55, sz_t4);
    nx_cmd_reset(cb);
    p.src = make_surf(t4_a, 1);
    p.dst = make_surf(lin_dst, 0);
    if (nx_cmd_blt_copy(cb, &p) != 0 || submit_blt(d, cb, t4_a, lin_dst, batch, &ex, &wt) != 0) {
        fails++;
    } else {
        size_t bad = 0;
        for (size_t i = 0; i < (size_t)w * h; i++)
            if (dp[i] != sp[i]) bad++;
        printf("Tile4->LIN round-trip: exec=%lluus wait=%lluus bad=%zu\n",
               (unsigned long long)ex, (unsigned long long)wt, bad);
        if (bad) fails++;
    }

    // 3. Tile4 -> Tile4 sub-rect copy -> LIN verify
    nx_cmd_reset(cb);
    nx_cmd_blt_copy_params sub{};
    sub.src = make_surf(t4_a, 1);
    sub.dst = make_surf(t4_b, 1);
    sub.src_x = 137; sub.src_y = 211;
    sub.dst_x = 503; sub.dst_y = 419;
    sub.width = 777; sub.height = 555;
    sub.bpp = 4;
    if (nx_cmd_blt_copy(cb, &sub) != 0 || submit_blt(d, cb, t4_a, t4_b, batch) != 0)
        fails++;
    memset(dp, 0, sz_t4);
    nx_cmd_reset(cb);
    p.src = make_surf(t4_b, 1);
    p.dst = make_surf(lin_dst, 0);
    if (nx_cmd_blt_copy(cb, &p) != 0 || submit_blt(d, cb, t4_b, lin_dst, batch) != 0) {
        fails++;
    } else {
        size_t bad = 0;
        for (uint32_t y = 0; y < h; y++) {
            for (uint32_t x = 0; x < w; x++) {
                uint32_t exp = 0;
                if (x >= sub.dst_x && x < sub.dst_x + sub.width &&
                    y >= sub.dst_y && y < sub.dst_y + sub.height) {
                    exp = pat(sub.src_x + (x - sub.dst_x), sub.src_y + (y - sub.dst_y));
                }
                if (dp[(size_t)y * w + x] != exp) bad++;
            }
        }
        printf("Tile4->Tile4 sub-rect (777x555): bad=%zu\n", bad);
        if (bad) fails++;
    }

    // 4. Reject out-of-bounds & unsupported bpp
    nx_cmd_blt_copy_params badp = sub;
    badp.dst_x = w - 10;
    if (nx_cmd_blt_copy(cb, &badp) >= 0) { printf("FAIL: oob accepted\n"); fails++; }
    badp = sub;
    badp.bpp = 3;
    if (nx_cmd_blt_copy(cb, &badp) >= 0) { printf("FAIL: bpp=3 accepted\n"); fails++; }

    nx_cmd_destroy(cb);
    nx_bo_free(d, batch);
    nx_bo_free(d, t4_b);
    nx_bo_free(d, t4_a);
    nx_bo_free(d, lin_dst);
    nx_bo_free(d, lin_src);
    nx_device_close(d);

    if (fails == 0) {
        printf("m3_blt_copy: PASS\n");
        return 0;
    }
    printf("m3_blt_copy: FAIL (%d)\n", fails);
    return 1;
}
