// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — 为 MTL* 协议里尚未实现的 selector 安装安全兜底实现。
//
// M2 只实现 render encoder 子集，但系统应用 / WindowServer 可能调用协议里的其它方法
// （setCullMode:、setDepthStencilState:、presentDrawable: 等）。ObjC 协议方法默认是
// required，未实现的选择器会 unrecognized selector 崩溃；这里在 +resolveInstanceMethod:
// 里从协议描述取 type encoding，按返回类型装一个 no-op / nil / 0 的实现。
// 结构体返回值不猜 ABI（返回 NO，让调用方拿到正常错误）。

#import "NXMetal.h"

#include <objc/runtime.h>

namespace {

void nx_stub_void(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
}

id nx_stub_nil(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return nil;
}

long nx_stub_zero(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return 0;
}

double nx_stub_zero_fp(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return 0.0;
}

} // namespace

extern "C" BOOL nx_install_protocol_stub(Class cls, Protocol *proto, SEL sel)
{
    if (!cls || !proto || !sel)
        return NO;
    struct objc_method_description d = protocol_getMethodDescription(proto, sel, YES, YES);
    if (!d.name)
        d = protocol_getMethodDescription(proto, sel, NO, YES);
    if (!d.name || !d.types || !d.types[0])
        return NO;

    IMP imp;
    switch (d.types[0]) {
    case 'v':
        imp = (IMP)nx_stub_void;
        break;
    case '@':
    case '#':
        imp = (IMP)nx_stub_nil;
        break;
    case 'f':
    case 'd':
        imp = (IMP)nx_stub_zero_fp;
        break;
    case '{':
    case '(':
        /* 结构体返回值（例如 MTLDevice 的 MTLSizeAndAlign）走隐藏 sret 指针，
         * 不猜 ABI；保持未实现。 */
        return NO;
    default:
        imp = (IMP)nx_stub_zero;
        break;
    }
    if (!class_addMethod(cls, sel, imp, d.types))
        return NO;
    nx_log_msg("protocol stub installed: -[%s %s]", class_getName(cls), sel_getName(sel));
    nx_oslog_msg("protocol stub installed: -[%s %s]", class_getName(cls), sel_getName(sel));
    return YES;
}

namespace {

/* 私有 SPI（不在公开协议里）的兜底：忽略参数、返回 0（void/id/整数/BOOL 都安全）。
 * 典型例子：SkyLight CompositorMetal::new_compositor 会调 MTLCommandQueueSPI 的
 * -setCompletionQueue:；没有它 WindowServer 直接 unrecognized selector abort。 */
uintptr_t nx_stub_catchall(id self, SEL _cmd)
{
    nx_log_msg("catch-all stub: -[%s %s]", class_getName(object_getClass(self)), sel_getName(_cmd));
    return 0;
}

} // namespace

extern "C" BOOL nx_install_catchall_stub(Class cls, SEL sel)
{
    if (!cls || !sel)
        return NO;
    if (!class_addMethod(cls, sel, (IMP)nx_stub_catchall, "@@:"))
        return NO;
    nx_log_msg("catch-all stub installed: +[%s resolveInstanceMethod:%s]",
               class_getName(cls), sel_getName(sel));
    nx_oslog_msg("catch-all stub installed: -[%s %s]", class_getName(cls), sel_getName(sel));
    return YES;
}
