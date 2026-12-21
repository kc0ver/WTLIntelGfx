# 上游代码取舍清单（相对 WTLIntelGfx main）

决策分三类：**保留**（原样沿用，新架构继续用）、**参考**（legacy，冻结，只读参考，新代码不得依赖）、**新增**。

> 说明：旧 Vulkan 路径目前仍留在树里，尚未物理删除（`translator/` 有 388 个文件，GitHub 连接器一次只能删一个文件）。
> 本地克隆后执行 `tools/nx/prune-legacy.sh` 即可一次 `git rm` 掉下表的“参考”项。
> 在新原生路径达到 M2 之前，保留它们做对照（出问题时能切回上游 Vulkan 路径验证是不是硬件/内核的问题）。

## 保留（继续使用，不改）

| 路径 | 作用 |
|---|---|
| `shim/` | FreeBSD 内核 API 在 XNU 上的实现（sched、vm、pci、dma、fd、misc、devfs、IOKit 胶水） |
| `shim/gen/`、`shim/include/` | FreeBSD/LinuxKPI 头文件的 XNU 覆盖；`xg_*` 接口 |
| `xkpi/` | drm-kmod 的 overlay：GPL 替换件、LinuxKPI 修正、`xg_i915_*` 胶水 |
| `kext/`、`kexts/XeGfxAccel/` | Metal accelerator（`IOAccelerator` family）+ 用户态 IOKit user client 通路 |
| `kexts/XeGfxIntelFB/`、`kexts/NMIntelFB/` | 内置面板的 framebuffer kext |
| `kexts/XeGfxAGDC/` | AppleGraphicsDeviceControl 服务（WindowServer 给 display pipe 的前置） |
| `harness/`、`tools/`（`igfx/`、`link.sh`、`kpi_check.py`、`shadow_check.py`、`install.sh` 等） | 内核栈构建、KPI 检查、安装脚本 |
| `build/build_xegfx.sh`、`build/build_xegfxaccel.sh`、`build/build_xegfxintelfb.sh`、`build/build_xegfxagdc.sh`、`build/build_nmintelfb.sh`、`build/kext_flags.sh`、`build/*-pkg/` | 内核栈构建脚本 |
| `userland/patches/libdrm-macos.patch`、`userland/patches/libdrm-xegfx.patch`、`userland/scripts/build_libdrm.sh`、`userland/scripts/env.sh` | libdrm 的 Darwin 补丁与构建脚本（新插件的用户态 ioctl 走这里） |
| `userland/tools/{drmdiag.c,drmlist.c,mtlprobe.m,mtlbench.m,tri.vert,tri.frag}`、`tools/xgprobe.c` | 诊断与 Metal 测试小工具；`xgprobe.c` 是 i915-on-XNU 上跑通的第一个 softpin 提交客户端，提交配方的参考实现；后续把 `mtlprobe` 改成原生路径的冒烟测试（`NM_TEST_PLUGIN` 模式，见 [findings.md](findings.md) §2、§4） |
| `docs/xg_*.md`、`docs/areas/`、`docs/HOW-IT-WORKS.md` | 内核栈设计文档 |
| `licenses/`、`LICENSE`、`NOTICE`、`README`（git 历史） | 许可与出处 |

## 参考（legacy：旧 Metal → Vulkan 路径，冻结，不构建、不依赖）

| 路径 | 原来是什么 | 为什么不再需要 | 保留作什么参考 |
|---|---|---|---|
| `plugin/`（33 个文件） | Metal → Vulkan 插件（`NVMTL*`，基于 NullMoth 驱动） | 新插件 `native/metal` 直接走原生后端 | `NXDevice : MTLIOAccelDevice` 的加载方式、`initWithAcceleratorPort:`、WindowServer 沙盒 → IOKit user client 通路、IOSurface 导入处理 |
| `translator/`（388 个文件，13 MB） | metal2vulkan：Metal AIR → SPIR-V（Rust，LGPL-3.0） | AIR 改走 `native/air-to-nir` | AIR 容器的解析思路、`coverage/refusals` 表（哪些 Metal 特性要明确拒绝） |
| `userland/patches/mesa-macos.patch`、`userland/patches/mesa-xegfx.patch` | Mesa/ANV 的 Darwin 补丁 | 不再用 ANV | 无 |
| `userland/scripts/build_mesa.sh`、`build_host_clc.sh`、`build_loader.sh`、`vk_chip_matrix_intel.sh`、`userland/BUILD.md`、`userland/native-*.ini` | 构建 ANV / Vulkan loader | 不再用 Vulkan | 无（Mesa 的取法见 `docs/native/dependencies.md`） |
| `userland/tools/{vkcoh.c,vkdraw.c,vkhost.c,vkprobe.c,fill.comp}` | Vulkan 测试工具 | 不再用 Vulkan | `vkdraw` 的“clear + 三角形 + 读回像素”可作为 `m2_triangle` 的期望值来源 |
| `build/build_xlate.sh`、`build/build_plugin.sh` | 构建 translator / 旧插件 | 不再构建 | 无 |

## 新增（本仓库）

| 路径 | 作用 |
|---|---|
| `native/metal/` | Metal 设备插件（ObjC++，`NX*` 类） |
| `native/air-to-nir/` | AIR → NIR（C++） |
| `native/nir-to-xe/` | NIR → Xe-LPG ISA（封装 Mesa brw 后端） |
| `native/xe-cmd/` | genxml 命令流打包 |
| `native/xe-plan/` | Metal 状态 → 计划 |
| `backend/include/nx_backend.h` | 后端接口 |
| `backend/linux-i915/` | M0 验证 harness（Linux，裸 i915 ioctl） |
| `backend/xnu-i915/` | XNU 后端实现（M1：`nx_backend_xnu.cpp` / `nx_xnu_ioctl.cpp` / UAPI 头 / Makefile） |
| `tests/` | 验收用例清单/脚本 |
| `docs/native/` | 本文档组 |
| `docs/native/findings.md` | 调研笔记：从 WTLIntelGfx 与 UniXNU/NativeMetal、AirNir、LLM-Docs 读出来的可复用结论与坑 |
| `tools/nx/prune-legacy.sh` | 删除上方“参考”项 |
| `AGENTS.md` | 给 AI 编码助手的约定 |

## 计划引入的外部代码（UniXNU）

| 来源 | 进哪 | 怎么用 |
|---|---|---|
| `UniXNU/NativeMetal` 的 `cpp/air-to-nir`（BSD-2-Clause-Patent） | `native/air-to-nir/` | 复用 AIR→NIR 前端（mtlb 解析、bitcode 读取、AIR 语义、C ABI 反射）；去掉 `ir3_pipeline.cpp` / `air_cache.cpp` 的 Adreno 部分。详见 [findings.md](findings.md) §1 |
| `UniXNU/NativeMetal` 的 `cpp/pm4-a740`、`objc/`、`rust/metal-plan` | 只读参考 | 设计参考（七契约、IbWriter、租约退休、结果七分类），不拷代码 |
| `UniXNU/LLM-Docs` 的 `native-metal/MACOS_METAL_BUNDLE_CONTRACT.md` | 只读参考 | Metal 私有 SPI 检查表（macOS 27.3 arm64e 数据，签名以 26 SDK 校验），见 [findings.md](findings.md) §5 |
| `UniXNU/AirNir`（MIT） | 不引入 | 只有容器解析和 12 条指令的玩具前端，不采用 |

## 不做的事

- 不删改 `shim/`、`xkpi/`、`kexts/`：它们属于上游内核栈，能跑就先别动。
- 不改 `plugin/`、`translator/`：冻结；要修 bug 去上游。
- 新增代码不允许 `#include` 任何 Vulkan 头、`nvmtl_*` 头、translator 的导出符号。
