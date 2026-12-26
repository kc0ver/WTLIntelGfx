# native/metal — Metal 设备插件（M1 compute + M2/M3 离屏 render）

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
| `src/NXMetal.h` | `MTLIOAccelDevice` / `MTLDeviceSPI` 最小声明 + `NXDevice` / `NXBuffer` / `NXLibrary` / `NXFunction` / `NXComputePipelineState` / `NXCommandQueue` / `NXCommandBuffer` / `NXComputeCommandEncoder` / `NXTexture` / `NXSamplerState` / `NXDepthStencilState` / `NXFence` / `NXRenderPipelineState` / `NXRenderCommandEncoder` 的内部接口（含 ivar） |
| `src/NXDevice.mm` | `NXDevice`（`initWithAcceleratorPort:` 打开 backend、枚举/创建资源、`newLibraryWithSource:` 走 super 取 `libraryDataContents` 后交给 `nx_air_parse`；`newTextureWithDescriptor:` / `...iosurface:plane:`、`newRenderPipelineStateWithDescriptor:error:`、`newDepthStencilStateWithDescriptor:`、`newSamplerStateWithDescriptor:`、`newFence`、`nx_clearPipelineWithColorFormat:...`）、`NXLibrary` / `NXFunction`、`NXComputePipelineState`（首次编译 AIR→NIR→Xe，code BO 随 pipeline 持有）、`NXDepthStencilState`、`NXFence` |
| `src/NXCommandQueue.mm` | `NXCommandQueue` 与 `NXCommandBuffer` 创建 |
| `src/NXCommandBuffer.mm` | `NXBuffer`（GEM BO + WC 映射）、`NXComputeCommandEncoder`（最多 32 个 buffer 绑定；槽 ≥ 4 时用 32 项 GPU VA 指针表放进 InlineData / dispatch / fence 记录 / 生成 `nx_cmd_compute` + `nx_submit_exec`）、`renderCommandEncoderWithDescriptor:`（只收 color attachment 0，支持深度/模板附件校验，失败时把错误记到 command buffer）、`NXCommandBuffer`（`commit` 异步派发到设备级串行队列，状态 `Committed → Scheduled → Completed/Error`；支持 `enqueue`、`waitUntilScheduled`、`waitUntilCompleted`、scheduled/completed handler；encoder 创建阶段失败会让 `commit` 走到 `Error` 而不是静默 `Completed`） |
| `src/NXTexture.mm` | `NXTexture`——颜色纹理为自有 linear BO（bpr 64B 对齐）或直接导入 IOSurface 的页（`nx_bo_import_host`，base 必须页对齐；size 按页向上取整并用 `mincore` 校验页已映射）；M3 深度/模板纹理为 Tile4 BO（D32F/D16/S8/D32F+S8/D24+S8，`_bo` 深度平面 + `_stencil_bo` 独立模板平面）；`getBytes:` / `replaceRegion:` / `iosurface` |
| `src/NXRender.mm` | `NXRenderPipelineState`（VS+FS 各一个 code BO，记录颜色/深度/模板格式）与 `NXRenderCommandEncoder`（clear + draw 收集，支持深度/模板状态、depth bounds、stencil reference、多个纹理/采样器槽与 fence 记录；执行时每个 job 一次同步提交并等待、全量重发状态） |
| `src/NXBlit.mm` | M3：线性缓冲区填充、缓冲区复制和 2D 纹理复制，在 command buffer 执行时按 encoder 顺序执行；fence 记录与协议兜底 |
| `src/NXProtocolStub.mm` | 为 `MTL*` 协议里尚未实现的 selector 安装兜底实现。协议外私有 SPI 的兜底在安装成功时按类和 selector 写一条 os_log |
| `build.sh` | 构建 `NXMTLDriver` bundle + 全部 C++ 模块（需要先跑 `build-mesa-macos.sh`） |
| `build-mesa-macos.sh` | 构建 macOS 所需 Mesa 26.2.5 静态库（NIR + Intel compiler + genxml + isl） |

### M1 语义 / 限制

- 只实现 compute 路径：`MTLDevice` 的 buffer / library / compute pipeline、`MTLCommandQueue`、`MTLCommandBuffer`（M1 为同步 `commit`，现已改为异步，见「M3 异步提交」）、`MTLComputeCommandEncoder`、`MTLBuffer`、`MTLLibrary`、`MTLFunction`、`MTLComputePipelineState`。
- M1 时 `commit` 同步做完提交和等待，状态直接到 `Completed`；现在 `commit` 异步返回，`waitUntilCompleted` 等待结果可见。`NX_LOG=info` 打印 BO 列表与 fence。
- 直绑 buffer 走 `COMPUTE_WALKER.InlineData`（最多 4 个 buffer）；`setBytes:` / 纹理 / 采样器 / render / blit 在 M1 返回失败或 nil。
- 系统级加载（2026-12-21 真机 PASS）：仓库里 `kexts/XeGfxAccel/accel/xe/Info.plist` 已指向 `../../../Library/GPUBundles/NXMTLDriver` / `NXDevice`；`build.sh` 会产出 `$NX_OUT/metal/NXMTLDriver.bundle`。已通过 `NX_OUT=/tmp/NativeXe-build sudo -E bash tools/nx/install-m1-plugin.sh` 安装并重建 AuxKC，重启 + `arm-gpu.sh --no-ws` 后系统 `MTLCopyAllDevices()` 枚举到 1 个设备（`Intel Arc 130T (NativeXe)`，`m1_device: PASS`）；回滚用 `--revert <backup-dir>`。进程内测试用 `NX_TEST_PLUGIN=<NXMTLDriver>` 不需要改内核栈（同样 PASS）。

### M2 语义 / 限制（2026-12-22 真机 PASS，离屏）

- 只支持单个 color attachment（`BGRA8Unorm` / `RGBA8Unorm`）、1x MSAA、triangle list、无深度/模板/混合/纹理/采样器/顶点缓冲；
  VS 用 `[[vertex_id]]`（SGVS），`setViewport:` / `setScissorRect:` 只用 viewport 矩形。
- clear 不用硬件 fast clear：`nx_clearPipelineWithColorFormat:...` 按 clear color/clearDepth/clearStencil 生成 MSL
  （深度/模板用 `[[depth(any)]]` / `[[stencil]]` 输出）→ 系统 Metal 编译器 → AIR → Xe（按格式与位模式缓存），
  然后走一次全屏三角形 draw；只清深度/模板而颜色为 Load 时用颜色写掩码 0 保留颜色。
- 执行语义：encoder 收集 clear + draw，command buffer 执行时**每个 job 一次同步提交**（`nx_cmd_render_draw` 全量重发状态 +
  `nx_submit_exec` 等待完成）；`commit` 本身异步返回，写 IOSurface 的结果在 `waitUntilCompleted` 返回后可见。
- IOSurface 零拷贝走 `nx_bo_import_host`（GEM_USERPTR `flags=0`）；RT 基址要求 4 KB 对齐。
- 复验：`m2_clear` / `m2_triangle` 连续 3 次 PASS；独立探针验证 UNORM 换算、三角形几何与方向、viewport、load/store 语义。
- 未完成：present / WindowServer 上屏、`'XGDR'` 转发通路。M3 真机测试通过进程内加载构建目录中的 bundle。

### M3 离屏纹理绘制

- `MTLVertexDescriptor` 支持一组逐顶点数据，可位于 `buffer(0…15)` 中任一槽。支持 Float / Float2 / Float3 / Float4
  和 UChar4Normalized。绘制记录保留调用时的管线、顶点缓冲与偏移、viewport、纹理和采样器。
- 片段着色器支持 `texture(0)` + `sampler(0)` 的单层 BGRA8Unorm / RGBA8Unorm 2D 纹理采样。采样器支持归一化坐标、clamp-to-edge、nearest / linear；纹理与绘制目标使用独立 BO。
- `tests/m3_tex_draw.m` 验证 `buffer(1)` 顶点缓冲偏移、非零 `vertexStart`、稀疏属性槽、插值、
  UChar4Normalized 颜色乘纹理以及逐像素回读。

### M3 blit / render 常量缓冲

- Blit 支持缓冲区字节填充及缓冲区、单层 2D 纹理之间的线性复制，覆盖 BGRA8Unorm / RGBA8Unorm。CPU 在 `commit` 时按记录顺序执行拷贝，前一个 GPU encoder 已同步等待完成，后续 encoder 可以立即使用结果。
- VS 和 FS 各可绑定 `buffer(0…15)` 的只读常量缓冲区。缓冲区偏移按 16 字节对齐，`setVertexBytes:` 和 `setFragmentBytes:` 在记录时复制最多 4096 字节。单次绘制使用记录时的绑定和偏移。
- `tests/m3_blit_constants.m` 让 GPU 使用 blit 上传的纹理和常量进行绘制，再用 blit 回读并验证像素、行尾填充及边界错误。

### M3 索引绘制与颜色混合

- 单颜色目标和三角形列表支持直接索引绘制。索引支持 16/32 位无符号整数、缓冲区字节偏移、正负 `baseVertex` 和 `baseInstance`。提交前校验索引缓冲区的字节范围和对齐。
- BGRA8/RGBA8 UNORM 支持独立 RGB/alpha 混合方程、常量混合色和分量写掩码。间接绘制、双源混合仍待实现。

### M3 深度/模板

- `MTLDepthStencilState` 支持深度比较函数、深度写使能、前后模板比较/操作/读写掩码与独立参考值；render encoder 支持 `setDepthStencilState:`、`setStencilReferenceValue:`、`setStencilFrontReferenceValue:backReferenceValue:` 和 `setDepthTestMinBound:maxBound:`（depth bounds）。
- 深度附件支持 `Depth32Float` / `Depth16Unorm`，模板附件支持 `Stencil8`，组合格式支持 `Depth32Float_Stencil8` / `Depth24Unorm_Stencil8`（1x MSAA）；load/store 支持 `Load` / `Clear` / `DontCare` / `Store`。组合格式要求深度和模板附件指向同一张纹理。
- clear 的深度/模板分别写入 `clearDepth` / `clearStencil`；`tests/m3_depth_stencil.m` 覆盖深度顺序/清除/相等比较/depth bounds、模板清除/Replace/掩码、独立 Stencil8 与格式不匹配拒绝。

### M3 多纹理/采样器与 fence

- FS 支持 `texture(0…15)` 与 `sampler(0…15)` 的稀疏绑定和任意配对；常量缓冲与纹理共享 31 项 BTI 预算并按使用槽紧凑编号。缺失的纹理/采样器绑定在提交前报错并保留目标纹理。
- 上屏兼容：`BGR10A2Unorm` 渲染目标、`MTLTextureType1DArray` + `R32Float` 纹理（切片写入/读取/blit）、
  函数常量（`newFunctionWithName:constantValues:` 的索引与命名常量，以及 `newFunctionWithDescriptor:error:`）、
  render 阶段的 device/SSBO 缓冲、`setScissorRect:`，以及 `/Library/GPUBundles/nvmtl-allow.txt` 进程白名单
  （`NX_TEST_PLUGIN` 进程内加载时放行）。`tests/m3_onscreen_compat.m` 覆盖前三项。
- 设备初始化调用继承的 `MTLIOAccelDevice initLimits`，使系统 Metal 纹理描述符校验使用已初始化的尺寸上限。
  `tests/m3_onscreen_compat.m` 检查 QuartzCore 创建 128×128 纹理所需的 2D 尺寸上限。
- `NXBuffer` 的公开缓冲区纹理方法（含 `newTiledTextureWithDescriptor:offset:bytesPerRow:`：优先零拷贝线性视图，被拒时回退为 `MTLStorageModeShared` 拷贝纹理并记录一次诊断）与 QuartzCore 的线性纹理 SPI 共用原 BO。视图保留其偏移和行距。
  绘制若采样同一颜色附件，则在每次绘制前从已完成的附件生成快照。
- 支持单 mip 3D 纹理的 CPU 分片读写和片段采样。AIR 内联采样器按其反射参数生成采样状态。
- 纹理槽空间 256（QuartzCore 会用到 192/194 号槽），sampler 受硬件 16 项限制；采样操作支持
  `tex`/`txl`/`txd`/`txb`/`txf`/`txs`/`query_levels`，其中 `txf`/`txs` 不占 sampler。
- 像素格式（`nx_mtl_cmd_format()`）：BGRA8/RGBA8（含 sRGB）、BGR10A2、R32Float、R/RG/RGBA 的
  8/16/32 位 unorm/float/uint 变体；整数格式只做采样，不做渲染目标。
- 诊断：`nx_fail`、函数常量/编译错误与 IOSurface 导入失败写 os_log（前缀 `NativeXe:`）；私有 SPI 的
  catch-all stub 安装成功时也写一次 os_log。可用
  `log show --predicate 'eventMessage CONTAINS "NativeXe"'` 定位失败原因。
- sampler 支持 nearest/linear、mip 过滤字段、`ClampToEdge` / `MirrorClampToEdge` / `Repeat` / `MirrorRepeat` / `ClampToZero` / `ClampToBorderColor`（透明黑/不透明黑/不透明白）、maxAnisotropy 1…16、lodMin/lodMax 钳制与 lodBias；片段着色器未显式绑定 sampler（`nil`）时回退为 Metal 默认 sampler（`nearest` / `clamp_to_edge` / `normalized=1` / `max_anisotropy=1`）。
- 顶点输入支持多顶点缓冲（最多 16 块，去重映射至 `3DSTATE_VERTEX_BUFFERS` 槽位 `0..15`）及 `MTLVertexStepFunctionPerVertex` / `MTLVertexStepFunctionPerInstance`（通过 `3DSTATE_VF_INSTANCING` 启用逐实例步进）。
- `MTLFence` 已实现；blit / render / compute encoder 的 `updateFence:` / `waitForFence:`（render 为 `afterStages:` / `beforeStages:`）按 encoder 执行顺序满足。`tests/m3_fence_multiencoder.m` 覆盖 blit → render → blit → compute → blit 的多 encoder 顺序、fence 对象与完成回调。命令缓冲异步提交见下节。

### M3 mipmap 与 LOD 采样（2026-12-22 真机 PASS）

- 2D 颜色纹理支持 `mipmapLevelCount > 1`（最多 16 级，且不超过尺寸允许的最大级数）；布局由 `nx_cmd_texture_layout()`
  按 ISL 的 linear mip 链计算，`replaceRegion:...mipmapLevel:` / `getBytes:...mipmapLevel:` 按级读写，
  越界级/尺寸静默忽略。深度/模板、IOSurface 导入与 1D array 仍只支持单级。
- Blit 支持各级缓冲区↔纹理、纹理↔纹理复制，`copyFromTexture:sourceSlice:sourceLevel:toTexture:...levelCount:`
  可一次复制多级；`generateMipmapsForTexture:` 用 CPU box filter 生成各级（当前只支持 BGRA8/RGBA8 unorm）。
- 采样 surface state 携带完整 mip 级数，`sample(sampler, coord, level(n))`（txl）、`sample`/`bias`（tex/txb）与
  `get_num_mip_levels()`（query_levels）走同一套 BTI/sampler 绑定；sampler 的 mipFilter、lodMinClamp/lodMaxClamp、
  lodBias 分别写入 `MipModeFilter` / `MinLOD` / `MaxLOD` / `TextureLODBias`。
- 渲染目标只能写 level 0（render pass descriptor 的 color attachment `level`/`slice` 必须为 0）。
- `tests/m3_mipmap.m` 覆盖逐级上传/回读、`generateMipmaps` 结果与多级 blit 复制、txl 显式级采样、LOD 0.5 三线性混合、
  LOD 钳制、无 mip 过滤 sampler 只取 level 0、`get_num_mip_levels`，以及级数超限 / 非 mip 纹理 generateMipmaps /
  越界级复制三条错误路径。

### M3 异步提交（2026-12-22 真机 PASS）

- `NXDevice` 持有设备级串行提交队列 `_execQueue` 与完成队列 `_waitQueue`，以及 3 槽复用渲染状态/命令缓冲池。`commit` 异步派发到 `_execQueue`；纯渲染末尾批次经 `nx_submit_async` 提交后移交 `_waitQueue` 串行执行 `GEM_WAIT`、释放槽位并触发 `Completed` 与完成回调（遇到 blit/compute/event 前先排空 `_waitQueue`）。
- CoreDisplay 的私有 SPI `commitAndWaitUntilSubmitted` 调用 `commit`：非 WindowServer 进程或内核 `debug.nvaccel_surface_gpu_on=0` 时等待 `Completed`；WindowServer 且内核开启 `debug.nvaccel_surface_gpu_on=1` 时，`commit` 先通过 `'XGDR'` selector 1（`nx_ws_surface_mark`）将写入的 `IOSurface` 标为 pending，`_waitQueue` 完成 `GEM_WAIT` 后再标为 ready，`commitAndWaitUntilSubmitted` 仅等待 `Scheduled`，由 `XeGfxAccel` 异步翻页线程等待完成标记实现 CPU/GPU 流水线重叠。
- WindowServer 的 `MTLTextureUsageRenderTarget` `IOSurface` 走定向 LRU 缓存（最多 32 项 / 192 MiB，绝不缓存仅 `ShaderRead` 的客户端窗口 surface，支持 `/Library/XeGfx/nosurfpin` 1 秒热关），避免每帧在 `EXECBUFFER2` 中重复 wire 20 MB 显示目标页。
- WindowServer 只读 `ShaderRead` 客户端 `IOSurface` 走 `GEM_CREATE` `shmem` staging 缓存（最多 32 项 / 192 MiB、`< 24 MiB`，空闲热态 BO 池 64 槽 / 384 MiB、`I915_MMAP_OFFSET_WB` 映射避免冷 `alloc+map+fault`；`IOSurfaceGetSeed` 脏检查跳过未变化窗口拷贝，变更时换用空闲池 BO 写入避免竞态；仅热态复用 BO 触发 `recopy >= 4 ms` 旁路到 `USERPTR`（128 槽 `_shmSlowSids`）；支持 `/Library/XeGfx/noshmstage` 与 `/Library/XeGfx/noshmseed` 热关）。
- `NXCaPacing.mm` 仅在 `WindowServer` 内通过 `CASetDebugOption` 开启 `CA_FORCE_TRIPLE_BUFFERED_LATENCY`（支持 `/Library/XeGfx/notriplebuf` 1 秒热关），并轻量打点 `CAWindowServerDisplay` 外部更新耗时。
- `NXTexture` 支持存储/视图纹理 `swizzle`（`newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:`），`nx_cmd_render_target` 透传 `has_swizzle` / `swizzle[4]` 到 `isl_view.swizzle`。
- `NXDevice` 补齐 `newComputePipelineStateWithDescriptor:error:` 与 `newComputePipelineStateWithDescriptor:completionHandler:`（`CA::OGL::MetalContext::get_compute_pipeline` 的 `compute_average_luma` 等调用路径）。
- `NXRenderCommandEncoder` 实现 `memoryBarrierWithScope:afterStages:beforeStages:`、`memoryBarrierWithResources:count:afterStages:beforeStages:` 与 `textureBarrier`；线性 buffer 纹理视图行距校验放宽至 32B 对齐（由 ISL 做最终硬件校验）。
- 跨 encoder 合并与自采样别名检测同时跟踪 `nx_bo *` 与 `IOSurfaceID`；批内 `3DSTATE_URB_ALLOC_*` 仅在 `VS urb_entry_size` 未变化时跳过。
- `NXTexture` 实现 `newTextureViewWithPixelFormat:` 与 `newTextureViewWithPixelFormat:textureType:levels:slices:`（零拷贝共享父纹理 BO/IOSurface，支持同 bpp 格式重解释与线性单级 mip 视图；修复 Maps `calculate_average_luma` 传入 `nil` 纹理导致命令缓冲失败与 Dock 背景消失）。
- `enqueue` 把状态置为 `Enqueued`；`commitAndContinue` 等同 `commit`。状态与 `error` 由 `NSCondition` 保护；
  已完成后添加的 completed handler 立即调用，已调度后添加的 scheduled handler 立即调用。
- 后端 `nx_device` 的递归互斥锁仅保护 `next_va`、惰性 `bo->map` 与 `EXECBUFFER2` 提交；`GEM_CREATE` / `GEM_USERPTR` / `GEM_CLOSE` / `MUNMAP` / `GEM_WAIT` 在锁外执行，避免 GPU 等待阻塞主线程资源分配与导入。
- 限制：`MTLEvent` / `MTLSharedEvent` 仍为基本语义，尚未接入真正的 GPU 硬件异步 fence。
- `tests/m3_async_submit.m` 覆盖异步提交、handler、提交顺序、错误后恢复以及 SPI 返回时的数据回读。
  `tests/m3_submit_state.m` 可在无加速器的进程内验证 `Scheduled` 唤醒和 SPI 成功、失败两条路径。

## TODO（按里程碑）

- M1（2026-12-21 真机 PASS）：compute 路径 + `tests/m1_metal_compute.m`（1024/1024 正确；见 `docs/native/m1-run.md`）。
- M2（2026-12-22 离屏真机 PASS，新 bundle 已装 `/Library/GPUBundles/`）：`MTLRenderCommandEncoder` 的
  clear / draw / `endEncoding`、`NXTexture` 绑定 IOSurface、`setViewport:`、`loadAction=Load/Clear`；
  `tests/m2_clear.m` + `tests/m2_triangle.m`（512 绿像素）；`NXProtocolStub.mm` 给未实现的 `MTL*`
  协议 selector 装 no-op/nil/0 兜底。**未完成**：WindowServer 上屏、`'XGDR'` 转发通路验证。
- M3（阶段暂停，2026-12-25 `m3-fix35`）：混合、深度/模板、多纹理/采样器、`MTLFence`、mipmap/LOD、函数常量、异步双队列提交、WS 完成标记（`wsmark`）及 `RenderTarget` 定向 `IOSurface` 缓存均已实现；详见 [M3 交接](../../docs/native/m3-handoff.md)。
- M4 进展（2026-12-26 `m4-fix80` 实机已验证）：
  - `m4-fix70`：`flink` 跨进程零拷贝共享 BO（`nx_bo_flink` / `nx_bo_open_flink`，XNU `'N' 0x44/0x45`）；
  - `m4-fix71`–`m4-fix72`：Apple stitcher 桥接、`newDefaultLibrary` / `newBinaryArchiveWithDescriptor:` 防护及 `bitCodeHash`/`label`/`externFunctionNames`；
  - `m4-fix73`：补齐 `newRenderPipelineStateWithDescriptor:options:reflection:error:` 与 2 个 `completionHandler` 重载，允许禁用 `colorAttachments[1..7]`（`writeMask == MTLColorWriteMaskNone`）；
  - `m4-fix74`：最小 2-RT MRT（`colorAttachments[1]`、`NXSC-v3`）；
  - `m4-fix75`–`m4-fix76`：`MTLLinkedFunctions`（`functions`/`privateFunctions`/`groups`）+ `specializedName` 别名；
  - `m4-fix77`：`fragmentFunction == nil` 仅模板管线自动合成并缓存 `nx_empty_fs`；
  - `m4-fix78`–`m4-fix79`：`RT1` barrier/flush 与 `hasStencil` flush 修正；
  - `m4-fix80`：`3DSTATE_VF` 开启 Metal primitive restart（`CutIndex` `0xffff` / `0xffffffff`），彻底修复 5 张真实 `1024×1024` 图标破碎与 Apps 面板日历图标显示（`iconservicesagent` `0` error / `0` `TextureIOError`）。
  - `m4-fix87`（真机 12/12 M3 + `m3_blt_copy` PASS）：新增设备级 compute/BLT 持久化复用池（`_computeStateBO` / `_computeTableBO` / `_computeBytesBO` / `_computeBatchBO` / `_computeCmdBuf`），compute `bos[]` 扩至 `128` 并将静默丢弃改为 `-ENOMEM`；`nx_ws_mark_pending` / `nx_vram_tag_publish` 补齐 2-RT MRT `colorTexture1`；`NXSharedEvent` 通知回调改为传递锁内 `_signaledValue`；`nx_state_blt.cpp` 防 `uint32_t` 溢出。
  - `m4-fix88`（P2.4）：`NXDevice` 持有 `_renderTimeline` / `_renderTimelineSeq`；异步 render batch 提交通过 `signal_timeline` 触发递增 seq，`_waitQueue` 优先走 `nx_timeline_wait`（不支持时回退 `GEM_WAIT`）。
- 全程：NSError 统一用 `NXErrorDomain`（见 `docs/native/conventions.md`）。
