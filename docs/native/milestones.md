# 里程碑

每个里程碑都要有一条**可复现的验收命令/用例**。当前暂停桌面上屏实验，独立推进 M3 离屏子集。
用例清单在 [`tests/README.md`](../../tests/README.md)。

## M0 — Linux i915 harness：提交 + compute 链路

**当前状态（2026-12-20）：M0 完成。** `m0_submit`、`m0_compile_cs`、`m0_compute_fill` 全部在 `8086:7D51` 真机 Linux 通过：`m0_submit` 读回 `0x4e580001`、`submit_wait: ok`；`m0_compile_cs` 输出 `code_size 336 bytes / SIMD16 / GRF 128 / SLM 0`；`m0_compute_fill` 真机跑通 64-invocation compute 并逐字节读回 256 字节（`m0_compute_fill: ok`，`fill_exit=0`）。完整记录见 [m0-run.md](m0-run.md)。M1 见下。

**目标**：不碰 XNU，在 Linux 上证明 `NIR → Xe ISA → genxml 命令流 → i915 execbuffer → GuC → 结果读回` 整条链能跑。

内容：

1. `backend/linux-i915`（已改为 xgprobe 同款 softpin 配方）：
   - `I915Device`：`open` / `get_param` / `bo_create` / `bo_map`（`GEM_MMAP_OFFSET` + `I915_MMAP_OFFSET_WC`）/ `bo_unmap` / `bo_close` / `query_engines` / `context_create` / `context_destroy` / `exec_softpin` / `wait`；
   - `main`：读 `I915_PARAM_CHIPSET_ID`（0x7D51）/ `REVISION` / `HAS_EXEC_SOFTPIN` → 枚举引擎（须有 Render）→ 建 context 与两个 4 KB BO → `MI_STORE_DWORD_IMM(target, 0x4e580001) + MI_BATCH_BUFFER_END` → softpin execbuffer（`NO_RELOC`）→ `GEM_WAIT` → CPU 读回校验；
   - 这套映射/提交顺序与 XNU 上 `tools/xgprobe.c` 一致（只有 mmap 换成了 `'N' 0x40`），见 [findings.md](findings.md) §2。
2. `native/nir-to-xe`：在 Linux 上锁一份 Mesa 源码（见 [dependencies.md](dependencies.md)），用 `brw_compile_cs` 编一个手写 NIR 的 compute shader（`nx_build_m0_fill_shader` → `nx_compile`），打印元数据（SIMD、GRF 数、SLM、线程数）；`NX_DUMP=nir,asm` 或 `NX_DUMP=<dir>` 落盘 NIR 与原始机器码 hex。
3. `native/xe-cmd`：用生成的 `gen125_pack.h` 发 Xe-LPG（GFX 12.7）compute 状态包：`PIPE_CONTROL(pre flush)` → `STATE_BASE_ADDRESS` → `PIPE_CONTROL(pre PIPELINE_SELECT flush)` → `PIPELINE_SELECT(GPGPU)` → `CFE_STATE` → `COMPUTE_WALKER` → `PIPE_CONTROL(post: HDC + Untyped flush)`。旧文档里的 `MEDIA_VFE_STATE` / `MEDIA_CURBE_LOAD` / `MEDIA_INTERFACE_DESCRIPTOR_LOAD` / `GPGPU_WALKER` 是 GFX<12.5 路径，Xe-LPG 不使用。
4. 新增用例 `m0_compute_fill`：shader 用 `COMPUTE_WALKER.InlineData` 拿输入/输出 GPU VA，64 个 invocation 各复制 1 个 dword（共 256 字节），CPU 读回逐字节校验。

**验收**

- `nx_i915_probe` 在 0x7D51 上依次打印 `softpin : 1`、`engine : class 0 (render) instance 0`、`readback : 0x4e580001 ok`、`submit_wait: ok`，退出码 0；
- `m0_compile_cs` 打印 SIMD/GRF/SLM 并退出码 0；
- `m0_compute_fill` 读回的值与预期逐字节一致（256/256 bytes）；
- 中间产物（`nx_shader.nir`、`nx_shader.lowered.nir`、`nx_shader.asm`、`m0_compute_fill.cmd`）能落盘。说明：Mesa 26.2.5 源码树不再带 BRW 反汇编器，`asm` 目前是原始 dword 十六进制 + 元数据头，不是可读助记符反汇编。

**风险**：Mesa 版本与 12.70/ARL-H 的 `devinfo` 匹配（M0 用 release 26.2.5 验证，pin 的 26.3.0-devel 提交在 M1 接入 `air-to-nir` 时再对齐）；GuC 提交必须是 i915 的默认路径（Linux 内核 ≥ 6.9 对 7D51 完整支持）；Xe-LPG compute 首次真机运行仍需确认 cache flush/读回可见性。
**回退方案**：若 i915 在 Linux 上对 7D51 有问题，换 `xe` 驱动先把着色器编译跑通，但提交 ABI 以 i915 为准（WTLIntelGfx 走 i915）。

## M1 — macOS：Metal 设备插件跑通 compute

**当前状态（2026-12-21）：M1 全部真机通过。** `backend/xnu-i915`、`native/metal`、`native/air-to-nir`（compute 子集）、`native/nir-to-xe` 已实现并在 `8086:7D51` / macOS 26.7.3 上实测：`m1_backend_submit` 读回 `0x4e580001`；`m1_compile_air` 把系统 `CoreImage/default.metallib` 的 compute kernel 编成 Xe-LPG（`1376 bytes / SIMD16 / GRF 128`）；`m1_metal_compute` 经 `NXDevice`/`MTLComputeCommandEncoder` 跑 fill shader，1024/1024 dword 全部正确（`0 of 1024 wrong`），`NX_LOG=info` 输出 BO 列表与 `GEM_WAIT`，连续 3 次 PASS。**系统级 `m1_device` 也已通过**：`kexts/XeGfxAccel/accel/xe/Info.plist` 已切到 `../../../Library/GPUBundles/NXMTLDriver` / `NXDevice`，经 `tools/nx/install-m1-plugin.sh` 安装并重建 AuxKC，重启 + `arm-gpu.sh --no-ws` 后，不设 `NX_TEST_PLUGIN` 运行 `out/m1_metal_compute` 输出 `Metal devices: 1`、`Intel Arc 130T (NativeXe)`、`m1_device: PASS`、`m1_metal_compute: PASS`。完整记录见 [m1-run.md](m1-run.md)。**未完成项**：WindowServer 沙盒下的 `'XGDR'` 转发通路留到 M2 验证；系统级插件切换后的旧 `NVMTLDriver.bundle` 仍留在 `/Library/GPUBundles/`（未删，可回滚）。

**目标**：`NXDevice` 被 WindowServer / 测试 App 认成 Metal 设备，`MTLComputeCommandEncoder` 能跑 `m0_compute_fill` 同一个 shader。

内容：

1. `native/metal`：`NXDevice : MTLIOAccelDevice <MTLDevice>` 实现最小 `MTLDevice` / `MTLCommandQueue` / `MTLCommandBuffer` / `MTLComputeCommandEncoder` / `MTLBuffer` / `MTLLibrary`；
2. `backend/xnu-i915`：实现 `nx_backend.h`（打开 render node、BO、softpin submit），WindowServer 沙盒下走上游同款通道（`'N' 0x40` 映射 + `'XGDR'` user client）；
3. `native/air-to-nir`：以 UniXNU/NativeMetal 的 `cpp/air-to-nir` 为底（见 [findings.md](findings.md) §1，统一 Mesa 提交 + `HAVE_FUNC_ATTRIBUTE_PACKED=1`），先支持最简单的 compute AIR（`kernel void`，无参数或只有 buffer 参数），接到 `nir-to-xe`；
4. 新增用例 `m1_metal_compute`：改上游 `mtlprobe.m` 为 `NX_TEST_PLUGIN=<bundle>` 进程内 `dlopen` + `[[NXDevice alloc] initWithAcceleratorPort:]`（`NMXAccel`），不装系统跑填 buffer 并 `[buffer contents]` 读回；同时对照 LLM-Docs 的私有 SPI 检查表（[findings.md](findings.md) §5）。

**验收**

- 系统里能看到名为 `Intel Arc 130T (NativeXe)` 的 Metal 设备；
- 计算读回正确，`NX_LOG=info` 能看到一次提交的 BO 列表与 fence。

**风险**：`MTLIOAccelDevice` 的私有行为（accelerator port、resource pools）；上游 `plugin/` 里的处理方法可参考（只读）。
**回退方案**：M1 的插件若在 WindowServer 下不稳，先用独立 App 进程验证（不依赖 WindowServer）。

## M2 — 上屏：clear / 全屏三角形 → IOSurface → WindowServer

**当前状态（2026-12-22 晚）：离屏渲染真机通过，上屏实验暂停。** 最新运行状态见 [M3 离屏阶段交接](m3-handoff.md)。
已完成的修复：`nx_compile.cpp` `key.nr_color_regions = 1` + `params.max_polygons = 1`；`nx_state_render.cpp` 补
`3DSTATE_DRAWING_RECTANGLE` / `3DSTATE_PRIMITIVE_REPLICATION` / `3DSTATE_BINDING_TABLE_POINTERS_VS/HS/DS/GS`、
`isl_view.swizzle = ISL_SWIZZLE_IDENTITY` 及尾部 `TileCacheFlushEnable`/`FlushLLC`/`DCFlushEnable`/`L3FabricFlush`；
`tests/m2_clear.m` 小端 BGRA8 红色预期值 `0xFFFF0000u`；`NXTexture.mm` IOSurface 小尺寸按页向上取整 + `mincore` 校验；
`NXCommandBuffer.mm` encoder 创建失败记错误并让 `commit` 走 `Error`；`NXProtocolStub.mm` 为 `MTL*` 协议未实现
selector 装 no-op 兜底（覆盖系统 bundle 前的安全前置）；`XeGfxAGDC/nvrm-agdc.cpp` 同时匹配
`AGDC_FB_CLASS` 与 `IONDRVFramebuffer`（本地补丁 0001 把类名改成 `XeGfxIntelFramebuffer`，本机无此服务，
这是 `debug.xegfx_agdc=-1` 的真正原因）。
实测（插件重建后，进程内 + 安装后的系统级 `MTLCopyAllDevices` 两种模式）：
- `m2_clear`：`iosurface clear: first=0xffff0000, 0 of 4096 pixels wrong`、`own texture clear: first=0xff00ff00, 0 of 4096 pixels wrong`、`PASS`；
- `m2_triangle`：`pixels: green=512 black=3584 other=0 first=0xff00ff00`、`PASS`；
- M1 回归：`m1_backend_submit` 与 `m1_metal_compute` 均 `PASS`；
- 独立探针（`~/nx-deps/probes`）：UNORM 换算、三角形几何/方向、viewport、load/store、stub smoke（未实现 encoder/command buffer 方法不崩且仍出 512 绿像素）全 PASS。
- 系统状态：`debug.xegfx_agdc=1`、`debug.nvaccel_heads_published=16`、`debug.nvaccel_heads_piped=16`（`--no-ws` 武装）；
  新 `NXMTLDriver.bundle` 已装到 `/Library/GPUBundles/`（2026-12-22 18:24，`backup-m1-plugin-20261222-182442`）。
**未完成项**：WindowServer 上屏（2026-12-22 18:28 首次尝试：新 bundle 已加载，但 SkyLight
`CompositorMetal::new_compositor` 调私有 SPI `setCompletionQueue:` 触发 unrecognized selector，WindowServer
崩溃循环导致卡死强制重启；已加 `nx_install_catchall_stub()` 兜底并 18:47 重装 bundle，`stub_spi` 探针通过，
待重试）；`'XGDR'` 转发通路验证；`debug.xegfx_agdc_fbmap: n=0 (noidx 1 ...)` —— 匹配到的
`IONDRVFramebuffer` 没有 `IOFBDependentIndex` 被 `nvdaAgdcScan()` 过滤，K5 有 `slot[0]=fb` 回退但 0x980 slot 表为空。
另：未武装 GPU 栈时面板由 `XeGfxIntelFramebuffer` 驱动，缩放/HiDPI/亮度正常；武装后显示节点变回普通
`IONDRVFramebuffer`（Unknown Display），HiDPI/亮度消失（XeGfxIntelFB 的 EDID/背光属性不在那条路径上）。
依赖已迁到 `$HOME/nx-deps`（Mesa 源码/`mesa-build`/`py312` 工具链；`/tmp` 重启会清空）。

**目标**：最简 render pass 走原生路径，画到 IOSurface，WindowServer 把结果显示在面板上。

内容：

1. `native/xe-plan` + `xe-cmd`：render pass（load / store、clear）、全屏三角形（VS + PS、`3DPRIMITIVE`）；
2. `native/metal`：`MTLRenderCommandEncoder` 的 clear / draw / `endEncoding`；`NXTexture` 的 IOSurface 绑定；非 WindowServer 进程的 command buffer 若写 IOSurface，`commit` 必须等其完成（上游 I-119，见 [findings.md](findings.md) §6）；
3. 上屏：沿用上游 framebuffer 链（先拷贝）。

**验收**

- 全屏 clear 为纯红，WindowServer 上屏可见；
- 全屏三角形：像素计数与预期一致（如 64×64 画面中 512 个绿色像素）；
- 用例：`m2_clear`、`m2_triangle`。

**风险**：surface state / 绑定表布局与 ANV 不一致导致不画东西；先对着 ANV 的 `genX_gfx_state.c` 字节级比对一次。
**回退方案**：先用 BLORP 式的“渲染清除”命令出图，再补 draw。

## M3 — Render encoder 子集 + 桌面原生合成

**目标**：WindowServer 桌面完整由原生路径合成（不是部分回退到软件）。

内容：

1. 顶点缓冲、索引、纹理、采样器、混合、深度/模板、MSAA（至少关闭时正确）；
2. `NXCommandBuffer` 支持多 encoder 串行 + fence；`MTLBlitCommandEncoder` 的 copy/fill（可先用 render 模拟）；
3. 把 WindowServer 的常规负载跑通：桌面、Dock、窗口文字。

**验收**

- 桌面完整显示、窗口拖动正常、无回退；
- 用例：`m3_tex_draw`、`m3_blit_constants`、`m3_indexed_blend`、`m3_desktop`；
- 稳定性：连续跑 ≥ 1 小时不 panic（参考上游的 N 编号测试方式）。

**进度（2026-12-22）**：离屏纹理绘制子集已实现。`m3_tex_draw` 在 Arc 130T 上连续 3 次通过，
每次 4096 个像素全部正确。测试通过进程内插件和 NMXAccel 提交，AGDC 和显示管线均未启用，
WindowServer 持续运行。`m1_metal_compute`、`m2_clear` 和 `m2_triangle` 同批复验通过。

**离屏扩展（2026-12-22）**：`m3_blit_constants` 验证 blit 填充和复制、VS/FS 常量缓冲
以及 blit → GPU render → blit 的执行顺序。真机连续 3 次回读全部 4096 个像素正确，
越界填充与过短常量绑定触发命令缓冲错误。

**深度/模板、多纹理/采样器与 fence（2026-12-22）**：新增 `m3_depth_stencil`（Depth32Float、
Depth32Float_Stencil8、独立 Stencil8 的测试/写使能/清除/比较、depth bounds、模板 Replace/清除及格式不匹配拒绝）、
`m3_texture_sampler`（稀疏 texture/sampler/常量槽联合绑定，clamp/repeat/mirror/zero/border color、
linear 过滤与 anisotropy 采样器）和 `m3_fence_multiencoder`（同一命令缓冲内 blit→render→blit→compute→blit
多 encoder + `MTLFence`）。三者在 0x7D51 真机全部 PASS。

**Mipmap / LOD 采样（2026-12-22）**：`m3_mipmap` 真机连续 3 次 PASS：8×8 BGRA8 4 级 mip 链逐级上传/回读、
`generateMipmapsForTexture:`、多级 blit 复制、txl 显式级采样、LOD 0.5 三线性混合、LOD 钳制、无 mip 过滤 sampler
与 `get_num_mip_levels()`，以及级数超限/非 mip 纹理 generateMipmaps/越界级复制三条错误路径。
**异步提交（2026-12-22）**：`m3_async_submit` 真机连续 3 次 PASS：`commit` 在 completed handler 阻塞时立即返回、
scheduled/completed handler 状态正确、连续两个 command buffer 按序执行、`enqueue` 与完成后补加 handler、
空 compute encoder 报 `Error` 后后续命令缓冲仍可完成。`NXDevice` 持设备级串行 GCD 队列，状态由 `NSCondition` 保护，
后端 `xnu-i915` 用递归互斥锁串行化所有 ioctl 与 VA 池分配。
剩余：`MTLEvent` / `MTLSharedEvent` 与真正的 GPU 异步 fence、2D 数组/立方纹理、3D mip、
阴影采样、间接绘制、MRT、`m3_desktop` 与一小时稳定性。
复现命令、实现边界和剩余工作见 [M3 离屏阶段交接](m3-handoff.md)。

**上屏尝试（2026-12-22 起，2026-12-23 继续）**：已补齐函数常量（索引/命名/`MTLFunctionDescriptor`）、render 阶段
device/SSBO 缓冲、256 号纹理槽、`txf`/`txs`、BGR10A2 与一组整型/浮点像素格式、1DArray R32Float LUT、
compute 指针表、scissor、进程 allow-list，并把 Mesa 编译放进 fork 子进程（Mesa 内部 trap 不再打死宿主）。
2026-12-22 三次重启 WindowServer 的崩溃点依次前移：QuartzCore 着色器特化 → SkyLight 软件合成 →
`CoreDisplay::DisplaySurface::GetMTLTexture` 抛异常（GPUPass 管线与函数常量已通过）。
2026-12-23 重试：`GetMTLTexture` / IOSurface 导入已通过（WindowServer 日志
`texture import iosurface 2880x1800 bpr=11520 alloc=20828160 va=0x400000`，`GEM_USERPTR` 按 `bpr * height` 取 size）；
随后 CoreDisplay `SurfaceColorFill` 调用未实现的 `commitAndWaitUntilSubmitted`，回退的 `waitUntilScheduled` 永久等待。
本地源码已实现该 SPI，并在进入 `Scheduled` 时唤醒等待者。2026-12-23 00:43，修复后的插件通过
13 项 M1–M3 真机离屏回归及 `m3_submit_state`，含新增 SPI 回归的 `m3_async_submit` 连续三次通过。
00:49 的拷贝上屏复测已越过调度等待，QuartzCore 管线 `PBGRAXb_Xc` 因顶点布局被拒绝而终止。
随后白名单拒绝加速器时 CoreDisplay 断言退出，用户重启后恢复软件桌面。已补非零顶点缓冲槽与
`UChar4Normalized`。01:08 真机验证通过原有 14 项离屏回归，新增的 QuartzCore CARenderer 探针
在 `PBGRAXb_Xgc` 管线的 Mesa 编译阶段失败，同时发现缓冲区线性纹理视图缺失，暂缓上屏。
01:12 的第二次拷贝上屏试验确认同一个 `Xgc` 编译崩溃会终止 WindowServer。内核完成 49 次面板拷贝，
用户观察到全屏花屏，像素异常原因待定位。看护限制设备访问后，后续 WindowServer 仍在 CoreDisplay 断言退出。
后续修复已使 `Xgc` 编译通过，并补齐线性视图、3D 采样、内联 sampler 与颜色附件自采样。
独立的 QuartzCore 离屏合成仍可触发 GPU HANG，桌面上屏尚未验收。
watchdog 40 s 杀 WindowServer 并循环重启导致系统卡死；看护脚本已去掉 `kmutil unload`（它会在 NMXAccel 被使用时内核死锁），
只写 allow-list `-WindowServer`。当前机器回到软件桌面（XeGfxAccel 未加载、allow-list `-WindowServer`）。
QuartzCore 180 个着色器中 150 个可编译，剩 16 个 imageblock 内核与 14 个 Mesa trap。
`m3_desktop`、GPU 翻页计数与一小时稳定性仍未验收。细节见 [M3 交接](m3-handoff.md)。

**QuartzCore 离屏修复（2026-12-23 晚）**：`m3_quartzcore` 连续 3 次 PASS（`corner=0xffff0000 center=0xff00ff00`）。
已修：`nx_device_urb_size_kb()` 从 GuC HWCONFIG 取实际 URB 480 KiB（Mesa 静态表默认 768 KiB；Xe-LPG `dev.l3 == NULL`
时 `intel_get_urb_config()` 回退到 `devinfo->urb.size`），解决 1/2 行 URB 切换导致的 `Xgc` GPU HANG；
`nx_vs_meta.input_metal_index[]` 按最终 NIR `load_input.base` 重排 `3DSTATE_VERTEX_ELEMENTS`；
`NXCommandBuffer` 补 label encoder 与 compute/blit 的 `_encoders` 初始化；`m3_quartzcore` 测试改用 sRGB 颜色并去掉
与空 backing store 矛盾的 `opaque=YES`（驱动输出与 QuartzCore `renderInContext:` CPU 参考一致）。
`m3_urb_transition` 与 16 项 M1–M3 离屏回归同批 PASS（仅 stage 1–7 离线模式）。
另：`newBufferWithBytesNoCopy` 的 GEM_USERPTR 零拷贝尝试触发 `pmap_recycle_page` 内核 panic，已回退为拷贝实现。

**真机上屏突破（2026-12-24 晚，`m3-fix20`）**：定位并修复 8×8 均匀色块花屏根因——`3DSTATE_CLIP`
漏设 `NonPerspectiveBarycentricEnable`（`fixed_frag_lpf_cpf` 使用 `INTERP_MODE_NOPERSPECTIVE` / `BIM_LINEAR_PIXEL`）。
`nx_ps_meta` 透传 `uses_nonperspective_interp_modes`，`nx_state_render.cpp` 补置该位后，离屏 `CARenderer`
`CGImage` 探针 64–2880×1800（含 IOSurface）全部 `0` 误差、`block8_unif=0.0%`；真机 WindowServer（`pid=10633`）
加速启动、液态玻璃正常、无花屏色块、`vbl_hit=488 vbl_miss=0`、无 `NativeXe` 报错。
剩余阻塞：**帧率仅 ~1–3 fps**（WS 98.2% CPU，每笔 draw 同步 `GEM_WAIT` + 全量重发状态 + 拷屏 `flips=0`）、
**IOSurface `GEM_USERPTR` 长跑 panic**（fix19 约 39.6 分钟后 panic，缺 `~/src/xe-src` 暂无法重编内核）。
详见 [findings.md](findings.md) §15 与 [M3 交接](m3-handoff.md)。

**阶段暂停与性能/稳定性现状（2026-12-25，`m3-fix35`）**：
- 在 `m3-fix20` 消除 8×8 花屏后，经 `m3-fix31`–`m3-fix35` 完成：修复 `3DSTATE_URB_ALLOC_*` 回归伪影（`m3-fix33`）；回退引发 2 分钟 `pmap_recycle_page` panic 的通用 64 项 IOSurface 缓存（`m3-fix32`→`m3-fix33`）；拆分后端 `d->lock` 并接入 `'XGDR'` selector 1 `wsmark`（`m3-fix34`）；加入 `RenderTarget` 定向 8 项 `IOSurface` 缓存、`_execQueue`/`_waitQueue` 双队列 + 3 槽 scratch ring，以及 `compute_average_luma` 的 `load_num_workgroups`/SLM/barrier 离线修复（`m3-fix35`）。
- **真机实测**：`debug.nvaccel_iop_zcflip=1`、`debug.nvaccel_surface_gpu_on=1` 下，Dock 悬停流畅度进步明显、输入法不再卡顿、滚网页与拖窗口有小幅提升，`async=21933 drop=0 fail=0 timeouts=3`；`batch-stat` 典型 `exec` 由 5.2–6.7 ms 降至 1.0–3.0 ms（重负载可达 4–7 ms），但仍未达到日用稳定 60 Hz。
- **M3 当前状态（2026-12-25 13:05，`m3-fix45` 基线）**：
  - 已完成并真机验证：`m3-fix36`/`37` 修复地图 `compute_average_luma` 崩溃与 `newTextureView` 缺失（Dock/地图恢复正常）；`m3-fix40`/`41` 修复 `shm` staging 递归锁并接入 SSE2 `movntdq` + `shm-bypass`；`m3-fix43` 补齐硬件纹理 `swizzle`；`m3-fix45` 回退有回归的多级 mip / 局部 dirty-rect `copyPs`，放宽 `shm` 缓存至 `< 24 MiB`（`recopy >= 4 ms` 单次旁路），12/12 M3 离屏 PASS 且实机稳定运行 34 分钟 0 panic（`upF=0.5 / 8.7 MB`、`rt-surf-stat` 命中率 `99.6%`、`drop=0 fail=0`）。
  - `m3-fix46`（2 步 `PIPE_CONTROL` + `Scheduled` 延后）离线 12/12 PASS 但重启 `WindowServer` 后冻结（`Retired/Kernel-2026-12-25-125113.panic`），系统插件与仓库源码均已回退至 `m3-fix45`。
  - **M3 最新进展（2026-12-25 午后，`m3-fix47` → `m3-fix49`）**：
    - `m3-fix47` 单变量拆分 `PIPE_CONTROL`（Flush + `DC`/`TileCache` → 单独 Invalidate），12/12 PASS 且运行稳定（排除 `m3-fix46` 冻结原因），但未解决 3 个画面 bug；
    - **`m3-fix48` 找到并修复真凶**：移除 `NXRender.mm:335` 单 encoder 64-draw 静默丢弃（放宽至 `2048` 并加 `draw-gt64:` 日志，实机 1 分钟命中 `com.apple.coreanimation.assembly-encoder` 16+ 次），**默认配置下（`shm` 缓存开启 + `wsmark=1`）全部 3 个桌面画面 bug（上半屏视觉暂留、访达左上角高光闪烁、锁屏回车背景加深）彻底恢复**；
    - `m3-fix49` 补齐 `NX_VERTEX_USHORT2`（`MTLVertexFormatUShort2`），放行 `!WeTypeSettings` 后 `0` 条 `NativeXe: error:`；`_shmSlowSids` 已扩至 128 槽。
  - **M3 最新进展（2026-12-25 晚，`m3-fix58` → `m3-fix59`）**：
    - `m3-fix56`/`57` 彻底定位「终端」客户区与「系统信息」左侧栏缺字根因（`nvmtl-allow.txt` 未放行导致回退残缺软件 `OGL`），放行后恢复；
    - `m3-fix58` 将 `nx_compile.cpp` 改为 4 槽并发 + 磁盘着色器缓存（`Terminal`/`System Information` 启动 `11–28s` → `< 0.5s`），并修 `_shmSlowSids` `(w, h, bpr, fmt)` 校验；
    - `m3-fix59`（12/12 M3 离屏 PASS，当前装机 `WindowServer[8290]`）保活 `_shmSurfCache` 的 `IOSurfaceRef`（跨进程 `2880×1578` 探针 `7.5 ms → 1.1 ms`；实机 `cp` `7.6–31.0 ms → 4.4–5.8 ms`）、将 `-[NXSurfaceBO dealloc]` 的 `_isShmem` BO 回收延后至 `_waitQueue`、拦截 `newLibraryWithStitchedDescriptor:error:` 防 `CoreImage` 崩溃；`-SecurityAgent` + `!*` 成功进入加速桌面（24 种进程）。
    - `m3-fix60`（12/12 M3 PASS，当前装机 `WindowServer[10378]`）：默认关闭 `shm-bypass -> GEM_USERPTR`（`upF=0.0(0.0MB)`、`exec=0.98–1.28 ms`、`avg=5.23–6.16 ms`、`shm-stat` 4,500 次均值 `2.60 ms`、`byp=0`、`rt-surf-stat=99.5%`、`error:/draw-drop:/shm-bypass:` 均为 `0`），并加固 `nx_compile.cpp` `NXSC-v2` 缓存（移除 `__DATE__|__TIME__`）。
    - `m3-fix61`（12/12 M3 PASS，当前装机 `WindowServer[12975]`）：完成 P1.1 `backend/xnu-i915` ppGTT VA 双向合并 free-list、P1.2 `gt_min` 三档实测（`2000` `wait=4.20–4.40 ms` / `max=9.40–10.71 ms`）与 P1.3 `tests/m3_desktop.sh`。
  - **M3 当前状态（2026-12-25 20:04）：按用户决策结项通过。** 实测连续稳定运行 **~27 分钟**（原定 60 分钟提前结项，`19:37:45 → 20:04:43`）：`WindowServer[12975]` 全程存活（`iop_ok=70757`、`zc_flips=70757`，+37,119 帧），`drop=0 fail=0 timeouts=0`，`error:/draw-drop:/shm-bypass:` 均为 `0`，无新增 `.ips`/`.panic`；`rt-surf-stat=99.9%`；`shm-stat` 完成 `35,000` 次 `17.3 MB` 拷贝（均值 `2.34 ms`、`byp=0`、`upF=0.0`）；`batch-stat` `avg=5.89–6.93 ms`、`exec=1.35–1.58 ms`。
  - **下一步**：进入 **M4**（装机验证已提交的 `m3-fix62` `I915_EXEC_BLT` + `RGB10A2Unorm (90)`，并按 [breakthrough-plan.md](breakthrough-plan.md) 推进 P2.2b–P2.5 与 P3）。
  - **内核边界（缺源码，不阻塞 M3 关门）**：鼠标指针切换破碎（`XeGfxIntelFB 0.10.4`）。
  详见 [breakthrough-plan.md](breakthrough-plan.md)、[findings.md](findings.md) §16–§21 与 [HANDOFF.md](../../HANDOFF.md)。

**风险**：Metal 的隐藏状态（`MTLDeviceSPI`、WindowServer 专用 SPI）；IOSurface 的 tiling/layout；
崩溃循环会触发内核 panic（`org.nativexe.onscreenwatch` 现在只写 allow-list `-WindowServer`，不再 `kmutil unload`；
不要在 NMXAccel 正被 WindowServer 使用时执行 `kmutil unload`）。
**回退方案**：保留 `plugin/`（legacy）随时切回对照，找出是状态问题还是 Metal 语义问题。

## M4 — 性能

**目标**：桌面帧率 / CPU 占用接近上游 Vulkan 路径的水平。

内容：

1. Tile4 / Tile-Y 布局与 CCS 压缩（main + aux）；
2. 增量状态：只重发变化的 `3DSTATE_*`（管线状态缓存）；
3. 异步队列（compute / copy 引擎）与 fence 驱动的帧节拍；
4. blit 引擎（copy）做 resolve / 拷贝；着色器缓存预热。

**验收**

- 桌面合成 GPU 帧率 ≥ 60 fps（面板 120 Hz 下稳定），CPU 占用不高于上游；
- 用例：`m4_perf`（记录帧率与 CPU 时间）。

**风险**：Tile4 / CCS 的 surface state 与 aux 生命周期；先别在 M4 之前碰压缩。

## 明确不做

光追、mesh shader、MetalFX、MPS、其他 GPU 代际、ARM64。要做另开里程碑。转轴：`simdgroup_matrix` 等 XMX/DPAS 路径验证后再评估。
