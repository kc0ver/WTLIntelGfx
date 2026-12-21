# NativeXe — Intel Xe-LPG 原生 Metal 驱动（骨架）

> 工作名 **NativeXe**，仓库沿用 fork 名 `WTLIntelGfx`。
> Fork 自 [watchthelight-labs/WTLIntelGfx](https://github.com/watchthelight-labs/WTLIntelGfx)（原名 XeGfx），
> 在它已经跑通的 i915-on-XNU 内核与显示栈之上，重建一个**不经过 Vulkan / metal2vulkan** 的原生 Metal 驱动。

**当前状态：M0（Linux）与 M1（macOS Metal 插件 compute）已在 `8086:7D51` 真机全部通过。** M0：`m0_submit`（softpin + `MI_STORE_DWORD_IMM` 读回 `0x4e580001`）、`m0_compile_cs`（Mesa 26.2.5 NIR→Xe-LPG，`336 bytes / SIMD16 / GRF 128`）、`m0_compute_fill`（真机 compute 复制 256 字节并逐字节读回 `ok`）全部 PASS，见 [docs/native/m0-run.md](docs/native/m0-run.md)。M1：`native/metal`（`NXDevice`/`NXCommandQueue`/`NXCommandBuffer`/`NXComputeCommandEncoder`/`NXBuffer`/`NXLibrary`/`NXComputePipelineState`）、`backend/xnu-i915`（softpin 提交 + `'N' 0x40` 映射 + `'XGDR'` 回退）、`native/air-to-nir`（NativeMetal AIR→NIR，接 Intel NIR options）与 `native/nir-to-xe`（`brw_preprocess_nir` + InlineData buffer 访问 lowering）已在真机跑通：`m1_backend_submit` 读回 `0x4e580001`；`m1_compile_air` 在系统 CoreImage compute kernel 上编出 Xe-LPG 机器码；`m1_metal_compute` 通过 `NXDevice`/`MTLComputeCommandEncoder` 跑 fill shader，1024/1024 个 dword 逐字节一致（`0 of 1024 wrong`），`NX_LOG=info` 可见 BO 列表与 `GEM_WAIT`。系统级 `m1_device` 枚举也已通过：`XeGfxAccel` 插件切到 `../../../Library/GPUBundles/NXMTLDriver` / `NXDevice` 并重建 AuxKC，重启 + `arm-gpu.sh --no-ws` 后 `out/m1_metal_compute` 输出 `Metal devices: 1`、`Intel Arc 130T (NativeXe)`、`m1_device: PASS`、`m1_metal_compute: PASS`。完整记录见 [docs/native/m1-run.md](docs/native/m1-run.md)。里程碑与验收见 [docs/native/milestones.md](docs/native/milestones.md)。

## 目标

| 项 | 值 |
|---|---|
| GPU | Intel Arc 130T（Core Ultra 5 225H，Arrow Lake-H） |
| PCI ID | `8086:7D51` |
| GPU 架构 | Xe-LPG+，GMD_ID graphics 12.70（与 Meteor Lake 同代，i915 按 MTL family 处理），7 Xe-core / 112 EU，2.2 GHz，XMX（DPAS），带光追单元 |
| 系统 | macOS 26 Tahoe（x86_64）Hackintosh，i915-on-XNU |
| 图形路径 | Metal API → AIR → NIR → Xe-LPG ISA → genxml 命令流 → i915 execbuffer → GuC → Xe-LPG |

```
Metal API（WindowServer / QuartzCore / CoreImage / MPS / App）
   │
   ▼
native/metal        Metal 设备插件（ObjC++，MTLIOAccelDevice 子类）
   │  AIR（.metallib 内的 AIR 2.9 模块）
   ▼
native/air-to-nir   AIR → Mesa NIR
   │
   ▼
native/nir-to-xe    NIR → Xe-LPG ISA（封装 Mesa intel/compiler 的 brw 后端）+ 磁盘缓存
   │  编译好的着色器 + 元数据（SIMD、寄存器数、SLM、绑定表）
   ▼
native/xe-plan      Metal 编码状态 → 画面通道 / 资源 / 同步 的“计划”
   │
   ▼
native/xe-cmd       genxml 打包：3DSTATE_*、MEDIA_*、GPGPU_WALKER、3DPRIMITIVE …
   │  命令流（dword 数组）
   ▼
backend/linux-i915  M0 验证后端（Linux，/dev/dri/renderD128）
backend/xnu-i915    WTLIntelGfx 的 i915-on-XNU（LinuxKPI shim + shim/ + xkpi/ + kexts/）
   │
   ▼
Xe-LPG → 显示（XeGfxIntelFB / NMIntelFB / XeGfxAGDC）
```

## 目录

| 路径 | 是什么 | 来源 |
|---|---|---|
| `native/` | **新**：原生 Metal 驱动的全部新代码（`metal` / `air-to-nir` / `nir-to-xe` / `xe-cmd` / `xe-plan`） | 本仓库新增 |
| `backend/` | **新**：提交后端。`linux-i915/` 是 M0 验证 harness，`xnu-i915/` 是对接 WTLIntelGfx 的说明与接口 | 本仓库新增 |
| `tests/` | **新**：M0–M3 验收用例清单 | 本仓库新增 |
| `docs/native/` | **新**：架构、里程碑、依赖、裁剪清单、约定 | 本仓库新增 |
| `tools/nx/prune-legacy.sh` | **新**：一条命令删掉旧 Vulkan 链（本地执行） | 本仓库新增 |
| `shim/` `xkpi/` `kext/` `kexts/` `harness/` `tools/` `build/` `docs/xg_*.md` | 沿用：FreeBSD shim → LinuxKPI → drm-kmod/i915 内核栈、accelerator、framebuffer、AGDC | WTLIntelGfx 原样保留 |
| `userland/patches/libdrm-*.patch`、`userland/scripts/build_libdrm.sh`、`userland/tools/{drmdiag,drmlist,mtlprobe,mtlbench,tri.*}` | 沿用：libdrm 的 Darwin 补丁与基础测试工具 | WTLIntelGfx 保留 |
| `plugin/` `translator/` `userland/patches/mesa-*.patch` 等 | **legacy（冻结）**：旧 Metal→Vulkan 路径，只作对照参考，新代码不得依赖 | 待 `prune-legacy.sh` 移除 |

逐项取舍见 [docs/native/upstream-map.md](docs/native/upstream-map.md)。上游的 README 在 git 历史里，或看<https://github.com/watchthelight-labs/WTLIntelGfx>。

## 文档

- [docs/native/architecture.md](docs/native/architecture.md) — 分层、接口、内存与同步模型
- [docs/native/milestones.md](docs/native/milestones.md) — M0 → M4 的验收标准
- [docs/native/dependencies.md](docs/native/dependencies.md) — 需要从 Mesa 取哪些组件
- [docs/native/upstream-map.md](docs/native/upstream-map.md) — 保留 / 裁剪 / 新增清单
- [docs/native/conventions.md](docs/native/conventions.md) — 命名、目录、错误处理约定
- [docs/native/findings.md](docs/native/findings.md) — 调研笔记：从 WTLIntelGfx 与 UniXNU 代码里可直接借用的东西
- [AGENTS.md](AGENTS.md) — 给 AI 编码助手的项目约定
- [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md) — 上游的内核栈说明（仍然有效）

## 许可

沿用上游的混合许可：`shim/`、`harness/`、`tools/`、`build/` 为 BSD-2-Clause（`LICENSE`）；`kexts/XeGfxAccel`、`kexts/XeGfxAGDC`、`kexts/NMIntelFB`、`plugin/` 为 PolyForm Noncommercial 1.0.0；`translator/` 为 LGPL-3.0。新增的 `native/`、`backend/`、`tests/`、`docs/native/`、`tools/nx/` 按 BSD-2-Clause 发布（文件头带 SPDX）。详见 `NOTICE`。