// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXTexture：自有 linear BO 或直接导入 IOSurface 的页（GEM_USERPTR）。

#import "NXMetal.h"

#include "nx_backend.h"

#include <IOSurface/IOSurface.h>
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

namespace {

bool nx_texture_format_ok(MTLPixelFormat fmt)
{
    return fmt == MTLPixelFormatBGRA8Unorm || fmt == MTLPixelFormatRGBA8Unorm;
}

bool nx_texture_desc_ok(MTLTextureDescriptor *desc)
{
    if (!desc || !nx_texture_format_ok(desc.pixelFormat))
        return false;
    if (desc.textureType != MTLTextureType2D)
        return false;
    if (desc.width == 0 || desc.height == 0)
        return false;
    if (desc.sampleCount > 1 || desc.mipmapLevelCount > 1 || desc.arrayLength > 1)
        return false;
    return desc.depth <= 1;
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
    t->_bytesPerRow = bpr;
    t->_allocSize = nx_bo_size(bo);
    t->_pixelFormat = desc.pixelFormat;
    t->_usage = desc.usage;
    t->_storageMode = desc.storageMode;
    t->_textureType = MTLTextureType2D;
    t->_label = nil;
}

} // namespace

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
    const NSUInteger bpr = (width * 4 + 63) & ~(NSUInteger)63;
    const NSUInteger need = bpr * height;

    char err[256] = {};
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
    return self;
}

- (instancetype)initWithDevice:(NXDevice *)dev
                    descriptor:(MTLTextureDescriptor *)desc
                     iosurface:(IOSurfaceRef)surface
                         plane:(NSUInteger)plane
{
    if (!dev || !dev->_dev || !surface || !nx_texture_desc_ok(desc))
        return nil;
    if (plane > 0)
        return nil;

    const size_t sw = IOSurfaceGetWidthOfPlane(surface, plane);
    const size_t sh = IOSurfaceGetHeightOfPlane(surface, plane);
    const size_t bpr = IOSurfaceGetBytesPerRowOfPlane(surface, plane);
    void *base = IOSurfaceGetBaseAddressOfPlane(surface, plane);
    const size_t alloc = IOSurfaceGetAllocSize(surface);
    if (!base || !bpr || sw < desc.width || sh < desc.height) {
        nx_log_msg("texture iosurface mismatch: surface %zux%zu bpr=%zu vs desc %lux%lu",
                   sw, sh, bpr, (unsigned long)desc.width, (unsigned long)desc.height);
        return nil;
    }
    if (((uintptr_t)base & 4095ull) != 0) {
        nx_log_msg("texture iosurface base %p is not page aligned", base);
        return nil;
    }
    /* GEM_USERPTR 要求 addr 页对齐、size 为页整数倍。IOSurface 的 alloc 可能小于一页
     * （例如 16x16 BGRA8 只有 1024 字节），所以按页向上取整；再用 mincore 确认这些页
     * 确实映射在进程里，避免 pin 到 IOSurface 分配之外的地址。 */
    const size_t need = (size_t)bpr * sh;
    size_t size = alloc > need ? alloc : need;
    size = (size + 4095) & ~(size_t)4095;
    if (size == 0) {
        nx_log_msg("texture iosurface has no usable size (bpr=%zu h=%zu)", bpr, sh);
        return nil;
    }
    {
        const size_t npages = size / 4096;
        char *vec = (char *)calloc(npages, 1);
        if (!vec) {
            nx_log_msg("texture iosurface mincore alloc failed");
            return nil;
        }
        const int mc = mincore(base, size, vec);
        free(vec);
        if (mc != 0) {
            nx_log_msg("texture iosurface pages for %zu bytes are not mapped (%s); "
                       "alloc=%zu bpr=%zu h=%zu", size, strerror(errno), alloc, bpr, sh);
            return nil;
        }
    }

    char err[256] = {};
    nx_bo *bo = nx_bo_import_host(dev->_dev, base, size, err, sizeof(err));
    if (!bo) {
        nx_log_msg("texture iosurface import failed: %s", err);
        return nil;
    }

    self = [super init];
    if (!self) {
        nx_bo_free(dev->_dev, bo);
        return nil;
    }
    _surface = (IOSurfaceRef)CFRetain(surface);
    nx_texture_common_init(self, dev, desc, desc.width, desc.height, bpr, base, bo);
    nx_log_msg("texture import iosurface %lux%lu bpr=%zu alloc=%zu va=0x%llx",
               (unsigned long)desc.width, (unsigned long)desc.height, bpr, alloc,
               (unsigned long long)nx_bo_gpu_addr(bo));
    return self;
}

- (void)dealloc
{
    if (_bo && _device && _device->_dev)
        nx_bo_free(_device->_dev, _bo);
    _bo = NULL;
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
- (NSUInteger)depth { return 1; }
- (NSUInteger)mipmapLevelCount { return 1; }
- (NSUInteger)sampleCount { return 1; }
- (NSUInteger)arrayLength { return 1; }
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

- (void)getBytes:(void *)pixelBytes
     bytesPerRow:(NSUInteger)bytesPerRow
      fromRegion:(MTLRegion)region
     mipmapLevel:(NSUInteger)level
{
    (void)level;
    if (!pixelBytes || !_cpu || bytesPerRow < region.size.width * 4)
        return;
    if (region.origin.x + region.size.width > _width ||
        region.origin.y + region.size.height > _height)
        return;
    const uint8_t *src = (const uint8_t *)_cpu +
        (NSUInteger)region.origin.y * _bytesPerRow + (NSUInteger)region.origin.x * 4;
    uint8_t *dst = (uint8_t *)pixelBytes;
    const size_t row = (size_t)region.size.width * 4;
    for (NSUInteger y = 0; y < region.size.height; y++)
        memcpy(dst + y * bytesPerRow, src + y * _bytesPerRow, row);
}

- (void)replaceRegion:(MTLRegion)region
          mipmapLevel:(NSUInteger)level
              withBytes:(const void *)pixelBytes
            bytesPerRow:(NSUInteger)bytesPerRow
{
    (void)level;
    if (!pixelBytes || !_cpu || bytesPerRow < region.size.width * 4)
        return;
    if (region.origin.x + region.size.width > _width ||
        region.origin.y + region.size.height > _height)
        return;
    uint8_t *dst = (uint8_t *)_cpu +
        (NSUInteger)region.origin.y * _bytesPerRow + (NSUInteger)region.origin.x * 4;
    const uint8_t *src = (const uint8_t *)pixelBytes;
    const size_t row = (size_t)region.size.width * 4;
    for (NSUInteger y = 0; y < region.size.height; y++)
        memcpy(dst + y * _bytesPerRow, src + y * bytesPerRow, row);
}

@end
