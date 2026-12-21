# M2 交接文档（2026-12-22 收尾版：离屏渲染已提交，M2 验收仍缺上屏）

> 面向接手的 agent。目标见 `docs/native/milestones.md` M2：最简 render pass 走原生路径，画到 IOSurface，
> 由 WindowServer 上屏。
> **现状：离屏渲染（clear / 全屏三角形）真机 PASS、已独立认证并提交；M2 验收里的「WindowServer 上屏可见」与
> M1 遗留的 `'XGDR'` 通路仍未验证，系统里装的还是 M1 版插件。**

## 1. 现状结论

- ✅ VS/FS 编译、Metal 渲染类、gen125 3D 状态序列全通，**真机出图**。
- ✅ `m2_clear` PASS（IOSurface BGRA8 `0xffff0000` 0/4096 错；自有 BO RGBA8 `0xff00ff00` 0/4096 错）。
- ✅ `m2_triangle` PASS（`green=512 black=3584 other=0`）。
- ✅ M1 回归 PASS（`m1_backend_submit`、`m1_metal_compute`）。
- ✅ 收尾已做：IOSurface 小尺寸导入修好（16×16 也 PASS）、encoder 创建失败不再静默 `Completed`、
  `NX_RENDER_DUMP` 调试代码删除、5 个 `README.md` 更新、代码已提交。
- ⛔ 未完成：把新 `NXMTLDriver.bundle` 装进 `/Library/GPUBundles/`（现装的是 12-21 22:35 的 M1 版，
  13,912,144 字节）；WindowServer 上屏；`'XGDR'` 转发通路；AGDC 仍 `-1`（根因已定位并改好源码，
  kext 已编出但**未安装**）。

## 2. 修复的根因

1. `native/nir-to-xe/src/nx_compile.cpp`：FS 的 `brw_fs_prog_key.nr_color_regions` 未置位（0），
   `brw_emit_fb_writes()` 走 `use_null_rt` 丢弃全部 RT 写。现为 `key.nr_color_regions = 1`
   与 `params.max_polygons = 1`（PS 由 96B 变 112B，含真实 RT 写）。
2. `native/xe-cmd/src/nx_state_render.cpp`：缺 `3DSTATE_DRAWING_RECTANGLE`（默认裁剪到 (0,0)..(0,0)）。
   现补上（`0,0 .. w-1,h-1`，origin 0,0），并补 `3DSTATE_PRIMITIVE_REPLICATION`（关闭）与
   `3DSTATE_BINDING_TABLE_POINTERS_VS/HS/DS/GS`（清零）。
3. 同上：`isl_view.swizzle` 零初始化是 `ISL_CHANNEL_SELECT_ZERO`，写出全 0；现为 `ISL_SWIZZLE_IDENTITY`；
   尾部 `PIPE_CONTROL` 补 `DCFlushEnable` / `TileCacheFlushEnable` / `FlushLLC` / `L3FabricFlush`。
4. `tests/m2_clear.m`：x86_64 小端下 BGRA8 纯红字节 `{B=0,G=0,R=255,A=255}` 对应 `0xFFFF0000u`
   （原断言 `0xFF0000FF` 是错的）；并改成无条件跑完两个子用例。
5. `native/metal/src/NXTexture.mm`：IOSurface `alloc` 小于 4 KB / 非页整数倍时（如 16×16 `alloc=1024`）
   `size = alloc & ~4095` 得到 0 → 纹理 nil。改为按页向上取整（取 `max(alloc, bpr*h)`）并用 `mincore`
   校验这些页确实映射，避免 pin 到分配之外的地址。
6. `native/metal/src/NXCommandBuffer.mm`：`renderCommandEncoderWithDescriptor:` 失败（nil descriptor /
   非 `NXTexture` / depth-stencil）时把错误记到 command buffer，`commit` 走 `Error` 而不是静默 `Completed`。

## 3. 复验记录（2026-12-22）

```bash
export PATH=/tmp/nx-pybin:/tmp/nx-py312/bin:$PATH PYTHONPATH=/tmp/nx-py312
NX_OUT=$PWD/out bash tests/build_m2.sh      # clean rebuild 插件 + out/m2_clear / out/m2_triangle
NX_TEST_PLUGIN=$PWD/out/metal/NXMTLDriver ./out/m2_clear
NX_TEST_PLUGIN=$PWD/out/metal/NXMTLDriver ./out/m2_triangle
```

- clean rebuild 后 `m2_clear` / `m2_triangle` / `m1_metal_compute` / `m1_backend_submit` 全 PASS；
  `ReadLints` 对全部改动文件无诊断。
- 独立认证探针（临时、不入库：`/tmp/m2_cert.m`、`/tmp/m2_cert_a.m`、`/tmp/m2_nilenc.m`）：

| 检查项 | 结果 |
|---|---|
| 非平凡 clear color (0.25, 0.5, 0.75, 1.0)，IOSurface 16×16 / 64×64 / 128×64 / 256×256 | 字节 `B=191 G=128 R=64 A=255`，0 像素错 → UNORM 换算由 GPU 完成，不是 CPU memset |
| 三角形几何与方向 | 每行绿色宽度 `62-4y`（y=0..15），y≥16 全黑，合计 512 → 顶边在 y=0，Metal 左上原点正确 |
| `setViewport(0,0,32,32)` | 绿色 128 像素且全在视口内 → viewport/scissor 状态生效 |
| `loadAction=Load` + draw | 先 clear 蓝再 Load 画三角形：green=512 / blue=3584 / other=0 → load/store 语义正确 |
| encoder 创建失败（nil descriptor） | `encoder=nil`、`status=5 (Error)`、带 `NXErrorDomain` 描述 → 不再静默成功 |

- 渲染路径没有对 RT 内存的 CPU 写入（`NXTexture` 只在创建时把自有 BO 清零；`nx_state_render.cpp` 只写状态内存）。

## 4. 剩余工作（按优先级）

1. **AGDC 未起（`debug.xegfx_agdc=-1`）**：根因是 `kexts/XeGfxAGDC/nvrm-agdc.cpp` 的 `nvdaAgdcTargets()`
   用 `copyMatchingService()` 只取任意一个 `IONDRVFramebuffer`，拿到固件的 `.Display_boot`（无 `IOPCIDevice` 祖先）
   就放弃。源码已改为 `getMatchingServices()` 遍历并挑第一个祖先是 `IOPCIDevice` 且 `vendor-id == 0x8086` 的
   framebuffer（带 `FBLOG` 计数日志）。已用 wtl 的编译参数编出
   `/tmp/XeGfxAGDC-build/XeGfxAGDC.kext`（cc/ld 均 0 错），**尚未安装**——安装需要替换
   `/Library/Extensions/XeGfxAGDC.kext` + 重建 AuxKC + 重启，然后 `arm-gpu.sh --no-ws`，
   用 `sysctl debug.xegfx_agdc` 变 `1`、`debug.nvaccel_heads_piped != 0` 判定成功。
2. **M2 验收缺口**：装新 `NXMTLDriver.bundle`（`NX_OUT=$PWD/out sudo -E bash tools/nx/install-m1-plugin.sh`）→
   验证 WindowServer 上屏 → 验证 `'XGDR'` 转发通路。覆盖系统 bundle 前先把 `MTLRenderCommandEncoder`
   剩余协议方法补成安全 no-op（SDK 头里有 120 个方法声明，现在只实现约 20 个），否则新启动应用可能
   因未实现选择器崩溃；`lsof` 显示当前有 33 个进程仍持有 M1 版 bundle。
3. **M3 预告**：`nr_color_regions = 1` 硬编码（多 RT 要由 pipeline 决定）；`nx_cmd_render_draw`
   每次 draw 全量重发状态；每个 job 一次同步提交；仅单 color attachment / triangle list / 无深度模板 /
   无顶点缓冲；RT 基址要求 4 KB 对齐；`native/xe-plan` 尚未接入。

## 5. 代码改动清单

| 文件 | 内容 |
|---|---|
| `backend/include/nx_backend.h` | `nx_bo_import_host()`（GEM_USERPTR） |
| `backend/xnu-i915/src/nx_backend_xnu.cpp` | userptr 导入；`nx_bo.userptr` 标记（释放不 munmap）；提交时除 batch 外对象加 `EXEC_OBJECT_WRITE` |
| `native/air-to-nir/src/air_reader.cpp` | 放开 vertex / fragment 入口点 |
| `native/nir-to-xe/include/nx_compile.h` / `src/nx_compile.cpp` | `nx_vs_meta` / `nx_ps_meta`；VS/FS 编译路径 + `nr_color_regions=1` / `max_polygons=1` |
| `native/xe-cmd/include/nx_cmd.h` | M2 接口（`nx_cmd_state_mem` / `nx_cmd_render_target` / `nx_cmd_pipeline_3d` / `nx_cmd_draw_3d` / `nx_cmd_render_draw` / `nx_cmd_render_end`） |
| `native/xe-cmd/src/nx_state_render.cpp`（新） | gen125 全量 3D 状态序列 + 16 KB 状态内存（surface state `0x0`、CC_VIEWPORT `0x40`、BLEND `0x80`、COLOR_CALC `0x100`、SCISSOR `0x140`、SF_CLIP_VIEWPORT `0x180`、绑定表 `0x1000`） |
| `native/metal/src/NXMetal.h` | `NXTexture` / `NXRenderPipelineState` / `NXRenderCommandEncoder` / `NXDevice` 新方法声明 |
| `native/metal/src/NXTexture.mm`（新） | 自有 linear BO + IOSurface 零拷贝导入（页向上取整 + `mincore` 校验）；`getBytes:` / `replaceRegion:` / `iosurface` |
| `native/metal/src/NXRender.mm`（新） | pipeline 编译（VS+FS 各一个 code BO）、encoder（clear + draw，每 job 一次同步提交） |
| `native/metal/src/NXDevice.mm` | `newTextureWithDescriptor:` / `...iosurface:plane:` / `newRenderPipelineStateWithDescriptor:error:` / `nx_clearPipelineForFormat:color:error:`（clear 用 `newLibraryWithSource:` 现编 MSL） |
| `native/metal/src/NXCommandBuffer.mm` | `renderCommandEncoderWithDescriptor:`（仅 color attachment 0，拒绝 depth/stencil，失败记错误）；commit 按 encoder 类型分发 |
| `native/metal/build.sh` | 加入 `NXTexture.mm` / `NXRender.mm` / `nx_state_render.cpp` |
| `tests/m2_clear.m` / `tests/m2_triangle.m` / `tests/build_m2.sh`（新） | M2 用例与构建脚本 |
| `docs/native/milestones.md` + 5 个 `README.md` | 状态与接口文档 |
| `kexts/XeGfxAGDC/nvrm-agdc.cpp`（单独提交） | `nvdaAgdcTargets()` 改为遍历匹配项（AGDC 起不来的根因） |

### 关键设计决定（接手时不要推翻）

- IOSurface 零拷贝：`I915_GEM_USERPTR` + `flags=0`（`I915_USERPTR_UNSYNCHRONIZED` 在 XNU shim 上 `ENOTSUPP`）。
- 无顶点缓冲：VS 用 `[[vertex_id]]`，走 SGVS 元素槽（`VertexBufferIndex = 31`），与 ANV `genX_shader.c` 一致。
- 坐标系：`flip_y = 1` 时 `SF_CLIP_VIEWPORT.m11 = -h/2`（Metal NDC +Y 向上）。
- clear 实现：按 clear color 生成 MSL → 系统 Metal 编译器 → AIR → Xe，走一次全屏三角形 draw。

## 6. AGDC kext 重建须知（重要）

仓库里的 `kexts/XeGfxAGDC/` 是**未打本地补丁的基线**；系统里已装的 `XeGfxAGDC.kext` 等于
基线 + `/Users/xiake/Desktop/xegfx/research/cnk/gpu/patches/wtlintelgfx/` 里三个补丁的 XeGfxAGDC 部分：

- `0001-local-zero-copy-intel-flip-…patch`（`nvrm-agdc.cpp`）
- `0008-local-agdc-k5-bgra-and-colour-stages.patch`（`nvrm-agdc-k5.h` + `nvrm-agdc.cpp`）
- `0016-local-agdc-planescaler-bgra-and-nvmtl-live-telemetry.patch`（`nvrm-agdc-k5.h`）

只编仓库基线会**丢掉 K5 BGRA(0x10001) / colour stages(1/2/4)** 等能力（`arm-gpu.sh` 会写
`debug.xegfx_agdc_k5_bgra=1 debug.xegfx_agdc_k5_colour=1`），CoreDisplay 会退回每帧一次全屏 GPUPass。
正确做法：`git apply -p1 --include='kexts/XeGfxAGDC/*' <patch>`（三个补丁按 0001 → 0008 → 0016 顺序），
再叠上本仓库 `nvdaAgdcTargets()` 的遍历修复，然后按 §7 的参数编译。校验方式：
`comm -23 <(strings -a 已装二进制 | sort -u) <(strings -a 新二进制 | sort -u)` 里不应再出现
`xegfx_agdc_k5_bgra` / `xegfx_agdc_k5_colour` / `xegfxagdcnobgra` 等特性字符串。

## 7. 环境备忘

- `/tmp` 依赖（重启会丢）：Mesa 26.2.5 源码 + `/tmp/mesa-build` 静态库、`/tmp/nx-py312`（meson/ninja/mako/pyyaml）、
  `/tmp/nx-pybin/python3`；下载走代理 `http://127.0.0.1:7897`；重建用 `native/metal/build-mesa-macos.sh`。
- 单文件快速重编 + 重链（临时脚本）：`/tmp/relink.sh <源文件>`（约 1.5 秒）；全量 `native/metal/build.sh` 约 58 秒。
- 内核栈：`printf '%s\n' '<sudo 密码>' | sudo -S bash /Users/xiake/Desktop/xegfx/package/scripts/arm-gpu.sh --no-ws`
  （用户已授权 sudo；密码不落盘）。
- AGDC kext 编译参数（来自 `/Users/xiake/Desktop/xegfx/research/wtl/build/build_xegfxagdc.sh`）：
  `xcrun clang++ -arch x86_64 -fapple-kext -mkernel -nostdinc -I$KHDR -I$D -DKERNEL -DKERNEL_PRIVATE
  -DDRIVER_PRIVATE -DAPPLE -DNeXT -DNMX_XEGFX -std=c++17 -fno-rtti -fno-exceptions -fno-builtin -fno-common -O2`，
  链接 `-Xlinker -kext -lkmodc++ -lkmod -lcc_kext`，`Info.plist` 取 `kexts/XeGfxAGDC/xe/Info.plist`。
- 临时工具（不入库）：`/tmp/m2_cert.m`、`/tmp/m2_cert_a.m`、`/tmp/m2_nilenc.m`、`/tmp/relink.sh`、
  `/tmp/compile_stage.cpp`、`/tmp/dump_metallib.mm`、`/tmp/userptr_probe.cpp`、`/tmp/m2_shaders.metal`。
