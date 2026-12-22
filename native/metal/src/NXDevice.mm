// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXDevice / NXLibrary / NXFunction / NXComputePipelineState（M1 compute）。

#import "NXMetal.h"

#import <IOKit/IOKitLib.h>
#import <os/log.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <errno.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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

id nx_fail(NSError **out, NSString *msg)
{
    nx_log_msg("error: %s", msg.UTF8String ?: "?");
    if (out)
        *out = nx_make_error(msg);
    return nil;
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
    _accelPort = port;
    nx_devinfo_init_arc130t(&_devinfo);

    char err[256] = {};
    _dev = nx_device_open(NULL, err, sizeof(err));
    if (!_dev) {
        nx_log_msg("initWithAcceleratorPort: backend open failed: %s", err);
        return nil;
    }
    nx_log_msg("device ready: Intel Arc 130T (NativeXe), chipset 0x%04x", 0x7d51);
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
- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)descriptor
{
    if (!descriptor || !descriptor.normalizedCoordinates ||
        descriptor.sAddressMode != MTLSamplerAddressModeClampToEdge ||
        descriptor.tAddressMode != MTLSamplerAddressModeClampToEdge ||
        descriptor.rAddressMode != MTLSamplerAddressModeClampToEdge ||
        descriptor.mipFilter != MTLSamplerMipFilterNotMipmapped || descriptor.maxAnisotropy != 1 ||
        descriptor.minFilter > MTLSamplerMinMagFilterLinear ||
        descriptor.magFilter > MTLSamplerMinMagFilterLinear ||
        descriptor.compareFunction != MTLCompareFunctionNever ||
        descriptor.reductionMode != MTLSamplerReductionModeWeightedAverage ||
        descriptor.supportArgumentBuffers || descriptor.lodMinClamp != 0 ||
        !(descriptor.lodMaxClamp >= 0) || descriptor.lodBias != 0)
        return nil;
    NXSamplerState *sampler = [NXSamplerState new];
    sampler->_device = self;
    sampler->_label = [descriptor.label copy];
    sampler->_minLinear = descriptor.minFilter == MTLSamplerMinMagFilterLinear;
    sampler->_magLinear = descriptor.magFilter == MTLSamplerMinMagFilterLinear;
    sampler->_maxLOD = descriptor.lodMaxClamp;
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
    if (fmt != MTLPixelFormatBGRA8Unorm && fmt != MTLPixelFormatRGBA8Unorm)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: unsupported pipeline color format %lu",
                             (unsigned long)fmt]);
    if (descriptor.rasterSampleCount != 1 ||
        descriptor.depthAttachmentPixelFormat != MTLPixelFormatInvalid ||
        descriptor.stencilAttachmentPixelFormat != MTLPixelFormatInvalid ||
        descriptor.alphaToCoverageEnabled || descriptor.alphaToOneEnabled ||
        !descriptor.rasterizationEnabled)
        return nx_fail(err, @"NativeXe: unsupported render pipeline configuration");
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
    ps->_label = [descriptor.label copy];
    if ([ps nx_compileWithError:err] != 0)
        return nil;
    const uint32_t mask = ps->_vs_bin.vs.attribute_mask;
    if (mask) {
        MTLVertexDescriptor *vertex = descriptor.vertexDescriptor;
        MTLVertexBufferLayoutDescriptor *layout = vertex.layouts[0];
        if (!layout || layout.stepFunction != MTLVertexStepFunctionPerVertex ||
            layout.stepRate != 1 || layout.stride == 0 || layout.stride > 4095 ||
            layout.stride % sizeof(float) != 0 ||
            ps->_vs_bin.vs.input_count > NX_CMD_MAX_VERTEX_ATTRIBUTES)
            return nx_fail(err, @"NativeXe: vertex input requires a per-vertex layout at buffer(0)");
        ps->_vertexStride = (uint32_t)layout.stride;
        unsigned slot = 0;
        for (unsigned loc = 0; loc < 32; loc++) {
            if (!(mask & (1u << loc)))
                continue;
            if (loc >= 31)
                return nx_fail(err, @"NativeXe: vertex attribute index out of range");
            MTLVertexAttributeDescriptor *attr = vertex.attributes[loc];
            uint32_t components = 0;
            if (attr.format == MTLVertexFormatFloat)
                components = 1;
            else if (attr.format >= MTLVertexFormatFloat2 && attr.format <= MTLVertexFormatFloat4)
                components = (uint32_t)(attr.format - MTLVertexFormatFloat2 + 2);
            if (!components || attr.bufferIndex != 0 || attr.offset > 2047 ||
                attr.offset % sizeof(float) != 0 ||
                attr.offset + components * sizeof(float) > layout.stride)
                return nx_fail(err, @"NativeXe: unsupported vertex attribute layout or format");
            ps->_vertexAttributes[slot++] = { (uint32_t)attr.offset, components };
        }
    }
    return ps;
}
- (NXRenderPipelineState *)nx_clearPipelineForFormat:(MTLPixelFormat)format
                                               color:(MTLClearColor)color
                                               error:(NSError **)err
{
    if (format != MTLPixelFormatBGRA8Unorm && format != MTLPixelFormatRGBA8Unorm)
        return nx_fail(err, @"NativeXe: unsupported clear format");
    if (!_clearPipelineCache)
        _clearPipelineCache = [NSMutableDictionary new];

    const float c[4] = { (float)color.red, (float)color.green,
                         (float)color.blue, (float)color.alpha };
    uint32_t bits[4] = {};
    memcpy(bits, c, sizeof(bits));
    NSString *key = [NSString stringWithFormat:@"%lu:%08x%08x%08x%08x",
                     (unsigned long)format, bits[0], bits[1], bits[2], bits[3]];
    NXRenderPipelineState *cached = _clearPipelineCache[key];
    if (cached)
        return cached;

    NSString *src = [NSString stringWithFormat:
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct NxClearOut { float4 pos [[position]]; };\n"
         "vertex NxClearOut nx_clear_vs(uint vid [[vertex_id]]) {\n"
         "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
         "    NxClearOut o; o.pos = float4(p, 0.0, 1.0); return o;\n"
         "}\n"
         "fragment float4 nx_clear_fs() {\n"
         "    return float4(%.9g, %.9g, %.9g, %.9g);\n"
         "}\n", c[0], c[1], c[2], c[3]];

    NSError *e = nil;
    id<MTLLibrary> lib = [self newLibraryWithSource:src options:nil error:&e];
    if (!lib)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: clear shader compile failed: %@",
                             e ? e.localizedDescription : @"?"]);
    id<MTLFunction> vf = [lib newFunctionWithName:@"nx_clear_vs"];
    id<MTLFunction> ff = [lib newFunctionWithName:@"nx_clear_fs"];
    if (![vf isKindOfClass:[NXFunction class]] || ![ff isKindOfClass:[NXFunction class]])
        return nx_fail(err, @"NativeXe: clear library missing entry points");

    NXRenderPipelineState *ps = [NXRenderPipelineState new];
    ps->_device = self;
    ps->_vertexFunction = (NXFunction *)vf;
    ps->_fragmentFunction = (NXFunction *)ff;
    ps->_pixelFormat = format;
    ps->_label = @"NativeXe clear";
    if ([ps nx_compileWithError:err] != 0)
        return nil;
    _clearPipelineCache[key] = ps;
    return ps;
}
- (id)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)descriptor { (void)descriptor; return nil; }

@end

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
    (void)constantValues;
    id<MTLFunction> fn = [self newFunctionWithName:name];
    if (!fn)
        return nx_fail(err, [NSString stringWithFormat:@"function not found: %@", name]);
    return fn;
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

    const struct nir_shader_compiler_options *nir_opts = nx_compile_nir_options(NX_AIR_STAGE_KERNEL);
    if (!nir_opts) {
        nx_fail(err, @"NativeXe: nx_compile_nir_options failed");
        return -ENODEV;
    }
    char e[512] = {};
    struct nir_shader *nir = nx_air_to_nir_ex(_function->_library->_module, _function->_index,
                                              nir_opts, &o, e, sizeof(e));
    if (!nir) {
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: AIR->NIR: %s", e]);
        return -EINVAL;
    }

    nx_shader_bin newbin{};
    int ret = nx_compile(NX_AIR_STAGE_KERNEL, &_device->_devinfo, nir, &newbin, e, sizeof(e));
    nx_nir_destroy(nir);
    if (ret != 0) {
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
