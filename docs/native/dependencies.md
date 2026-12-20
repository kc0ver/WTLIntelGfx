# 依赖：要从 Mesa 取哪些组件

`native/nir-to-xe` 和 `native/xe-cmd` 依赖 Mesa 的 Intel 编译器资产（MIT，见 `licenses/Mesa-license.rst`）。不在仓库里放 Mesa 源码，和上游一样放在 `~/src/mesa`。

## Mesa（MIT）

上游 `userland/BUILD.md` 记录的 Mesa 提交：`bffd91947efc1932da99aca69fc540d6d4201b0c`（26.3.0-devel，2026-10-10）。
先用同一个提交把流程跑通，需要更新的 Xe-LPG+ 修正再升级，升级前跑一遍 `tests/`。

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

## 其他第三方

| 组件 | 来源 | 许可 | 说明 |
|---|---|---|---|
| libdrm（含 `libdrm-*.patch`） | `userland/patches/` | `libdrm-macos.patch` 为 PolyForm NC（NullMoth），`libdrm-xegfx.patch` 为 MIT | 上游已有构建脚本 `userland/scripts/build_libdrm.sh` |
| GuC 固件 `mtl_guc_70.bin` | linux-firmware | Intel 许可 | 已在 `build/build_xegfx.sh` 链入 kext；不用改 |
| Xcode CLT / SDK | 系统 | — | 插件与 kext 构建 |
| meson / ninja / python3 | Homebrew / MacPorts | — | 只给 Mesa 用 |
| 内核源码（linux、freebsd、drm-kmod） | `~/src/xe-src` | MIT / BSD | 沿用上游 `harness/` 与 `build/` 的流程，不用改 |

## 许可注意

- `native/` 新代码 BSD-2-Clause；链接的 Mesa 是 MIT，兼容。
- 不要从 `plugin/`（PolyForm Noncommercial）、`translator/`（LGPL-3.0）拷贝代码到 `native/`。需要参考时只看思路，重写。
- `userland/patches/libdrm-macos.patch` 是 PolyForm NC：保持原样即可，不要合并进 `native/`。
