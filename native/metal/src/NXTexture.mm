// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXTexture：自有 linear BO 或直接导入 IOSurface 的页（GEM_USERPTR）。

#import "NXMetal.h"

#include "nx_backend.h"

#include <IOSurface/IOSurface.h>
#include <errno.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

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
        { MTLPixelFormatRG16Uint,       NX_CMD_FMT_RG16_UINT,   4, false },
        { MTLPixelFormatRGBA16Float,    NX_CMD_FMT_RGBA16_FLOAT, 8, true },
        { MTLPixelFormatRGBA16Uint,     NX_CMD_FMT_RGBA16_UINT, 8, false },
        { MTLPixelFormatRGBA8Uint,      NX_CMD_FMT_RGBA8_UINT,  4, false },
        { MTLPixelFormatR32Uint,        NX_CMD_FMT_R32_UINT,    4, false },
        { MTLPixelFormatRG32Float,      NX_CMD_FMT_RG32_FLOAT,  8, true },
        { MTLPixelFormatRGBA32Float,    NX_CMD_FMT_RGBA32_FLOAT, 16, true },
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
        /* 1D linear surface 的 ISL row pitch 为 128B 对齐，切片连续存放。 */
        bpr = is_1d_array ? ((width * bpp + 127) & ~(NSUInteger)127)
                          : ((width * bpp + 63) & ~(NSUInteger)63);
        if (__builtin_mul_overflow(bpr, is_1d_array ? (NSUInteger)desc.arrayLength : height, &need) ||
            need == 0)
            return nil;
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
    memset(map, 0, nx_bo_size(bo));
    nx_texture_common_init(self, dev, desc, width, height, bpr, map, bo);
    _mipmapLevels = levels;
    if (levels == 1)
        _levels[0] = {0, (uint32_t)width, (uint32_t)height, (uint32_t)bpr};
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
    NSUInteger rowBytes, imageBytes;
    if (!bpp || desc.width > UINT32_MAX || desc.height > UINT32_MAX ||
        bytesPerRow > UINT32_MAX || offset % 64 || bytesPerRow % 64 ||
        __builtin_mul_overflow(desc.width, bpp, &rowBytes) || bytesPerRow < rowBytes ||
        __builtin_mul_overflow(bytesPerRow, desc.height, &imageBytes) ||
        bytesPerImage < imageBytes || offset > buffer->_length ||
        bytesPerImage > buffer->_length - offset)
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
    if (nx_texture_depth_format(desc.pixelFormat) || plane > 0 ||
        desc.textureType != MTLTextureType2D) {
        nx_texture_log("iosurface texture: unsupported depth/plane/type (fmt=%lu plane=%lu type=%lu)",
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
    if (((uintptr_t)base & 4095ull) != 0) {
        nx_texture_log("texture iosurface base %p is not page aligned", base);
        return nil;
    }
    /* GEM_USERPTR 要求 addr 页对齐、size 为页整数倍。只 pin 实际用到的平面字节数
     * （bpr * 高度）并按页向上取整：IOSurfaceGetAllocSize 可能包含未被该平面映射的
     * 尾部填充，按 alloc 取整会 mincore 越界失败（WindowServer 的显示 surface 即如此）。
     * 再用 mincore 确认这些页确实映射在进程里，避免 pin 到 IOSurface 分配之外的地址。 */
    const size_t need = (size_t)bpr * sh;
    size_t size = (need + 4095) & ~(size_t)4095;
    if (size == 0) {
        nx_texture_log("texture iosurface has no usable size (bpr=%zu h=%zu)", bpr, sh);
        return nil;
    }
    {
        const size_t npages = size / 4096;
        char *vec = (char *)calloc(npages, 1);
        if (!vec) {
            nx_texture_log("texture iosurface mincore alloc failed");
            return nil;
        }
        const int mc = mincore(base, size, vec);
        const int mc_errno = errno;
        free(vec);
        if (mc != 0) {
            nx_texture_log("texture iosurface pages for %zu bytes are not mapped (%s); "
                           "alloc=%zu bpr=%zu h=%zu", size, strerror(mc_errno), alloc, bpr, sh);
            return nil;
        }
    }

    char err[256] = {};
    nx_bo *bo = nx_bo_import_host(dev->_dev, base, size, err, sizeof(err));
    if (!bo) {
        nx_texture_log("texture iosurface import failed: %s", err);
        return nil;
    }

    self = [super init];
    if (!self) {
        nx_bo_free(dev->_dev, bo);
        return nil;
    }
    _surface = (IOSurfaceRef)CFRetain(surface);
    nx_texture_common_init(self, dev, desc, desc.width, desc.height, bpr, base, bo);
    _mipmapLevels = 1;
    _levels[0] = {0, (uint32_t)desc.width, (uint32_t)desc.height, (uint32_t)bpr};
    nx_texture_log("texture import iosurface %lux%lu bpr=%zu alloc=%zu va=0x%llx",
                   (unsigned long)desc.width, (unsigned long)desc.height, bpr, alloc,
                   (unsigned long long)nx_bo_gpu_addr(bo));
    return self;
}

- (void)dealloc
{
    if (_bo && !_buffer && _device && _device->_dev)
        nx_bo_free(_device->_dev, _bo);
    if (_stencil_bo && _device && _device->_dev)
        nx_bo_free(_device->_dev, _stencil_bo);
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
- (BOOL)isFramebufferOnly { return NO; }
- (BOOL)allowGPUOptimizedContents { return NO; }
- (BOOL)isSparse { return NO; }
- (MTLTextureSwizzleChannels)swizzle { return MTLTextureSwizzleChannelsDefault; }
- (IOSurfaceRef)iosurface { return _surface; }
- (NSUInteger)iosurfacePlane { return 0; }
- (id<MTLBuffer>)buffer { return _buffer; }
- (NSUInteger)bufferOffset { return _bufferOffset; }
- (NSUInteger)bufferBytesPerRow { return _buffer ? _bytesPerRow : 0; }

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
    if (!pixelBytes || !dst)
        return;
    const uint8_t *src = (const uint8_t *)pixelBytes;
    const size_t pitch = _levels[level].pitch;
    const size_t row = (size_t)region.size.width * _bpp;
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
