// SPDX-License-Identifier: BSD-2-Clause
#pragma once

#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <stdint.h>
#include <stdio.h>

static id<MTLDevice> nx_test_device(void)
{
    const char *plugin = getenv("NX_TEST_PLUGIN");
    if (!plugin) {
        for (id<MTLDevice> device in MTLCopyAllDevices()) {
            if ([device.name isEqualToString:@"Intel Arc 130T (NativeXe)"])
                return device;
        }
        return nil;
    }
    if (!dlopen(plugin, RTLD_NOW | RTLD_LOCAL)) {
        fprintf(stderr, "dlopen: %s\n", dlerror());
        return nil;
    }
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel"));
    if (!service) {
        fprintf(stderr, "no NMXAccel service\n");
        return nil;
    }
    Class cls = NSClassFromString(@"NXDevice");
    id device = ((id (*)(id, SEL, mach_port_t))objc_msgSend)([cls alloc],
        NSSelectorFromString(@"initWithAcceleratorPort:"), service);
    IOObjectRelease(service);
    return device;
}
