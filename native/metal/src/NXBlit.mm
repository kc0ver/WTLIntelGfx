// SPDX-License-Identifier: BSD-2-Clause
// Linear CPU blits executed in command-buffer order between synchronous GPU submissions.

#import "NXMetal.h"

#include "nx_backend.h"
#include "nx_cmd.h"

#include <IOSurface/IOSurface.h>
#include <algorithm>
#include <errno.h>
#include <string.h>

namespace {

struct NXBlitSpan {
    NXBuffer *buffer;
    NXTexture *texture;
    NSUInteger offset;
    NSUInteger pitch;
    uint32_t originXByte;
    uint32_t originY;
    bool tiled;

    uint8_t *address() const
    {
        void *base = buffer ? [buffer contents] : texture->_cpu;
        return static_cast<uint8_t *>(base) + offset;
    }
};

bool nx_blit_range_fits(NSUInteger length, NSUInteger offset, NSUInteger pitch,
                        NSUInteger rowBytes, NSUInteger rows)
{
    NSUInteger lastRow, end;
    return pitch >= rowBytes && !__builtin_mul_overflow(rows - 1, pitch, &lastRow) &&
           !__builtin_add_overflow(offset, lastRow, &end) &&
           !__builtin_add_overflow(end, rowBytes, &end) && end <= length;
}

bool nx_blit_buffer(NXDevice *device, id<MTLBuffer> resource, NSUInteger offset,
                     NSUInteger pitch, NSUInteger rowBytes, NSUInteger rows, NXBlitSpan *span)
{
    if (![resource isKindOfClass:[NXBuffer class]] || resource.device != device)
        return false;
    NXBuffer *buffer = (NXBuffer *)resource;
    if (!nx_blit_range_fits(buffer->_length, offset, pitch, rowBytes, rows))
        return false;
    *span = {buffer, nil, offset, pitch, 0, 0, false};
    return true;
}

bool nx_blit_texture(NXDevice *device, id<MTLTexture> resource, NSUInteger slice, NSUInteger level,
                      MTLOrigin origin, MTLSize size, NXBlitSpan *span)
{
    if (![resource isKindOfClass:[NXTexture class]] || resource.device != device ||
        origin.z || size.depth != 1)
        return false;
    NXTexture *texture = (NXTexture *)resource;
    if (!texture->_cpu || level >= texture.mipmapLevelCount ||
        slice >= (texture->_arrayLength ? texture->_arrayLength : 1))
        return false;
    const nx_cmd_texture_level &lv = texture->_levels[level];
    const NSUInteger bpp = texture->_bpp ? texture->_bpp : 4;
    if (origin.x > lv.width || size.width > lv.width - origin.x ||
        origin.y > lv.height || size.height > lv.height - origin.y)
        return false;
    NSUInteger rowBytes, x, y, sliceBytes, sliceOff, end, offset;
    const NSUInteger pitch = lv.pitch;
    if (__builtin_mul_overflow(size.width, bpp, &rowBytes) ||
        __builtin_mul_overflow(origin.x, bpp, &x) ||
        __builtin_mul_overflow(origin.y, pitch, &y) ||
        __builtin_mul_overflow((NSUInteger)lv.height, pitch, &sliceBytes) ||
        __builtin_mul_overflow(slice, sliceBytes, &sliceOff) ||
        __builtin_add_overflow(sliceOff, (NSUInteger)lv.offset, &sliceOff) ||
        __builtin_add_overflow(x, rowBytes, &end) || end > pitch ||
        __builtin_add_overflow(sliceOff, y, &offset) ||
        __builtin_add_overflow(offset, x, &offset) ||
        !nx_blit_range_fits(texture->_allocSize, offset, pitch, rowBytes, size.height))
        return false;
    if (texture->_tiled) {
        *span = {nil, texture, 0, pitch, (uint32_t)x, (uint32_t)origin.y, true};
        return true;
    }
    *span = {nil, texture, offset, pitch, (uint32_t)x, (uint32_t)origin.y, false};
    return true;
}

} // namespace

typedef void (^NXBlitOperation)(void);

@implementation NXBlitCommandEncoder

+ (BOOL)resolveInstanceMethod:(SEL)selector
{
    if (nx_install_protocol_stub(self, @protocol(MTLBlitCommandEncoder), selector) ||
        nx_install_protocol_stub(self, @protocol(MTLCommandEncoder), selector))
        return YES;
    if (nx_install_catchall_stub(self, selector))
        return YES;
    return [super resolveInstanceMethod:selector];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (void)endEncoding { _ended = YES; }
- (void)updateFence:(id<MTLFence>)fence { (void)fence; }
- (void)waitForFence:(id<MTLFence>)fence { (void)fence; }
- (void)memoryBarrier { }

- (void)nx_recordOperation:(NXBlitOperation)operation
{
    if (_ended || _error)
        return;
    if (!_operations)
        _operations = [NSMutableArray new];
    [_operations addObject:[operation copy]];
}

- (void)nx_recordWrittenTexture:(NXTexture *)tex
{
    if (!tex || !tex->_surface)
        return;
    const uint32_t sid = IOSurfaceGetID(tex->_surface);
    if (!sid)
        return;
    if (!_writtenSurfaceIDs)
        _writtenSurfaceIDs = [NSMutableSet new];
    [_writtenSurfaceIDs addObject:@(sid)];
}

- (void)nx_recordCopyFrom:(const NXBlitSpan &)source to:(const NXBlitSpan &)destination
                rowBytes:(NSUInteger)rowBytes rows:(NSUInteger)rows
{
    if (destination.texture)
        [self nx_recordWrittenTexture:destination.texture];
    const NXBlitSpan sourceSpan = source;
    const NXBlitSpan destinationSpan = destination;
    [self nx_recordOperation:^{
        uint8_t *src = sourceSpan.address();
        uint8_t *dst = destinationSpan.address();
        /* 大尺寸单级 2D 纹理拷贝（>= 64 KiB、不同 BO）优先走专用 Copy/BLT 引擎
         * （I915_EXEC_BLT / GFX125_XY_BLOCK_COPY_BLT），免去 CPU Tile4 swizzle。 */
        if (sourceSpan.texture && destinationSpan.texture &&
            sourceSpan.texture->_bo && destinationSpan.texture->_bo &&
            sourceSpan.texture->_bo != destinationSpan.texture->_bo &&
            sourceSpan.texture.mipmapLevelCount == 1 &&
            destinationSpan.texture.mipmapLevelCount == 1 &&
            sourceSpan.texture->_arrayLength <= 1 &&
            destinationSpan.texture->_arrayLength <= 1 &&
            sourceSpan.texture->_pixelFormat == destinationSpan.texture->_pixelFormat &&
            (sourceSpan.tiled || destinationSpan.tiled) &&
            rowBytes * rows >= (64u << 10) &&
            _device && _device->_dev) {
            const uint32_t bpp = sourceSpan.texture->_bpp ? sourceSpan.texture->_bpp : 4u;
            const bool sameSurf = sourceSpan.texture->_surface && destinationSpan.texture->_surface &&
                IOSurfaceGetID(sourceSpan.texture->_surface) == IOSurfaceGetID(destinationSpan.texture->_surface);
            if (!sameSurf && (rowBytes % bpp) == 0 && (sourceSpan.originXByte % bpp) == 0 &&
                (destinationSpan.originXByte % bpp) == 0) {
                nx_cmd_blt_copy_params bp{};
                bp.src.addr = nx_bo_gpu_addr(sourceSpan.texture->_bo);
                bp.src.width = (uint32_t)sourceSpan.texture->_width;
                bp.src.height = (uint32_t)sourceSpan.texture->_height;
                bp.src.pitch = (uint32_t)sourceSpan.pitch;
                bp.src.tiled = sourceSpan.tiled ? 1u : 0u;
                bp.dst.addr = nx_bo_gpu_addr(destinationSpan.texture->_bo);
                bp.dst.width = (uint32_t)destinationSpan.texture->_width;
                bp.dst.height = (uint32_t)destinationSpan.texture->_height;
                bp.dst.pitch = (uint32_t)destinationSpan.pitch;
                bp.dst.tiled = destinationSpan.tiled ? 1u : 0u;
                bp.src_x = sourceSpan.originXByte / bpp;
                bp.src_y = sourceSpan.originY;
                bp.dst_x = destinationSpan.originXByte / bpp;
                bp.dst_y = destinationSpan.originY;
                bp.width = (uint32_t)(rowBytes / bpp);
                bp.height = (uint32_t)rows;
                bp.bpp = bpp;
                if ([_device nx_ensureComputeScratchNeedState:NO
                                                    needTable:NO
                                                    needBytes:NO
                                                   batchBytes:4096
                                                        error:NULL]) {
                    nx_cmd_buf *cb = _device->_computeCmdBuf;
                    nx_bo *batch = _device->_computeBatchBO;
                    nx_cmd_reset(cb);
                    if (cb && batch && nx_cmd_blt_copy(cb, &bp) == 0 && nx_cmd_blt_end(cb) == 0) {
                        __sync_synchronize();
                        nx_bo *bos[3] = { sourceSpan.texture->_bo, destinationSpan.texture->_bo, batch };
                        uint8_t wr[3] = { 0, 1, 0 };
                        nx_submit sub{};
                        sub.ring = NX_RING_COPY;
                        sub.cmd = nx_cmd_data(cb);
                        sub.cmd_dwords = nx_cmd_len(cb);
                        sub.bos = bos;
                        sub.n_bos = 3;
                        sub.bo_writable = wr;
                        char berr[128] = {};
                        const int r = nx_submit_exec(_device->_dev, &sub, berr, sizeof(berr));
                        if (r == 0)
                            return;
                        nx_oslog_msg("blt-copy fallback to CPU (%s)", berr);
                    }
                }
            }
        }
        if (sourceSpan.tiled || destinationSpan.tiled) {
            if (sourceSpan.tiled && !destinationSpan.tiled) {
                nx_tile4_copy_tiled_to_linear(dst, (uint32_t)destinationSpan.pitch,
                                              src, (uint32_t)sourceSpan.pitch,
                                              sourceSpan.originXByte, sourceSpan.originY,
                                              (uint32_t)rowBytes, (uint32_t)rows);
            } else if (!sourceSpan.tiled && destinationSpan.tiled) {
                nx_tile4_copy_linear_to_tiled(dst, (uint32_t)destinationSpan.pitch,
                                              src, (uint32_t)sourceSpan.pitch,
                                              destinationSpan.originXByte, destinationSpan.originY,
                                              (uint32_t)rowBytes, (uint32_t)rows);
            } else {
                const bool sameTex = sourceSpan.texture == destinationSpan.texture;
                uint8_t *tmp = sameTex ? (uint8_t *)malloc(rowBytes * rows) : nullptr;
                if (tmp) {
                    nx_tile4_copy_tiled_to_linear(tmp, (uint32_t)rowBytes,
                                                  src, (uint32_t)sourceSpan.pitch,
                                                  sourceSpan.originXByte, sourceSpan.originY,
                                                  (uint32_t)rowBytes, (uint32_t)rows);
                    nx_tile4_copy_linear_to_tiled(dst, (uint32_t)destinationSpan.pitch,
                                                  tmp, (uint32_t)rowBytes,
                                                  destinationSpan.originXByte, destinationSpan.originY,
                                                  (uint32_t)rowBytes, (uint32_t)rows);
                    free(tmp);
                } else {
                    for (NSUInteger r = 0; r < rows; r++) {
                        uint8_t rowBuf[4096];
                        for (NSUInteger x = 0; x < rowBytes; x += sizeof(rowBuf)) {
                            const uint32_t n = (uint32_t)std::min<NSUInteger>(rowBytes - x, sizeof(rowBuf));
                            nx_tile4_copy_tiled_to_linear(rowBuf, n, src, (uint32_t)sourceSpan.pitch,
                                                          sourceSpan.originXByte + (uint32_t)x,
                                                          sourceSpan.originY + (uint32_t)r, n, 1);
                            nx_tile4_copy_linear_to_tiled(dst, (uint32_t)destinationSpan.pitch, rowBuf, n,
                                                          destinationSpan.originXByte + (uint32_t)x,
                                                          destinationSpan.originY + (uint32_t)r, n, 1);
                        }
                    }
                }
            }
            return;
        }
        const bool sameTexture = sourceSpan.texture &&
            (sourceSpan.texture == destinationSpan.texture ||
             (destinationSpan.texture && sourceSpan.texture->_surface && destinationSpan.texture->_surface &&
              IOSurfaceGetID(sourceSpan.texture->_surface) == IOSurfaceGetID(destinationSpan.texture->_surface)));
        for (NSUInteger i = 0; i < rows; i++) {
            const NSUInteger row = sameTexture && destinationSpan.offset > sourceSpan.offset ? rows - 1 - i : i;
            memmove(dst + row * destinationSpan.pitch, src + row * sourceSpan.pitch, rowBytes);
        }
    }];
}

- (void)fillBuffer:(id<MTLBuffer>)resource range:(NSRange)range value:(uint8_t)value
{
    NXBlitSpan span{};
    if (!nx_blit_buffer(_device, resource, range.location, range.length, range.length, 1, &span)) {
        _error = nx_make_error(@"NativeXe: invalid blit fill buffer or range");
        return;
    }
    [self nx_recordOperation:^{ memset(span.address(), value, range.length); }];
}

- (void)copyFromBuffer:(id<MTLBuffer>)source sourceOffset:(NSUInteger)sourceOffset
             toBuffer:(id<MTLBuffer>)destination destinationOffset:(NSUInteger)destinationOffset
                 size:(NSUInteger)size
{
    NXBlitSpan src{}, dst{};
    if (!nx_blit_buffer(_device, source, sourceOffset, size, size, 1, &src) ||
        !nx_blit_buffer(_device, destination, destinationOffset, size, size, 1, &dst)) {
        _error = nx_make_error(@"NativeXe: invalid blit buffer copy range");
        return;
    }
    [self nx_recordCopyFrom:src to:dst rowBytes:size rows:1];
}

- (void)copyFromTexture:(id<MTLTexture>)source sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel sourceOrigin:(MTLOrigin)sourceOrigin
             sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)destination
       destinationSlice:(NSUInteger)destinationSlice destinationLevel:(NSUInteger)destinationLevel
      destinationOrigin:(MTLOrigin)destinationOrigin
{
    if (!size.width || !size.height)
        return;
    NXBlitSpan src{}, dst{};
    const NSUInteger bpp = nx_mtl_format_bpp(source.pixelFormat);
    if (!bpp ||
        !nx_blit_texture(_device, source, sourceSlice, sourceLevel, sourceOrigin, size, &src) ||
        !nx_blit_texture(_device, destination, destinationSlice, destinationLevel, destinationOrigin, size, &dst) ||
        source.pixelFormat != destination.pixelFormat) {
        _error = nx_make_error(@"NativeXe: invalid blit texture copy region or format");
        return;
    }
    [self nx_recordCopyFrom:src to:dst rowBytes:size.width * bpp rows:size.height];
}

- (void)copyFromTexture:(id<MTLTexture>)source sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel toTexture:(id<MTLTexture>)destination
       destinationSlice:(NSUInteger)destinationSlice destinationLevel:(NSUInteger)destinationLevel
             sliceCount:(NSUInteger)sliceCount levelCount:(NSUInteger)levelCount
{
    if (!sliceCount || !levelCount || source.pixelFormat != destination.pixelFormat) {
        _error = nx_make_error(@"NativeXe: invalid blit whole-texture copy count or format");
        return;
    }
    for (NSUInteger level = 0; level < levelCount; level++) {
        const NSUInteger srcLevel = sourceLevel + level;
        const NSUInteger dstLevel = destinationLevel + level;
        if (srcLevel >= source.mipmapLevelCount || dstLevel >= destination.mipmapLevelCount) {
            _error = nx_make_error(@"NativeXe: blit whole-texture copy level out of range");
            return;
        }
        const NSUInteger sw = source.width >> srcLevel ? source.width >> srcLevel : 1;
        const NSUInteger sh = source.height >> srcLevel ? source.height >> srcLevel : 1;
        const NSUInteger dw = destination.width >> dstLevel ? destination.width >> dstLevel : 1;
        const NSUInteger dh = destination.height >> dstLevel ? destination.height >> dstLevel : 1;
        if (sw != dw || sh != dh) {
            _error = nx_make_error(@"NativeXe: blit whole-texture copy size mismatch");
            return;
        }
        for (NSUInteger slice = 0; slice < sliceCount; slice++) {
            [self copyFromTexture:source sourceSlice:sourceSlice + slice sourceLevel:srcLevel
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(sw, sh, 1) toTexture:destination
                 destinationSlice:destinationSlice + slice destinationLevel:dstLevel
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            if (_error)
                return;
        }
    }
}

- (void)copyFromTexture:(id<MTLTexture>)source toTexture:(id<MTLTexture>)destination
{
    [self copyFromTexture:source sourceSlice:0 sourceLevel:0 toTexture:destination
         destinationSlice:0 destinationLevel:0 sliceCount:1 levelCount:1];
}

- (void)copyFromBuffer:(id<MTLBuffer>)source sourceOffset:(NSUInteger)offset
     sourceBytesPerRow:(NSUInteger)pitch sourceBytesPerImage:(NSUInteger)imagePitch sourceSize:(MTLSize)size
             toTexture:(id<MTLTexture>)destination destinationSlice:(NSUInteger)slice
      destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)origin options:(MTLBlitOption)options
{
    (void)imagePitch; /* The 2D subset transfers one image. */
    if (!size.width || !size.height)
        return;
    NXBlitSpan src{}, dst{};
    const NSUInteger bpp = nx_mtl_format_bpp(destination.pixelFormat);
    if (options != MTLBlitOptionNone || !bpp ||
        !nx_blit_texture(_device, destination, slice, level, origin, size, &dst) ||
        !nx_blit_buffer(_device, source, offset, pitch, size.width * bpp, size.height, &src)) {
        _error = nx_make_error(@"NativeXe: invalid blit buffer-to-texture copy");
        return;
    }
    [self nx_recordCopyFrom:src to:dst rowBytes:size.width * bpp rows:size.height];
}

- (void)copyFromBuffer:(id<MTLBuffer>)source sourceOffset:(NSUInteger)offset
     sourceBytesPerRow:(NSUInteger)pitch sourceBytesPerImage:(NSUInteger)imagePitch sourceSize:(MTLSize)size
             toTexture:(id<MTLTexture>)destination destinationSlice:(NSUInteger)slice
      destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)origin
{
    [self copyFromBuffer:source sourceOffset:offset sourceBytesPerRow:pitch sourceBytesPerImage:imagePitch
              sourceSize:size toTexture:destination destinationSlice:slice destinationLevel:level
       destinationOrigin:origin options:MTLBlitOptionNone];
}

- (void)copyFromTexture:(id<MTLTexture>)source sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
           sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)destination
      destinationOffset:(NSUInteger)offset destinationBytesPerRow:(NSUInteger)pitch
destinationBytesPerImage:(NSUInteger)imagePitch options:(MTLBlitOption)options
{
    (void)imagePitch;
    if (!size.width || !size.height)
        return;
    NXBlitSpan src{}, dst{};
    const NSUInteger bpp = nx_mtl_format_bpp(source.pixelFormat);
    if (options != MTLBlitOptionNone || !bpp ||
        !nx_blit_texture(_device, source, slice, level, origin, size, &src) ||
        !nx_blit_buffer(_device, destination, offset, pitch, size.width * bpp, size.height, &dst)) {
        _error = nx_make_error(@"NativeXe: invalid blit texture-to-buffer copy");
        return;
    }
    [self nx_recordCopyFrom:src to:dst rowBytes:size.width * bpp rows:size.height];
}

- (void)copyFromTexture:(id<MTLTexture>)source sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
           sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)destination
      destinationOffset:(NSUInteger)offset destinationBytesPerRow:(NSUInteger)pitch
destinationBytesPerImage:(NSUInteger)imagePitch
{
    [self copyFromTexture:source sourceSlice:slice sourceLevel:level sourceOrigin:origin sourceSize:size
                 toBuffer:destination destinationOffset:offset destinationBytesPerRow:pitch
 destinationBytesPerImage:imagePitch options:MTLBlitOptionNone];
}

- (void)generateMipmapsForTexture:(id<MTLTexture>)texture
{
    if (![texture isKindOfClass:[NXTexture class]] || texture.device != _device) {
        _error = nx_make_error(@"NativeXe: invalid blit generateMipmaps texture");
        return;
    }
    NXTexture *t = (NXTexture *)texture;
    if (t->_mipmapLevels <= 1 || !t->_cpu ||
        (t->_pixelFormat != MTLPixelFormatBGRA8Unorm && t->_pixelFormat != MTLPixelFormatRGBA8Unorm)) {
        _error = nx_make_error(@"NativeXe: generateMipmaps requires a mipmapped 8-bit unorm color texture");
        return;
    }
    [self nx_recordWrittenTexture:t];
    [self nx_recordOperation:^{
        for (NSUInteger level = 1; level < t->_mipmapLevels; level++) {
            const nx_cmd_texture_level &src = t->_levels[level - 1];
            const nx_cmd_texture_level &dst = t->_levels[level];
            const uint8_t *sp = (const uint8_t *)t->_cpu + src.offset;
            uint8_t *dp = (uint8_t *)t->_cpu + dst.offset;
            for (uint32_t y = 0; y < dst.height; y++) {
                const uint32_t y0 = y * 2 < src.height ? y * 2 : src.height - 1;
                const uint32_t y1 = y * 2 + 1 < src.height ? y * 2 + 1 : src.height - 1;
                for (uint32_t x = 0; x < dst.width; x++) {
                    const uint32_t x0 = x * 2 < src.width ? x * 2 : src.width - 1;
                    const uint32_t x1 = x * 2 + 1 < src.width ? x * 2 + 1 : src.width - 1;
                    const uint8_t *a = sp + (NSUInteger)y0 * src.pitch + x0 * 4;
                    const uint8_t *b = sp + (NSUInteger)y0 * src.pitch + x1 * 4;
                    const uint8_t *c = sp + (NSUInteger)y1 * src.pitch + x0 * 4;
                    const uint8_t *d = sp + (NSUInteger)y1 * src.pitch + x1 * 4;
                    uint8_t *out = dp + (NSUInteger)y * dst.pitch + x * 4;
                    for (unsigned ch = 0; ch < 4; ch++)
                        out[ch] = (uint8_t)((a[ch] + b[ch] + c[ch] + d[ch] + 2) >> 2);
                }
            }
        }
    }];
}

- (void)synchronizeResource:(id<MTLResource>)resource
{
    if (resource.device != _device)
        _error = nx_make_error(@"NativeXe: cannot synchronize a resource from another device");
    /* Earlier GPU submissions have already completed and flushed their writes. */
}

- (void)synchronizeTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level
{
    if (level || (texture && slice >= (texture.arrayLength ? texture.arrayLength : 1)))
        _error = nx_make_error(@"NativeXe: invalid blit synchronization slice or level");
    else
        [self synchronizeResource:texture];
}

- (int)nx_executeWithError:(NSError **)err
{
    if (_error || !_ended) {
        if (err)
            *err = _error ?: nx_make_error(@"NativeXe: blit encoder was not ended");
        return -EINVAL;
    }
    for (NXBlitOperation operation in _operations)
        operation();
    __sync_synchronize();
    return 0;
}

@end
