// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M1 用例：进程内加载 NXMTLDriver（NXDevice）并跑 compute fill。
//
//   NX_TEST_PLUGIN=<NXMTLDriver 路径> NX_LOG=info tests/m1_metal_compute
//
// 不设置 NX_TEST_PLUGIN 时走系统枚举（MTLCopyAllDevices），检查
// "Intel Arc 130T (NativeXe)" 是否出现（m1_device）。
//
// 可选：NX_TEST_METALLIB=<path.metallib> 直接加载离线 .metallib，
// 跳过系统 Metal 源码编译器（调试 AIR 路径用）。

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static NSString *const kSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void fill(device uint *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
     "    out[i] = i * 3u + 0x58670000u;\n"
     "}\n";

static int run_compute(id<MTLDevice> dev)
{
    NSError *err = nil;
    id<MTLLibrary> lib = nil;
    const char *metallib = getenv("NX_TEST_METALLIB");
    if (metallib) {
        printf("  loading metallib %s\n", metallib);
        lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(metallib)] error:&err];
    } else {
        lib = [dev newLibraryWithSource:kSource options:nil error:&err];
    }
    printf("  library: %s\n", lib ? "OK" : (err ? err.localizedDescription.UTF8String : "nil"));
    if (!lib)
        return 3;
    id<MTLFunction> fn = [lib newFunctionWithName:@"fill"];
    if (!fn) {
        printf("  function fill: not found\n");
        return 3;
    }
    id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:fn error:&err];
    printf("  compute pipeline: %s\n", ps ? "OK" : (err ? err.localizedDescription.UTF8String : "nil"));
    if (!ps)
        return 3;

    const NSUInteger n = 1024;
    id<MTLBuffer> buf = [dev newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
    if (!buf || !buf.contents) {
        printf("  buffer alloc: failed\n");
        return 3;
    }
    memset(buf.contents, 0, n * 4);
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:ps];
    [enc setBuffer:buf offset:0 atIndex:0];
    [enc dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];

    printf("  command buffer status %ld%s%s\n", (long)cb.status,
           cb.error ? " error " : "", cb.error ? cb.error.localizedDescription.UTF8String : "");
    const uint32_t *v = buf.contents;
    NSUInteger bad = 0;
    for (NSUInteger i = 0; i < n; i++)
        bad += v[i] != i * 3u + 0x58670000u;
    printf("  values: [0]=0x%08x [1023]=0x%08x, %lu of %lu wrong\n",
           v[0], v[n - 1], (unsigned long)bad, (unsigned long)n);
    int ok = bad == 0 && cb.status == MTLCommandBufferStatusCompleted;
    printf("m1_metal_compute: %s\n", ok ? "PASS" : "FAIL");
    return ok ? 0 : 4;
}

int main(void)
{
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        const char *plugin = getenv("NX_TEST_PLUGIN");
        if (!plugin)
            plugin = getenv("NM_TEST_PLUGIN");

        id<MTLDevice> dev = nil;
        if (plugin) {
            void *h = dlopen(plugin, RTLD_NOW | RTLD_LOCAL);
            if (!h) {
                printf("dlopen: %s\n", dlerror());
                return 3;
            }
            Class cls = NSClassFromString(@"NXDevice");
            if (!cls) {
                printf("NXDevice class not found in %s\n", plugin);
                return 3;
            }
            io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel"));
            if (!svc) {
                printf("no NMXAccel service (is the XeGfx kernel stack loaded?)\n");
                return 2;
            }
            dev = ((id (*)(id, SEL, mach_port_t))objc_msgSend)([cls alloc],
                                                              NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
            IOObjectRelease(svc);
            printf("test plugin %s: %s\n", plugin, dev ? dev.name.UTF8String : "no device");
            if (!dev)
                return 2;
        } else {
            NSArray<id<MTLDevice>> *all = MTLCopyAllDevices();
            printf("Metal devices: %lu\n", (unsigned long)all.count);
            for (id<MTLDevice> d in all) {
                printf("  %s | registryID 0x%llx | lowPower %d | headless %d\n",
                       d.name.UTF8String, d.registryID, d.lowPower, d.headless);
                if ([d.name isEqualToString:@"Intel Arc 130T (NativeXe)"])
                    dev = d;
            }
            if (!dev) {
                printf("m1_device: FAIL (no NXDevice in system Metal devices)\n");
                return 2;
            }
            printf("m1_device: PASS\n");
        }
        printf("using %s\n", dev.name.UTF8String);
        return run_compute(dev);
    }
}
