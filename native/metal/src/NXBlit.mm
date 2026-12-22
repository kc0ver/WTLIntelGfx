// SPDX-License-Identifier: BSD-2-Clause
// Linear CPU blits executed in command-buffer order between synchronous GPU submissions.

#import "NXMetal.h"

#include <errno.h>
#include <string.h>

namespace {

struct NXBlitSpan {
    NXBuffer *buffer;
    NXTexture *texture;
    NSUInteger offset;
    NSUInteger pitch;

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
    *span = {buffer, nil, offset, pitch};
    return true;
}

bool nx_blit_texture(NXDevice *device, id<MTLTexture> resource, NSUInteger slice, NSUInteger level,
                      MTLOrigin origin, MTLSize size, NXBlitSpan *span)
{
    if (![resource isKindOfClass:[NXTexture class]] || resource.device != device ||
        slice || level || origin.z || size.depth != 1)
        return false;
    NXTexture *texture = (NXTexture *)resource;
    if (origin.x > texture->_width || size.width > texture->_width - origin.x ||
        origin.y > texture->_height || size.height > texture->_height - origin.y)
        return false;
    NSUInteger rowBytes, x, y, end, offset;
    const NSUInteger pitch = texture->_bytesPerRow;
    if (__builtin_mul_overflow(size.width, 4u, &rowBytes) ||
        __builtin_mul_overflow(origin.x, 4u, &x) ||
        __builtin_mul_overflow(origin.y, pitch, &y) ||
        __builtin_add_overflow(x, rowBytes, &end) || end > pitch ||
        __builtin_add_overflow(y, x, &offset) ||
        !nx_blit_range_fits(texture->_allocSize, offset, pitch, rowBytes, size.height))
        return false;
    *span = {nil, texture, offset, pitch};
    return true;
}

} // namespace

typedef void (^NXBlitOperation)(void);

@implementation NXBlitCommandEncoder

+ (BOOL)resolveInstanceMethod:(SEL)selector
{
    if (nx_install_protocol_stub(self, @protocol(MTLCommandEncoder), selector))
        return YES;
    return [super resolveInstanceMethod:selector];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (void)endEncoding { _ended = YES; }

- (void)nx_recordOperation:(NXBlitOperation)operation
{
    if (_ended || _error)
        return;
    if (!_operations)
        _operations = [NSMutableArray new];
    [_operations addObject:[operation copy]];
}

- (void)nx_recordCopyFrom:(const NXBlitSpan &)source to:(const NXBlitSpan &)destination
                rowBytes:(NSUInteger)rowBytes rows:(NSUInteger)rows
{
    const NXBlitSpan sourceSpan = source;
    const NXBlitSpan destinationSpan = destination;
    [self nx_recordOperation:^{
        uint8_t *src = sourceSpan.address();
        uint8_t *dst = destinationSpan.address();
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
    if (!nx_blit_texture(_device, source, sourceSlice, sourceLevel, sourceOrigin, size, &src) ||
        !nx_blit_texture(_device, destination, destinationSlice, destinationLevel, destinationOrigin, size, &dst) ||
        source.pixelFormat != destination.pixelFormat) {
        _error = nx_make_error(@"NativeXe: invalid blit texture copy region or format");
        return;
    }
    [self nx_recordCopyFrom:src to:dst rowBytes:size.width * 4 rows:size.height];
}

- (void)copyFromTexture:(id<MTLTexture>)source sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel toTexture:(id<MTLTexture>)destination
       destinationSlice:(NSUInteger)destinationSlice destinationLevel:(NSUInteger)destinationLevel
             sliceCount:(NSUInteger)sliceCount levelCount:(NSUInteger)levelCount
{
    if (sliceCount != 1 || levelCount != 1 || source.width != destination.width ||
        source.height != destination.height) {
        _error = nx_make_error(@"NativeXe: whole-texture blit requires matching single-level 2D textures");
        return;
    }
    [self copyFromTexture:source sourceSlice:sourceSlice sourceLevel:sourceLevel sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(source.width, source.height, 1) toTexture:destination
         destinationSlice:destinationSlice destinationLevel:destinationLevel destinationOrigin:MTLOriginMake(0, 0, 0)];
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
    if (options != MTLBlitOptionNone ||
        !nx_blit_texture(_device, destination, slice, level, origin, size, &dst) ||
        !nx_blit_buffer(_device, source, offset, pitch, size.width * 4, size.height, &src)) {
        _error = nx_make_error(@"NativeXe: invalid blit buffer-to-texture copy");
        return;
    }
    [self nx_recordCopyFrom:src to:dst rowBytes:size.width * 4 rows:size.height];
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
    if (options != MTLBlitOptionNone ||
        !nx_blit_texture(_device, source, slice, level, origin, size, &src) ||
        !nx_blit_buffer(_device, destination, offset, pitch, size.width * 4, size.height, &dst)) {
        _error = nx_make_error(@"NativeXe: invalid blit texture-to-buffer copy");
        return;
    }
    [self nx_recordCopyFrom:src to:dst rowBytes:size.width * 4 rows:size.height];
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

- (void)synchronizeResource:(id<MTLResource>)resource
{
    if (resource.device != _device)
        _error = nx_make_error(@"NativeXe: cannot synchronize a resource from another device");
    /* Earlier GPU submissions have already completed and flushed their writes. */
}

- (void)synchronizeTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level
{
    if (slice || level)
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
