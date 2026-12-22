# M2 离屏与上屏准备记录

> 以下是 M2 实验记录。当前已暂停上屏和 AGDC A/B 测试，最新状态与真机复现命令见 [M3 离屏阶段交接](m3-handoff.md)。

> 面向接手的 agent。目标见 `docs/native/milestones.md` M2：最简 render pass 走原生路径，画到 IOSurface，
> 由 WindowServer 上屏。
> **现状：离屏渲染真机 PASS；AGDC 修复生效（`debug.xegfx_agdc=1`）；编码器协议兜底已加；新
> `NXMTLDriver.bundle` 已安装并在系统级 `MTLCopyAllDevices` 模式验证。M2 验收只剩 WindowServer 上屏
> （需重启 WindowServer，会注销会话）与 `'XGDR'` 通路验证。依赖已从 `/tmp` 迁到 `$HOME/nx-deps`。**

## 1. 现状结论

- ✅ VS/FS 编译、Metal 渲染类、gen125 3D 状态序列全通，**真机出图**；进程内与系统级两种模式都通过。
- ✅ `m2_clear` PASS（IOSurface BGRA8 `0xffff0000` 0/4096 错；自有 BO RGBA8 `0xff00ff00` 0/4096 错）。
- ✅ `m2_triangle` PASS（`green=512 black=3584 other=0`）。
- ✅ M1 回归 PASS（`m1_backend_submit`、`m1_metal_compute`）。
- ✅ 收尾：IOSurface 小尺寸导入修好（16×16 PASS）、encoder 创建失败不再静默 `Completed`、`NX_RENDER_DUMP` 已删、
  5 个 README + 文档已更新。
- ✅ **AGDC**：`debug.xegfx_agdc=1`、`heads_published=16`、`heads_piped=16`（`arm-gpu.sh --no-ws`）。
- ✅ **协议兜底**：`native/metal/src/NXProtocolStub.mm` 为 `MTL*` 协议未实现 selector 装 no-op/nil/0
  （`+resolveInstanceMethod:`；结构体返回值不猜 ABI）。`stub_smoke` 探针验证调用未实现 encoder/command buffer
  方法不崩且仍出 512 绿像素。
- ✅ **新插件已装**：`/Library/GPUBundles/NXMTLDriver.bundle`（14,017,072 字节，12-22 18:24；备份
  `/Library/XeGfx/backup-m1-plugin-20261222-182442`）；不带 `NX_TEST_PLUGIN` 的 `m2_clear`/`m2_triangle`/`m1_metal_compute` 全 PASS。
- ⛔ 未完成：重启 WindowServer 验上屏。**2026-12-22 18:28 首次尝试失败**：WindowServer 加载新 bundle 后
  `CompositorMetal::new_compositor` 调私有 SPI `-[MTLCommandQueue setCompletionQueue:]`（不在公开
  `MTLCommandQueue` 协议里）→ unrecognized selector → SIGABRT 崩溃循环（crash report consecutiveCrashCount 6），
  桌面卡死、用户强制重启。**已修**：`NXProtocolStub.mm` 加 `nx_install_catchall_stub()`，所有 `NX*` 类的
  `+resolveInstanceMethod:` 在协议查不到时再装一个忽略参数、返回 0 的兜底 IMP（void/id/整数/BOOL 安全）。
  `stub_spi` 探针验证 `setCompletionQueue:` / `setSubmissionQueue:` / 未知 getter 不再崩溃；新 bundle 已于 18:47 重装。
- ℹ️ **当前开机（18:31）未武装 GPU 栈**（autostart 被 `/Library/XeGfx/autostart.disabled` 禁用，也没跑 arm-gpu.sh）：
  `debug.xegfx_stage=0`、`debug.xegfx_agdc=0`、无 `/dev/dri`。此时面板由 `XeGfxIntelFramebuffer`
  （class `XeGfxIntelFramebuffer`，节点 `.Display_boot`，带 `IOFBDependentIndex=0`、`IOFBUIScale`、
  `IOBacklightHandlerID`、`IOFBConfig`、`NVRMTiming`，EDID 走 eDP AUX 读出）驱动 → **缩放/HiDPI/亮度滑块都正常**。
  武装后（18:17–18:28 那次）显示节点变回普通 `IONDRVFramebuffer`（"Unknown Display"，无 EDID override/背光）→ 没缩放/亮度；
  另外 XeGfxIntelFB 有 boot guard（NVRAM `xeintelfb-starts`：连续两次没撑过 120 s 的启动会拒绝 probe，退回
  `IONDRVFramebuffer`；现在该值为 0）。**即：要保留 HiDPI/亮度就别武装；测上屏必须武装并重启 WindowServer，
  会回到简单显示路径。**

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
export PATH=$HOME/nx-deps/pybin:$HOME/nx-deps/py312/bin:$PATH PYTHONPATH=$HOME/nx-deps/py312
NX_OUT=$PWD/out bash tests/build_m2.sh      # clean rebuild 插件 + out/m2_clear / out/m2_triangle
NX_TEST_PLUGIN=$PWD/out/metal/NXMTLDriver ./out/m2_clear      # 进程内模式
./out/m2_clear                                                 # 系统级（用已装 bundle，MTLCopyAllDevices）
./out/m2_triangle
```

- clean rebuild 后 `m2_clear` / `m2_triangle` / `m1_metal_compute` / `m1_backend_submit` 全 PASS；
  `ReadLints` 对全部改动文件无诊断。
- 独立认证探针（源码存在 `~/nx-deps/probes/`，不进仓库）：`m2_cert`（UNORM/几何/viewport/load-store）、
  `m2_cert_a`（IOSurface 尺寸）、`m2_nilenc`（nil encoder → Error）、`stub_smoke`（未实现协议方法兜底）。

| 检查项 | 结果 |
|---|---|
| 非平凡 clear color (0.25, 0.5, 0.75, 1.0)，IOSurface 16×16 / 64×64 / 128×64 / 256×256 | 字节 `B=191 G=128 R=64 A=255`，0 像素错 → UNORM 换算由 GPU 完成，不是 CPU memset |
| 三角形几何与方向 | 每行绿色宽度 `62-4y`（y=0..15），y≥16 全黑，合计 512 → 顶边在 y=0，Metal 左上原点正确 |
| `setViewport(0,0,32,32)` | 绿色 128 像素且全在视口内 → viewport/scissor 状态生效 |
| `loadAction=Load` + draw | 先 clear 蓝再 Load 画三角形：green=512 / blue=3584 / other=0 → load/store 语义正确 |
| encoder 创建失败（nil descriptor） | `encoder=nil`、`status=5 (Error)`、带 `NXErrorDomain` 描述 → 不再静默成功 |

- 渲染路径没有对 RT 内存的 CPU 写入（`NXTexture` 只在创建时把自有 BO 清零；`nx_state_render.cpp` 只写状态内存）。
- 新插件安装后（12-22 18:24）**不带 `NX_TEST_PLUGIN`** 的系统级 `m2_clear` / `m2_triangle` / `m1_metal_compute`
  也全 PASS；`stub_smoke` PASS（调用 20+ 个 M2 未实现的 encoder/command buffer 方法无崩溃，仍 512 绿像素）。
- 18:47 重装后（catch-all 兜底）在未武装状态下用 `stub_spi` 验证：`setCompletionQueue:` /
  `setSubmissionQueue:` / 未知 getter 均返回安全值、不崩溃（GPU 用例因未武装 `/dev/dri` 缺失暂未复跑）。

## 4. 剩余工作（按优先级）

1. **重启 WindowServer 验上屏（会注销当前会话，需先征得用户同意；且会切到 GPU 显示路径，HiDPI/亮度会暂时消失）**：
   - 需先 `arm-gpu.sh --no-ws` 或直接 `arm-gpu.sh`；新 bundle（18:47，含 catch-all）已装在
     `/Library/GPUBundles/NXMTLDriver.bundle`。若 WindowServer 仍崩：crash report 里看
     `unrecognized selector`，把新 selector 加进对应协议兜底/catch-all 日志（`NX_LOG=info` 可看到
     `catch-all stub installed: ...`）。
   - 崩溃时防止卡死：`/Library/GPUBundles/nvmtl-allow.txt` 里 `!WindowServer` 需在两次崩溃后被 guard 改成
     `-WindowServer`（18:28 那次 guard 没生效，allow.txt 没变，WindowServer 连续崩了 6 次）；重试前确认
     `/tmp/xegfx-ws-guard.sh` 在跑或手动准备回滚（把 allow 改 `-WindowServer` 或重启）。
   - 风险点：`debug.xegfx_agdc_fbmap: n=0 (noidx 1 ...)` slot 表空（K5 有 `slot[0]=fb` 回退）；
     若配不到显示管道，给 `nvdaAgdcScan()` 加「无 `IOFBDependentIndex` → slot 0」回退（再编/装 kext + 重启）。
2. **`'XGDR'` 转发通路验证**：WindowServer 沙盒下 `/dev/dri` 只读 clone 节点 → `NMXAccel` `'XGDR'` user client
   （`native/metal` 插件与 `backend/xnu-i915` 已有实现，见 `findings.md`）。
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
| `native/metal/src/NXProtocolStub.mm`（新） | M2：`MTL*` 协议未实现 selector 的 no-op/nil/0 兜底（`+resolveInstanceMethod:`；结构体返回值不猜 ABI）；各 `NX*` 类加 `+resolveInstanceMethod:` |
| `native/metal/src/NXDevice.mm` | `newTextureWithDescriptor:` / `...iosurface:plane:` / `newRenderPipelineStateWithDescriptor:error:` / `nx_clearPipelineForFormat:color:error:`（clear 用 `newLibraryWithSource:` 现编 MSL） |
| `native/metal/src/NXCommandBuffer.mm` | `renderCommandEncoderWithDescriptor:`（仅 color attachment 0，拒绝 depth/stencil，失败记错误）；commit 按 encoder 类型分发 |
| `native/metal/build.sh` | 加入 `NXTexture.mm` / `NXRender.mm` / `NXProtocolStub.mm` / `nx_state_render.cpp` |
| `tests/m2_clear.m` / `tests/m2_triangle.m` / `tests/build_m2.sh`（新） | M2 用例与构建脚本 |
| `docs/native/milestones.md` + 5 个 `README.md` | 状态与接口文档 |
| `kexts/XeGfxAGDC/nvrm-agdc.cpp`（单独提交 `d312a21` + `7c43e10`） | `nvdaAgdcTargets()` / `nvdaAgdcScan()`：遍历全部匹配项 + 同时尝试 `AGDC_FB_CLASS` 与 `IONDRVFramebuffer`，保留 `IOPCIDevice` 祖先 + `vendor-id 0x8086` 过滤 |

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
再叠上本仓库 `nvdaAgdcTargets()` / `nvdaAgdcScan()` 的修复（遍历 + 双类名匹配，已提交 `7c43e10`），
然后按 §7 的参数编译。**注意补丁 0001 会把 `AGDC_FB_CLASS` 改成 `"XeGfxIntelFramebuffer"`，但本机
XeGfxIntelFB 0.10.2 发布的 framebuffer 类名是 `IONDRVFramebuffer`（registry 里没有 `XeGfxIntelFramebuffer`），
所以仓库源码里的双类名回退不能删，否则 `debug.xegfx_agdc` 会退回 `-1`。** 校验方式：
`comm -23 <(strings -a 已装二进制 | sort -u) <(strings -a 新二进制 | sort -u)` 里不应再出现
`xegfx_agdc_k5_bgra` / `xegfx_agdc_k5_colour` / `xegfxagdcnobgra` 等特性字符串。

## 7. 环境备忘

- **依赖目录（不要放 `/tmp`，重启会清空）**：`$HOME/nx-deps/`
  - `$HOME/nx-deps/mesa-26.2.5`（源码）、`$HOME/nx-deps/mesa-build`（静态库；`build-mesa-macos.sh` 默认指向这里）
  - `$HOME/nx-deps/pybin/python` → `~/.local/bin/python3.12`；`$HOME/nx-deps/py312`（meson/ninja/mako/packaging/pyyaml）
  - 重建：`export PATH=$HOME/nx-deps/pybin:$HOME/nx-deps/py312/bin:$PATH PYTHONPATH=$HOME/nx-deps/py312;
    bash native/metal/build-mesa-macos.sh`（脚本与 tests 的默认路径已改为 `$HOME/nx-deps`）
  - `$HOME/nx-deps/probes/`：独立认证探针源码（临时性质，不进仓库）
- `native/metal/build.sh` 全量重编约 58 秒；`tests/build_m2.sh` 一并重建两个 M2 用例。
- 内核栈：`printf '%s\n' '<sudo 密码>' | sudo -S bash /Users/xiake/Desktop/xegfx/package/scripts/arm-gpu.sh --no-ws`
  （用户已授权 sudo；密码不落盘；不带 `--no-ws` 会重启 WindowServer 并注销会话）。
- 新插件安装：`printf '%s\n' '<sudo 密码>' | sudo -S env NX_OUT=$PWD/out bash tools/nx/install-m1-plugin.sh`
  （会替换 `/Library/GPUBundles/NXMTLDriver.bundle`、重建 AuxKC；本次执行于 12-22 18:24，备份
  `/Library/XeGfx/backup-m1-plugin-20261222-182442`）。
- AGDC kext 安装备份：`/Library/XeGfx/backup-agdc-20261222-005415`（最终版；deploy 脚本逻辑与
  `tools/nx/install-m1-plugin.sh` 的 `rebuild_auxkc` 相同，替换 `/Library/Extensions/XeGfxAGDC.kext` +
  `kmutil create -n aux ...`；`kmutil unload -b org.watchthelight.XeGfxAGDC` 可以，但 `kmutil load` 要求重启才生效）。
- AGDC kext 编译参数（来自 `/Users/xiake/Desktop/xegfx/research/wtl/build/build_xegfxagdc.sh`）：
  `xcrun clang++ -arch x86_64 -fapple-kext -mkernel -nostdinc -I$KHDR -I$D -DKERNEL -DKERNEL_PRIVATE
  -DDRIVER_PRIVATE -DAPPLE -DNeXT -DNMX_XEGFX -std=c++17 -fno-rtti -fno-exceptions -fno-builtin -fno-common -O2`，
  链接 `-Xlinker -kext -lkmodc++ -lkmod -lcc_kext`，`Info.plist` 取 `kexts/XeGfxAGDC/xe/Info.plist`。
- 临时工具（不入库）：`/tmp/m2_cert.m`、`/tmp/m2_cert_a.m`、`/tmp/m2_nilenc.m`、`/tmp/relink.sh`、
  `/tmp/compile_stage.cpp`、`/tmp/dump_metallib.mm`、`/tmp/userptr_probe.cpp`、`/tmp/m2_shaders.metal`。
