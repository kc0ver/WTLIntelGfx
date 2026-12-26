// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXTexture：自有 linear BO 或直接导入 IOSurface 的页（GEM_USERPTR）。

#import "NXMetal.h"

#include "nx_backend.h"

#include <IOSurface/IOSurface.h>
#include <atomic>
#include <emmintrin.h>
#include <errno.h>
#include <os/lock.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

namespace {

void nx_texture_log(const char *fmt, ...)
{
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    nx_log_msg("%s", buf);
    nx_oslog_msg("%s", buf);
}

struct NxFormatInfo {
    MTLPixelFormat fmt;
    uint32_t cmd;
    uint32_t bpp;
    bool renderable;
};

const NxFormatInfo *nx_texture_format_info(MTLPixelFormat fmt)
{
    static const NxFormatInfo table[] = {
        { MTLPixelFormatBGRA8Unorm,     NX_CMD_RT_BGRA8,        4, true },
        { MTLPixelFormatRGBA8Unorm,     NX_CMD_RT_RGBA8,        4, true },
        { MTLPixelFormatBGR10A2Unorm,   NX_CMD_RT_BGR10A2,      4, true },
        { MTLPixelFormatRGB10A2Unorm,   NX_CMD_FMT_RGB10A2,     4, true },
        { MTLPixelFormatR32Float,       NX_CMD_TEX_R32F,        4, true },
        { MTLPixelFormatBGRA8Unorm_sRGB, NX_CMD_FMT_BGRA8_SRGB, 4, true },
        { MTLPixelFormatRGBA8Unorm_sRGB, NX_CMD_FMT_RGBA8_SRGB, 4, true },
        { MTLPixelFormatR8Unorm,        NX_CMD_FMT_R8_UNORM,    1, true },
        { MTLPixelFormatR8Uint,         NX_CMD_FMT_R8_UINT,     1, false },
        { MTLPixelFormatR8Sint,         NX_CMD_FMT_R8_SINT,     1, false },
        { MTLPixelFormatRG8Unorm,       NX_CMD_FMT_RG8_UNORM,   2, true },
        { MTLPixelFormatRG8Uint,        NX_CMD_FMT_RG8_UINT,    2, false },
        { MTLPixelFormatR16Unorm,       NX_CMD_FMT_R16_UNORM,   2, true },
        { MTLPixelFormatR16Float,       NX_CMD_FMT_R16_FLOAT,   2, true },
        { MTLPixelFormatR16Uint,        NX_CMD_FMT_R16_UINT,    2, false },
        { MTLPixelFormatRG16Unorm,      NX_CMD_FMT_RG16_UNORM,  4, true },
        { MTLPixelFormatRG16Float,      NX_CMD_FMT_RG16_FLOAT,  4, true },
        { MTLPixelFormatRG16Uint,       NX_CMD_FMT_RG16_UINT,   4, true },
        { MTLPixelFormatRGBA16Float,    NX_CMD_FMT_RGBA16_FLOAT, 8, true },
        { MTLPixelFormatRGBA16Uint,     NX_CMD_FMT_RGBA16_UINT, 8, false },
        { MTLPixelFormatRGBA8Uint,      NX_CMD_FMT_RGBA8_UINT,  4, false },
        { MTLPixelFormatR32Uint,        NX_CMD_FMT_R32_UINT,    4, false },
        { MTLPixelFormatRG32Float,      NX_CMD_FMT_RG32_FLOAT,  8, true },
        { MTLPixelFormatRGBA32Float,    NX_CMD_FMT_RGBA32_FLOAT, 16, true },
        { MTLPixelFormatA8Unorm,        NX_CMD_FMT_A8_UNORM,    1, false },
        { MTLPixelFormatRGBA16Unorm,    NX_CMD_FMT_RGBA16_UNORM, 8, true },
    };
    for (const NxFormatInfo &info : table) {
        if (info.fmt == fmt)
            return &info;
    }
    return nullptr;
}

bool nx_texture_color_format(MTLPixelFormat fmt)
{
    return nx_texture_format_info(fmt) != nullptr;
}

bool nx_texture_depth_format(MTLPixelFormat fmt)
{
    return fmt == MTLPixelFormatDepth32Float || fmt == MTLPixelFormatDepth16Unorm ||
           fmt == MTLPixelFormatStencil8 || fmt == MTLPixelFormatDepth32Float_Stencil8 ||
           fmt == MTLPixelFormatDepth24Unorm_Stencil8;
}

uint32_t nx_texture_cmd_depth_format(MTLPixelFormat fmt)
{
    switch (fmt) {
    case MTLPixelFormatDepth32Float: return NX_CMD_DS_DEPTH32_FLOAT;
    case MTLPixelFormatDepth16Unorm: return NX_CMD_DS_DEPTH16_UNORM;
    case MTLPixelFormatStencil8: return NX_CMD_DS_STENCIL8;
    case MTLPixelFormatDepth32Float_Stencil8: return NX_CMD_DS_DEPTH32_FLOAT_STENCIL8;
    case MTLPixelFormatDepth24Unorm_Stencil8: return NX_CMD_DS_DEPTH24_UNORM_STENCIL8;
    default: return 0;
    }
}

bool nx_texture_desc_ok(MTLTextureDescriptor *desc)
{
    if (!desc)
        return false;
    if (desc.textureType == MTLTextureType1DArray) {
        /* CoreDisplay 的 LUT：1D array R32Float。 */
        if (desc.pixelFormat != MTLPixelFormatR32Float)
            return false;
        if (desc.width == 0 || desc.height != 1 || desc.depth > 1)
            return false;
        if (desc.sampleCount > 1 || desc.mipmapLevelCount > 1 || desc.arrayLength == 0)
            return false;
        if (desc.usage & MTLTextureUsageRenderTarget)
            return false;
        return true;
    }
    if (desc.textureType == MTLTextureType3D)
        return nx_texture_color_format(desc.pixelFormat) &&
               desc.width > 0 && desc.width <= 2048 &&
               desc.height > 0 && desc.height <= 2048 &&
               desc.depth > 0 && desc.depth <= 2048 &&
               desc.sampleCount == 1 && desc.mipmapLevelCount == 1 && desc.arrayLength == 1 &&
               !(desc.usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite));
    if (desc.textureType != MTLTextureType2D)
        return false;
    if (!(nx_texture_color_format(desc.pixelFormat) ||
          nx_texture_depth_format(desc.pixelFormat)))
        return false;
    if (desc.width == 0 || desc.height == 0)
        return false;
    if (desc.sampleCount > 1 || desc.arrayLength > 1)
        return false;
    if (desc.depth > 1)
        return false;
    const NSUInteger levels = desc.mipmapLevelCount ? desc.mipmapLevelCount : 1;
    if (levels > NX_MAX_TEXTURE_MIP_LEVELS)
        return false;
    if (nx_texture_depth_format(desc.pixelFormat)) {
        if (levels > 1)
            return false;
        if ((desc.usage & ~(MTLTextureUsageRenderTarget)) != 0)
            return false;
    } else {
        NSUInteger maxLevels = 1;
        for (NSUInteger w = desc.width, h = desc.height; w > 1 || h > 1; maxLevels++) {
            w = w > 1 ? w / 2 : 1;
            h = h > 1 ? h / 2 : 1;
        }
        if (levels > maxLevels)
            return false;
    }
    return true;
}

static bool nx_swizzle_is_default(MTLTextureSwizzleChannels s)
{
    return s.red == MTLTextureSwizzleRed &&
           s.green == MTLTextureSwizzleGreen &&
           s.blue == MTLTextureSwizzleBlue &&
           s.alpha == MTLTextureSwizzleAlpha;
}

static MTLTextureSwizzle nx_swizzle_compose_ch(MTLTextureSwizzle parent[4], MTLTextureSwizzle ch)
{
    switch (ch) {
    case MTLTextureSwizzleZero: return MTLTextureSwizzleZero;
    case MTLTextureSwizzleOne: return MTLTextureSwizzleOne;
    case MTLTextureSwizzleRed: return parent[0];
    case MTLTextureSwizzleGreen: return parent[1];
    case MTLTextureSwizzleBlue: return parent[2];
    case MTLTextureSwizzleAlpha: return parent[3];
    default: return ch;
    }
}

static MTLTextureSwizzleChannels nx_swizzle_compose(MTLTextureSwizzleChannels base,
                                                    MTLTextureSwizzleChannels over)
{
    MTLTextureSwizzle p[4] = { base.red, base.green, base.blue, base.alpha };
    return MTLTextureSwizzleChannelsMake(nx_swizzle_compose_ch(p, over.red),
                                         nx_swizzle_compose_ch(p, over.green),
                                         nx_swizzle_compose_ch(p, over.blue),
                                         nx_swizzle_compose_ch(p, over.alpha));
}

static void nx_log_custom_swizzle(MTLPixelFormat fmt, NSUInteger w, NSUInteger h,
                                  MTLTextureSwizzleChannels s, const char *tag)
{
    static uint64_t s_seen[16];
    static unsigned s_n = 0;
    const uint64_t key = ((uint64_t)(fmt & 0xffff) << 24) |
                         ((uint64_t)(s.red & 7) << 12) |
                         ((uint64_t)(s.green & 7) << 9) |
                         ((uint64_t)(s.blue & 7) << 6) |
                         ((uint64_t)(s.alpha & 7) << 3);
    for (unsigned i = 0; i < s_n; i++)
        if (s_seen[i] == key) return;
    if (s_n < 16) {
        s_seen[s_n++] = key;
        nx_oslog_msg("tex-swizzle(%s): %lux%lu fmt=%lu swz=%u,%u,%u,%u",
                     tag, (unsigned long)w, (unsigned long)h, (unsigned long)fmt,
                     (unsigned)s.red, (unsigned)s.green, (unsigned)s.blue, (unsigned)s.alpha);
    }
}

void nx_texture_common_init(NXTexture *t, NXDevice *dev, MTLTextureDescriptor *desc,
                            NSUInteger width, NSUInteger height, NSUInteger bpr,
                            void *cpu, nx_bo *bo)
{
    t->_device = dev;
    t->_bo = bo;
    t->_cpu = cpu;
    t->_width = width;
    t->_height = height;
    t->_depth = desc.textureType == MTLTextureType3D ? desc.depth : 1;
    t->_arrayLength = desc.arrayLength ? desc.arrayLength : 1;
    t->_bytesPerRow = bpr;
    t->_bpp = nx_mtl_format_bpp(desc.pixelFormat) ? nx_mtl_format_bpp(desc.pixelFormat) : 4;
    t->_allocSize = nx_bo_size(bo);
    t->_pixelFormat = desc.pixelFormat;
    t->_usage = desc.usage;
    t->_storageMode = desc.storageMode;
    t->_textureType = desc.textureType;
    t->_swizzle = desc.swizzle;
    t->_hasCustomSwizzle = !nx_swizzle_is_default(t->_swizzle);
    if (t->_hasCustomSwizzle)
        nx_log_custom_swizzle(desc.pixelFormat, width, height, t->_swizzle, "desc");
    t->_label = nil;
}

} // namespace

uint32_t nx_mtl_cmd_format(MTLPixelFormat fmt)
{
    const NxFormatInfo *info = nx_texture_format_info(fmt);
    return info ? info->cmd : 0;
}

uint32_t nx_mtl_format_bpp(MTLPixelFormat fmt)
{
    const NxFormatInfo *info = nx_texture_format_info(fmt);
    return info ? info->bpp : 0;
}

BOOL nx_mtl_format_supported(MTLPixelFormat fmt)
{
    return nx_texture_format_info(fmt) != nullptr;
}

BOOL nx_mtl_format_renderable(MTLPixelFormat fmt)
{
    const NxFormatInfo *info = nx_texture_format_info(fmt);
    return info && info->renderable;
}

static bool nx_rt_surfpin_enabled(void)
{
    static int is_ws = -1;
    if (is_ws < 0) {
        const char *me = getprogname();
        is_ws = (me && strcmp(me, "WindowServer") == 0) ? 1 : 0;
    }
    if (!is_ws)
        return false;
    static std::atomic<uint64_t> last_chk{0};
    static std::atomic<int> enabled{1};
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t prev = last_chk.load(std::memory_order_relaxed);
    if (now - prev > 1000000000ull &&
        last_chk.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
        enabled.store(access("/Library/XeGfx/nosurfpin", F_OK) != 0 ? 1 : 0, std::memory_order_relaxed);
    }
    return enabled.load(std::memory_order_relaxed) != 0;
}

static bool nx_shm_stage_enabled(void)
{
    static int is_ws = -1;
    if (is_ws < 0) {
        const char *me = getprogname();
        is_ws = (me && strcmp(me, "WindowServer") == 0) ? 1 : 0;
    }
    if (!is_ws)
        return false;
    static std::atomic<uint64_t> last_chk{0};
    static std::atomic<int> enabled{1};
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t prev = last_chk.load(std::memory_order_relaxed);
    if (now - prev > 1000000000ull &&
        last_chk.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
        enabled.store(access("/Library/XeGfx/noshmstage", F_OK) != 0 ? 1 : 0, std::memory_order_relaxed);
    }
    return enabled.load(std::memory_order_relaxed) != 0;
}

static bool nx_shm_seed_enabled(void)
{
    static std::atomic<uint64_t> last_chk{0};
    static std::atomic<int> enabled{1};
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t prev = last_chk.load(std::memory_order_relaxed);
    if (now - prev > 1000000000ull &&
        last_chk.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
        enabled.store(access("/Library/XeGfx/noshmseed", F_OK) != 0 ? 1 : 0, std::memory_order_relaxed);
    }
    return enabled.load(std::memory_order_relaxed) != 0;
}

static bool nx_vram_tag_enabled(void)
{
    static std::atomic<uint64_t> last_chk{0};
    static std::atomic<int> enabled{1};
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t prev = last_chk.load(std::memory_order_relaxed);
    if (now - prev > 1000000000ull &&
        last_chk.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
        enabled.store(access("/Library/XeGfx/novramtag", F_OK) != 0 ? 1 : 0, std::memory_order_relaxed);
    }
    return enabled.load(std::memory_order_relaxed) != 0;
}

static void nx_stream_copy_wc(void *dst, const void *src, size_t n)
{
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    const uintptr_t mis = (uintptr_t)d & 15u;
    if (mis) {
        const size_t head = 16u - mis;
        const size_t take = n < head ? n : head;
        memcpy(d, s, take);
        d += take;
        s += take;
        n -= take;
    }
    size_t i = 0;
    for (; i + 64 <= n; i += 64) {
        __m128i v0 = _mm_loadu_si128((const __m128i *)(s + i));
        __m128i v1 = _mm_loadu_si128((const __m128i *)(s + i + 16));
        __m128i v2 = _mm_loadu_si128((const __m128i *)(s + i + 32));
        __m128i v3 = _mm_loadu_si128((const __m128i *)(s + i + 48));
        _mm_stream_si128((__m128i *)(d + i), v0);
        _mm_stream_si128((__m128i *)(d + i + 16), v1);
        _mm_stream_si128((__m128i *)(d + i + 32), v2);
        _mm_stream_si128((__m128i *)(d + i + 48), v3);
    }
    for (; i + 16 <= n; i += 16) {
        _mm_stream_si128((__m128i *)(d + i), _mm_loadu_si128((const __m128i *)(s + i)));
    }
    _mm_sfence();
    if (i < n)
        memcpy(d + i, s + i, n - i);
}

static bool nx_shm_bypass_allowed(void)
{
    static std::atomic<uint64_t> s_last_chk{0};
    static std::atomic<int> s_on{0};
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t prev = s_last_chk.load(std::memory_order_relaxed);
    if (now - prev > 1000000000ull &&
        s_last_chk.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
        /* m3-fix60: 默认禁止 shm-bypass -> GEM_USERPTR（防止 4-6ms recopy 触发
         * 每帧 +3.6-5.9ms EXECBUFFER2 与 pmap_recycle_page/zone_require panic）。 */
        s_on.store(access("/Library/XeGfx/allowshmbypass", F_OK) == 0 ? 1 : 0,
                   std::memory_order_relaxed);
    }
    return s_on.load(std::memory_order_relaxed) != 0;
}

static bool nx_shm_sid_bypassed(NXDevice *dev, uint32_t sid, uint32_t w, uint32_t h,
                                size_t bpr, uint32_t fmt)
{
    if (!nx_shm_bypass_allowed())
        return false;
    bool bypassed = false;
    os_unfair_lock_lock(&dev->_shmSurfCacheLock);
    for (int k = 0; k < 128; k++) {
        if (dev->_shmSlowSids[k] == sid) {
            if (dev->_shmSlowW[k] == w && dev->_shmSlowH[k] == h &&
                dev->_shmSlowBpr[k] == bpr && dev->_shmSlowFmt[k] == fmt) {
                if (dev->_shmSlowStrikes[k] >= 2) {
                    dev->_shmBypassHits++;
                    bypassed = true;
                }
            } else {
                /* IOSurfaceID 被不同尺寸/格式复用时清除旧 bypass 记录。 */
                dev->_shmSlowSids[k] = 0;
                dev->_shmSlowStrikes[k] = 0;
            }
            break;
        }
    }
    os_unfair_lock_unlock(&dev->_shmSurfCacheLock);
    return bypassed;
}

static void nx_shm_note_copy_time(NXDevice *dev, uint32_t sid, uint32_t w, uint32_t h,
                                  size_t bytes, size_t bpr, uint32_t fmt,
                                  uintptr_t srcAlign, uintptr_t dstAlign,
                                  bool usedMemcpy, uint64_t lockUs, uint64_t cpUs, uint64_t ulUs,
                                  bool isRecopy)
{
    const uint64_t totalUs = lockUs + cpUs + ulUs;
    if (totalUs < 4000ull)
        return;
    if (!nx_shm_bypass_allowed()) {
        static std::atomic<uint64_t> s_slow_n{0};
        const uint64_t n = s_slow_n.fetch_add(1, std::memory_order_relaxed);
        if (isRecopy && (n < 8 || (n % 200) == 0)) {
            nx_oslog_msg("shm-slow(kept): sid=%u %ux%u %.1fMB bpr=%zu sa=%lu da=%lu fn=%s lock=%lluus cp=%lluus ul=%lluus n=%llu",
                         sid, w, h, (double)bytes / 1048576.0, bpr,
                         (unsigned long)srcAlign, (unsigned long)dstAlign,
                         usedMemcpy ? "memcpy" : "sse2_nt",
                         (unsigned long long)lockUs, (unsigned long long)cpUs, (unsigned long long)ulUs,
                         (unsigned long long)n);
        }
        return;
    }
    bool tripped = false;
    os_unfair_lock_lock(&dev->_shmSurfCacheLock);
    int idx = -1;
    for (int k = 0; k < 128; k++) {
        if (dev->_shmSlowSids[k] == sid) { idx = k; break; }
    }
    if (idx < 0) {
        idx = (int)(dev->_shmSlowNext++ & 127u);
        dev->_shmSlowSids[idx] = sid;
        dev->_shmSlowW[idx] = w;
        dev->_shmSlowH[idx] = h;
        dev->_shmSlowBpr[idx] = bpr;
        dev->_shmSlowFmt[idx] = fmt;
        dev->_shmSlowStrikes[idx] = 0;
    } else if (dev->_shmSlowW[idx] != w || dev->_shmSlowH[idx] != h ||
               dev->_shmSlowBpr[idx] != bpr || dev->_shmSlowFmt[idx] != fmt) {
        dev->_shmSlowW[idx] = w;
        dev->_shmSlowH[idx] = h;
        dev->_shmSlowBpr[idx] = bpr;
        dev->_shmSlowFmt[idx] = fmt;
        dev->_shmSlowStrikes[idx] = 0;
    }
    if (isRecopy) {
        /* seed 变化后重拷仍 >= 4 ms（动态大窗口）：1 次即旁路到 USERPTR，避免连续卡顿；
         * 首次 miss 仅记 1 而不旁路，让静止的 4–24 MiB Retina 窗口保留在 shm 缓存里走 seed skip。 */
        if (dev->_shmSlowStrikes[idx] < 2) {
            dev->_shmSlowStrikes[idx] = 2;
            tripped = true;
        }
    } else if (dev->_shmSlowStrikes[idx] == 0) {
        dev->_shmSlowStrikes[idx] = 1;
    }
    os_unfair_lock_unlock(&dev->_shmSurfCacheLock);
    if (tripped) {
        nx_oslog_msg("shm-bypass: sid=%u %ux%u %.1fMB bpr=%zu sa=%lu da=%lu fn=%s lock=%lluus cp=%lluus ul=%lluus -> USERPTR",
                     sid, w, h, (double)bytes / 1048576.0, bpr,
                     (unsigned long)srcAlign, (unsigned long)dstAlign,
                     usedMemcpy ? "memcpy" : "sse2_nt",
                     (unsigned long long)lockUs, (unsigned long long)cpUs, (unsigned long long)ulUs);
    }
}

static nx_bo *nx_shm_alloc_bo(NXDevice *dev, size_t size, bool *reused, char *err, size_t errlen)
{
    const size_t need = (size + 4095u) & ~(size_t)4095u;
    nx_bo *found = NULL;
    os_unfair_lock_lock(&dev->_shmSurfCacheLock);
    for (size_t i = 0; i < dev->_shmFreeCount; i++) {
        nx_bo *cand = dev->_shmFreeBOs[i];
        const size_t csz = cand ? nx_bo_size(cand) : 0;
        if (cand && csz >= need && csz <= need + (need >> 2) + (256u << 10)) {
            found = cand;
            dev->_shmFreeBytes -= csz;
            dev->_shmFreeCount--;
            dev->_shmFreeBOs[i] = dev->_shmFreeBOs[dev->_shmFreeCount];
            dev->_shmFreeBOs[dev->_shmFreeCount] = NULL;
            dev->_shmFreeReuses++;
            break;
        }
    }
    os_unfair_lock_unlock(&dev->_shmSurfCacheLock);
    if (found) {
        if (reused) *reused = true;
        return found;
    }
    if (reused) *reused = false;
    return nx_bo_alloc(dev->_dev, need, err, errlen);
}

@implementation NXSurfaceBO
- (void)dealloc
{
    nx_bo *raw = _bo;
    NXDevice *dev = _device;
    const BOOL isShmem = _isShmem;
    const BOOL isFlink = _isFlink;
    IOSurfaceRef surf = _surface;
    _bo = NULL;
    _surface = NULL;

    if (raw && dev && dev->_dev) {
        if ((isShmem || isFlink) && dev->_waitQueue) {
            /* 延后到串行 _waitQueue 再回收或释放：保证此前提交并引用该 BO 的 GPU 批已 GEM_WAIT 完成。 */
            dispatch_async(dev->_waitQueue, ^{
                bool recycled = false;
                if (isShmem && dev->_shmSurfCache != nil) {
                    const size_t bsz = nx_bo_size(raw);
                    os_unfair_lock_lock(&dev->_shmSurfCacheLock);
                    if (dev->_shmSurfCache != nil &&
                        dev->_shmFreeCount < NX_SHM_FREE_MAX &&
                        dev->_shmFreeBytes + bsz <= (384u << 20)) {
                        dev->_shmFreeBOs[dev->_shmFreeCount++] = raw;
                        dev->_shmFreeBytes += bsz;
                        recycled = true;
                    }
                    os_unfair_lock_unlock(&dev->_shmSurfCacheLock);
                }
                if (!recycled)
                    nx_bo_free(dev->_dev, raw);
            });
        } else {
            nx_bo_free(dev->_dev, raw);
        }
    }
    if (surf)
        CFRelease(surf);
}
@end

@implementation NXTexture

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLTexture), sel) ||
        nx_install_protocol_stub(self, @protocol(MTLResource), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (instancetype)initWithDevice:(NXDevice *)dev
                    descriptor:(MTLTextureDescriptor *)desc
{
    return [self initWithDevice:dev descriptor:desc zeroFill:YES];
}

- (instancetype)initWithDevice:(NXDevice *)dev
                    descriptor:(MTLTextureDescriptor *)desc
                      zeroFill:(BOOL)zeroFill
{
    if (!dev || !dev->_dev || !nx_texture_desc_ok(desc))
        return nil;
    self = [super init];
    if (!self)
        return nil;

    const NSUInteger width = desc.width;
    const NSUInteger height = desc.height;
    char err[256] = {};
    if (nx_texture_depth_format(desc.pixelFormat)) {
        const uint32_t dfmt = nx_texture_cmd_depth_format(desc.pixelFormat);
        size_t depth_size = 0, stencil_size = 0;
        if (!dfmt || nx_cmd_depth_surface_size(dev->_devinfo.pci_device, dfmt,
                                               (uint32_t)width, (uint32_t)height,
                                               &depth_size, &stencil_size) != 0) {
            nx_log_msg("depth texture %lux%lu format %lu: surface size query failed",
                       (unsigned long)width, (unsigned long)height,
                       (unsigned long)desc.pixelFormat);
            return nil;
        }
        nx_bo *depth_bo = NULL;
        nx_bo *stencil_bo = NULL;
        if (depth_size) {
            depth_bo = nx_bo_alloc(dev->_dev, depth_size, err, sizeof(err));
            if (!depth_bo) {
                nx_log_msg("depth texture alloc %lux%lu failed: %s", (unsigned long)width,
                           (unsigned long)height, err);
                return nil;
            }
            void *map = nx_bo_map(depth_bo);
            if (!map) {
                nx_bo_free(dev->_dev, depth_bo);
                nx_log_msg("depth texture map %lux%lu failed", (unsigned long)width,
                           (unsigned long)height);
                return nil;
            }
            memset(map, 0, nx_bo_size(depth_bo));
        }
        if (stencil_size) {
            stencil_bo = nx_bo_alloc(dev->_dev, stencil_size, err, sizeof(err));
            if (!stencil_bo) {
                if (depth_bo)
                    nx_bo_free(dev->_dev, depth_bo);
                nx_log_msg("stencil texture alloc %lux%lu failed: %s", (unsigned long)width,
                           (unsigned long)height, err);
                return nil;
            }
            void *map = nx_bo_map(stencil_bo);
            if (!map) {
                nx_bo_free(dev->_dev, stencil_bo);
                if (depth_bo)
                    nx_bo_free(dev->_dev, depth_bo);
                nx_log_msg("stencil texture map %lux%lu failed", (unsigned long)width,
                           (unsigned long)height);
                return nil;
            }
            memset(map, 0, nx_bo_size(stencil_bo));
        }
        _stencil_bo = stencil_bo;
        nx_texture_common_init(self, dev, desc, width, height, 0, NULL, depth_bo);
        if (!depth_bo)
            self->_allocSize = nx_bo_size(stencil_bo);
        _mipmapLevels = 1;
        _levels[0] = {0, (uint32_t)width, (uint32_t)height, 0};
        return self;
    }

    const bool is_1d_array = desc.textureType == MTLTextureType1DArray;
    const NSUInteger bpp = nx_mtl_format_bpp(desc.pixelFormat);
    if (!bpp)
        return nil;
    const NSUInteger levels = desc.mipmapLevelCount ? desc.mipmapLevelCount : 1;
    NSUInteger bpr = 0;
    NSUInteger need = 0;
    BOOL tiled = NO;
    if (desc.textureType == MTLTextureType3D) {
        uint32_t pitch = 0;
        if (nx_cmd_volume_layout(dev->_devinfo.pci_device, nx_mtl_cmd_format(desc.pixelFormat),
                                 (uint32_t)width, (uint32_t)height, (uint32_t)desc.depth,
                                 &need, &pitch, &_volumeSlicePitch) != 0)
            return nil;
        bpr = pitch;
    } else if (levels > 1) {
        /* mip 链布局由 xe-cmd 按 ISL 的 linear surface 布局计算（各级偏移/行距），
         * 与采样 surface state 使用同一份布局。 */
        size_t total = 0;
        if (nx_cmd_texture_layout(dev->_devinfo.pci_device, nx_mtl_cmd_format(desc.pixelFormat),
                                  (uint32_t)width, (uint32_t)height, (uint32_t)levels,
                                  &total, _levels, NX_MAX_TEXTURE_MIP_LEVELS) != 0 ||
            total == 0)
            return nil;
        bpr = _levels[0].pitch;
        need = total;
    } else {
        static const bool s_tile4 = []() {
            const char *v = getenv("NX_TILE4");
            return !(v && v[0] == '0');
        }();
        const bool want_tile4 = s_tile4 &&
            desc.textureType == MTLTextureType2D &&
            desc.arrayLength <= 1 &&
            desc.storageMode == MTLStorageModePrivate &&
            !(desc.usage & MTLTextureUsageShaderWrite) &&
            nx_mtl_format_renderable(desc.pixelFormat) &&
            desc.pixelFormat != MTLPixelFormatRG16Uint;
        if (want_tile4) {
            uint32_t pitch = 0;
            size_t total = 0;
            if (nx_cmd_tile4_layout(dev->_devinfo.pci_device, nx_mtl_cmd_format(desc.pixelFormat),
                                    (uint32_t)width, (uint32_t)height, &total, &pitch) == 0 &&
                total > 0) {
                bpr = pitch;
                need = total;
                tiled = YES;
            }
        }
        if (!tiled) {
            /* 1D linear surface 的 ISL row pitch 为 128B 对齐，切片连续存放。 */
            bpr = is_1d_array ? ((width * bpp + 127) & ~(NSUInteger)127)
                              : ((width * bpp + 63) & ~(NSUInteger)63);
            if (__builtin_mul_overflow(bpr, is_1d_array ? (NSUInteger)desc.arrayLength : height, &need) ||
                need == 0)
                return nil;
        }
    }

    nx_bo *bo = nx_bo_alloc(dev->_dev, need, err, sizeof(err));
    if (!bo) {
        nx_log_msg("texture alloc %lux%lu failed: %s", (unsigned long)width,
                   (unsigned long)height, err);
        return nil;
    }
    void *map = nx_bo_map(bo);
    if (!map) {
        nx_bo_free(dev->_dev, bo);
        nx_log_msg("texture map %lux%lu failed", (unsigned long)width,
                   (unsigned long)height);
        return nil;
    }
    if (zeroFill)
        memset(map, 0, nx_bo_size(bo));
    nx_texture_common_init(self, dev, desc, width, height, bpr, map, bo);
    _tiled = tiled;
    _mipmapLevels = levels;
    if (levels == 1)
        _levels[0] = {0, (uint32_t)width, (uint32_t)height, (uint32_t)bpr};
    if (width * height >= 262144) {
        static uint64_t s_seen[24];
        static unsigned s_nseen = 0;
        const uint64_t key = ((uint64_t)desc.storageMode << 48) |
                             ((uint64_t)(desc.usage & 0xff) << 40) |
                             ((uint64_t)(desc.pixelFormat & 0xffff) << 24) |
                             ((uint64_t)(levels & 0xff) << 16) |
                             ((uint64_t)(tiled ? 1u : 0u));
        bool found = false;
        for (unsigned i = 0; i < s_nseen; i++)
            if (s_seen[i] == key) { found = true; break; }
        if (!found && s_nseen < 24) {
            s_seen[s_nseen++] = key;
            nx_oslog_msg("tex-stat: %lux%lu fmt=%lu storage=%lu usage=0x%lx mip=%lu tiled=%d",
                         (unsigned long)width, (unsigned long)height,
                         (unsigned long)desc.pixelFormat, (unsigned long)desc.storageMode,
                         (unsigned long)desc.usage, (unsigned long)levels, (int)tiled);
        }
    }
    return self;
}

- (instancetype)initWithBuffer:(NXBuffer *)buffer
                    descriptor:(MTLTextureDescriptor *)desc
                        offset:(NSUInteger)offset
                   bytesPerRow:(NSUInteger)bytesPerRow
                 bytesPerImage:(NSUInteger)bytesPerImage
{
    if (!buffer || !buffer->_bo || !nx_texture_desc_ok(desc) ||
        desc.textureType != MTLTextureType2D || desc.mipmapLevelCount != 1 ||
        !nx_texture_color_format(desc.pixelFormat))
        return nil;
    const NSUInteger bpp = nx_mtl_format_bpp(desc.pixelFormat);
    NSUInteger rowBytes, lastRow, imageBytes;
    /* 2D 纹理忽略 bytesPerImage；CA 会传“最后一行结束”的紧凑值（小于 bpr*height）。
     * 只需确认 offset + (height-1)*bpr + width*bpp 落在 buffer 内。 */
    (void)bytesPerImage;
    /* Intel Xe-LPG linear 表面（非 display）ISL 只要求 row_pitch 按元素大小对齐（采样纹理为 1B）；
     * 这里放宽至 32B（仍为所有受支持像素格式 bpp 的整数倍），由 isl_surf_init_s 做最终硬件校验。 */
    if (!bpp || desc.width > UINT32_MAX || desc.height > UINT32_MAX ||
        bytesPerRow > UINT32_MAX || offset % 64 || bytesPerRow % 32 ||
        __builtin_mul_overflow(desc.width, bpp, &rowBytes) || bytesPerRow < rowBytes ||
        __builtin_mul_overflow(desc.height - 1, bytesPerRow, &lastRow) ||
        __builtin_add_overflow(lastRow, rowBytes, &imageBytes) ||
        offset > buffer->_length || imageBytes > buffer->_length - offset)
        return nil;
    void *map = buffer.contents;
    if (!map)
        return nil;
    self = [super init];
    if (!self)
        return nil;
    _buffer = buffer;
    _bufferOffset = offset;
    nx_texture_common_init(self, buffer->_device, desc, desc.width, desc.height,
                           bytesPerRow, (uint8_t *)map + offset, buffer->_bo);
    _storageMode = buffer.storageMode;
    _allocSize = imageBytes;
    _mipmapLevels = 1;
    _levels[0] = {0, (uint32_t)_width, (uint32_t)_height, (uint32_t)bytesPerRow};
    return self;
}

- (instancetype)initWithDevice:(NXDevice *)dev
                    descriptor:(MTLTextureDescriptor *)desc
                     iosurface:(IOSurfaceRef)surface
                         plane:(NSUInteger)plane
{
    if (!dev || !dev->_dev) {
        nx_texture_log("iosurface texture: no backend device");
        return nil;
    }
    if (!surface) {
        nx_texture_log("iosurface texture: nil surface");
        return nil;
    }
    if (!nx_texture_desc_ok(desc)) {
        nx_texture_log("iosurface texture: descriptor rejected (type=%lu fmt=%lu %lux%lu depth=%lu levels=%lu samples=%lu array=%lu usage=0x%lx storage=%lu)",
                       (unsigned long)(desc ? desc.textureType : 0),
                       (unsigned long)(desc ? desc.pixelFormat : 0),
                       (unsigned long)(desc ? desc.width : 0),
                       (unsigned long)(desc ? desc.height : 0),
                       (unsigned long)(desc ? desc.depth : 0),
                       (unsigned long)(desc ? desc.mipmapLevelCount : 0),
                       (unsigned long)(desc ? desc.sampleCount : 0),
                       (unsigned long)(desc ? desc.arrayLength : 0),
                       (unsigned long)(desc ? desc.usage : 0),
                       (unsigned long)(desc ? desc.storageMode : 0));
        return nil;
    }
    if (nx_texture_depth_format(desc.pixelFormat) ||
        desc.textureType != MTLTextureType2D) {
        nx_texture_log("iosurface texture: unsupported depth/type (fmt=%lu plane=%lu type=%lu)",
                       (unsigned long)desc.pixelFormat, (unsigned long)plane,
                       (unsigned long)desc.textureType);
        return nil;
    }

    const size_t sw = IOSurfaceGetWidthOfPlane(surface, plane);
    const size_t sh = IOSurfaceGetHeightOfPlane(surface, plane);
    const size_t bpr = IOSurfaceGetBytesPerRowOfPlane(surface, plane);
    void *base = IOSurfaceGetBaseAddressOfPlane(surface, plane);
    const size_t alloc = IOSurfaceGetAllocSize(surface);
    if (!base || !bpr || sw < desc.width || sh < desc.height) {
        nx_texture_log("texture iosurface mismatch: surface %zux%zu bpr=%zu base=%p vs desc %lux%lu",
                       sw, sh, bpr, base, (unsigned long)desc.width, (unsigned long)desc.height);
        return nil;
    }
    /* IOSurface 的 base 可能不是页对齐（例如 CA 的 3840x2160 大图 0x...bc0）；
     * GEM_USERPTR 要求页对齐，所以向下对齐导入并把页内偏移记在 _bufferOffset 里，
     * 采样/RT 绑定时再加到 BO 基址上。 */
    const uintptr_t base_u = (uintptr_t)base;
    const size_t align_off = (size_t)(base_u & 4095ull);
    void *aligned = (void *)(base_u & ~(uintptr_t)4095ull);
    /* 只 pin 实际用到的平面字节数（页内偏移 + bpr * 高度）并按页向上取整：
     * IOSurfaceGetAllocSize 可能包含未被该平面映射的尾部填充，按 alloc 取整会
     * mincore 越界失败（WindowServer 的显示 surface 即如此）。再用 mincore 确认
     * 这些页确实映射在进程里，避免 pin 到 IOSurface 分配之外的地址。 */
    const size_t need = align_off + (size_t)bpr * sh;
    size_t size = (need + 4095) & ~(size_t)4095;
    if (size == 0) {
        nx_texture_log("texture iosurface has no usable size (bpr=%zu h=%zu)", bpr, sh);
        return nil;
    }
    /* 仅缓存 WindowServer 自有的 RenderTarget swapchain IOSurface（最多 32 项 / 192 MiB）：
     * 实测 fresh 20 MB USERPTR 每次 EXECBUFFER2 需 ~6.6 ms，复用后仅 0.17 ms；
     * 8 项在多窗口重绘时会集中淘汰抖动（00:58 出现 4000 次连续 miss 且仅占用 16–36 MB），
     * 扩至 32 项仍受 192 MiB 上限约束；
     * 绝不缓存仅 ShaderRead 的客户端窗口 IOSurface，避免放大 XNU pmap_recycle_page。
     * 创建 /Library/XeGfx/nosurfpin 可在 1 秒内热关闭并清空缓存。 */
    /* 只读 ShaderRead 客户端 IOSurface（非 RenderTarget / 非 ShaderWrite）：
     * 走 shmem staging BO（GEM_CREATE + IOSurfaceGetSeed 脏检查 + memcpy 至 WC BO），
     * 彻底避免每帧 fresh GEM_USERPTR wire/unwire（实测 1.3–20 MB 耗 1.4–3.5 ms），
     * 且绝不 pin 客户端 VM 页（0 pmap_recycle_page 风险）。
     * /Library/XeGfx/noshmstage 可 1 秒热关，/Library/XeGfx/noshmseed 可关闭 seed 跳过。 */
    const uint32_t sid = IOSurfaceGetID(surface);
    bool sidInRtCache = false;
    if (sid != 0 && (desc.usage & MTLTextureUsageRenderTarget) == 0 && dev->_rtSurfCacheBytes > 0) {
        os_unfair_lock_lock(&dev->_rtSurfCacheLock);
        for (NXSurfaceBO *e in dev->_rtSurfCache) {
            if (e->_surfaceID == sid && e->_plane == plane) {
                sidInRtCache = true;
                break;
            }
        }
        os_unfair_lock_unlock(&dev->_rtSurfCacheLock);
    }
    const size_t copyBytesRaw = (size_t)bpr * sh;
    const bool wantShmStage = sid != 0 && !sidInRtCache &&
                              copyBytesRaw < (24u << 20) &&
                              (desc.usage & MTLTextureUsageShaderRead) != 0 &&
                              (desc.usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite)) == 0 &&
                              nx_shm_stage_enabled() &&
                              !nx_shm_sid_bypassed(dev, sid, (uint32_t)desc.width, (uint32_t)desc.height,
                                                   bpr, (uint32_t)desc.pixelFormat);
    if (wantShmStage) {
        const size_t copyBytes = (size_t)bpr * sh;
        const size_t stageSize = (copyBytes + 4095u) & ~(size_t)4095u;
        const uint32_t curSeed = IOSurfaceGetSeed(surface);
        const bool useSeed = nx_shm_seed_enabled();

        /* P2.1: 若同 GPU 客户端已通过 NXVramTag 发布 GEM_FLINK 且 seed/维度一致，直接 GEM_OPEN 零拷贝共享。 */
        if (nx_vram_tag_enabled()) {
            CFTypeRef rawTag = IOSurfaceCopyValue(surface, CFSTR("NXVramTag"));
            struct nx_vram_tag tag{};
            bool validTag = false;
            if (rawTag) {
                if (CFGetTypeID(rawTag) == CFDataGetTypeID() &&
                    CFDataGetLength((CFDataRef)rawTag) == (CFIndex)sizeof(tag)) {
                    CFDataGetBytes((CFDataRef)rawTag, CFRangeMake(0, sizeof(tag)), (UInt8 *)&tag);
                    validTag = (tag.magic == NX_VRAM_TAG_MAGIC && tag.flink != 0 &&
                                tag.seed == curSeed &&
                                tag.width == (uint32_t)desc.width &&
                                tag.height == (uint32_t)desc.height &&
                                tag.bpr == (uint32_t)bpr &&
                                tag.fmt == (uint32_t)desc.pixelFormat &&
                                tag.plane == (uint32_t)plane);
                }
                CFRelease(rawTag);
            }
            if (validTag) {
                NXSurfaceBO *fhit = nil;
                os_unfair_lock_lock(&dev->_shmSurfCacheLock);
                NSMutableArray *cache = dev->_shmSurfCache;
                for (NSUInteger i = 0; i < cache.count; i++) {
                    NXSurfaceBO *e = cache[i];
                    if (e->_isFlink && e->_surfaceID == sid && e->_plane == plane &&
                        e->_flinkName == tag.flink &&
                        e->_width == (uint32_t)desc.width && e->_height == (uint32_t)desc.height &&
                        e->_bpr == bpr && e->_pixelFormat == desc.pixelFormat) {
                        fhit = e;
                        if (i > 0) {
                            [cache removeObjectAtIndex:i];
                            [cache insertObject:fhit atIndex:0];
                        }
                        dev->_shmFlinkHits++;
                        dev->_shmHits++;
                        break;
                    }
                }
                os_unfair_lock_unlock(&dev->_shmSurfCacheLock);
                if (!fhit) {
                    char ferr[256] = {};
                    nx_bo *fbo = nx_bo_open_flink(dev->_dev, tag.flink, copyBytes, ferr, sizeof(ferr));
                    if (fbo) {
                        fhit = [NXSurfaceBO new];
                        if (fhit) {
                            fhit->_device = dev;
                            fhit->_bo = fbo;
                            fhit->_surface = (IOSurfaceRef)CFRetain(surface);
                            fhit->_surfaceID = sid;
                            fhit->_plane = plane;
                            fhit->_aligned = NULL;
                            fhit->_size = nx_bo_size(fbo);
                            fhit->_allocSize = copyBytes;
                            fhit->_seed = curSeed;
                            fhit->_width = (uint32_t)desc.width;
                            fhit->_height = (uint32_t)desc.height;
                            fhit->_bpr = bpr;
                            fhit->_pixelFormat = desc.pixelFormat;
                            fhit->_isShmem = NO;
                            fhit->_isFlink = YES;
                            fhit->_flinkName = tag.flink;
                            NSMutableArray *evicted = nil;
                            os_unfair_lock_lock(&dev->_shmSurfCacheLock);
                            if (!dev->_shmSurfCache)
                                dev->_shmSurfCache = [NSMutableArray new];
                            [dev->_shmSurfCache insertObject:fhit atIndex:0];
                            dev->_shmSurfCacheBytes += fhit->_size;
                            dev->_shmFlinkOpens++;
                            dev->_shmFlinkHits++;
                            dev->_shmHits++;
                            while (dev->_shmSurfCache.count > 1 &&
                                   (dev->_shmSurfCache.count > 32 || dev->_shmSurfCacheBytes > (256u << 20))) {
                                NXSurfaceBO *old = [dev->_shmSurfCache lastObject];
                                dev->_shmSurfCacheBytes -= old->_size;
                                if (!evicted)
                                    evicted = [NSMutableArray new];
                                [evicted addObject:old];
                                [dev->_shmSurfCache removeLastObject];
                            }
                            os_unfair_lock_unlock(&dev->_shmSurfCacheLock);
                            if (evicted)
                                [evicted removeAllObjects];
                        } else {
                            nx_bo_free(dev->_dev, fbo);
                        }
                    }
                }
                if (fhit) {
                    self = [super init];
                    if (!self)
                        return nil;
                    _surfaceBO = fhit;
                    _surface = (IOSurfaceRef)CFRetain(surface);
                    _surfacePlane = plane;
                    nx_texture_common_init(self, dev, desc, desc.width, desc.height, bpr, base, fhit->_bo);
                    _bufferOffset = 0;
                    _mipmapLevels = 1;
                    _levels[0] = {0, (uint32_t)desc.width, (uint32_t)desc.height, (uint32_t)bpr};
                    return self;
                }
            }
        }

        NXSurfaceBO *hit = nil;
        CFTypeRef removed = NULL;
        bool needRecopy = false;
        os_unfair_lock_lock(&dev->_shmSurfCacheLock);
        NSMutableArray *cache = dev->_shmSurfCache;
        for (NSUInteger i = 0; i < cache.count; i++) {
            NXSurfaceBO *e = cache[i];
            if (e->_surfaceID == sid && e->_plane == plane && !e->_isFlink &&
                e->_width == (uint32_t)desc.width && e->_height == (uint32_t)desc.height &&
                e->_bpr == bpr && e->_pixelFormat == desc.pixelFormat) {
                if (useSeed && e->_seed == curSeed) {
                    hit = e; /* 先强引用，避免 removeObjectAtIndex 期间 ARC 提前释放触发 dealloc 递归锁 */
                    if (i > 0) {
                        [cache removeObjectAtIndex:i];
                        [cache insertObject:hit atIndex:0];
                    }
                    dev->_shmHits++;
                    dev->_shmSeedSkips++;
                } else {
                    /* seed 变化：手动 retain 后移出并在锁外 CFRelease，杜绝 -O2 ARC 提前释放触发递归锁。 */
                    removed = (__bridge_retained CFTypeRef)e;
                    dev->_shmSurfCacheBytes -= e->_size;
                    [cache removeObjectAtIndex:i];
                    dev->_shmHits++;
                    dev->_shmRecopies++;
                    needRecopy = true;
                }
                break;
            }
        }
        if (!hit && !needRecopy)
            dev->_shmMisses++;
        os_unfair_lock_unlock(&dev->_shmSurfCacheLock);

        if (!hit) {
            char serr[256] = {};
            bool reused = false;
            nx_bo *sbo = nx_shm_alloc_bo(dev, stageSize, &reused, serr, sizeof(serr));
            void *smap = sbo ? nx_bo_map_wb(sbo) : NULL;
            if (sbo && !smap)
                smap = nx_bo_map(sbo);
            if (sbo && smap) {
                const uint64_t tc0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                const bool locked = (IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL) == kIOReturnSuccess);
                const uint64_t tc1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                static std::atomic<uint64_t> s_mc_chk{0};
                static std::atomic<int> s_use_mc{0};
                const uint64_t nowChk = tc0;
                uint64_t prevChk = s_mc_chk.load(std::memory_order_relaxed);
                if (nowChk - prevChk > 1000000000ull &&
                    s_mc_chk.compare_exchange_strong(prevChk, nowChk, std::memory_order_relaxed)) {
                    s_use_mc.store(access("/Library/XeGfx/shmmemcpy", F_OK) == 0 ? 1 : 0, std::memory_order_relaxed);
                }
                const bool useMemcpy = s_use_mc.load(std::memory_order_relaxed) != 0;
                void *srcPtr = (locked ? IOSurfaceGetBaseAddressOfPlane(surface, plane) : base) ?: base;
                if (useMemcpy)
                    memcpy(smap, srcPtr, copyBytes);
                else
                    nx_stream_copy_wc(smap, srcPtr, copyBytes);
                const uint64_t tc2 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                if (locked)
                    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
                const uint64_t tc3 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                const uint64_t lockUs = (tc1 - tc0) / 1000ull;
                const uint64_t cpUs = (tc2 - tc1) / 1000ull;
                const uint64_t ulUs = (tc3 - tc2) / 1000ull;
                /* 仅对已 fault 的热态复用 BO 计入 shm-bypass，避免冷建 BO 的 1st fault (11–38 ms) 误将大窗口踢回 GEM_USERPTR。 */
                if (reused) {
                    nx_shm_note_copy_time(dev, sid, (uint32_t)desc.width, (uint32_t)desc.height,
                                          copyBytes, bpr, (uint32_t)desc.pixelFormat,
                                          ((uintptr_t)srcPtr & 63u), ((uintptr_t)smap & 63u),
                                          useMemcpy, lockUs, cpUs, ulUs, needRecopy);
                }

                hit = [NXSurfaceBO new];
                if (hit) {
                    hit->_device = dev;
                    hit->_bo = sbo;
                    /* 保留 IOSurfaceRef 以保活跨进程虚拟映射（不走 GEM_USERPTR、不 pin IOMemoryDescriptor）：
                     * 实测 2880x1578 跨进程重新 lookup 每次 minor fault 耗 7.0-7.9 ms (2.1-2.4 GB/s)，
                     * 保活后降至 1.0-1.4 ms (12.4-16.3 GB/s)；淘汰/recopy 时在锁外 CFRelease。 */
                    hit->_surface = (IOSurfaceRef)CFRetain(surface);
                    hit->_surfaceID = sid;
                    hit->_plane = plane;
                    hit->_aligned = NULL;
                    hit->_size = nx_bo_size(sbo);
                    hit->_allocSize = copyBytes;
                    hit->_seed = curSeed;
                    hit->_width = (uint32_t)desc.width;
                    hit->_height = (uint32_t)desc.height;
                    hit->_bpr = bpr;
                    hit->_pixelFormat = desc.pixelFormat;
                    hit->_isShmem = YES;
                    NSMutableArray *evicted = nil;
                    os_unfair_lock_lock(&dev->_shmSurfCacheLock);
                    if (!dev->_shmSurfCache)
                        dev->_shmSurfCache = [NSMutableArray new];
                    [dev->_shmSurfCache insertObject:hit atIndex:0];
                    dev->_shmSurfCacheBytes += hit->_size;
                    dev->_shmLockUs += lockUs;
                    dev->_shmCopyUs += cpUs;
                    dev->_shmUnlockUs += ulUs;
                    dev->_shmCopyBytes += copyBytes;
                    if (lockUs + cpUs + ulUs > dev->_shmCopyMaxUs) {
                        dev->_shmCopyMaxUs = lockUs + cpUs + ulUs;
                        dev->_shmLastW = (uint32_t)desc.width;
                        dev->_shmLastH = (uint32_t)desc.height;
                        dev->_shmLastFmt = (uint32_t)desc.pixelFormat;
                    }
                    dev->_shmCopies++;
                    while (dev->_shmSurfCache.count > 1 &&
                           (dev->_shmSurfCache.count > 32 || dev->_shmSurfCacheBytes > (256u << 20))) {
                        NXSurfaceBO *old = [dev->_shmSurfCache lastObject];
                        dev->_shmSurfCacheBytes -= old->_size;
                        if (!evicted)
                            evicted = [NSMutableArray new];
                        [evicted addObject:old];
                        [dev->_shmSurfCache removeLastObject];
                    }
                    os_unfair_lock_unlock(&dev->_shmSurfCacheLock);
                    if (evicted)
                        [evicted removeAllObjects];
                } else {
                    nx_bo_free(dev->_dev, sbo);
                }
            } else {
                if (sbo) nx_bo_free(dev->_dev, sbo);
                nx_texture_log("shm stage alloc/map failed (%s), falling back to USERPTR", serr);
            }
        }
        if (removed)
            CFRelease(removed);
        if (hit) {
            uint64_t o_h = 0, o_sk = 0, o_rc = 0, o_m = 0, o_fr = 0, o_byp = 0;
            uint64_t o_fh = 0, o_fo = 0;
            uint64_t o_lu = 0, o_cu = 0, o_uu = 0, o_cb = 0, o_mx = 0, o_cn = 0;
            uint32_t o_lw = 0, o_lh = 0, o_lf = 0;
            size_t o_cnt = 0, o_mb = 0;
            os_unfair_lock_lock(&dev->_shmSurfCacheLock);
            const uint64_t tot = dev->_shmHits + dev->_shmMisses;
            const bool logIt = (tot == 50 || tot == 200 || (tot && (tot % 500 == 0)));
            if (logIt) {
                o_h = dev->_shmHits; o_sk = dev->_shmSeedSkips; o_rc = dev->_shmRecopies;
                o_m = dev->_shmMisses; o_fr = dev->_shmFreeReuses; o_byp = dev->_shmBypassHits;
                o_fh = dev->_shmFlinkHits; o_fo = dev->_shmFlinkOpens;
                o_lu = dev->_shmLockUs; o_cu = dev->_shmCopyUs; o_uu = dev->_shmUnlockUs;
                o_cb = dev->_shmCopyBytes; o_mx = dev->_shmCopyMaxUs; o_cn = dev->_shmCopies;
                o_lw = dev->_shmLastW; o_lh = dev->_shmLastH; o_lf = dev->_shmLastFmt;
                o_cnt = dev->_shmSurfCache.count; o_mb = dev->_shmSurfCacheBytes >> 20;
            }
            os_unfair_lock_unlock(&dev->_shmSurfCacheLock);
            if (logIt) {
                const uint64_t div = o_cn ? o_cn : 1;
                nx_oslog_msg("shm-stat: hits=%llu(skip=%llu recopy=%llu flink=%llu/%llu) miss=%llu reuse=%llu byp=%llu held=%zu bytes=%zuMB "
                             "avg(lock=%llu cp=%llu ul=%llu)us max=%lluus(%ux%u f=%u) avg=%.1fMB",
                             (unsigned long long)o_h, (unsigned long long)o_sk, (unsigned long long)o_rc,
                             (unsigned long long)o_fh, (unsigned long long)o_fo,
                             (unsigned long long)o_m, (unsigned long long)o_fr, (unsigned long long)o_byp,
                             o_cnt, o_mb,
                             (unsigned long long)(o_lu / div), (unsigned long long)(o_cu / div), (unsigned long long)(o_uu / div),
                             (unsigned long long)o_mx, o_lw, o_lh, o_lf,
                             (double)o_cb / (double)div / 1048576.0);
            }
            self = [super init];
            if (!self)
                return nil;
            _surfaceBO = hit;
            _surface = (IOSurfaceRef)CFRetain(surface);
            _surfacePlane = plane;
            nx_texture_common_init(self, dev, desc, desc.width, desc.height, bpr, base, hit->_bo);
            _bufferOffset = 0;
            _mipmapLevels = 1;
            _levels[0] = {0, (uint32_t)desc.width, (uint32_t)desc.height, (uint32_t)bpr};
            return self;
        }
    } else if (dev->_shmSurfCacheBytes > 0 && !nx_shm_stage_enabled()) {
        NSMutableArray *drained = nil;
        os_unfair_lock_lock(&dev->_shmSurfCacheLock);
        drained = dev->_shmSurfCache;
        dev->_shmSurfCache = nil;
        dev->_shmSurfCacheBytes = 0;
        memset(dev->_shmSlowSids, 0, sizeof(dev->_shmSlowSids));
        memset(dev->_shmSlowStrikes, 0, sizeof(dev->_shmSlowStrikes));
        os_unfair_lock_unlock(&dev->_shmSurfCacheLock);
        (void)drained;
    }

    const bool wantCache = sid != 0 &&
                           ((desc.usage & MTLTextureUsageRenderTarget) != 0) &&
                           nx_rt_surfpin_enabled();
    NXSurfaceBO *cached = nil;
    if (wantCache) {
        os_unfair_lock_lock(&dev->_rtSurfCacheLock);
        NSMutableArray *cache = dev->_rtSurfCache;
        for (NSUInteger i = 0; i < cache.count; i++) {
            NXSurfaceBO *e = cache[i];
            if (e->_surfaceID == sid && e->_plane == plane &&
                e->_aligned == aligned && e->_size == size) {
                cached = e; /* 先强引用，避免 removeObjectAtIndex 期间引用计数归零 */
                if (i > 0) {
                    [cache removeObjectAtIndex:i];
                    [cache insertObject:cached atIndex:0];
                }
                dev->_rtSurfHits++;
                break;
            }
        }
        if (!cached)
            dev->_rtSurfMisses++;
        const uint64_t total = dev->_rtSurfHits + dev->_rtSurfMisses;
        const uint64_t hits = dev->_rtSurfHits;
        const uint64_t misses = dev->_rtSurfMisses;
        const NSUInteger cnt = cache.count;
        const size_t mb = dev->_rtSurfCacheBytes >> 20;
        os_unfair_lock_unlock(&dev->_rtSurfCacheLock);
        if (total && (total % 500 == 0)) {
            nx_oslog_msg("rt-surf-stat: hits=%llu misses=%llu (%.1f%%) held=%lu bytes=%zuMB",
                         (unsigned long long)hits, (unsigned long long)misses,
                         100.0 * (double)hits / (double)total,
                         (unsigned long)cnt, mb);
        }
    } else if (dev->_rtSurfCacheBytes > 0 && !nx_rt_surfpin_enabled()) {
        NSMutableArray *drained = nil;
        os_unfair_lock_lock(&dev->_rtSurfCacheLock);
        drained = dev->_rtSurfCache;
        dev->_rtSurfCache = nil;
        dev->_rtSurfCacheBytes = 0;
        os_unfair_lock_unlock(&dev->_rtSurfCacheLock);
        (void)drained;
    }

    nx_bo *bo = NULL;
    if (cached) {
        bo = cached->_bo;
    } else {
        {
            const size_t npages = size / 4096;
            char *vec = (char *)calloc(npages, 1);
            if (!vec) {
                nx_texture_log("texture iosurface mincore alloc failed");
                return nil;
            }
            const int mc = mincore(aligned, size, vec);
            const int mc_errno = errno;
            free(vec);
            if (mc != 0) {
                nx_texture_log("texture iosurface pages for %zu bytes are not mapped (%s); "
                               "alloc=%zu bpr=%zu h=%zu", size, strerror(mc_errno), alloc, bpr, sh);
                return nil;
            }
        }

        char err[256] = {};
        bo = nx_bo_import_host(dev->_dev, aligned, size, err, sizeof(err));
        if (!bo) {
            nx_texture_log("texture iosurface import failed: %s", err);
            return nil;
        }
        if (wantCache) {
            cached = [NXSurfaceBO new];
            if (cached) {
                cached->_device = dev;
                cached->_bo = bo;
                cached->_surface = (IOSurfaceRef)CFRetain(surface);
                cached->_surfaceID = sid;
                cached->_plane = plane;
                cached->_aligned = aligned;
                cached->_size = size;
                cached->_allocSize = alloc;
                NSMutableArray *evicted = nil;
                os_unfair_lock_lock(&dev->_rtSurfCacheLock);
                if (!dev->_rtSurfCache)
                    dev->_rtSurfCache = [NSMutableArray new];
                [dev->_rtSurfCache insertObject:cached atIndex:0];
                dev->_rtSurfCacheBytes += alloc;
                while (dev->_rtSurfCache.count > 1 &&
                       (dev->_rtSurfCache.count > 32 || dev->_rtSurfCacheBytes > (192u << 20))) {
                    NXSurfaceBO *old = [dev->_rtSurfCache lastObject];
                    dev->_rtSurfCacheBytes -= old->_allocSize;
                    if (!evicted)
                        evicted = [NSMutableArray new];
                    [evicted addObject:old];
                    [dev->_rtSurfCache removeLastObject];
                }
                os_unfair_lock_unlock(&dev->_rtSurfCacheLock);
                (void)evicted;
            }
        }
    }

    self = [super init];
    if (!self) {
        if (!cached)
            nx_bo_free(dev->_dev, bo);
        return nil;
    }
    _surfaceBO = cached;
    _surface = (IOSurfaceRef)CFRetain(surface);
    _surfacePlane = plane;
    nx_texture_common_init(self, dev, desc, desc.width, desc.height, bpr, base, bo);
    _bufferOffset = align_off;
    _mipmapLevels = 1;
    _levels[0] = {0, (uint32_t)desc.width, (uint32_t)desc.height, (uint32_t)bpr};
    if (!cached) {
        nx_log_msg("texture import iosurface %lux%lu bpr=%zu alloc=%zu va=0x%llx",
                   (unsigned long)desc.width, (unsigned long)desc.height, bpr, alloc,
                   (unsigned long long)nx_bo_gpu_addr(bo));
    }
    return self;
}

- (void)dealloc
{
    if (_bo && !_buffer && !_surfaceBO && !_parentTexture && _device && _device->_dev)
        nx_bo_free(_device->_dev, _bo);
    _surfaceBO = nil;
    if (_stencil_bo && !_parentTexture && _device && _device->_dev)
        nx_bo_free(_device->_dev, _stencil_bo);
    _parentTexture = nil;
    _bo = NULL;
    _stencil_bo = NULL;
    if (_surface) {
        CFRelease(_surface);
        _surface = NULL;
    }
    _cpu = NULL;
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (NSUInteger)width { return _width; }
- (NSUInteger)height { return _height; }
- (NSUInteger)depth { return _depth; }
- (NSUInteger)mipmapLevelCount { return _mipmapLevels ? _mipmapLevels : 1; }
- (NSUInteger)sampleCount { return 1; }
- (NSUInteger)arrayLength { return _arrayLength ? _arrayLength : 1; }
- (MTLPixelFormat)pixelFormat { return _pixelFormat; }
- (MTLTextureType)textureType { return _textureType; }
- (MTLTextureUsage)usage { return _usage; }
- (MTLStorageMode)storageMode { return _storageMode; }
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheModeDefaultCache; }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeDefault; }
- (NSUInteger)resourceOptions { return _storageMode; }
- (NSUInteger)allocatedSize { return _allocSize; }
- (NSUInteger)heapOffset { return 0; }
- (NSUInteger)parentRelativeLevel { return 0; }
- (NSUInteger)parentRelativeSlice { return 0; }
- (BOOL)isFramebufferOnly { return NO; }
- (BOOL)allowGPUOptimizedContents { return NO; }
- (BOOL)isSparse { return NO; }
- (MTLTextureSwizzleChannels)swizzle
{
    return _hasCustomSwizzle ? _swizzle : MTLTextureSwizzleChannelsDefault;
}
- (IOSurfaceRef)iosurface { return _surface; }
- (NSUInteger)iosurfacePlane { return _surfacePlane; }
- (id<MTLBuffer>)buffer { return _buffer; }
- (NSUInteger)bufferOffset { return _bufferOffset; }
- (NSUInteger)bufferBytesPerRow { return _buffer ? _bytesPerRow : 0; }

- (id<MTLTexture>)parentTexture { return _parentTexture; }
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
{
    return [self newTextureViewWithPixelFormat:pixelFormat
                                   textureType:_textureType
                                        levels:NSMakeRange(0, self.mipmapLevelCount)
                                        slices:NSMakeRange(0, self.arrayLength)];
}

- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
                                    textureType:(MTLTextureType)textureType
                                         levels:(NSRange)levelRange
                                         slices:(NSRange)sliceRange
{
    return [self newTextureViewWithPixelFormat:pixelFormat
                                   textureType:textureType
                                        levels:levelRange
                                        slices:sliceRange
                                       swizzle:MTLTextureSwizzleChannelsDefault];
}

- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)pixelFormat
                                    textureType:(MTLTextureType)textureType
                                         levels:(NSRange)levelRange
                                         slices:(NSRange)sliceRange
                                        swizzle:(MTLTextureSwizzleChannels)swizzle
{
    if (!_bo || !nx_texture_color_format(pixelFormat) ||
        nx_mtl_format_bpp(pixelFormat) != _bpp ||
        textureType != _textureType ||
        levelRange.length == 0 ||
        levelRange.location > self.mipmapLevelCount ||
        levelRange.length > self.mipmapLevelCount - levelRange.location ||
        sliceRange.length == 0 ||
        sliceRange.location > self.arrayLength ||
        sliceRange.length > self.arrayLength - sliceRange.location) {
        nx_oslog_msg("texture view rejected: self fmt=%lu type=%lu mips=%lu arr=%lu -> fmt=%lu type=%lu lv=%lu+%lu sl=%lu+%lu",
                     (unsigned long)_pixelFormat, (unsigned long)_textureType,
                     (unsigned long)self.mipmapLevelCount, (unsigned long)self.arrayLength,
                     (unsigned long)pixelFormat, (unsigned long)textureType,
                     (unsigned long)levelRange.location, (unsigned long)levelRange.length,
                     (unsigned long)sliceRange.location, (unsigned long)sliceRange.length);
        return nil;
    }
    if (sliceRange.location != 0) {
        nx_oslog_msg("texture view rejected: non-zero slice %lu", (unsigned long)sliceRange.location);
        return nil;
    }
    if (levelRange.location != 0 && (_tiled || levelRange.length != 1)) {
        nx_oslog_msg("texture view rejected: mip view lv=%lu+%lu tiled=%d",
                     (unsigned long)levelRange.location, (unsigned long)levelRange.length, (int)_tiled);
        return nil;
    }
    NXTexture *v = [NXTexture new];
    if (!v)
        return nil;
    v->_device = _device;
    v->_bo = _bo;
    v->_cpu = _cpu;
    v->_surface = _surface ? (IOSurfaceRef)CFRetain(_surface) : NULL;
    v->_surfacePlane = _surfacePlane;
    v->_surfaceBO = _surfaceBO;
    v->_buffer = _buffer;
    v->_parentTexture = self;
    v->_bufferOffset = _bufferOffset;
    v->_width = _width;
    v->_height = _height;
    v->_depth = _depth;
    v->_arrayLength = sliceRange.length;
    v->_bytesPerRow = _bytesPerRow;
    v->_volumeSlicePitch = _volumeSlicePitch;
    v->_bpp = _bpp;
    v->_allocSize = _allocSize;
    v->_pixelFormat = pixelFormat;
    v->_usage = _usage;
    v->_storageMode = _storageMode;
    v->_textureType = textureType;
    v->_tiled = _tiled;
    const MTLTextureSwizzleChannels baseSwz = _hasCustomSwizzle ? _swizzle : MTLTextureSwizzleChannelsDefault;
    v->_swizzle = nx_swizzle_compose(baseSwz, swizzle);
    v->_hasCustomSwizzle = !nx_swizzle_is_default(v->_swizzle);
    if (v->_hasCustomSwizzle)
        nx_log_custom_swizzle(pixelFormat, _width, _height, v->_swizzle, "view");
    if (levelRange.location == 0) {
        v->_mipmapLevels = levelRange.length;
        memcpy(v->_levels, _levels, sizeof(_levels));
    } else {
        const nx_cmd_texture_level &lv = _levels[levelRange.location];
        v->_bufferOffset = _bufferOffset + lv.offset;
        v->_cpu = _cpu ? (uint8_t *)_cpu + lv.offset : NULL;
        v->_width = lv.width;
        v->_height = lv.height;
        v->_bytesPerRow = lv.pitch;
        v->_mipmapLevels = 1;
        v->_levels[0] = {0, lv.width, lv.height, lv.pitch};
    }
    return v;
}

- (const nx_cmd_texture_level *)nx_levelInfo:(NSUInteger)level
{
    if (level >= self.mipmapLevelCount)
        return NULL;
    return &_levels[level];
}

- (uint8_t *)nx_regionAddress:(MTLRegion)region mipmapLevel:(NSUInteger)level
                         slice:(NSUInteger)slice bytesPerRow:(NSUInteger)bytesPerRow
                 bytesPerImage:(NSUInteger)bytesPerImage
{
    const nx_cmd_texture_level *lv = [self nx_levelInfo:level];
    if (!_cpu || !lv || slice >= self.arrayLength ||
        !region.size.width || !region.size.height || !region.size.depth ||
        region.origin.x > lv->width || region.size.width > lv->width - region.origin.x ||
        region.origin.y > lv->height || region.size.height > lv->height - region.origin.y ||
        region.origin.z > _depth || region.size.depth > _depth - region.origin.z ||
        bytesPerRow < region.size.width * _bpp || bytesPerRow > NSUIntegerMax / region.size.height)
        return NULL;
    if (region.size.depth > 1) {
        NSUInteger imageBytes;
        if (__builtin_mul_overflow(bytesPerRow, region.size.height, &imageBytes) ||
            bytesPerImage < imageBytes || bytesPerImage > NSUIntegerMax / region.size.depth)
            return NULL;
    }
    NSUInteger sliceOff = 0;
    if (__builtin_mul_overflow((NSUInteger)lv->height * lv->pitch, slice, &sliceOff) ||
        __builtin_add_overflow(sliceOff, (NSUInteger)lv->offset, &sliceOff) ||
        sliceOff > _allocSize)
        return NULL;
    return (uint8_t *)_cpu + sliceOff + region.origin.z * _volumeSlicePitch +
           region.origin.y * lv->pitch + region.origin.x * _bpp;
}

static inline size_t nx_tile4_byte_offset(uint32_t xb, uint32_t y, uint32_t pitch)
{
    const size_t tiles_per_row = pitch >> 7;
    const size_t tile_idx = (size_t)(y >> 5) * tiles_per_row + (xb >> 7);
    const size_t tx = xb & 127u;
    const size_t ty = y & 31u;
    const size_t in_tile = ((ty >> 3) << 10) | ((tx >> 6) << 9) | (((ty >> 2) & 1u) << 8) |
                           (((tx >> 4) & 3u) << 6) | ((ty & 3u) << 4) | (tx & 15u);
    return (tile_idx << 12) | in_tile;
}

void nx_tile4_copy_linear_to_tiled(uint8_t *dstTiled, uint32_t dstPitch,
                                   const uint8_t *srcLin, uint32_t srcPitch,
                                   uint32_t dstXByte, uint32_t dstY,
                                   uint32_t wBytes, uint32_t h)
{
    for (uint32_t row = 0; row < h; row++) {
        const uint8_t *sp = srcLin + (size_t)row * srcPitch;
        const uint32_t ty = dstY + row;
        uint32_t x = 0;
        while (x < wBytes) {
            const uint32_t tx = dstXByte + x;
            const uint32_t rem = 16u - (tx & 15u);
            const uint32_t chunk = (wBytes - x) < rem ? (wBytes - x) : rem;
            uint8_t *dp = dstTiled + nx_tile4_byte_offset(tx, ty, dstPitch);
            memcpy(dp, sp + x, chunk);
            x += chunk;
        }
    }
}

void nx_tile4_copy_tiled_to_linear(uint8_t *dstLin, uint32_t dstPitch,
                                   const uint8_t *srcTiled, uint32_t srcPitch,
                                   uint32_t srcXByte, uint32_t srcY,
                                   uint32_t wBytes, uint32_t h)
{
    for (uint32_t row = 0; row < h; row++) {
        uint8_t *dp = dstLin + (size_t)row * dstPitch;
        const uint32_t ty = srcY + row;
        uint32_t x = 0;
        while (x < wBytes) {
            const uint32_t tx = srcXByte + x;
            const uint32_t rem = 16u - (tx & 15u);
            const uint32_t chunk = (wBytes - x) < rem ? (wBytes - x) : rem;
            const uint8_t *sp = srcTiled + nx_tile4_byte_offset(tx, ty, srcPitch);
            memcpy(dp + x, sp, chunk);
            x += chunk;
        }
    }
}

- (void)getBytes:(void *)pixelBytes bytesPerRow:(NSUInteger)bytesPerRow
  bytesPerImage:(NSUInteger)bytesPerImage fromRegion:(MTLRegion)region
     mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice
{
    const uint8_t *src = [self nx_regionAddress:region mipmapLevel:level slice:slice
                                    bytesPerRow:bytesPerRow bytesPerImage:bytesPerImage];
    if (!pixelBytes || !src)
        return;
    uint8_t *dst = (uint8_t *)pixelBytes;
    const size_t pitch = _levels[level].pitch;
    const size_t row = (size_t)region.size.width * _bpp;
    if (_tiled) {
        nx_tile4_copy_tiled_to_linear(dst, (uint32_t)bytesPerRow,
                                      (const uint8_t *)_cpu, (uint32_t)pitch,
                                      (uint32_t)(region.origin.x * _bpp),
                                      (uint32_t)region.origin.y,
                                      (uint32_t)row, (uint32_t)region.size.height);
        return;
    }
    for (NSUInteger z = 0; z < region.size.depth; z++)
        for (NSUInteger y = 0; y < region.size.height; y++)
            memcpy(dst + z * bytesPerImage + y * bytesPerRow,
                   src + z * _volumeSlicePitch + y * pitch, row);
}

- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice
            withBytes:(const void *)pixelBytes bytesPerRow:(NSUInteger)bytesPerRow
        bytesPerImage:(NSUInteger)bytesPerImage
{
    uint8_t *dst = [self nx_regionAddress:region mipmapLevel:level slice:slice
                              bytesPerRow:bytesPerRow bytesPerImage:bytesPerImage];
    if (!pixelBytes || !dst) {
        static unsigned s_drop = 0;
        if (pixelBytes && s_drop < 12) {
            s_drop++;
            nx_oslog_msg("replaceRegion dropped: %lux%lu fmt=%lu lv=%lu sl=%lu bpr=%lu bpi=%lu reg=%lu,%lu %lux%lux%lu cpu=%d",
                         (unsigned long)_width, (unsigned long)_height, (unsigned long)_pixelFormat,
                         (unsigned long)level, (unsigned long)slice,
                         (unsigned long)bytesPerRow, (unsigned long)bytesPerImage,
                         (unsigned long)region.origin.x, (unsigned long)region.origin.y,
                         (unsigned long)region.size.width, (unsigned long)region.size.height,
                         (unsigned long)region.size.depth, _cpu != NULL);
        }
        return;
    }
    const uint8_t *src = (const uint8_t *)pixelBytes;
    const size_t pitch = _levels[level].pitch;
    const size_t row = (size_t)region.size.width * _bpp;
    if (_tiled) {
        nx_tile4_copy_linear_to_tiled((uint8_t *)_cpu, (uint32_t)pitch,
                                      src, (uint32_t)bytesPerRow,
                                      (uint32_t)(region.origin.x * _bpp),
                                      (uint32_t)region.origin.y,
                                      (uint32_t)row, (uint32_t)region.size.height);
        return;
    }
    for (NSUInteger z = 0; z < region.size.depth; z++)
        for (NSUInteger y = 0; y < region.size.height; y++)
            memcpy(dst + z * _volumeSlicePitch + y * pitch,
                   src + z * bytesPerImage + y * bytesPerRow, row);
}

- (void)getBytes:(void *)pixelBytes bytesPerRow:(NSUInteger)bytesPerRow
      fromRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level
{
    [self getBytes:pixelBytes bytesPerRow:bytesPerRow bytesPerImage:0 fromRegion:region
       mipmapLevel:level slice:0];
}

- (void)replaceRegion:(MTLRegion)region mipmapLevel:(NSUInteger)level
            withBytes:(const void *)pixelBytes bytesPerRow:(NSUInteger)bytesPerRow
{
    [self replaceRegion:region mipmapLevel:level slice:0 withBytes:pixelBytes
            bytesPerRow:bytesPerRow bytesPerImage:0];
}

@end
