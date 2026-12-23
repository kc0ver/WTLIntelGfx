# 依赖：要从 Mesa 取哪些组件

`native/nir-to-xe` 和 `native/xe-cmd` 依赖 Mesa 的 Intel 编译器资产（MIT，见 `licenses/Mesa-license.rst`）。不在仓库里放 Mesa 源码，和上游一样放在 `~/src/mesa`。

## Mesa（MIT）

上游 `userland/BUILD.md` 记录的 Mesa 提交：`bffd91947efc1932da99aca69fc540d6d4201b0c`（26.3.0-devel，2026-10-10）。
UniXNU/NativeMetal 的 `cpp/air-to-nir` 锁的是 `85fda3b36405bcaea8bffc64aa4f2651dc90770d`。

**提交要统一**：M0–M3 实测使用 Mesa 26.2.5 发布版。`nir`、`intel/compiler`、`genxml` 与 ISL
须来自同一源码树与构建目录。上面的两个提交用于上游对照。升级 Mesa 时重新核对编译器接口，
并跑 `tests/` 中的编译和真机回归。

**M0 实际构建版本**：2026-12-20 用 `archive.mesa3d.org/mesa-26.2.5.tar.xz`（26.2.5 release，目录结构与 pin 的 `brw/` 新布局一致）在云主机配置、编译、链接验证；`scripts/build-mesa.sh` 会在 Live 机器上自动下载并构建同一版本（约 69MB 压缩包，首次构建几分钟）。M1 接入 `air-to-nir` 时若必须回到 `85fda3b`，需重新核对 `brw_*` API 并跑 `m0_compile_cs`。

**编译宏**：任何包含 Mesa `compiler/nir/nir.h` 的编译单元必须带 `-DHAVE_FUNC_ATTRIBUTE_PACKED=1`（release 下与 `-DNDEBUG` 配套）；另外要有 `-DHAVE_ENDIAN_H=1` 供 `util/u_endian.h` 判定字节序。
漏掉它时 `sizeof(nir_instr_type)` 会从 1 变 4（NativeMetal 的 `air_to_nir_internal.hpp` 有 `static_assert` 守着），
表现是运行期悄悄踩坏 NIR 结构体。NIR 静态库与 `air-to-nir` 必须用同一套宏、同一个 `nir.h`。

需要的目录：

| 目录 | 用途 |
|---|---|
| `src/compiler/nir/` | NIR 核心、lowering pass、`nir_print`（dump） |
| `src/intel/compiler/` | brw 后端：`brw_compiler_create`、`brw_compile_cs/vs/fs`、`nir_to_brw` |
| `src/intel/genxml/` | 生成 `genX_*_pack()` 与状态结构体；Xe-LPG 对应的 gen 版本按 devinfo 选择 |
| `src/intel/dev/` | `intel_device_info`（devinfo：`0x7D51` 的 EU 数、gen 版本等） |
| `src/intel/isl/` | surface 布局（linear / Tile4 / CCS；M4 前只用到 linear） |
| `src/intel/common/` | 状态辅助（如 `intel_l3_config`），用到再取 |
| `src/util/` | `bitset`、`ralloc` 等基础件（NIR 依赖） |

不需要的：`src/vulkan/`（ANV）、`src/gallium/`、`spirv/`、`mesa_clc`、`compiler/glsl/`。

## 怎么接

1. **推荐：在 Mesa 源码树里加一个静态库目标**（例如 `src/intel/compiler/meson.build` 里加 `nx_intel_shader`），把上面目录编成一个 `.a`，只导出 `src/intel/compiler/nx_api.cpp` 里的几个 C 函数；`native/nir-to-xe` 写个薄封装。
   - 好处：Mesa 内部 API 随便变，只需要维护一个适配文件。
2. 不推荐把 Mesa 文件拷进本仓库：NIR 每周都在变，且许可证头不能丢。

`build/genxml` 这一步是 Meson 自动从 `intel/genxml/*.xml` 生成的，不要手写。

M0 的接法：`native/nir-to-xe/src/nx_compile.cpp` 是薄适配（`intel_get_device_info_from_pci_id(0x7D51)` → `brw_compiler_create` → `brw_nir_lower_cs_intrinsics` → `brw_compile`）；`native/xe-cmd/src/nx_state_compute.cpp` 直接 `#include "gen125_pack.h"`（来自 `$MESA_BUILD/src/intel/genxml/`）打包 compute 命令。构建步骤：

```bash
bash scripts/build-mesa.sh                         # 自动装 libdrm-dev 等并构建静态库
make -C backend/linux-i915 clean all               # 链接 nx_i915_probe
./backend/linux-i915/nx_i915_probe m0_compile_cs   # CPU 验证 NIR→Xe
./backend/linux-i915/nx_i915_probe m0_compute_fill # 真机 compute（需要 renderD128）
```

## macOS 构建（M1 实际做法，2026-12-21）

在 macOS 26 x86_64 上只需要 NIR + Intel compiler + genxml + isl 的静态库；不需要 libdrm（`backend/xnu-i915/include/uapi` 已自带 Mesa 的 DRM UAPI 头）。
**依赖目录用 `$HOME/nx-deps`（不要放 `/tmp`：macOS 重启会清空 `/tmp`，2026-12-22 已因此重建过两次）。**

```bash
# 1) 下载 Mesa 26.2.5 源码（约 69MB；需要代理时给 curl 加 -x 或设 http_proxy）
mkdir -p ~/nx-deps && cd ~/nx-deps
curl -L -o mesa-26.2.5.tar.xz https://archive.mesa3d.org/mesa-26.2.5.tar.xz
tar -xJf mesa-26.2.5.tar.xz

# 2) Python >= 3.10 + meson/ninja/mako/packaging/pyyaml（系统 Python 3.9 不够）
#    本机用 uv 装的 Python 3.12（~/.local/bin/python3.12），依赖装在 ~/nx-deps/py312：
mkdir -p ~/nx-deps/pybin ~/nx-deps/py312
ln -sf ~/.local/bin/python3.12 ~/nx-deps/pybin/python
~/.local/bin/python3.12 -m pip install --target ~/nx-deps/py312 'meson>=1.4' ninja mako packaging pyyaml
chmod +x ~/nx-deps/py312/bin/meson
export PATH=$HOME/nx-deps/pybin:$HOME/nx-deps/py312/bin:$PATH PYTHONPATH=$HOME/nx-deps/py312

# 3) 构建 Mesa 静态库。脚本对依赖源码应用驱动门控和 NIR 循环回边检查。
bash native/metal/build-mesa-macos.sh        # 默认 ~/nx-deps/mesa-26.2.5 -> ~/nx-deps/mesa-build

# 4) 构建 NXMTLDriver + M1/M2 测试（默认输出到 ~/src/NativeXe-build；可用 NX_OUT 覆盖）
NX_OUT=/tmp/NativeXe-build bash tests/build_m1.sh
```

产物：`$NX_OUT/metal/NXMTLDriver`（bundle）、`$NX_OUT/m1_backend_submit`、`$NX_OUT/m1_metal_compute`、`$NX_OUT/m1_compile_air`。

用旧的 `mesa-build` 目录构建 M3 时，先重跑 `native/metal/build-mesa-macos.sh`，
再运行 `tests/build_m3.sh` 重新链接插件。循环回边检查解决 QuartzCore 的 `Xgc` 编译崩溃，
GPU 执行状态见 [M3 交接](m3-handoff.md)。

## 其他第三方

| 组件 | 来源 | 许可 | 说明 |
|---|---|---|---|
| `cpp/air-to-nir`（AIR→NIR 编译器） | UniXNU/NativeMetal（https://github.com/UniXNU/NativeMetal ） | BSD-2-Clause-Patent | 放进 `native/air-to-nir/` 复用，去掉其中的 ir3 后端；保留原 SPDX 与版权头。详见 [findings.md](findings.md) §1 |
| libdrm（含 `libdrm-*.patch`） | `userland/patches/` | `libdrm-macos.patch` 为 PolyForm NC（NullMoth），`libdrm-xegfx.patch` 为 MIT | 上游已有构建脚本 `userland/scripts/build_libdrm.sh` |
| GuC 固件 `mtl_guc_70.bin` | linux-firmware | Intel 许可 | 已在 `build/build_xegfx.sh` 链入 kext；不用改 |
| Xcode CLT / SDK | 系统 | — | 插件与 kext 构建 |
| meson / ninja / python3 | Homebrew / MacPorts | — | 只给 Mesa 用 |
| 内核源码（linux、freebsd、drm-kmod） | `~/src/xe-src` | MIT / BSD | 沿用上游 `harness/` 与 `build/` 的流程，不用改 |

## 许可注意

- `native/` 新代码 BSD-2-Clause；链接的 Mesa 是 MIT，兼容；来自 NativeMetal 的文件是 BSD-2-Clause-Patent，兼容（保留原文件头）。
- 不要从 `plugin/`（PolyForm Noncommercial）、`translator/`（LGPL-3.0）拷贝代码到 `native/`。需要参考时只看思路，重写。
- `userland/patches/libdrm-macos.patch` 是 PolyForm NC：保持原样即可，不要合并进 `native/`。
