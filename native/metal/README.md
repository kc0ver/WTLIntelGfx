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
| `src/NXBlit.mm` | M3：线性缓冲区填充、缓冲区复制和 2D 纹理复制，在同步命令缓冲中按 encoder 顺序执行 |
| `src/NXProtocolStub.mm` | M2：为 `MTL*` 协议里尚未实现的 selector 安装兜底实现（`+resolveInstanceMethod:` → void/id/标量返回 no-op/nil/0；结构体返回值不猜 ABI），避免系统 bundle 被新应用调用时 unrecognized selector 崩溃 |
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
- 未完成：present / WindowServer 上屏、`'XGDR'` 转发通路。M3 真机测试通过进程内加载构建目录中的 bundle。

### M3 离屏纹理绘制

- `MTLVertexDescriptor` 支持一组逐顶点数据（`buffer(0)`），属性格式为 Float / Float2 / Float3 / Float4。绘制记录保留调用时的管线、顶点缓冲与偏移、viewport、纹理和采样器。
- 片段着色器支持 `texture(0)` + `sampler(0)` 的单层 BGRA8Unorm / RGBA8Unorm 2D 纹理采样。采样器支持归一化坐标、clamp-to-edge、nearest / linear；纹理与绘制目标使用独立 BO。
- `tests/m3_tex_draw.m` 验证顶点缓冲偏移、非零 `vertexStart`、稀疏属性槽、插值以及逐像素回读。

### M3 blit / render 常量缓冲

- Blit 支持缓冲区字节填充及缓冲区、单层 2D 纹理之间的线性复制，覆盖 BGRA8Unorm / RGBA8Unorm。CPU 在 `commit` 时按记录顺序执行拷贝，前一个 GPU encoder 已同步等待完成，后续 encoder 可以立即使用结果。
- VS 和 FS 各可绑定 `buffer(0…15)` 的只读常量缓冲区。缓冲区偏移按 16 字节对齐，`setVertexBytes:` 和 `setFragmentBytes:` 在记录时复制最多 4096 字节。单次绘制使用记录时的绑定和偏移。
- `tests/m3_blit_constants.m` 让 GPU 使用 blit 上传的纹理和常量进行绘制，再用 blit 回读并验证像素、行尾填充及边界错误。

### M3 索引绘制与颜色混合

- 单颜色目标和三角形列表支持直接索引绘制。索引支持 16/32 位无符号整数、缓冲区字节偏移、正负 `baseVertex` 和 `baseInstance`。提交前校验索引缓冲区的字节范围和对齐。
- BGRA8/RGBA8 UNORM 支持独立 RGB/alpha 混合方程、常量混合色和分量写掩码。间接绘制、双源混合和深度/模板仍待实现。

## TODO（按里程碑）

- M1（2026-12-21 真机 PASS）：compute 路径 + `tests/m1_metal_compute.m`（1024/1024 正确；见 `docs/native/m1-run.md`）。
- M2（2026-12-22 离屏真机 PASS，新 bundle 已装 `/Library/GPUBundles/`）：`MTLRenderCommandEncoder` 的
  clear / draw / `endEncoding`、`NXTexture` 绑定 IOSurface、`setViewport:`、`loadAction=Load/Clear`；
  `tests/m2_clear.m` + `tests/m2_triangle.m`（512 绿像素）；`NXProtocolStub.mm` 给未实现的 `MTL*`
  协议 selector 装 no-op/nil/0 兜底。**未完成**：WindowServer 上屏、`'XGDR'` 转发通路验证。
- M3：更多顶点布局和纹理/采样器绑定、深度/模板、异步队列 / fence。
- 全程：NSError 统一用 `NXErrorDomain`（见 `docs/native/conventions.md`）。
