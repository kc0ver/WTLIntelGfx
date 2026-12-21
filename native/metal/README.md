# native/metal — Metal 设备插件（M1 compute + M2 离屏 render）

替代上游 `plugin/`（legacy，Metal→Vulkan）的 Metal 设备层。

## 吃什么 / 吐什么

- 吃：Metal API 调用（`MTLDevice`、`MTLCommandQueue`、`MTLCommandBuffer`、encoders、resources、`MTLLibrary` 的 `.metallib`）。
- 吐：着色器交给 `air-to-nir` → `nir-to-xe`；每帧的状态交给 `xe-plan` → `xe-cmd` → `backend`（`nx_backend.h`）。

## 加载方式（沿用上游思路，M1 落地）

- 构建产物是一个 bundle（`NXMTLDriver`），安装到 `/Library/GPUBundles/` 下（目录名与 Info.plist 见上游 `tools/install.sh`、`build/build_plugin.sh`，M1 时照做）。
- 入口类 `NXDevice` 继承 `MTLIOAccelDevice`，实现 `<MTLDevice, MTLDeviceSPI>`；macOS 通过 `-initWithAcceleratorPort:` 创建它。
- accelerator port 交给 `backend/xnu-i915`（`nx_device_open`）。
- WindowServer 沙盒下 `/dev/dri` 打不开，按上游补丁的做法走 accelerator 的 IOKit user client（见 `backend/xnu-i915/README.md`）。

## 文件（M1 + M2 实现）

| 文件 | 内容 |
|---|---|
| `src/NXMetal.h` | `MTLIOAccelDevice` / `MTLDeviceSPI` 最小声明 + `NXDevice` / `NXBuffer` / `NXLibrary` / `NXFunction` / `NXComputePipelineState` / `NXCommandQueue` / `NXCommandBuffer` / `NXComputeCommandEncoder` / `NXTexture` / `NXRenderPipelineState` / `NXRenderCommandEncoder` 的内部接口（含 ivar） |
| `src/NXDevice.mm` | `NXDevice`（`initWithAcceleratorPort:` 打开 backend、枚举/创建资源、`newLibraryWithSource:` 走 super 取 `libraryDataContents` 后交给 `nx_air_parse`；M2：`newTextureWithDescriptor:`、`newTextureWithDescriptor:iosurface:plane:`、`newRenderPipelineStateWithDescriptor:error:`、`nx_clearPipelineForFormat:color:error:`）、`NXLibrary` / `NXFunction`、`NXComputePipelineState`（首次编译 AIR→NIR→Xe，code BO 随 pipeline 持有） |
| `src/NXCommandQueue.mm` | `NXCommandQueue` 与 `NXCommandBuffer` 创建 |
| `src/NXCommandBuffer.mm` | `NXBuffer`（GEM BO + WC 映射）、`NXComputeCommandEncoder`（buffer 绑定 / dispatch / 生成 `nx_cmd_compute` + `nx_submit_exec`）、`renderCommandEncoderWithDescriptor:`（只收 color attachment 0，拒绝 depth/stencil，失败时把错误记到 command buffer）、同步 `NXCommandBuffer`（encoder 创建阶段失败会让 `commit` 走到 `Error` 而不是静默 `Completed`） |
| `src/NXTexture.mm` | M2：`NXTexture`——自有 linear BO（bpr 64B 对齐）或直接导入 IOSurface 的页（`nx_bo_import_host`，base 必须页对齐；size 按页向上取整并用 `mincore` 校验页已映射）；`getBytes:` / `replaceRegion:` / `iosurface` |
| `src/NXRender.mm` | M2：`NXRenderPipelineState`（VS+FS 各一个 code BO）与 `NXRenderCommandEncoder`（clear + draw 收集，commit 时每个 job 一次同步提交、全量重发状态） |
| `build.sh` | 构建 `NXMTLDriver` bundle + 全部 C++ 模块（需要先跑 `build-mesa-macos.sh`） |
| `build-mesa-macos.sh` | 构建 macOS 所需 Mesa 26.2.5 静态库（NIR + Intel compiler + genxml + isl） |

### M1 语义 / 限制

- 只实现 compute 路径：`MTLDevice` 的 buffer / library / compute pipeline、`MTLCommandQueue`、`MTLCommandBuffer`（同步 `commit` + `waitUntilCompleted`）、`MTLComputeCommandEncoder`、`MTLBuffer`、`MTLLibrary`、`MTLFunction`、`MTLComputePipelineState`。
- `commit` 同步做完提交和等待，状态直接到 `Completed`；`NX_LOG=info` 打印 BO 列表与 fence。
- 直绑 buffer 走 `COMPUTE_WALKER.InlineData`（最多 4 个 buffer）；`setBytes:` / 纹理 / 采样器 / render / blit 在 M1 返回失败或 nil。
- 系统级加载（2026-12-21 真机 PASS）：仓库里 `kexts/XeGfxAccel/accel/xe/Info.plist` 已指向 `../../../Library/GPUBundles/NXMTLDriver` / `NXDevice`；`build.sh` 会产出 `$NX_OUT/metal/NXMTLDriver.bundle`。已通过 `NX_OUT=/tmp/NativeXe-build sudo -E bash tools/nx/install-m1-plugin.sh` 安装并重建 AuxKC，重启 + `arm-gpu.sh --no-ws` 后系统 `MTLCopyAllDevices()` 枚举到 1 个设备（`Intel Arc 130T (NativeXe)`，`m1_device: PASS`）；回滚用 `--revert <backup-dir>`。进程内测试用 `NX_TEST_PLUGIN=<NXMTLDriver>` 不需要改内核栈（同样 PASS）。

### M2 语义 / 限制（2026-12-22 真机 PASS，离屏）

- 只支持单个 color attachment（`BGRA8Unorm` / `RGBA8Unorm`）、1x MSAA、triangle list、无深度/模板/混合/纹理/采样器/顶点缓冲；
  VS 用 `[[vertex_id]]`（SGVS），`setViewport:` / `setScissorRect:` 只用 viewport 矩形。
- clear 不用硬件 fast clear：`nx_clearPipelineForFormat:color:error:` 按 clear color 生成 MSL → 系统 Metal 编译器 →
  AIR → Xe（按 format + color 位模式缓存），然后走一次全屏三角形 draw。
- 同步语义：encoder 收集 clear + draw，`commit` 时**每个 job 一次同步提交**（`nx_cmd_render_draw` 全量重发状态 +
  `nx_submit_exec` 等待完成），写 IOSurface 的 command buffer 在 `commit` 返回时结果已可见。
- IOSurface 零拷贝走 `nx_bo_import_host`（GEM_USERPTR `flags=0`）；RT 基址要求 4 KB 对齐。
- 复验：`m2_clear` / `m2_triangle` 连续 3 次 PASS；独立探针验证 UNORM 换算、三角形几何与方向、viewport、load/store 语义。
- 未完成：present / WindowServer 上屏、`'XGDR'` 转发通路；系统 `/Library/GPUBundles/NXMTLDriver.bundle` 仍是 M1 版。

## TODO（按里程碑）

- M1（2026-12-21 真机 PASS）：compute 路径 + `tests/m1_metal_compute.m`（1024/1024 正确；见 `docs/native/m1-run.md`）。
- M2（2026-12-22 离屏真机 PASS）：`MTLRenderCommandEncoder` 的 clear / draw / `endEncoding`、`NXTexture` 绑定 IOSurface、
  `setViewport:`、`loadAction=Load/Clear`；`tests/m2_clear.m` + `tests/m2_triangle.m`（512 绿像素）。
  **未完成**：present / WindowServer 上屏、`'XGDR'` 转发通路验证、`NXMTLDriver.bundle` 重新安装到系统。
- M3：顶点缓冲、索引、纹理、采样器、混合、深度/模板、blit encoder、异步队列 / fence；
  覆盖系统 bundle 前需要先把 `MTLRenderCommandEncoder` 剩余协议方法补成安全 no-op（现在只实现了约 20/120 个）。
- 全程：NSError 统一用 `NXErrorDomain`（见 `docs/native/conventions.md`）。
