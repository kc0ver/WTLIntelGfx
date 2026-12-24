// SPDX-License-Identifier: BSD-2-Clause
// Exercise the system compositor without involving WindowServer.
#import "include/nx_test_device.h"
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>

int main(void)
{
    @autoreleasepool {
        const NSUInteger size = 64;
        id<MTLDevice> device = nx_test_device();
        id<MTLCommandQueue> queue = [device newCommandQueue];
        MTLTextureDescriptor *desc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
            width:size height:size mipmapped:NO];
        desc.storageMode = MTLStorageModeShared;
        desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
        if (!texture || !queue) {
            fprintf(stderr, "m3_quartzcore: setup failed\n");
            return 2;
        }
        CARenderer *renderer = [CARenderer rendererWithMTLTexture:texture
                    options:nil];
        if (!renderer) {
            fprintf(stderr, "m3_quartzcore: renderer unavailable\n");
            return 2;
        }
        const CGRect area = CGRectMake(0, 0, size, size);
        CALayer *root = [CALayer layer];
        root.frame = area;
        /* 不用 root.opaque = YES：图层有 setNeedsDisplay 但没有自定义绘制，
         * QuartzCore 会建出空的 backing store；opaque=YES 时它会认为 contents
         * 不透明覆盖整个图层而跳过 backgroundColor 填充（CA 的 CPU 参考路径
         * renderInContext: 同样是这个结果）。sRGB 颜色保证回读像素与期望值逐位一致。 */
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGColorRef red = CGColorCreate(srgb, (CGFloat[]){ 1, 0, 0, 1 });
        root.backgroundColor = red;
        CGColorRelease(red);
        CALayer *child = [CALayer layer];
        child.frame = CGRectMake(16, 16, 32, 32);
        child.cornerRadius = 4;
        CGColorRef green = CGColorCreate(srgb, (CGFloat[]){ 0, 1, 0, 1 });
        child.backgroundColor = green;
        CGColorRelease(green);
        CGColorSpaceRelease(srgb);
        [root addSublayer:child];
        [child setNeedsDisplay];
        [root setNeedsDisplay];
        renderer.layer = root;
        renderer.bounds = area;
        [CATransaction flush];
        for (unsigned frame = 0; frame < 3; frame++) {
            [renderer beginFrameAtTime:CACurrentMediaTime() timeStamp:NULL];
            [renderer addUpdateRect:area];
            [renderer render];
            [renderer endFrame];
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
        }
        id<MTLCommandBuffer> drain = [queue commandBuffer];
        [drain commit];
        [drain waitUntilCompleted];
        if (drain.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "m3_quartzcore: command queue error: %s\n",
                    drain.error.localizedDescription.UTF8String ?: "unknown");
            return 1;
        }
        uint32_t corner = 0, center = 0;
        [texture getBytes:&corner bytesPerRow:sizeof(corner)
               fromRegion:MTLRegionMake2D(2, 2, 1, 1) mipmapLevel:0];
        [texture getBytes:&center bytesPerRow:sizeof(center)
               fromRegion:MTLRegionMake2D(32, 32, 1, 1) mipmapLevel:0];
        printf("m3_quartzcore: corner=%#010x center=%#010x\n", corner, center);
        const int ok = corner == 0xffff0000u && center == 0xff00ff00u;
        if (ok)
            puts("m3_quartzcore: PASS");
        return !ok;
    }
}
