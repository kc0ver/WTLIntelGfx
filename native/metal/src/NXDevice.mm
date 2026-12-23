// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXDevice / NXLibrary / NXFunction / NXComputePipelineState（M1 compute）。

#import "NXMetal.h"

#import <IOKit/IOKitLib.h>
#import <os/log.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <algorithm>
#include <errno.h>
#include <fnmatch.h>
#include <map>
#include <sys/sysctl.h>
#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vector>

int nx_log_enabled(void)
{
    static int cached = -1;
    if (cached < 0) {
        const char *v = getenv("NX_LOG");
        cached = (v && *v && strcmp(v, "0") != 0) ? 1 : 0;
    }
    return cached;
}

void nx_log_msg(const char *fmt, ...)
{
    if (!nx_log_enabled())
        return;
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "NativeXe: ");
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
}

void nx_oslog_msg(const char *fmt, ...)
{
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    os_log(OS_LOG_DEFAULT, "NativeXe: %{public}s", buf);
}

id nx_fail(NSError **out, NSString *msg)
{
    nx_log_msg("error: %s", msg.UTF8String ?: "?");
    nx_oslog_msg("error: %s", msg.UTF8String ?: "?");
    if (out)
        *out = nx_make_error(msg);
    return nil;
}

static bool nx_accel_armed(void)
{
    int v = 0;
    size_t n = sizeof(v);
    if (sysctlbyname("debug.xegfx_stage", &v, &n, NULL, 0) == 0 && v >= 7)
        return true;
    v = 0;
    n = sizeof(v);
    if (sysctlbyname("debug.nvaccelfb", &v, &n, NULL, 0) == 0 && v != 0)
        return true;
    return false;
}

static bool nx_process_allowed(const char *me)
{
    /* 进程内加载测试插件时放行（NX_TEST_PLUGIN 由测试 harness 设置）。 */
    if (getenv("NX_TEST_PLUGIN"))
        return true;
    if (!me || !*me)
        return false;
    FILE *f = fopen("/Library/GPUBundles/nvmtl-allow.txt", "r");
    if (!f)
        f = fopen("/Library/Extensions/nvmtl-allow.txt", "r");
    if (!f) {
        nx_log_msg("allow-list unreadable: no device for %s", me);
        return false;
    }
    char line[256];
    bool allowed = false;
    const bool armed = nx_accel_armed();
    while (fgets(line, sizeof(line), f)) {
        char *nl = strpbrk(line, "\r\n");
        if (nl)
            *nl = '\0';
        char *p = line;
        while (*p == ' ' || *p == '\t')
            p++;
        if (!*p || *p == '#')
            continue;
        bool deny = false;
        if (*p == '-' || *p == '+') {
            deny = (*p == '-');
            p++;
            while (*p == ' ' || *p == '\t')
                p++;
        }
        bool armed_only = false;
        if (*p == '!') {
            armed_only = true;
            p++;
            while (*p == ' ' || *p == '\t')
                p++;
        }
        if (fnmatch(p, me, 0) != 0)
            continue;
        if (deny) {
            allowed = false;
            break;
        }
        if (armed_only && !armed) {
            nx_log_msg("'%s' is armed-only and accelerator is not armed: no device", me);
            allowed = false;
            break;
        }
        allowed = true;
        break;
    }
    fclose(f);
    if (!allowed) {
        nx_log_msg("not allow-listed: no device for %s", me);
        nx_oslog_msg("not allow-listed: no device for %s", me);
    } else {
        nx_oslog_msg("allow-listed: device for %s", me);
    }
    return allowed;
}

@implementation NXDevice

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLDevice), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

+ (void)load
{
    os_log(OS_LOG_DEFAULT, "NativeXe: NXDevice +load (pid %d)", getpid());
}

- (instancetype)initWithAcceleratorPort:(mach_port_t)port
{
    self = [super initWithAcceleratorPort:port];
    if (!self)
        return nil;
    if (!nx_process_allowed(getprogname()))
        return nil;
    _accelPort = port;
    nx_devinfo_init_arc130t(&_devinfo);

    char err[256] = {};
    _dev = nx_device_open(NULL, err, sizeof(err));
    if (!_dev) {
        nx_log_msg("initWithAcceleratorPort: backend open failed: %s", err);
        return nil;
    }
    nx_log_msg("device ready: Intel Arc 130T (NativeXe), chipset 0x%04x", 0x7d51);
    _execQueue = dispatch_queue_create("org.nativexe.exec", DISPATCH_QUEUE_SERIAL);
    // Metal validates descriptors against the inherited limit table.
    if ([MTLIOAccelDevice instancesRespondToSelector:@selector(initLimits)])
        [super initLimits];
    return self;
}

- (void)dealloc
{
    if (_dev)
        nx_device_close(_dev);
    _dev = NULL;
}

- (NSString *)name { return @"Intel Arc 130T (NativeXe)"; }
- (uint64_t)registryID { return 0x7d51; }
- (BOOL)isLowPower { return NO; }
- (BOOL)isHeadless { return NO; }
- (BOOL)hasUnifiedMemory { return YES; }
- (uint64_t)recommendedMaxWorkingSetSize { return (uint64_t)8 << 30; }
- (NSUInteger)maxBufferLength { return (NSUInteger)1 << 32; }
- (MTLSize)maxThreadsPerThreadgroup { return MTLSizeMake(1024, 1024, 64); }
- (MTLReadWriteTextureTier)readWriteTextureSupport { return MTLReadWriteTextureTier1; }
- (MTLArgumentBuffersTier)argumentBuffersSupport { return MTLArgumentBuffersTier1; }
- (BOOL)isDepth24Stencil8PixelFormatSupported { return YES; }
- (BOOL)isRemovable { return NO; }

- (BOOL)supportsFamily:(MTLGPUFamily)gpuFamily
{
    switch (gpuFamily) {
    case MTLGPUFamilyCommon1:
    case MTLGPUFamilyCommon2:
    case MTLGPUFamilyCommon3:
    case MTLGPUFamilyMac2:
        return YES;
    default:
        return NO;
    }
}

- (BOOL)supportsFeatureSet:(MTLFeatureSet)featureSet
{
    return featureSet <= MTLFeatureSet_macOS_GPUFamily1_v4;
}

- (id<MTLCommandQueue>)newCommandQueue
{
    NXCommandQueue *q = [NXCommandQueue new];
    q->_device = self;
    return q;
}

- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)maxCount
{
    (void)maxCount;
    return [self newCommandQueue];
}

- (id<MTLCommandQueue>)newCommandQueueWithDescriptor:(MTLCommandQueueDescriptor *)descriptor
{
    (void)descriptor;
    return [self newCommandQueue];
}

- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
    if (!_dev || length == 0)
        return nil;
    return [[NXBuffer alloc] initWithDevice:self length:length options:options];
}

- (id<MTLBuffer>)newBufferWithBytes:(const void *)pointer length:(NSUInteger)length
                            options:(MTLResourceOptions)options
{
    id<MTLBuffer> b = [self newBufferWithLength:length options:options];
    if (b && pointer)
        memcpy([b contents], pointer, length);
    return b;
}

- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length
                                  options:(MTLResourceOptions)options
                              deallocator:(void (^)(void *, NSUInteger))deallocator
{
    // M1 先拷贝一份（不共享调用方页）；deallocator 暂不调用。
    (void)deallocator;
    return [self newBufferWithBytes:pointer length:length options:options];
}

- (id<MTLLibrary>)nx_newLibraryWithData:(NSData *)bytes error:(NSError **)err
{
    if (!bytes || bytes.length < 4)
        return nx_fail(err, @"NativeXe: empty metallib");
    char e[512] = {};
    nx_air_module *m = nx_air_parse(bytes.bytes, bytes.length, e, sizeof(e));
    if (!m)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: AIR parse failed: %s", e]);
    NXLibrary *lib = [NXLibrary new];
    lib->_device = self;
    lib->_module = m;
    lib->_data = [bytes copy];
    nx_log_msg("library: %zu functions from %lu bytes", nx_air_function_count(m),
               (unsigned long)bytes.length);
    return lib;
}

- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)err
{
    NSData *bytes = [NSData dataWithData:(NSData *)data];
    return [self nx_newLibraryWithData:bytes error:err];
}

- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)err
{
    NSData *bytes = url.isFileURL ? [NSData dataWithContentsOfURL:url]
                                  : [NSData dataWithContentsOfFile:url.path];
    if (!bytes)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: cannot read %@", url]);
    return [self nx_newLibraryWithData:bytes error:err];
}

- (id<MTLLibrary>)newLibraryWithFile:(NSString *)filepath error:(NSError **)err
{
    NSData *bytes = [NSData dataWithContentsOfFile:filepath];
    if (!bytes)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: cannot read %@", filepath]);
    return [self nx_newLibraryWithData:bytes error:err];
}

- (id<MTLLibrary>)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)options
                                 error:(NSError **)err
{
    if (err)
        *err = nil;
    if (!source)
        return nx_fail(err, @"NativeXe: nil source");
    /* 用 MTLIOAccelDevice（super）的系统 Metal 编译器把 MSL 编成 MTLB 容器，
     * 再取出 libraryDataContents 交给 AIR→NIR。与上游 plugin/NVMTLDevice.m 同法。 */
    struct objc_super sup = { self, class_getSuperclass(object_getClass(self)) };
    NSError *super_err = nil;
    id apple = ((id (*)(struct objc_super *, SEL, id, id, NSError **))objc_msgSendSuper)(
        &sup, @selector(newLibraryWithSource:options:error:), source, options, &super_err);
    if (!apple) {
        if (err && super_err) {
            *err = super_err;
            return nil;
        }
        return nx_fail(err, super_err ? super_err.localizedDescription
                                      : @"NativeXe: system Metal source compiler failed");
    }
    SEL sel = sel_registerName("libraryDataContents");
    if (![apple respondsToSelector:sel])
        return nx_fail(err, @"NativeXe: compiler result has no libraryDataContents");
    NSData *mtlb = ((id (*)(id, SEL))objc_msgSend)(apple, sel);
    if (![mtlb isKindOfClass:[NSData class]] || mtlb.length < 4)
        return nx_fail(err, @"NativeXe: compiler result is not a metallib");
    return [self nx_newLibraryWithData:mtlb error:err];
}

- (void)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)options
           completionHandler:(MTLNewLibraryCompletionHandler)completionHandler
{
    NSError *e = nil;
    id<MTLLibrary> lib = [self newLibraryWithSource:source options:options error:&e];
    if (completionHandler) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            completionHandler(lib, e);
        });
    }
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                                              error:(NSError **)err
{
    if (![computeFunction isKindOfClass:[NXFunction class]])
        return nx_fail(err, @"NativeXe: function is not from this device");
    NXComputePipelineState *ps = [NXComputePipelineState new];
    ps->_function = (NXFunction *)computeFunction;
    ps->_device = self;
    const uint32_t default_ls[3] = { 64, 1, 1 };
    if ([ps nx_ensureCompiledForLocalSize:default_ls error:err] != 0)
        return nil;
    return ps;
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                                             options:(MTLPipelineOption)options
                                                          reflection:(MTLAutoreleasedComputePipelineReflection *)reflection
                                                               error:(NSError **)err
{
    (void)options;
    if (reflection)
        *reflection = nil;
    return [self newComputePipelineStateWithFunction:computeFunction error:err];
}

- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                          completionHandler:(MTLNewComputePipelineStateCompletionHandler)completionHandler
{
    NSError *e = nil;
    id<MTLComputePipelineState> ps = [self newComputePipelineStateWithFunction:computeFunction error:&e];
    if (completionHandler) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            completionHandler(ps, e);
        });
    }
}

- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                    options:(MTLPipelineOption)options
                          completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)completionHandler
{
    (void)options;
    NSError *e = nil;
    id<MTLComputePipelineState> ps = [self newComputePipelineStateWithFunction:computeFunction error:&e];
    if (completionHandler) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            completionHandler(ps, nil, e);
        });
    }
}

// ---- MTLDevice 私有 SPI：系统 Metal 编译器（_MTLGetMTLCompilerLLVMVersionForDevice）
// 会查询这些选择器；值按 Arc 130T（Xe-LPG+）如实填写，M1 只用到编译必要的部分。 ----
- (NSUInteger)featureProfile { return 10002; }
- (NSUInteger)doubleFPConfig { return 0; }
- (NSUInteger)singleFPConfig { return 0; }
- (NSUInteger)halfFPConfig { return 0; }
- (NSUInteger)getTimestampFrequency { return 1000000000ULL; }
- (BOOL)metalAssertionsEnabled { return NO; }
- (void)setMetalAssertionsEnabled:(BOOL)enabled { (void)enabled; }
- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)format { (void)format; return 256; }
- (MTLSize)tileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format
                       sampleCount:(NSUInteger)samples
{
    (void)type; (void)format; (void)samples;
    return MTLSizeMake(32, 32, 1);
}
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format
                             sampleCount:(NSUInteger)samples
{
    (void)type; (void)format; (void)samples;
    return MTLSizeMake(32, 32, 1);
}
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format
                             sampleCount:(NSUInteger)samples sparsePageSize:(MTLSparsePageSize)pageSize
{
    (void)type; (void)format; (void)samples; (void)pageSize;
    return MTLSizeMake(32, 32, 1);
}
- (BOOL)areRasterOrderGroupsSupported { return NO; }
- (BOOL)supports32BitFloatFiltering { return YES; }
- (uint64_t)maxTransferRate { return 0; }
- (MTLDeviceLocation)location { return MTLDeviceLocationBuiltIn; }
- (NSUInteger)locationNumber { return 0; }
- (NSUInteger)resourcePatchingTypeForResourceType:(NSUInteger)type { (void)type; return 0; }
- (void)reserveResourceIndicesForResourceType:(NSUInteger)type indices:(NSUInteger *)indices
                                   indexCount:(NSUInteger)count
{
    (void)type; (void)indices; (void)count;
}
- (void)receive:(id)obj { (void)obj; }

- (id)newDefaultLibrary { return nil; }
- (id)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)err { (void)bundle; return nx_fail(err, @"not implemented (M1)"); }
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
{
    NXTexture *t = [[NXTexture alloc] initWithDevice:self descriptor:descriptor];
    if (!t)
        nx_log_msg("newTextureWithDescriptor: failed (fmt=%lu %lux%lu)",
                   (unsigned long)descriptor.pixelFormat,
                   (unsigned long)descriptor.width, (unsigned long)descriptor.height);
    return t;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                 iosurface:(IOSurfaceRef)surface
                                     plane:(NSUInteger)plane
{
    NXTexture *t = [[NXTexture alloc] initWithDevice:self descriptor:descriptor
                                           iosurface:surface plane:plane];
    if (!t)
        nx_log_msg("newTextureWithDescriptor:iosurface:plane: failed");
    return t;
}
- (id<MTLFence>)newFence
{
    NXFence *fence = [NXFence new];
    fence->_device = self;
    return fence;
}

- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)descriptor
{
    if (!descriptor || descriptor.minFilter > MTLSamplerMinMagFilterLinear ||
        descriptor.magFilter > MTLSamplerMinMagFilterLinear ||
        descriptor.mipFilter > MTLSamplerMipFilterLinear ||
        descriptor.sAddressMode > MTLSamplerAddressModeClampToBorderColor ||
        descriptor.tAddressMode > MTLSamplerAddressModeClampToBorderColor ||
        descriptor.rAddressMode > MTLSamplerAddressModeClampToBorderColor ||
        descriptor.maxAnisotropy < 1 || descriptor.maxAnisotropy > 16 ||
        descriptor.borderColor > MTLSamplerBorderColorOpaqueWhite ||
        descriptor.compareFunction != MTLCompareFunctionNever ||
        descriptor.reductionMode != MTLSamplerReductionModeWeightedAverage ||
        descriptor.supportArgumentBuffers)
        return nil;
    const double lodMin = descriptor.lodMinClamp;
    const double lodMax = descriptor.lodMaxClamp;
    const double lodBias = descriptor.lodBias;
    if (!isfinite(lodMin) || !isfinite(lodMax) || !isfinite(lodBias) ||
        lodMin < 0 || lodMax < lodMin)
        return nil;
    auto clampd = [](double v, double lo, double hi) {
        return (float)(v < lo ? lo : v > hi ? hi : v);
    };
    NXSamplerState *sampler = [NXSamplerState new];
    sampler->_device = self;
    sampler->_label = [descriptor.label copy];
    sampler->_normalized = descriptor.normalizedCoordinates ? YES : NO;
    sampler->_minLinear = descriptor.minFilter == MTLSamplerMinMagFilterLinear;
    sampler->_magLinear = descriptor.magFilter == MTLSamplerMinMagFilterLinear;
    sampler->_mipFilter = (uint8_t)descriptor.mipFilter;
    sampler->_address[0] = (uint8_t)descriptor.sAddressMode;
    sampler->_address[1] = (uint8_t)descriptor.tAddressMode;
    sampler->_address[2] = (uint8_t)descriptor.rAddressMode;
    sampler->_borderColor = (uint8_t)descriptor.borderColor;
    sampler->_maxAnisotropy = (uint8_t)descriptor.maxAnisotropy;
    sampler->_lodMin = clampd(lodMin, 0.0, 14.0);
    sampler->_lodMax = std::max(sampler->_lodMin, clampd(lodMax, 0.0, 14.0));
    sampler->_lodBias = clampd(lodBias, -16.0, 15.996);
    return sampler;
}
static bool nx_blend_factor(MTLBlendFactor factor, bool source, nx_cmd_blend_factor *out)
{
    constexpr nx_cmd_blend_factor factors[] = {
        NX_BLEND_ZERO, NX_BLEND_ONE, NX_BLEND_SRC_COLOR, NX_BLEND_INV_SRC_COLOR,
        NX_BLEND_SRC_ALPHA, NX_BLEND_INV_SRC_ALPHA, NX_BLEND_DST_COLOR, NX_BLEND_INV_DST_COLOR,
        NX_BLEND_DST_ALPHA, NX_BLEND_INV_DST_ALPHA, NX_BLEND_SRC_ALPHA_SATURATE,
        NX_BLEND_CONST_COLOR, NX_BLEND_INV_CONST_COLOR, NX_BLEND_CONST_ALPHA, NX_BLEND_INV_CONST_ALPHA
    };
    static_assert(sizeof(factors) / sizeof(*factors) == MTLBlendFactorOneMinusBlendAlpha + 1);
    if (factor == MTLBlendFactorUnspecialized) {
        *out = source ? NX_BLEND_ONE : NX_BLEND_ZERO;
        return true;
    }
    if (factor >= sizeof(factors) / sizeof(*factors) ||
        (!source && factor == MTLBlendFactorSourceAlphaSaturated))
        return false;
    *out = factors[factor];
    return true;
}

static bool nx_blend_attachment(MTLRenderPipelineColorAttachmentDescriptor *ca, nx_cmd_blend *blend)
{
    const MTLColorWriteMask mask = ca.writeMask == MTLColorWriteMaskUnspecialized
        ? MTLColorWriteMaskAll : ca.writeMask;
    if (mask & ~MTLColorWriteMaskAll)
        return false;
    blend->disable_mask = (!(mask & MTLColorWriteMaskRed) << 0) |
                          (!(mask & MTLColorWriteMaskGreen) << 1) |
                          (!(mask & MTLColorWriteMaskBlue) << 2) |
                          (!(mask & MTLColorWriteMaskAlpha) << 3);
    blend->enabled = ca.blendingEnabled;
    if (!blend->enabled)
        return true;
    constexpr nx_cmd_blend_op ops[] = {
        NX_BLEND_ADD, NX_BLEND_SUBTRACT, NX_BLEND_REVERSE_SUBTRACT,
        NX_BLEND_MIN, NX_BLEND_MAX, NX_BLEND_ADD
    };
    static_assert(sizeof(ops) / sizeof(*ops) == MTLBlendOperationUnspecialized + 1);
    if (ca.rgbBlendOperation >= sizeof(ops) / sizeof(*ops) ||
        ca.alphaBlendOperation >= sizeof(ops) / sizeof(*ops))
        return false;
    blend->rgb_op = ops[ca.rgbBlendOperation];
    blend->alpha_op = ops[ca.alphaBlendOperation];
    return nx_blend_factor(ca.sourceRGBBlendFactor, true, &blend->src_rgb) &&
           nx_blend_factor(ca.destinationRGBBlendFactor, false, &blend->dst_rgb) &&
           nx_blend_factor(ca.sourceAlphaBlendFactor, true, &blend->src_alpha) &&
           nx_blend_factor(ca.destinationAlphaBlendFactor, false, &blend->dst_alpha);
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                                              error:(NSError **)err
{
    if (!descriptor)
        return nx_fail(err, @"NativeXe: nil render pipeline descriptor");
    id<MTLFunction> vf = descriptor.vertexFunction;
    id<MTLFunction> ff = descriptor.fragmentFunction;
    if (![vf isKindOfClass:[NXFunction class]] || ![ff isKindOfClass:[NXFunction class]] ||
        vf.device != self || ff.device != self)
        return nx_fail(err, @"NativeXe: vertex/fragment function is not from this device");
    MTLRenderPipelineColorAttachmentDescriptor *ca = descriptor.colorAttachments[0];
    MTLPixelFormat fmt = ca ? ca.pixelFormat : MTLPixelFormatInvalid;
    if (!nx_mtl_format_renderable(fmt))
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: unsupported pipeline color format %lu",
                             (unsigned long)fmt]);
    if (descriptor.rasterSampleCount != 1 ||
        descriptor.alphaToCoverageEnabled || descriptor.alphaToOneEnabled ||
        !descriptor.rasterizationEnabled)
        return nx_fail(err, @"NativeXe: unsupported render pipeline configuration");
    const MTLPixelFormat depthFmt = descriptor.depthAttachmentPixelFormat;
    const MTLPixelFormat stencilFmt = descriptor.stencilAttachmentPixelFormat;
    const bool depthOk = depthFmt == MTLPixelFormatInvalid ||
                         depthFmt == MTLPixelFormatDepth32Float ||
                         depthFmt == MTLPixelFormatDepth16Unorm ||
                         depthFmt == MTLPixelFormatDepth32Float_Stencil8 ||
                         depthFmt == MTLPixelFormatDepth24Unorm_Stencil8;
    const bool stencilOk = stencilFmt == MTLPixelFormatInvalid ||
                           stencilFmt == MTLPixelFormatStencil8 ||
                           stencilFmt == MTLPixelFormatDepth32Float_Stencil8 ||
                           stencilFmt == MTLPixelFormatDepth24Unorm_Stencil8;
    const bool depthCombined = depthFmt == MTLPixelFormatDepth32Float_Stencil8 ||
                               depthFmt == MTLPixelFormatDepth24Unorm_Stencil8;
    const bool stencilCombined = stencilFmt == MTLPixelFormatDepth32Float_Stencil8 ||
                                 stencilFmt == MTLPixelFormatDepth24Unorm_Stencil8;
    if (!depthOk || !stencilOk ||
        (depthCombined && depthFmt != stencilFmt) ||
        (stencilCombined && depthFmt != stencilFmt))
        return nx_fail(err, @"NativeXe: unsupported or mismatched depth/stencil attachment format");
    for (NSUInteger i = 1; i < 8; i++) {
        if (descriptor.colorAttachments[i].pixelFormat != MTLPixelFormatInvalid)
            return nx_fail(err, @"NativeXe: only color attachment 0 is supported");
    }

    NXRenderPipelineState *ps = [NXRenderPipelineState new];
    if (!nx_blend_attachment(ca, &ps->_blend))
        return nx_fail(err, @"NativeXe: unsupported color write mask or blend configuration");
    ps->_device = self;
    ps->_vertexFunction = (NXFunction *)vf;
    ps->_fragmentFunction = (NXFunction *)ff;
    ps->_pixelFormat = fmt;
    ps->_depthFormat = depthFmt;
    ps->_stencilFormat = stencilFmt;
    ps->_label = [descriptor.label copy];
    if ([ps nx_compileWithError:err] != 0)
        return nil;
    if ((ps->_fs_bin.ps.computed_depth_mode || ps->_fs_bin.ps.computed_stencil) &&
        ((ps->_fs_bin.ps.computed_depth_mode && depthFmt == MTLPixelFormatInvalid) ||
         (ps->_fs_bin.ps.computed_stencil && stencilFmt == MTLPixelFormatInvalid))) {
        return nx_fail(err, @"NativeXe: fragment shader writes depth/stencil without a matching attachment format");
    }
    const uint32_t mask = ps->_vs_bin.vs.attribute_mask;
    if (mask) {
        MTLVertexDescriptor *vertex = descriptor.vertexDescriptor;
        if (!vertex || ps->_vs_bin.vs.input_count > NX_CMD_MAX_VERTEX_ATTRIBUTES)
            return nx_fail(err, @"NativeXe: missing vertex descriptor or too many vertex inputs");
        if (mask & (1u << 31))
            return nx_fail(err, @"NativeXe: vertex attribute index out of range");
        const NSUInteger bufferIndex = vertex.attributes[__builtin_ctz(mask)].bufferIndex;
        if (bufferIndex >= NX_MAX_RENDER_BUFFERS)
            return nx_fail(err, @"NativeXe: vertex input buffer index out of range");
        MTLVertexBufferLayoutDescriptor *layout = vertex.layouts[bufferIndex];
        if (!layout || layout.stepFunction != MTLVertexStepFunctionPerVertex ||
            layout.stepRate != 1 || layout.stride == 0 || layout.stride > 4095 ||
            layout.stride % sizeof(float) != 0)
            return nx_fail(err, [NSString stringWithFormat:
                @"NativeXe: unsupported vertex layout at buffer(%lu): stride=%lu step=%lu rate=%lu",
                (unsigned long)bufferIndex, (unsigned long)layout.stride,
                (unsigned long)layout.stepFunction, (unsigned long)layout.stepRate]);
        ps->_vertexBufferIndex = bufferIndex;
        ps->_vertexStride = (uint32_t)layout.stride;
        unsigned slot = 0;
        for (unsigned loc = 0; loc < 32; loc++) {
            if (!(mask & (1u << loc)))
                continue;
            MTLVertexAttributeDescriptor *attr = vertex.attributes[loc];
            nx_cmd_vertex_format format;
            NSUInteger size;
            if (attr.format >= MTLVertexFormatFloat && attr.format <= MTLVertexFormatFloat4) {
                const NSUInteger components = attr.format - MTLVertexFormatFloat + 1;
                format = (nx_cmd_vertex_format)(NX_VERTEX_FLOAT1 + components - 1);
                size = components * sizeof(float);
            } else if (attr.format == MTLVertexFormatUChar4Normalized) {
                format = NX_VERTEX_UCHAR4_NORMALIZED;
                size = 4;
            } else {
                return nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: unsupported vertex format %lu at attribute %u",
                    (unsigned long)attr.format, loc]);
            }
            if (attr.bufferIndex != bufferIndex || attr.offset > 2047 ||
                attr.offset % sizeof(float) != 0 || attr.offset + size > layout.stride)
                return nx_fail(err, @"NativeXe: unsupported vertex attribute layout or format");
            ps->_vertexAttributes[slot++] = { (uint32_t)attr.offset, format };
        }
    }
    return ps;
}
- (NXRenderPipelineState *)nx_clearPipelineWithColorFormat:(MTLPixelFormat)colorFormat
                                                writeColor:(BOOL)writeColor
                                                     color:(MTLClearColor)color
                                               depthFormat:(MTLPixelFormat)depthFormat
                                                writeDepth:(BOOL)writeDepth
                                                clearDepth:(float)depthValue
                                             stencilFormat:(MTLPixelFormat)stencilFormat
                                              writeStencil:(BOOL)writeStencil
                                            clearStencil:(uint8_t)stencilValue
                                                     error:(NSError **)err
{
    if (!nx_mtl_format_renderable(colorFormat))
        return nx_fail(err, @"NativeXe: unsupported clear format");
    if ((writeDepth && depthFormat == MTLPixelFormatInvalid) ||
        (writeStencil && stencilFormat == MTLPixelFormatInvalid))
        return nx_fail(err, @"NativeXe: clear writes an absent depth/stencil attachment");
    if (!_clearPipelineCache)
        _clearPipelineCache = [NSMutableDictionary new];

    const float c[4] = { (float)color.red, (float)color.green,
                         (float)color.blue, (float)color.alpha };
    uint32_t bits[4] = {};
    memcpy(bits, c, sizeof(bits));
    uint32_t dbits = 0;
    memcpy(&dbits, &depthValue, sizeof(dbits));
    NSString *key = [NSString stringWithFormat:@"%lu:%d:%08x%08x%08x%08x:%lu:%d:%08x:%lu:%d:%u",
                     (unsigned long)colorFormat, writeColor ? 1 : 0,
                     bits[0], bits[1], bits[2], bits[3],
                     (unsigned long)depthFormat, writeDepth ? 1 : 0, dbits,
                     (unsigned long)stencilFormat, writeStencil ? 1 : 0,
                     (unsigned)stencilValue];
    NXRenderPipelineState *cached = _clearPipelineCache[key];
    if (cached)
        return cached;

    NSMutableString *src = [NSMutableString stringWithFormat:
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct NxClearVsOut { float4 pos [[position]]; };\n"
         "vertex NxClearVsOut nx_clear_vs(uint vid [[vertex_id]]) {\n"
         "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
         "    NxClearVsOut o; o.pos = float4(p, 0.0, 1.0); return o;\n"
         "}\n"];
    if (!writeDepth && !writeStencil) {
        [src appendFormat:@"fragment float4 nx_clear_fs() {\n"
                          "    return float4(%.9g, %.9g, %.9g, %.9g);\n"
                          "}\n", c[0], c[1], c[2], c[3]];
    } else {
        [src appendString:@"struct NxClearOut { float4 color [[color(0)]];"];
        if (writeDepth)
            [src appendString:@" float depth [[depth(any)]];"];
        if (writeStencil)
            [src appendString:@" uint stencil [[stencil]];"];
        [src appendString:@" };\n"];
        [src appendFormat:@"fragment NxClearOut nx_clear_fs() {\n"
                          "    NxClearOut o; o.color = float4(%.9g, %.9g, %.9g, %.9g);",
         c[0], c[1], c[2], c[3]];
        if (writeDepth)
            [src appendFormat:@" o.depth = %.9g;", depthValue];
        if (writeStencil)
            [src appendFormat:@" o.stencil = %uu;", (unsigned)stencilValue];
        [src appendString:@" return o;\n}\n"];
    }

    NSError *e = nil;
    id<MTLLibrary> lib = [self newLibraryWithSource:src options:nil error:&e];
    if (!lib)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: clear shader compile failed: %@",
                             e ? e.localizedDescription : @"?"]);
    id<MTLFunction> vf = [lib newFunctionWithName:@"nx_clear_vs"];
    id<MTLFunction> ff = [lib newFunctionWithName:@"nx_clear_fs"];
    if (![vf isKindOfClass:[NXFunction class]] || ![ff isKindOfClass:[NXFunction class]])
        return nx_fail(err, @"NativeXe: clear library missing entry points");

    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vf;
    desc.fragmentFunction = ff;
    desc.colorAttachments[0].pixelFormat = colorFormat;
    if (!writeColor)
        desc.colorAttachments[0].writeMask = 0;
    desc.depthAttachmentPixelFormat = depthFormat;
    desc.stencilAttachmentPixelFormat = stencilFormat;
    id<MTLRenderPipelineState> state = [self newRenderPipelineStateWithDescriptor:desc error:err];
    if (!state)
        return nil;
    NXRenderPipelineState *ps = (NXRenderPipelineState *)state;
    ps->_label = @"NativeXe clear";
    _clearPipelineCache[key] = ps;
    return ps;
}

- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)descriptor
{
    if (!descriptor)
        return nil;
    auto map_stencil = [](MTLStencilDescriptor *src, nx_cmd_stencil_face *dst) {
        if (!src)
            return false;
        dst->compare = (uint8_t)src.stencilCompareFunction;
        dst->fail = (uint8_t)src.stencilFailureOperation;
        dst->depth_fail = (uint8_t)src.depthFailureOperation;
        dst->pass = (uint8_t)src.depthStencilPassOperation;
        dst->read_mask = (uint8_t)(src.readMask & 0xffu);
        dst->write_mask = (uint8_t)(src.writeMask & 0xffu);
        return dst->compare < NX_CMP_COUNT && dst->fail < NX_STENCIL_OP_COUNT &&
               dst->depth_fail < NX_STENCIL_OP_COUNT && dst->pass < NX_STENCIL_OP_COUNT;
    };
    NXDepthStencilState *ds = [NXDepthStencilState new];
    ds->_device = self;
    ds->_label = [descriptor.label copy];
    ds->_depth_compare = (uint8_t)descriptor.depthCompareFunction;
    ds->_depth_write = descriptor.depthWriteEnabled ? YES : NO;
    MTLStencilDescriptor *front = descriptor.frontFaceStencil;
    MTLStencilDescriptor *back = descriptor.backFaceStencil;
    nx_cmd_stencil_face f{}, b{};
    if (!map_stencil(front, &f) || !map_stencil(back, &b) ||
        ds->_depth_compare >= NX_CMP_COUNT)
        return nil;
    ds->_front = f;
    ds->_back = b;
    ds->_double_sided = !(front == back ||
        (f.compare == b.compare && f.fail == b.fail && f.depth_fail == b.depth_fail &&
         f.pass == b.pass && f.read_mask == b.read_mask && f.write_mask == b.write_mask));
    return ds;
}

@end

@implementation NXFence

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLFence), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }

@end

@implementation NXDepthStencilState

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLDepthStencilState), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }

@end

static bool nx_fc_type_info(NSUInteger dataType, uint32_t *outType, uint32_t *outSize)
{
    struct Family {
        NSUInteger base;
        uint32_t fc_base;
        uint32_t elem_bytes;
    };
    static const Family families[] = {
        { MTLDataTypeBool,   1, 1 },
        { MTLDataTypeChar,   2, 1 },
        { MTLDataTypeUChar,  3, 1 },
        { MTLDataTypeShort,  4, 2 },
        { MTLDataTypeUShort, 5, 2 },
        { MTLDataTypeInt,    6, 4 },
        { MTLDataTypeUInt,   7, 4 },
        { MTLDataTypeFloat,  8, 4 },
        { MTLDataTypeHalf,   9, 2 },
        { MTLDataTypeLong,  10, 8 },
        { MTLDataTypeULong, 11, 8 },
    };
    for (const Family &f : families) {
        if (dataType >= f.base && dataType <= f.base + 3) {
            const uint32_t comps = (uint32_t)(dataType - f.base) + 1;
            *outType = f.fc_base | (comps > 1 ? (comps << 8) : 0);
            *outSize = f.elem_bytes * comps;
            return true;
        }
    }
    return false;
}

static NSArray *nx_copy_private_constant_array(id cv, NSString *methodName)
{
    SEL sel = NSSelectorFromString(methodName);
    if (!cv || ![cv respondsToSelector:sel])
        return nil;
    id (*fn)(id, SEL) = (id (*)(id, SEL))(void *)[cv methodForSelector:sel];
    id result = fn(cv, sel);
    return (NSArray *)CFBridgingRelease((__bridge CFTypeRef)result);
}

static bool nx_fc_read_element(id v, uint32_t *index, uint32_t *type, uint32_t *size,
                               uint8_t *data, NSString **name)
{
    const uint8_t *base = (const uint8_t *)(__bridge void *)v;
    Ivar it = class_getInstanceVariable([v class], "_dataType");
    Ivar idata = class_getInstanceVariable([v class], "_data");
    if (!it || !idata) {
        nx_oslog_msg("function constant: class %s has no _dataType/_data ivars",
                     class_getName([v class]));
        return false;
    }
    const NSUInteger dataType = *(const NSUInteger *)(base + ivar_getOffset(it));
    const void *payload = *(const void *const *)(base + ivar_getOffset(idata));
    uint32_t fcType = 0, byteSize = 0;
    if (!payload || !nx_fc_type_info(dataType, &fcType, &byteSize) ||
        byteSize > 32) {
        nx_oslog_msg("function constant: unsupported element (dataType=%lu payload=%p)",
                     (unsigned long)dataType, payload);
        return false;
    }
    if (name) {
        Ivar ni = class_getInstanceVariable([v class], "_name");
        if (!ni)
            return false;
        id n = object_getIvar(v, ni);
        if (![n isKindOfClass:[NSString class]])
            return false;
        *name = (NSString *)n;
    } else {
        Ivar ii = class_getInstanceVariable([v class], "_index");
        if (!ii)
            return false;
        *index = (uint32_t)*(const NSUInteger *)(base + ivar_getOffset(ii));
    }
    *type = fcType;
    *size = byteSize;
    memcpy(data, payload, byteSize);
    return true;
}

static int nx_function_set_constants(NXFunction *fn, MTLFunctionConstantValues *cv,
                                     NSError **err)
{
    if (!cv)
        return 0;
    nx_air_module *mod = fn->_library ? fn->_library->_module : NULL;
    const size_t count = nx_air_function_constant_list(mod, fn->_index, NULL, 0);
    size_t alloc_count = count ? count : 64;
    std::vector<nx_air_func_constant_info> infos(alloc_count);
    const size_t got = nx_air_function_constant_list(mod, fn->_index, infos.data(), infos.size());
    infos.resize(got);

    nx_oslog_msg("function '%s': %zu declared constant(s), named=%lu indexed=%lu",
                 fn->_name.UTF8String ?: "?", count,
                 (unsigned long)[nx_copy_private_constant_array(cv, @"newNamedConstantArray") count],
                 (unsigned long)[nx_copy_private_constant_array(cv, @"newIndexedConstantArray") count]);
    NSMutableDictionary<NSString *, NSNumber *> *names = [NSMutableDictionary dictionary];
    for (const nx_air_func_constant_info &info : infos) {
        if (info.name[0])
            names[[NSString stringWithUTF8String:info.name]] = @(info.index);
    }

    std::map<uint32_t, nx_air_func_constant> values;
    NSArray *named = nx_copy_private_constant_array(cv, @"newNamedConstantArray");
    for (id v in named) {
        uint32_t type = 0, size = 0;
        uint8_t data[32] = {};
        NSString *name = nil;
        if (!nx_fc_read_element(v, NULL, &type, &size, data, &name)) {
            nx_fail(err, @"NativeXe: unsupported named function constant type");
            return -EINVAL;
        }
        NSNumber *idx = names[name];
        if (!idx)
            continue;
        nx_air_func_constant fc{};
        fc.index = (uint32_t)idx.unsignedIntValue;
        fc.type = type;
        fc.size = size;
        memcpy(fc.data, data, size);
        values[fc.index] = fc;
    }
    NSArray *indexed = nx_copy_private_constant_array(cv, @"newIndexedConstantArray");
    for (id v in indexed) {
        uint32_t index = 0, type = 0, size = 0;
        uint8_t data[32] = {};
        if (!nx_fc_read_element(v, &index, &type, &size, data, NULL)) {
            nx_fail(err, @"NativeXe: unsupported indexed function constant type");
            return -EINVAL;
        }
        nx_air_func_constant fc{};
        fc.index = index;
        fc.type = type;
        fc.size = size;
        memcpy(fc.data, data, size);
        values[index] = fc;
    }

    if (!values.empty()) {
        NSMutableData *blob = [NSMutableData dataWithLength:values.size() * sizeof(nx_air_func_constant)];
        nx_air_func_constant *dst = (nx_air_func_constant *)blob.mutableBytes;
        size_t n = 0;
        for (const auto &entry : values)
            dst[n++] = entry.second;
        fn->_funcConstants = [blob copy];
        fn->_funcConstantCount = (uint32_t)values.size();
        nx_log_msg("function '%s': %u function constant(s)", fn->_name.UTF8String,
                   fn->_funcConstantCount);
    }
    return 0;
}

@implementation NXLibrary

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLLibrary), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (void)dealloc
{
    if (_module)
        nx_air_module_destroy(_module);
    _module = NULL;
}

- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (id<MTLDevice>)device { return _device; }
- (MTLLibraryType)type { return MTLLibraryTypeExecutable; }
- (MTLLanguageVersion)languageVersion { return MTLLanguageVersion2_4; }

- (NSArray<NSString *> *)functionNames
{
    size_t n = nx_air_function_count(_module);
    NSMutableArray<NSString *> *a = [NSMutableArray arrayWithCapacity:n];
    for (size_t i = 0; i < n; i++) {
        const char *s = nx_air_function_name(_module, i);
        if (s)
            [a addObject:[NSString stringWithUTF8String:s]];
    }
    return a;
}

- (id<MTLFunction>)newFunctionWithName:(NSString *)functionName
{
    if (!functionName)
        return nil;
    size_t n = nx_air_function_count(_module);
    for (size_t i = 0; i < n; i++) {
        const char *s = nx_air_function_name(_module, i);
        if (!s || strcmp(s, functionName.UTF8String) != 0)
            continue;
        NXFunction *fn = [NXFunction new];
        fn->_library = self;
        fn->_index = i;
        fn->_name = [functionName copy];
        nx_air_stage st = nx_air_function_stage(_module, i);
        fn->_type = (st == NX_AIR_STAGE_VERTEX) ? MTLFunctionTypeVertex
                 : (st == NX_AIR_STAGE_FRAGMENT) ? MTLFunctionTypeFragment
                                                 : MTLFunctionTypeKernel;
        return fn;
    }
    return nil;
}

- (id<MTLFunction>)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)constantValues
                                 error:(NSError **)err
{
    if (err)
        *err = nil;
    id<MTLFunction> fn = [self newFunctionWithName:name];
    if (!fn) {
        nx_oslog_msg("newFunctionWithName:constantValues: '%s' not found in library",
                     name.UTF8String ?: "?");
        return nx_fail(err, [NSString stringWithFormat:@"function not found: %@", name]);
    }
    if (nx_function_set_constants((NXFunction *)fn, constantValues, err) != 0) {
        nx_oslog_msg("newFunctionWithName:constantValues: '%s' constant extraction failed",
                     name.UTF8String ?: "?");
        return nil;
    }
    nx_oslog_msg("newFunctionWithName:constantValues: '%s' -> %u constant(s)",
                 name.UTF8String ?: "?", ((NXFunction *)fn)->_funcConstantCount);
    return fn;
}

- (id<MTLFunction>)newFunctionWithDescriptor:(id)descriptor error:(NSError **)err
{
    if (err)
        *err = nil;
    if (!descriptor)
        return nx_fail(err, @"NativeXe: nil function descriptor");
    NSString *name = [descriptor respondsToSelector:@selector(name)] ? [descriptor name] : nil;
    id cv = [descriptor respondsToSelector:@selector(constantValues)] ? [descriptor constantValues] : nil;
    NSString *specialized = [descriptor respondsToSelector:@selector(specializedName)]
        ? [descriptor specializedName] : nil;
    nx_oslog_msg("newFunctionWithDescriptor: class=%s name=%s specialized=%s constants=%d",
                 class_getName([descriptor class]), name.UTF8String ?: "?",
                 specialized.UTF8String ?: "-", cv != nil);
    if (![name isKindOfClass:[NSString class]] || !name.length)
        return nx_fail(err, @"NativeXe: function descriptor has no name");
    if (cv)
        return [self newFunctionWithName:name constantValues:(MTLFunctionConstantValues *)cv error:err];
    id<MTLFunction> fn = [self newFunctionWithName:name];
    if (!fn)
        return nx_fail(err, [NSString stringWithFormat:@"function not found: %@", name]);
    return fn;
}

- (void)newFunctionWithDescriptor:(id)descriptor
                completionHandler:(void (^)(id<MTLFunction> function, NSError *error))completionHandler
{
    NSError *e = nil;
    id<MTLFunction> fn = [self newFunctionWithDescriptor:descriptor error:&e];
    if (completionHandler) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            completionHandler(fn, e);
        });
    }
}

- (void)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)constantValues
          completionHandler:(void (^)(id<MTLFunction> function, NSError *error))completionHandler
{
    NSError *e = nil;
    id<MTLFunction> fn = [self newFunctionWithName:name constantValues:constantValues error:&e];
    if (completionHandler) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            completionHandler(fn, e);
        });
    }
}

@end

@implementation NXFunction

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLFunction), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (NSString *)name { return _name; }
- (MTLFunctionType)functionType { return _type; }
- (NSString *)label { return _name; }
- (id<MTLDevice>)device { return _library->_device; }
- (NSArray *)functionConstants { return @[]; }
- (NSUInteger)functionConstantCount { return 0; }

@end

@implementation NXComputePipelineState

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLComputePipelineState), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (void)dealloc
{
    if (_compiled) {
        if (_code_bo && _device && _device->_dev)
            nx_bo_free(_device->_dev, _code_bo);
        _code_bo = NULL;
        _compiled = NO;
    }
    nx_shader_bin_destroy(&_bin);
}

- (int)nx_ensureCompiledForLocalSize:(const uint32_t *)ls error:(NSError **)err
{
    if (_compiled && _local_size[0] == ls[0] && _local_size[1] == ls[1] && _local_size[2] == ls[2])
        return 0;
    if (!_function || !_function->_library || !_function->_library->_module || !_device || !_device->_dev) {
        nx_fail(err, @"NativeXe: pipeline has no function/device");
        return -EINVAL;
    }

    nx_air_options o{};
    for (int d = 0; d < 3; d++)
        o.local_size[d] = ls[d] ? ls[d] : 1u;
    if (_function->_funcConstantCount && _function->_funcConstants) {
        o.func_constants = (const nx_air_func_constant *)_function->_funcConstants.bytes;
        o.func_constant_count = _function->_funcConstantCount;
    }

    const struct nir_shader_compiler_options *nir_opts = nx_compile_nir_options(NX_AIR_STAGE_KERNEL);
    if (!nir_opts) {
        nx_fail(err, @"NativeXe: nx_compile_nir_options failed");
        return -ENODEV;
    }
    char e[512] = {};
    struct nir_shader *nir = nx_air_to_nir_ex(_function->_library->_module, _function->_index,
                                              nir_opts, &o, e, sizeof(e));
    if (!nir) {
        nx_oslog_msg("compile '%s' (compute) AIR->NIR failed: %s",
                     _function->_name.UTF8String ?: "?", e);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: AIR->NIR: %s", e]);
        return -EINVAL;
    }

    nx_shader_bin newbin{};
    int ret = nx_compile(NX_AIR_STAGE_KERNEL, &_device->_devinfo, nir, &newbin, e, sizeof(e));
    nx_nir_destroy(nir);
    if (ret != 0) {
        nx_oslog_msg("compile '%s' (compute) NIR->Xe failed: %s",
                     _function->_name.UTF8String ?: "?", e);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: NIR->Xe: %s", e]);
        return ret;
    }

    nx_bo *newbo = nx_bo_alloc(_device->_dev, newbin.size, e, sizeof(e));
    if (!newbo) {
        nx_shader_bin_destroy(&newbin);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: code BO alloc: %s", e]);
        return -ENOMEM;
    }
    void *p = nx_bo_map(newbo);
    if (!p) {
        nx_bo_free(_device->_dev, newbo);
        nx_shader_bin_destroy(&newbin);
        nx_fail(err, @"NativeXe: code BO map failed");
        return -EIO;
    }
    memcpy(p, newbin.code, newbin.size);
    __sync_synchronize();

    if (_compiled) {
        nx_shader_bin_destroy(&_bin);
        if (_code_bo)
            nx_bo_free(_device->_dev, _code_bo);
    }
    _bin = newbin;
    _code_bo = newbo;
    for (int d = 0; d < 3; d++)
        _local_size[d] = ls[d];
    _compiled = YES;
    nx_log_msg("pipeline '%s': %zu bytes, simd=%u threads=%u grf=%u slm=%u ls=%ux%ux%u code_va=0x%llx",
               _function->_name.UTF8String, _bin.size, _bin.simd, _bin.threads, _bin.reg_count,
               _bin.slm_size, _local_size[0], _local_size[1], _local_size[2],
               (unsigned long long)nx_bo_gpu_addr(_code_bo));
    return 0;
}

- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (id<MTLDevice>)device { return _device; }
- (NSUInteger)maxTotalThreadsPerThreadgroup { return _compiled && _bin.max_threads ? _bin.max_threads : 1024; }
- (NSUInteger)threadExecutionWidth { return _compiled && _bin.simd ? _bin.simd : 16; }
- (NSUInteger)staticThreadgroupMemoryLength { return _compiled ? _bin.slm_size : 0; }
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)dim { (void)dim; return 0; }
- (BOOL)isGuarded { return NO; }

@end
