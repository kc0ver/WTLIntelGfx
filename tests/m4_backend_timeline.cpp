// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 (P2.4) — verify public nx_backend.h timeline syncobj API on 8086:7D51.

#include "nx_backend.h"

#include <stdint.h>
#include <stdio.h>
#include <string.h>

int main(void)
{
    char err[256]{};
    nx_device *d = nx_device_open(NULL, err, sizeof(err));
    if (!d) {
        fprintf(stderr, "m4_backend_timeline: nx_device_open failed: %s\n", err);
        return 1;
    }
    if (!nx_device_has_timeline(d)) {
        fprintf(stderr, "m4_backend_timeline: timeline unsupported on this backend\n");
        nx_device_close(d);
        return 1;
    }
    nx_timeline *tl = nx_timeline_create(d, 0, err, sizeof(err));
    nx_bo *target = nx_bo_alloc(d, 4096, err, sizeof(err));
    nx_bo *b1 = nx_bo_alloc(d, 4096, err, sizeof(err));
    nx_bo *b2 = nx_bo_alloc(d, 4096, err, sizeof(err));
    if (!tl || !target || !b1 || !b2) {
        fprintf(stderr, "m4_backend_timeline: alloc failed: %s\n", err);
        return 1;
    }
    volatile uint32_t *tmap = (volatile uint32_t *)nx_bo_map(target);
    if (!tmap) {
        fprintf(stderr, "m4_backend_timeline: map failed\n");
        return 1;
    }
    tmap[0] = 0xdeadbeefu;
    const uint64_t tva = nx_bo_gpu_addr(target);
    const uint32_t cmd1[6] = {
        0x10000002u, (uint32_t)tva, (uint32_t)(tva >> 32), 0xaaaa0001u, 0x05000000u, 0u
    };
    const uint32_t cmd2[6] = {
        0x10000002u, (uint32_t)tva, (uint32_t)(tva >> 32), 0xbbbb0002u, 0x05000000u, 0u
    };
    nx_bo *bos1[2] = { target, b1 };
    nx_bo *bos2[2] = { target, b2 };
    uint8_t wr[2] = { 1, 0 };

    nx_submit s1{};
    s1.cmd = cmd1; s1.cmd_dwords = 6; s1.bos = bos1; s1.n_bos = 2; s1.bo_writable = wr;
    s1.ring = NX_RING_RENDER;
    s1.signal_timeline = tl; s1.signal_value = 1;

    nx_submit s2{};
    s2.cmd = cmd2; s2.cmd_dwords = 6; s2.bos = bos2; s2.n_bos = 2; s2.bo_writable = wr;
    s2.ring = NX_RING_COPY;
    s2.wait_timeline = tl; s2.wait_value = 1;
    s2.signal_timeline = tl; s2.signal_value = 2;

    uint32_t h1 = 0, h2 = 0;
    uint64_t wait_us = 0, qval = 0;
    int r = nx_submit_async(d, &s1, &h1, err, sizeof(err));
    if (r == 0) r = nx_submit_async(d, &s2, &h2, err, sizeof(err));
    if (r == 0) r = nx_timeline_wait(d, tl, 2, 2000000000ull, &wait_us, err, sizeof(err));
    if (r == 0) r = nx_timeline_query(d, tl, &qval, err, sizeof(err));
    __sync_synchronize();
    const uint32_t got = tmap[0];

    nx_bo_free(d, b2);
    nx_bo_free(d, b1);
    nx_bo_free(d, target);
    nx_timeline_destroy(d, tl);
    nx_device_close(d);

    if (r != 0 || got != 0xbbbb0002u || qval != 2) {
        fprintf(stderr, "m4_backend_timeline: FAIL r=%d got=0x%08x q=%llu err=%s\n",
                r, got, (unsigned long long)qval, err);
        return 1;
    }
    printf("m4_backend_timeline: PASS (RENDER->BLT wait=%lluus q=%llu readback=0x%08x)\n",
           (unsigned long long)wait_us, (unsigned long long)qval, got);
    return 0;
}
