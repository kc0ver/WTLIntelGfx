// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — 命令缓冲区基础实现（骨架里唯一“能跑”的部分）。
//
// 只做 dword 追加与两条 MI 命令；genxml 打包、地址回填、状态块都在 M0 里补。

#include "nx_cmd.h"

#include <errno.h>
#include <limits.h>
#include <stdlib.h>

#define NX_MI_NOOP              0x00000000u
#define NX_MI_BATCH_BUFFER_END  0x05000000u

struct nx_cmd_buf {
    uint32_t *data;
    size_t len;
    size_t cap;
};

extern "C" nx_cmd_buf *nx_cmd_create(size_t initial_dwords)
{
    if (initial_dwords < 16)
        initial_dwords = 16;
    if (initial_dwords > SIZE_MAX / sizeof(uint32_t))
        return NULL;
    nx_cmd_buf *c = (nx_cmd_buf *)calloc(1, sizeof(*c));
    if (!c)
        return NULL;
    c->data = (uint32_t *)malloc(initial_dwords * sizeof(uint32_t));
    if (!c->data) {
        free(c);
        return NULL;
    }
    c->len = 0;
    c->cap = initial_dwords;
    return c;
}

extern "C" void nx_cmd_destroy(nx_cmd_buf *c)
{
    if (!c)
        return;
    free(c->data);
    free(c);
}

extern "C" void nx_cmd_reset(nx_cmd_buf *c)
{
    if (c)
        c->len = 0;
}

extern "C" size_t nx_cmd_len(const nx_cmd_buf *c)
{
    return c ? c->len : 0;
}

extern "C" const uint32_t *nx_cmd_data(const nx_cmd_buf *c)
{
    return c ? c->data : NULL;
}

static int nx_cmd_reserve(nx_cmd_buf *c, size_t extra)
{
    if (extra > SIZE_MAX - c->len)
        return -EOVERFLOW;
    size_t need = c->len + extra;
    if (need <= c->cap)
        return 0;
    size_t cap = c->cap;
    while (cap < need) {
        if (cap > SIZE_MAX / 2)
            return -ENOMEM;
        cap *= 2;
    }
    uint32_t *p = (uint32_t *)realloc(c->data, cap * sizeof(uint32_t));
    if (!p)
        return -ENOMEM;
    c->data = p;
    c->cap = cap;
    return 0;
}

extern "C" int nx_cmd_emit(nx_cmd_buf *c, uint32_t dword)
{
    if (!c)
        return -EINVAL;
    int ret = nx_cmd_reserve(c, 1);
    if (ret)
        return ret;
    c->data[c->len++] = dword;
    return 0;
}

extern "C" int nx_cmd_emit_array(nx_cmd_buf *c, const uint32_t *dw, size_t n)
{
    if (!c || (!dw && n))
        return -EINVAL;
    int ret = nx_cmd_reserve(c, n);
    if (ret)
        return ret;
    for (size_t i = 0; i < n; i++)
        c->data[c->len++] = dw[i];
    return 0;
}

extern "C" int nx_cmd_noop(nx_cmd_buf *c, unsigned count)
{
    if (!c)
        return -EINVAL;
    int ret = nx_cmd_reserve(c, count);
    if (ret)
        return ret;
    for (unsigned i = 0; i < count; i++)
        c->data[c->len++] = NX_MI_NOOP;
    return 0;
}

extern "C" int nx_cmd_batch_end(nx_cmd_buf *c)
{
    return nx_cmd_emit(c, NX_MI_BATCH_BUFFER_END);
}
