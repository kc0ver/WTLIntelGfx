# M3 离屏阶段交接

2026-12-22 在 Intel Arc 130T（`8086:7D51`）、macOS 26.7.3（25G342）完成多组离屏验收。测试进程从构建目录加载 NativeXe，经 NMXAccel 和 i915 提交 GPU 绘制。WindowServer PID 始终为 198，AGDC、framebuffer 注册、IOP 和显示管线计数均为 0。

最新状态（2026-12-25 01:02，**阶段暂停于 `m3-fix35`**）：
- **已完成并真机验证**：8×8 花屏已修复（`m3-fix20`）；`m3-fix31` 的锁屏梯形/竖线伪影已在 `m3-fix33` 修复（`3DSTATE_URB_ALLOC_*` 移回 `if (!skip_ps)` 外）；`m3-fix32` 引发 2 分钟 `pmap_recycle_page` panic 的通用 64 项 IOSurface 缓存已移除；`m3-fix34` 完成后端 `d->lock` 拆分与 `'XGDR'` selector 1 `wsmark` 异步交接；`m3-fix35` 上线定向 `RenderTarget` 8 项 `IOSurface` 缓存、`_execQueue`/`_waitQueue` 双队列 + 3 槽 scratch ring，以及 `compute_average_luma` 的 `load_num_workgroups`/SLM/barrier 离线修复。
- **真机反馈（`m3-fix35`）**：Dock 悬停流畅度明显进步，输入法不再卡顿；滚网页与拖窗口有微小进步，但距日用稳定 60 Hz 仍有差距。`sysctl` 统计（01:02）：`debug.nvaccel_iop_zcflip=1`、`debug.nvaccel_surface_gpu_on=1`、`async=21933 drop=0 fail=0 timeouts=3`、`dt_us=33330`。
- **当前未决问题（下次恢复优先项）**：
  1. **打开「地图」App 仍导致 WindowServer `SIGABRT`**（`WindowServer-2026-12-25-005538.ips`，`COREANIMATION / function=compute_average_luma`，崩溃前仅见 `newFunctionWithDescriptor:`，无编译报错日志）；
  2. **拖动「系统信息」窗口有视觉暂留**（窗口部分内容残留在旧位置）；
  3. **「终端」与「系统信息」左侧栏文字缺失**（暂缓）；
  4. **性能**：`rt-surf-stat` 在 `held=8` 时窗口切换会出现集中 miss 抖动（`misses=4901`），未缓存的 `ShaderRead` 客户端 IOSurface 每次仍走 `GEM_USERPTR`，`exec_us` 仍占 1–4 ms（重负载可达 7 ms）；
  5. **正式验收**：≥ 1 小时连续稳定性无 panic 与 `m3_desktop` 验收尚未完成。
  详见 `docs/native/findings.md` §16。

此前状态（2026-12-23 晚）：`m3_quartzcore`（系统 CARenderer 离屏合成红背景 + 圆角绿子层）连续 3 次
PASS（`corner=0xffff0000 center=0xff00ff00`）；`m3_urb_transition` 与全部 16 项 M1/M2/M3 离屏回归同批 PASS。

## 已通过的验收

| 用例 | 真机结果 | 覆盖范围 |
|---|---|---|
| `m3_tex_draw` | 4096/4096 像素正确，连续两次自采样均读取到上一绘制结果 | `buffer(1)`、顶点偏移和非零 `vertexStart`、UChar4Normalized、缓冲区线性视图和颜色附件自采样 |
| `m3_blit_constants` | 连续 3 次 4096/4096 像素正确，行尾填充和常量字节一致 | 缓冲区 fill/copy、缓冲区与纹理间复制、纹理间复制、VS/FS 常量绑定及 `setBytes:` 快照、blit → GPU render → blit 顺序 |
| `m3_blit_constants` 错误路径 | 越界填充与过短常量绑定均使命令缓冲返回 `Error` | 无效 blit 批次保留目标缓冲区内容，无效绘制保留目标纹理内容 |
| `m3_indexed_blend` | 192/192 像素正确，越界索引读取返回错误且保留目标纹理 | 16/32 位索引、正负基顶点、顺序/索引绘制的基实例、独立 alpha、常量混合和写掩码 |
| `m3_depth_stencil` | 深度/模板各段均 0 错误像素，格式不匹配返回 `Error` 且保留目标 | Depth32Float / Depth32Float_Stencil8 / 独立 Stencil8 的测试/写使能/清除/相等比较、depth bounds、模板比较/Replace/清除掩码 |
| `m3_texture_sampler` | 多纹理混合 0 错误，12 个 sampler 单元 0 错误，缺失纹理索引返回错误且保留目标 | 稀疏 `texture(0/2)` + `sampler(0/3)` + `buffer(5)` 常量联合绑定；clamp/repeat/mirror/clamp-to-zero/border color、linear 过滤与 anisotropy |
| `m3_fence_multiencoder` | 渲染 512/512、compute 512/512 正确，fence 有效且完成回调被调用 | 同一命令缓冲内 blit→render→blit→compute→blit 多 encoder 串行 + `MTLFence` |
| `m3_onscreen_compat` | BGR10A2 位模式、1DArray LUT、函数常量及 3D 两层回读均通过 | BGR10A2、1DArray、3D、显式与内联采样器、函数常量、系统 Metal 纹理上限 |
| `m3_mipmap` | 连续 3 次 `cpu 0 wrong, generate 0 wrong, gpu 0 wrong, 0 failures` | 8×8 BGRA8 4 级 mip 链逐级上传/回读、`generateMipmapsForTexture:` box filter、多级 blit 复制、txl 显式级采样、LOD 0.5 三线性混合、LOD 钳制、无 mip 过滤 sampler、`get_num_mip_levels()` 及三条错误路径 |
| `m3_async_submit` | 连续 3 次 `PASS (0 failures)` | `commit` 在 completed handler 阻塞时立即返回、scheduled/completed handler 状态、两个 command buffer 按序执行、`enqueue` + 完成后补加 handler、空 compute encoder 报 `Error` 且后续命令缓冲仍可完成 |
| M1/M2 回归 | `m1_metal_compute`、`m2_clear`、`m2_triangle` 同批通过 | compute 1024/1024 dword、IOSurface 和自有纹理 clear、绿色三角形 512 像素 |

AIR 输入槽已统一映射到 Mesa 的顶点属性和插值槽。修复后，CoreDisplay 的 `TextureCopy` 可编成 304 字节 Xe 机器码，`m3_tex_draw` 首轮出现的 384 个错误像素全部消失。

Blit 目前在同步 `commit` 中使用 CPU 映射执行，支持线性缓冲区和单层 BGRA8/RGBA8 2D 纹理。GPU 绘制在前一批提交完成后读取数据。VS/FS 常量通过绑定表读取，每阶段支持 `buffer(0…15)`，缓冲区偏移按 16 字节对齐，`setBytes:` 每次最多复制 4096 字节。

深度/模板使用 Tile4 surface（`nx_cmd_depth_surface_size()` 按 ISL 描述算 BO 大小，backend 的 ppGTT VA 池已改为 1 MiB 对齐以满足 ISL 的 1 MiB 基址对齐），`3DSTATE_WM_DEPTH_STENCIL` 直接携带动态状态，暂不启用 HiZ。clear 的深度/模板由 clear 着色器的 `[[depth(any)]]` / `[[stencil]]` 输出写入；颜色为 Load 而只清深度/模板时用颜色写掩码 0 保留颜色。

FS 支持 `texture(0…15)` / `sampler(0…15)` 稀疏绑定和任意配对；编译产物给出 `texture_bti` / `constant_bti` / `sampler_used_mask`，使用槽紧凑编号（FS BTI 0 留给 RT，纹理与常量合计最多 31 项；VS 独立绑定表）。sampler 支持 nearest/linear、mip 过滤字段、六种地址模式（border color 含透明黑/不透明黑/不透明白）、anisotropy 1…16、LOD 钳制与 bias。`MTLFence` 与各 encoder 的 update/wait 已实现，因各 encoder 同步串行执行，语义由顺序直接满足。

Mipmap（2026-12-22）：2D 颜色纹理支持 2…16 级 mip（深度/模板、IOSurface、1D array 仍单级）。
`nx_cmd_texture_layout()` 用 ISL 计算 linear mip 链的总字节数、行距与各级偏移，Metal 侧按同一布局分配 BO 并逐级读写；
采样 surface state 写 `MIPCountLOD = levels - 1`、`MipTailStartLOD = levels`（linear 无 miptail），
渲染目标视图固定 level 0。Blit 支持逐级/多级复制，`generateMipmapsForTexture:` 在同步 commit 里用 CPU box filter
生成各级（当前只支持 BGRA8/RGBA8 unorm）。`sample(..., level(n))`（txl）、`sample`/`bias`（tex/txb）和
`get_num_mip_levels()`（query_levels）在 `m3_mipmap` 中真机验证：显式级采样、LOD 0.5 三线性混合、LOD 钳制与
无 mip 过滤 sampler 均符合预期。

另修复 `nx_state_render.cpp` 中 `nx_render_dev()` 按值返回含 `isl_device` 的静态缓存导致 `isl.info` 指向悬空栈地址的隐患（改为返回静态缓存引用）。

异步提交（2026-12-22）：`NXDevice` 持设备级串行 GCD 队列 `_execQueue`，`commit` 立即返回并在队列上执行
`nx_run`：`Scheduled`（调用 scheduled handlers）→ 依次执行各 encoder（内部仍同步提交并 `GEM_WAIT`）→
`Completed`/`Error`（调用 completed handlers）→ `broadcast` 唤醒等待者。2026-12-23 的修复在进入
`Scheduled` 时也唤醒等待者。
状态与 `error` 由 `NSCondition` 保护，`enqueue`、`commitAndContinue` 和完成后补加 handler 均已支持。
后端 `nx_device` 加递归互斥锁串行化所有 ioctl 与 VA 池分配（含 `GEM_WAIT` 期间）。
GPU 侧仍是同步提交，`MTLEvent` / `MTLSharedEvent` 与真正的异步 fence 尚未实现。

## QuartzCore 离屏合成修复（2026-12-23 晚）

`m3_quartzcore` 之前卡在 i915 GPU HANG / 错误像素，本轮已定位并修复：

- **URB 容量**：GuC HWCONFIG key 68 报告本机每 slice URB 为 480 KiB，Mesa 静态 devinfo 默认 768 KiB。
  `nx_device_urb_size_kb()` 查询 HWCONFIG，`nx_cmd_state_mem.urb_size_kb` 传入 `intel_get_urb_config()`，
  修复 1/2 行 URB 切换超容量导致的 GPU HANG。`m3_urb_transition` 交替 2/6 varying 连续 4 帧 PASS。
- **VS 顶点输入槽**：`3DSTATE_VERTEX_ELEMENTS` 必须按最终 NIR 的 `load_input.base`（活跃输入压缩槽）排布；
  `nx_vs_meta` 新增 `input_metal_index[16]`，修复稀疏 Metal attribute（loc 2 未用、读 loc 0/1/3）时颜色读到 0 的问题。
  修复后中心绿色 `0xff00ff00` 正确。
- **m3_quartzcore 测试本身**：原测试 `root.opaque = YES` 且 `setNeedsDisplay` 无自定义绘制，CA 会建空
  backing store 并跳过 backgroundColor 填充；GenericRGB 颜色在 CA 色彩空间转换下也不是精确
  `0xffff0000`/`0xff00ff00`。用 QuartzCore 自己的 CPU 参考 `renderInContext:` 验证后，测试改用 sRGB 颜色并去掉
  `root.opaque = YES`，驱动输出与 CA 参考一致，连续 3 次 PASS。
- **`NXCommandBuffer`**：补上 `renderCommandEncoderWithDescriptor:label:`、compute/blit encoder 的 `_encoders`
  惰性初始化及已提交检查。
- **已回退的高危改动**：`newBufferWithBytesNoCopy` 曾改为 `nx_bo_import_host`（GEM_USERPTR pin 调用方页），
  多次运行后触发内核 `pmap_recycle_page: page is referenced` panic（panic 在 WindowServer 的 `munmap`，
  看护日志确认 WindowServer 从未映射 NXMTLDriver）。现已恢复拷贝实现，暂不要启用 userptr 零拷贝。

全量离屏回归（2026-12-23 晚）：`m3_submit_state`、`m1_backend_submit`、`m1_metal_compute`、`m2_clear`、
`m2_triangle`、`m3_tex_draw`、`m3_blit_constants`、`m3_indexed_blend`、`m3_depth_stencil`、`m3_texture_sampler`、
`m3_fence_multiencoder`、`m3_onscreen_compat`、`m3_mipmap`、`m3_async_submit`、`m3_urb_transition`、
`m3_quartzcore` 全部 PASS（仅 stage 1–7 离线模式，AGDC/framebuffer/IOP 为 0）。

## 上屏兼容（2026-12-22）

为让 WindowServer 走原生 GPU 合成路径，先补齐了 CoreDisplay / QuartzCore 用到的 Metal 能力：

- **函数常量**：`nx_air_options` 增加 `func_constants`，`nx_air_function_constant_list()` 给出入口点的常量元数据；
  `NXFunction` 在 `newFunctionWithName:constantValues:error:` / `newFunctionWithDescriptor:error:` 时用私有
  `newIndexedConstantArray` / `newNamedConstantArray` 提取索引/命名常量（`MTLDataType` → `NM_AIR_FC_*` 编码），
  编译阶段传入 AIR lowering。CoreDisplay `GPUPass`（`availableFeatures` / `optionalFeatures`）经插件编成
  13664 字节 Xe 机器码，WindowServer 侧 os_log 记录到「2 个常量提取成功」。
- **render 阶段的 device/SSBO 缓冲**：`nx_lower_render_resources` 现在同时接受 `load_ubo` / `load_ssbo` /
  `store_ssbo`，按 Metal buffer 槽统一映射到绑定表 raw buffer surface state（偏移只需 4 字节对齐）。
- **纹理槽空间**：Metal 纹理槽扩到 256（QuartzCore 会用到 192/194 号槽），sampler 仍受硬件 16 项限制；
  支持 `tex` / `txl` / `txd` / `txb` / `txf` / `txs` / `query_levels`，`txf`/`txs` 不占用 sampler。
- **像素格式**：颜色目标与采样纹理支持 BGRA8 / RGBA8 / BGR10A2 / R32Float / sRGB 变体与一组 R/RG/RGBA
  单通道与整型格式（`nx_mtl_cmd_format()` 表）。
- **`BGR10A2Unorm` 与 1DArray R32Float LUT**：`NX_CMD_RT_BGR10A2`（`ISL_FORMAT_B10G10R10A2_UNORM`）渲染目标；
  `MTLTextureType1DArray` + `R32Float` 纹理（128B 对齐行距、切片连续）、`replaceRegion:...slice:` / `getBytes:...slice:`、
  blit 切片；`nx_shader_bin.texture_dimension[]` 记录 1D array 采样槽，surface state 走 ISL `ISL_SURF_DIM_1D`。
- **compute 指针表**：buffer 槽 ≥ 4 时，InlineData[0..1] 指向 32 项 GPU VA 指针表（`uses_buffer_table`）。
- **编译隔离**：`nx_compile()` 改为 fork 子进程执行 Mesa brw 编译；Mesa 内部 `__builtin_trap`（SIGILL）或超时
  只返回错误，不再打死宿主进程（WindowServer 尤其需要）。`NX_COMPILE_INPROCESS=1` 可退回进程内编译。
- **allow-list**：`NXDevice initWithAcceleratorPort:` 先读 `/Library/GPUBundles/nvmtl-allow.txt`
  （`-name` 拒绝、`!name` 仅在 armed 时放行、`*`/`fnmatch` 通配），未列出的进程拿不到设备；
  `NX_TEST_PLUGIN` 进程内加载时放行。
- **scissor**：`setScissorRect:` 生效（不再退化成 viewport 矩形）。
- **诊断**：`nx_fail`、函数常量、编译错误和 IOSurface 纹理导入失败写 os_log（前缀 `NativeXe:`）。
  私有 SPI 的 catch-all stub 在安装成功时按类与 selector 写一条 os_log。
- Mesa `glsl_type` 缓存需要进程级 `glsl_type_singleton_init_or_ref()`，`air_reader.cpp` / `nx_compile.cpp` 已补。

### QuartzCore 着色器覆盖面

`QuartzCore.framework/Resources/default.metallib` 共 180 个入口点，当前 150 个可编成 Xe 机器码：

| 结果 | 数量 | 说明 |
|---|---|---|
| 编译通过 | 150 | 含 `fixed_vert_*` / `fixed_frag_*` / `path_blit_frag_*` / `read_surf_frag_*` / `rim_outline_*` 等 |
| imageblock 不支持 | 16 | `tile_*` / `variable_blur_*` compute 内核；AIR lowering 要求 `opts.bindless`，当前关闭 |
| Mesa 内部 trap | 14 | `compute_average_luma` / `glass_foreground_*` / `simple_rim_*` / `rgb_to_420f` 等，brw 编译期 `__builtin_trap`（已被 fork 隔离挡住，但管线创建仍会失败） |

复现方式（临时脚本，未入库）：把 metallib 的每个入口点按「声明的函数常量填 0」走
`nx_air_to_nir_ex` + `nx_compile`，统计成功/失败；常量元数据可用 `nx_air_function_constant_list()` 读取。

## 上屏实验记录

### 内屏时序核对（2026-12-23）

- 上游 WTLIntelGfx 的 `XeGfxAGDC` 在 framebuffer 缺少 `NVRMTiming` 时会回报 Legion 的 `2560×1600 @ 165 Hz`。这组数据用于 K5 `0x921` 的 link timing 和 `0x711` 的 plane-scaler 尺寸。[上游 AGDC](https://github.com/watchthelight-labs/WTLIntelGfx/blob/main/kexts/XeGfxAGDC/nvrm-agdc.cpp)
- 本机内屏 EDID 为三星 `SDC:4203`、`ATNA40HQ01-0`。基础块没有详细时序。已安装的 `XeGfxIntelFB 0.10.2` 从 Pipe A 发布 `2880×1800`、总行列 `3080×3840`。本次读取的 `NVRMTiming` 为 `58.581 Hz`、估算像素时钟 `692,849,203 Hz`。01:12 花屏试验前，同一次启动的内核日志已记录本机时序，随后 AGDC 扫描命中了 Intel framebuffer。现有日志缺少 K5 回包内容，无法用旧回退单独解释花屏。
- 仓库版 `XeGfxIntelFB` 已补齐基于活动 Pipe A 的 `NVRMTiming` 发布，并删除 AGDC 的固定回退。同步极性取自 transcoder，VRR 开启时采用 `VMAX`，像素时钟由总行列和实测刷新率估算。代码只读取硬件时序，不设置刷新率。对照了同款面板的 fork 和 Linux i915 的寄存器定义。[同款面板补丁](https://github.com/cnkzlyr/ideapad-pro-5i-tahoe/blob/main/gpu/patches/xegfxintelfb/0002-xifb-0.10-bootvram-hwcursor-pipetiming-vbl-120hz.patch) · [i915 VRR 寄存器](https://github.com/torvalds/linux/blob/master/drivers/gpu/drm/i915/display/intel_vrr_regs.h)
- 两个 kext 已在工作区构建。以本机读出的时序为输入的主机探针校验了 K5 link、plane-scaler、无时序和非法时序。新 kext 尚未安装，仍待实际 K5 回包和面板像素验收。

### 采样器槽位与 QuartzCore 离屏复现（2026-12-23）

- Mesa 26.2.5 的 Iris 将 sampler 表按 32 字节对齐，以 genxml 的 `SAMPLER_STATE` 长度逐项写入。NativeXe 把表的对齐误用成了槽间距。已改为 `GFX125_SAMPLER_STATE_length * sizeof(uint32_t)`，即 16 字节。[Mesa 26.2.5 Iris](https://gitlab.freedesktop.org/mesa/mesa/-/blob/mesa-26.2.5/src/gallium/drivers/iris/iris_state.c)
- `m3_texture_sampler` 的稀疏绑定现在验证 `sampler(3)` 的白色边框和 `sampler(0)` 的边缘钳制。原插件读错 2048 个颜色通道，修复版 0 错误。
- 临时探针在每笔 batch 尾部写入 GPU 完成标记。基线首帧四笔均写回，包括 `Xgc`；下一帧第一笔 544 B PS 的索引绘制超时。将 `Xgc` 的顶点数临时置为 0 时，下一帧仍超时。整个 `Xgc` batch 都省略时，剩余绘制能完成，像素仍错误。这把排查范围缩小到 `Xgc` batch 的状态与后续提交。额外的 L3 刷新和 `Wa_14016712196` 对照未解决故障，临时探针未纳入源码。
- 修复版通过原有 14 项真机离屏回归。`m3_quartzcore` 连续两次在相同位置超时，角落和中心均读为黑色。关闭 sampler 预取的对照在实际提交 `Xgc` 后也复现超时。本轮设备只启用 stage 1–7，AGDC、framebuffer 注册和 IOP 均为 0，未进行新一轮上屏。

### 第二次上屏后的离屏修复

- Mesa 26.2.5 的循环剥离现在要求循环头的前驱确实是前置块和循环体尾块。提前 continue 可使尾块不可达，
  旧代码仍查找对应的 phi 来源并在 `should_peel_initial_break` 崩溃。更新后的构建可以编译 `PBGRAXb_Xgc`。
- 补齐 QuartzCore 用到的缓冲区线性纹理视图、单 mip 3D 纹理、片段 point coordinate、AIR 内联采样器
  和渲染目标自采样快照。缓冲区视图的 GPU 渲染和 CPU 回读使用相同 BO，快照在每次自采样绘制前刷新。
- `m3_tex_draw` 在 Arc 130T 上验证 4096 个像素、线性视图的源/目标别名和连续绘制间的快照刷新。
  `m3_onscreen_compat` 验证 3D 纹理逐片上传、CPU 回读和 GPU 采样，并在同一着色器中混用显式及内联 sampler。
- `m3_quartzcore` 仍未通过。测试由编译崩溃推进到实际提交，随后出现像素错误与 `GEM_WAIT` 超时，
  i915 记录 `GPU HANG: ecode 12:1:85dffffb`。逐帧排空、替代 AIR 控制流、仅 SIMD8、
  关闭 NIR 循环展开的离屏对照均未解决。日志可定位到首帧含 6 个顶点的 `Xgc` 绘制与后续等待，
  目前尚无证据能把故障归因于某条 Xe 指令或 render 状态包。
- 修复只在工作区构建产物中测试。WindowServer 保持软件桌面，AGDC 和显示管线均为 0。

### 2026-12-23 01:12 第二次拷贝上屏试验

- 系统加载了顶点布局和 `initLimits` 修复版（Mach-O UUID `56232B3A-9F81-37ED-9B3A-31E9EBC95780`）。
  显示头 4 接收了 2880×1800 BGRA8 IOSurface，行距为 11520。用户看到全屏花屏。
  内核 K6 首次拷贝的 64 个源像素采样全黑，后续样本包含非零像素。看护在首个进程退出后记录
  `iop_ok=49`、`flips=0`。这些数据确认帧到达面板，缺少拷贝前后的画面比对，花屏原因仍待定位。
- 首个 WindowServer（PID 10325）越过前一轮顶点布局拒绝，因 `PBGRAXb_Xgc` 编译失败退出。
  `WindowServer-2026-12-23-011256.ips` 的终止域为 `COREANIMATION`，同时间的两个编译子进程报告
  在 `should_peel_initial_break + 99` 收到 SIGSEGV。这与离屏 `m3_quartzcore` 的失败一致。
- 看护在 01:12:57 写回 `-WindowServer`。后续 PID 10440、10443、10470 均在
  `CoreDisplay_CreateDisplayForCGXDisplayDevice` 断言退出。用户贴出的报告为 PID 10470。
  01:15:08 用户重启后，`debug.xegfx_agdc=0`，XeGfx stage 未发布，软件桌面已恢复。
- 系统试验日志位于 `/Library/XeGfx/onscreen-trial-20261223-011228`，原插件与白名单备份位于
  `/Library/XeGfx/backup-m1-plugin-20261223-011234`。后续先在 `m3_quartzcore` 隔离修复
  `Xgc` 编译失败，再用源 IOSurface 与面板读回比对排查花屏。

### 2026-12-23 01:08 上屏前离屏验收

- Arc 130T 仅启用 XeGfx stage 1–7。修复后的 `m3_tex_draw` 用 `buffer(1)` 和 `UChar4Normalized`
  读回 4096 个正确像素，M1–M3 原有 14 个用例全部通过。
- 新增 `m3_quartzcore`，直接让系统 CARenderer 合成带圆角子层的离屏画面。初次探针在 Metal 校验
  128×128 纹理时触发断言，因为继承的 2D 纹理尺寸上限仍为 0。确认 macOS 26 的
  `MTLIOAccelDevice initLimits` ABI 后接入该初始化，实测宽度上限恢复为 16384，
  QuartzCore 随后成功建立使用上一轮顶点布局的渲染管线。
- 上屏前验收仍失败。`NXBuffer newLinearTextureWithDescriptor:offset:bytesPerRow:bytesPerImage:`
  返回 nil，QuartzCore 请求从偏移 0x100 创建 64×64、每行 256 字节的线性纹理。
  另有 `fixed_frag_lpf_cpf` 的 `Xgc` 特化导致 Mesa 编译子进程收到 SIGSEGV，
  父进程在管线 `PBGRAXb_Xgc` 上以 `COREANIMATION` 终止。子进程的首帧是
  `should_peel_initial_break + 99`，崩溃指令位于查找循环尾块 phi 来源的过程。
- 本轮未安装新插件或重启 WindowServer。验收后 PID 仍为 198，stage 为 7，AGDC、framebuffer 注册、
  IOP 和显示管线计数均为 0。

### 2026-12-23 00:49 拷贝上屏试验

- 系统插件已更新为通过 00:43 离屏回归的版本。启用 AGDC 和显示管线，拷贝上屏模式下计划重启 WindowServer。
  新进程 8716 导入了 2880×1800 IOSurface，随后进入 QuartzCore 渲染管线创建。
- 首次失败见 `WindowServer-2026-12-23-004958.ips`，终止原因 `COREANIMATION`，管线 `PBGRAXb_Xc`。
  `fixed_vert_lpf_spc` / `fixed_frag_lpf_cpf` 特化成功后，驱动报 `vertex input requires a per-vertex layout at buffer(0)`。
  对照本机 QuartzCore 二进制，`create_pipeline_state` 的顶点描述符构造使用 `layouts[1]` 和 `setBufferIndex:1`，
  颜色属性为 `MTLVertexFormatUChar4Normalized`。源码已补这两项，构建与 CPU 命令打包验证通过，
  更新后的 `m3_tex_draw` 待真机复验。
- 看护脚本连续三次查不到 PID 后，于 00:49:59 将白名单写回 `-WindowServer`。显示管线仍启用时，后续
  WindowServer 8811、8821 被拒绝访问设备，并在 `CoreDisplay_CreateDisplayForCGXDisplayDevice` 断言退出。
  用户贴出的 00:50:13 报告对应 8821。实测白名单回退无法保证已启用显示管线的机器恢复桌面。
- 00:52:23 用户重启后回到软件桌面。当前 `debug.xegfx_agdc=0`，XeGfx stage 和 render 节点均未出现，
  白名单为 `-WindowServer`。上次系统插件仍在，顶点布局修复只在工作区。试验未观察到面板拷贝事务或零拷贝翻页。

2026-12-22 三次尝试，崩溃点逐步前移：

| 尝试 | 崩溃点 | 结论 |
|---|---|---|
| 1（22:00） | `QuartzCore CA::OGL::MetalContext::create_fragment_shader` abort（日志 `Metal failed to specialize fragment function`）；guard 生效后转为 `CoreDisplay_CreateDisplayForCGXDisplayDevice` 断言 | 缺 `newFunctionWithDescriptor:`；且“加速器已 armed 但拒绝 WindowServer”会让 CoreDisplay 断言 |
| 2（22:13） | `SkyLight layer_blit_byte_ARGB8_RGB8` SIGSEGV（软件合成路径） | 仍是设备被拒绝状态下的回退崩溃 |
| 3（22:39） | `CoreDisplay::DisplaySurface::GetMTLTexture` 抛 ObjC 异常（`SurfaceColorFill` → `GetNextSurface`） | GPUPass 管线与函数常量已通过（os_log 证实），卡在取显示 surface 的 MTLTexture |

2026-12-23 两次尝试（**关键进展：GetMTLTexture 已通过，新阻塞点已定位**）：

| 尝试 | 现象 | 结论 |
|---|---|---|
| 4（00:01） | WindowServer 7581 在 `newTextureWithDescriptor:iosurface:plane:` 失败后于 `GetMTLTexture` 抛异常（`WindowServer-2026-12-23-000124.ips`）；内核日志 `NMXAccel::terminate(kIOServiceSynchronous): THREAD_TIMED_OUT` | **测试被旧看护脚本污染**：主动重启被误判为崩溃，脚本执行 `kmutil unload` 时 NMXAccel 正被 WindowServer 使用，内核死锁/卡死；`GEM_USERPTR` 在 NMXAccel 拆除期间返回 EIO，不是纹理导入本身失败。已修看护脚本 |
| 5（00:15–00:17） | `WindowServer[4278]` 日志 `NativeXe: texture import iosurface 2880x1800 bpr=11520 alloc=20828160 va=0x400000`；随后主线程卡在 `CoreDisplay::MetalDevice::SurfaceColorFill` → `-[NXCommandBuffer waitUntilScheduled] + 74`，40 s 后 watchdog 杀 WindowServer（`WindowServer-2026-12-23-001617.ips`、`001707.ips`、`.spin`），连续重启 4278 → 4669 → 5052，系统卡死 | **GetMTLTexture 阻塞点已解除**（IOSurface 导入成功）；新阻塞点是 CoreDisplay 私有 SPI `commitAndWaitUntilSubmitted` 未实现（catch-all stub 返回 0 且不提交），回退的 `waitUntilScheduled` 等一个未 commit 的命令缓冲；另 `nx_run` 进入 `Scheduled` 时缺 broadcast |

### 2026-12-23 上屏问题细节（给接手 agent）

**1. GetMTLTexture / IOSurface 导入已通过**

- `NXTexture.mm` 的 IOSurface 导入改为按 `bpr * surfaceHeight` 计算 `GEM_USERPTR` size 并页对齐（不再用
  `IOSurfaceGetAllocSize` 的尾部 padding，避免 `mincore` 越界）；失败路径统一走 `nx_texture_log`
  （`nx_log_msg` + `nx_oslog_msg`）。
- 2026-12-23 00:15 干净重试中 WindowServer 成功导入 2880×1800 BGRA8 显示 surface
  （`alloc=20828160`，`GEM_USERPTR(20738048)` 成功，`va=0x400000`），22:39 的 `GetMTLTexture` 异常不再出现。

**2. 新阻塞点：`commitAndWaitUntilSubmitted` 未实现导致 WindowServer 挂死**

- 反汇编 `CoreDisplay::MetalDevice::SurfaceColorFill`（调用位于 CoreDisplay 镜像偏移 `0xe4d2d` 和 `0xe4d41`）：
  ```
  [cb commitAndWaitUntilSubmitted]   ; 私有 SPI，返回 BOOL
  testb %al,%al
  jne  done
  [cb waitUntilScheduled]            ; SPI 返回 NO 时走这里
  ```
- `NXCommandBuffer` 没实现 `commitAndWaitUntilSubmitted`，`NXProtocolStub.mm` 的 catch-all stub 安装返回 0 的
  no-op，既不提交也不等待；CoreDisplay 随后调用 `waitUntilScheduled`，命令缓冲从未 commit，主线程永久阻塞。
- 证据（`WindowServer_2026-12-23-001707_xiakes-MacBook-Pro.userspace_watchdog_timeout.spin`）：`ws_main_thread`
  12 个采样全在 `CoreDisplay + 937287`（`SurfaceColorFill`）→ `NXMTLDriver + 43978`（符号化
  `-[NXCommandBuffer waitUntilScheduled] + 74`）→ `libsystem_kernel.dylib + 14098`（`__psynch_cvwait`）。
- 另：`NXCommandBuffer.mm` 的 `nx_run` 设置 `_status = Scheduled` 后没有 `[_cond broadcast]`，只在全部 encoder
  执行完、completed handlers 跑完才 broadcast；所以即使已 commit，`waitUntilScheduled` 也会一直等到整条命令缓冲完成。
- 独立复核：已装插件的 Mach-O UUID 与 spin 一致，`atos` 将插件帧 `0xabca` 解析为
  `-[NXCommandBuffer waitUntilScheduled] + 74`。在同 UUID 的系统 CoreDisplay 中，`dyld_info -disassemble`
  显示返回地址对应上面的第二次消息发送，加载框架后读取两个 selector 引用确认调用顺序。
  统一日志也记录了同一 PID（4669）在挂死前成功导入 2880×1800 IOSurface。
- 修复：`commitAndWaitUntilSubmitted` 先 commit 再等待完成，成功返回 `YES`，执行出错返回 `NO`。
  `Scheduled` 在 encoder 执行前到达。当前提交接口将 GPU 提交与 `GEM_WAIT` 封装在一起，
  SPI 等到执行结束可让 CoreDisplay 在交接 IOSurface 前拿到完整结果。
  `nx_run` 进入 `Scheduled` 时立即广播，catch-all stub 安装成功时写一次 os_log。
- 验证：`m3_submit_state` 在已装旧插件复现漏唤醒，在新构建连续三次通过。
  2026-12-23 00:43，在 Arc 130T 上仅启用 XeGfx stage 1–7，使用本地新插件运行 M1–M3 回归，
  13 项真机用例与 `m3_submit_state` 全部通过。含新增 SPI 成功回读与错误返回的
  `m3_async_submit` 连续三次通过。WindowServer PID 始终为 198，AGDC、framebuffer 注册、IOP 和显示管线计数均为 0。
  修复后的上屏路径待复测。

**3. 看护脚本（`tools/nx/onscreen-watch.sh`）**

- 旧版在 WindowServer PID 变化时执行 `sysctl debug.nvaccel_iop=0` / `debug.nvaccelfb=0` / `debug.xegfx_agdc=0` +
  `kmutil unload -b org.watchthelight.XeGfxAccel`；在 NMXAccel 仍被 WindowServer 使用时 `kmutil unload` 会内核死锁
  （日志 `NMXAccel[0x100000c02]::terminate(kIOServiceSynchronous): THREAD_TIMED_OUT`），导致系统卡死。
- 看护遇到非预期 PID 变化或连续三次查不到 PID 时，把白名单写回 `-WindowServer`。
  `NX_WATCH_EXPECT_RESTART=1` 跳过主动重启引起的第一次 PID 变化。两次实测中，白名单恢复后显示管线仍启用，
  随后启动的 WindowServer 在 CoreDisplay 初始化时再次断言。用户通过整机重启恢复软件桌面。
- 仓库中的看护可用 `NX_WATCH_CAPTURE_DIR` 启动同目录的 `capture-panel.sh`。在拷贝上屏且
  `debug.nvaccel_iop_vblsync=1` 的试验中，脚本通过 vblank 拷贝钩子保存一对 384×384 BGRA 裁剪
  `panel.bgra` 和 `source.bgra`。可用 `NX_WATCH_CAPTURE_X` / `NX_WATCH_CAPTURE_Y` 指定裁剪起点。
  本轮没有面板与源的成对采样结果。

### 试验与恢复

- 最近离屏回归结束时 XeGfx 为 stage 7，AGDC、framebuffer 注册和 IOP 均为 0，WindowServer 使用软件桌面。
- 下一轮上屏前用 `m3_quartzcore` 验证正确的像素回读和 GPU 完成。上屏试验的安装工具
  `tools/nx/install-onscreen-plugin.sh` 会备份旧 bundle 与白名单。用系统级 LaunchDaemon 运行看护，使其在图形会话注销后仍能写日志。
- 上屏失败后，保留 `-WindowServer` 并在 `/Library/XeGfx/autostart.disabled` 存在时重启整机，
  两次试验均据此恢复软件桌面。NMXAccel 被 WindowServer 使用时执行 `kmutil unload` 曾导致内核死锁。
- WindowServer 崩溃与挂死报告位于 `/Library/Logs/DiagnosticReports/`，看护日志位于
  `/Library/XeGfx/onscreen-watch.log`。统一日志可用 `log show --start ... --predicate 'eventMessage CONTAINS "NativeXe"'` 查看。

## 复现

前提是 XeGfx 已运行到 stage 7，`NMXAccel` 和 `/dev/dri/renderD128` 已出现。纯离屏验证执行
`arm-gpu.sh` 的 stage 1–7 初始化部分即可。`--no-ws` 仍会开启 AGDC 和显示管线，只跳过 WindowServer 重启。
以下命令只构建本地插件并在测试进程中加载。

```bash
export NX_OUT="$PWD/out"
bash native/metal/build-mesa-macos.sh  # 重建带循环回边检查的 Mesa 26.2.5 静态库
bash tests/build_m3.sh
export NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver"
"$NX_OUT/m3_submit_state"  # 此用例可在 XeGfx 未加载时运行
"$NX_OUT/m3_tex_draw"
"$NX_OUT/m3_blit_constants"
"$NX_OUT/m3_indexed_blend"
"$NX_OUT/m3_depth_stencil"
"$NX_OUT/m3_texture_sampler"
"$NX_OUT/m3_fence_multiencoder"
"$NX_OUT/m3_onscreen_compat"
"$NX_OUT/m3_mipmap"
"$NX_OUT/m3_async_submit"
sysctl debug.xegfx_stage debug.xegfx_agdc debug.nvaccelfb debug.nvaccel_iop debug.nvaccel_heads_piped
# 独立复现桌面着色器的已知 GPU HANG
NX_LOG=info "$NX_OUT/m3_quartzcore"
```

离屏验收时 `debug.xegfx_stage=7`，其余四项为 0。M3 测试使用构建目录里的插件，系统插件仍是此前的测试版本。

## 待完成

- 单颜色目标已接入直接索引绘制、颜色混合、深度/模板（D32F、D16、S8、D32F+S8、D24+S8，1× MSAA，无 HiZ）、
  多纹理/多采样器槽、地址模式/过滤配置，以及 256 号纹理槽空间。
- 多 encoder 按 command buffer 执行顺序串行；`MTLFence` 与 encoder 的 update/wait 已实现；command buffer 异步提交已实现（设备级串行队列 + `NSCondition` + scheduled/completed handler）。`MTLEvent` / `MTLSharedEvent` 与真正的 GPU 异步 fence 仍待实现。
- 仍缺：2D 数组 / 立方纹理、3D mip 与多切片 blit、阴影采样（sampler compare）、`tgather`、顶点纹理、间接绘制、
  多 render target、更多顶点属性格式（UInt/Normalized/Half 等）。
  mipmap 已支持 2D 线性颜色纹理（2…16 级）；`generateMipmapsForTexture:` 目前只做 BGRA8/RGBA8 unorm 的 CPU box filter。
- **上屏（`m3_desktop`）阶段暂停（未正式完成）**：真机桌面加速已可运行、`zcflip=1` 与 `wsmark=1` 生效、无 8×8 花屏、Dock 与输入法流畅度提升；但仍存在「地图」崩溃（`compute_average_luma`）、拖动「系统信息」视觉暂留、终端/系统信息侧栏文字缺失、未达稳定 60 Hz，以及待 ≥ 1 小时无 panic 稳定性验收。
  另：面板时序修复（`intelfb.cpp` 读 Pipe A 发布 `NVRMTiming`、`nvrm-agdc.cpp` 删除固定回退）仍在工作区未安装。
- 早期 QuartzCore 着色器扫描发现 16 个不支持的 imageblock 内核与 14 个触发 Mesa trap 的条目。
  全量扫描待在当前编译器上复跑。

完整验收标准和用例见 [里程碑](milestones.md) 与 [测试清单](../../tests/README.md)。
