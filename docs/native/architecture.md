# NativeXe 架构

本文描述 `native/` 与 `backend/` 的分层、每层的职责和接口边界。里程碑与验收见 [milestones.md](milestones.md)，裁剪清单见 [upstream-map.md](upstream-map.md)。

## 1. 目标与范围

- **目标**：在 macOS 26 Tahoe（x86_64）上，让 Intel Arc 130T（`8086:7D51`，Xe-LPG+）走一条
  `Metal → AIR → NIR → Xe-LPG ISA → genxml 命令流 → i915 → GuC → Xe-LPG`
  的原生路径，**不经过 Vulkan / metal2vulkan / ANV / SPIR-V**。
- **沿用**：WTLIntelGfx 已经跑通的 i915-on-XNU 内核栈（`shim/`、`xkpi/`、`kexts/`）、libdrm 补丁、framebuffer / AGDC 上屏链。
- **非目标（初版）**：Metal 3 全集、光追、mesh shader、MetalFX、Metal Performance Shaders、其他 GPU 代际、ARM64。

## 2. 组件与数据流

```
                        ┌──────────────────────────────┐
                        │  native/metal                │  ObjC++（NX* 类）
                        │  NXDevice : MTLIOAccelDevice │
                        │  NXCommandQueue / CommandBuffer / Encoders
                        └───────┬──────────────┬───────┘
              .metallib (AIR)   │              │  Metal 编码状态（管线、绑定、render pass）
                                ▼              ▼
                 ┌──────────────────┐   ┌──────────────┐
                 │ native/air-to-nir│   │ native/xe-plan│
                 │ AIR 2.9 → NIR    │   │ 状态 → 计划    │
                 └────────┬─────────┘   └──────┬───────┘
                          ▼                    ▼
                 ┌──────────────────┐   ┌──────────────┐
                 │ native/nir-to-xe │   │ native/xe-cmd│  genxml pack
                 │ NIR → Xe ISA     │──▶│ → 命令流      │
                 └──────────────────┘   └──────┬───────┘
                                               ▼
                                    ┌────────────────────┐
                                    │ backend (nx_backend.h) │
                                    │ linux-i915 / xnu-i915  │
                                    └────────────────────┘
```

依赖方向是单向的：`metal → (air-to-nir → nir-to-xe) / xe-plan → xe-cmd → backend`。
所有层只通过头文件里的 C 接口交互；`native/` 里的代码不直接 `ioctl`，后端细节全部收在 `backend/`。

### 2.1 native/metal —— Metal 设备插件

- 形态：一个安装到 `/Library/GPUBundles/` 的 ObjC++ bundle，入口是 `NXDevice`（`MTLIOAccelDevice` 子类，实现 `MTLDevice` / `MTLDeviceSPI`）。
  这个加载方式、`-initWithAcceleratorPort:` 的用法、以及 WindowServer 沙盒下经 accelerator 的 IOKit user client 走 ioctl 的通路，
  都参考上游 `plugin/`（legacy，只读）；**不参考**它里面的 Vulkan 调用。
- 职责：
  - 实现 Metal 对象的**语义**：`MTLDevice`、`MTLCommandQueue`、`MTLCommandBuffer`、`MTLComputeCommandEncoder`、`MTLRenderCommandEncoder`、`MTLBlitCommandEncoder`、`MTLBuffer`、`MTLTexture`、`MTLSamplerState`、`MTLRenderPipelineState`、`MTLComputePipelineState`、`MTLLibrary`。
  - 拿到 `.metallib` 的 AIR → 交给 `air-to-nir` → `nir-to-xe`；结果进 `NXShaderCache`（磁盘缓存，key = AIR 的 sha256 + devinfo 指纹 + 编译器版本）。
  - 每个 encoder 收集状态到 `nx_plan`；`commit` 把 command buffer 异步派发到设备级串行队列，执行时把 plan 交给 `xe-plan` / `xe-cmd` 生成命令流，再 `nx_submit_exec`。
  - `MTLIOAccelDevice` 的 accelerator port 转交给后端（xnu-i915）。
- 边界：`native/metal` 不写寄存器，不认识 `3DSTATE_*`；它只说“Metal 要什么”。

### 2.2 native/air-to-nir —— AIR → NIR

- 输入：`.metallib` 里的 AIR 模块（当前目标是 AIR 2.9），以及每个入口点的 stage（vertex / fragment / kernel）与反射信息。
- 输出：Mesa 的 `nir_shader *`（一个入口点一个）。M1 只开放 compute 入口；`nx_air_to_nir_ex(m, i, nir_options, &nx_air_options{local_size}, err, errlen)` 是插件实际使用的接口，bindless 描述符路径在 M1 关闭。
- 内容：
  - 容器解析（metallib 头、入口点列表、AIR bitcode 段）；
  - AIR 指令 → NIR：ALU、比较、类型转换、纹理/图像采样、原子、`simdgroup`（→ subgroup ops）、`threadgroup` 内存（→ shared）、stage in/out、builtin；
  - 资源映射：Metal 的 buffer / texture / sampler 绑定、argument buffer（先 tier 1）→ NIR 变量（uniform、storage、texture、sampler、image）+ push 常量布局。
- 只依赖 `nx_air.h` 和 Mesa NIR 头文件，不依赖 Intel 后端。
- **复用决定**（见 [findings.md](findings.md) §1）：直接以 UniXNU/NativeMetal 的 `cpp/air-to-nir`（BSD-2-Clause-Patent，15.6k 行 AIR→NIR + 2.2k 行零 libLLVM bitcode 读取）为底，去掉其中的 freedreno/ir3 后端部分，
  换成本项目的 `nx_air_to_nir()`（返回 `nir_shader *`）与反射结构。不要用 UniXNU/AirNir 的独立 `Frontend.cpp`。所有包含 Mesa `nir.h` 的编译单元统一 `-DHAVE_FUNC_ATTRIBUTE_PACKED=1` 并使用同一份 Mesa 提交。

### 2.3 native/nir-to-xe —— NIR → Xe-LPG ISA

- 职责：调用 Mesa `intel/compiler` 的 brw 后端（`nir_to_brw` 一系），把 `nir_shader` 编成 Xe-LPG 机器码。
- 入口：`nx_compile(stage, devinfo, nir, &bin)`（见 `include/nx_compile.h`）；另提供 `nx_compile_nir_options(stage)` 给 `air-to-nir` 取 Intel brw 后端的 `nir_shader_compiler_options`。
- 编译前先跑 `nir_shader_gather_info` + `brw_preprocess_nir`，再做 `brw_nir_lower_cs_intrinsics` 与 `brw_compile`；M1 的 `nx_lower_mem_to_inline()` 把直绑 buffer 的 SSBO/UBO 访问改写成 `InlineData` 里的 GPU VA 全局访问。
- 产物 `nx_shader_bin`：机器码 + 元数据（SIMD 宽度、dispatch width、GRF 寄存器数、SLM 大小、surface/sampler/push 常量数量）。
- 设备描述：`nx_devinfo`（Arc 130T：`0x7D51`、graphics 12.70、7 Xe-core、112 EU）；`brw_compiler_create(devinfo)` 每个设备建一次。
- 缓存：`NX_SHADER_CACHE_DIR`（默认 `$DARWIN_USER_CACHE_DIR/org.nativexe.sc`；设 `NX_NO_SHADER_CACHE=1` 或 `NX_DUMP` 关闭）。
- 约束：不链接 `libLLVM`；只链接 Mesa 的编译器组件（见 [dependencies.md](dependencies.md)）。

### 2.4 native/xe-plan —— Metal 状态 → 计划

- 职责：把 Metal 的一次编码（一个 draw / dispatch / blit / clear / resolve）翻译成**设备无关的“计划”**：
  - 用哪个管线（`nx_pipeline`）、哪些 surface state、sampler state、绑定表；
  - 需要哪些 BO、偏移和 GPU 地址；
  - 渲染通道的起止（load / store、clear / resolve）；
  - 前后依赖（fence、barrier、等待）。
- 第一版策略：**每次 draw 重发全量状态**（容易对，先不管开销）；优化留到 M4。
- 对应 NativeMetal 的 `metal-plan`；Intel 这边要做的是把 Metal 的 render pass 映射成 `3DSTATE_*` 状态序列，而不是 tile-based 的 GMEM 规划。

### 2.5 native/xe-cmd —— genxml 命令流

- 职责：把 `xe-plan` 的计划写成 dword 命令流。
- 打包函数来自 Mesa `src/intel/genxml/` 生成的 `genX_*_pack()` / 结构体，**不手写寄存器位域**。
- 命令类别：
  - 通用：`STATE_BASE_ADDRESS`、`PIPELINE_SELECT`、`MI_*`、`PIPE_CONTROL`；
  - compute：`CFE_STATE`、`COMPUTE_WALKER`（Xe-LPG 路径）；
  - 3D：`3DSTATE_VS/HS/DS/GS/PS`、`3DSTATE_VF*`、`3DSTATE_VERTEX_ELEMENTS`、`3DSTATE_VERTEX_BUFFERS`、`3DSTATE_INDEX_BUFFER`、`3DSTATE_SURFACE_STATE` / 绑定表、`3DSTATE_SAMPLER_STATE_POINTERS_*`、`3DSTATE_BLEND_STATE_POINTERS`、`3DSTATE_CC_STATE_POINTERS`、`3DSTATE_WM_DEPTH_STENCIL` / `3DSTATE_DEPTH_BOUNDS`、ISL `emit_depth_stencil_hiz_s`、`3DSTATE_*_RT`、`3DPRIMITIVE`；
  - 地址回填：地址在分配时由后端 softpin 固定，命令直接写入 BO 的 GPU 地址。
- `nx_cmd_buf` 已有动态数组、`MI_NOOP` / `MI_BATCH_BUFFER_END`、`nx_cmd_emit_compute`、`nx_cmd_render_draw` / `nx_cmd_render_end`（M3，离屏真机 PASS）。

### 2.6 backend —— 提交后端

接口在 `backend/include/nx_backend.h`（以头文件为准）：

```c
nx_device *nx_device_open(const char *node, char *err, size_t errlen);
nx_bo     *nx_bo_alloc(nx_device *d, size_t size, char *err, size_t errlen);
int        nx_submit_exec(nx_device *d, const nx_submit *s, char *err, size_t errlen);
```

- `backend/linux-i915`：M0 harness。打开 `/dev/dri/renderD128`，用裸 ioctl 做 BO、`GEM_MMAP_OFFSET(WC)` + `mmap`、`GEM_CONTEXT_CREATE`、
  `EXECBUFFER2`（softpin：`EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS`，batch 放对象表最后，`flags = engine | I915_EXEC_NO_RELOC`，`rsvd1 = ctx_id`）、`GEM_WAIT`。
  这是上游 `tools/xgprobe.c` 在 XNU 上验证过、并已改成探针的配方（探针做 `MI_STORE_DWORD_IMM` 后 CPU 读回校验）。
- `backend/xnu-i915`：macOS 上对接 WTLIntelGfx 的 i915-on-XNU（M1 已实现 `nx_backend.h`，`src/nx_backend_xnu.cpp` + `src/nx_xnu_ioctl.cpp`）。Tiger Lake 之后 i915 拒绝 relocations / pread / pwrite，kext 也不能给设备节点做 `mmap(2)`：
  映射统一走 `DRM_IOCTL_I915_GEM_MMAP_OFFSET`（WC）+ `'N' 0x40` ioctl（`{offset,size,prot,flags,addr}`），munmap 走 `'N' 0x41`，GTT 类型不可用；
  ioctl 走补丁版 libdrm 的 `drmXeGfxOpen` / `drmXeGfxRawIoctl`（WindowServer 沙盒里转成 `NMXAccel` 服务的 `'XGDR'` user client，method 0，in = {minor, request, arg}，out = errno）。细节见 `backend/xnu-i915/README.md` 与 [findings.md](findings.md) §2–§3。
  `xnu-i915` 在 `nx_device` 内用递归互斥锁串行化所有 ioctl 与 VA 池分配（含 `GEM_WAIT` 期间），使 Metal 侧的异步提交队列可安全调用。

## 3. 内存模型

- Xe-LPG 是核显：**没有独立显存**，所有 BO 都在系统内存里，i915 通过 GGTT/ppGTT 映射给 GPU。
- `MTLStorageModeShared` / `Private` 都分配普通 BO；`MTLHeap` 先按最简单的“每次独立分配”实现。
- 纹理布局：颜色纹理/采样纹理用线性（linear），2D 颜色纹理支持 2…16 级 mip 链（`nx_cmd_texture_layout()` 按 ISL linear 布局给出各级偏移/行距，CPU 读写与 surface state 共用同一份布局）；深度/模板附件用 Tile4（ISL 要求基址 1 MiB 对齐，ppGTT VA 池按 1 MiB 对齐）；M4 再评估颜色 Tile4 / Tile-Y。压缩（CCS/HiZ）在 M4 之前不启用——要启用就必须 main + aux 成对分配。
- M1 直绑 buffer：不使用 surface state / 绑定表；`setBuffer:offset:atIndex:` 的 BO GPU VA 放进 `COMPUTE_WALKER.InlineData`（每槽 64-bit），`nx_compile` 把 NIR 的 SSBO/UBO 访问改写成全局 load/store。槽 ≥ 4 时改为 InlineData[0..1] 指向一张 32 项 GPU VA 指针表（`uses_buffer_table`）。`setBytes:` 仍返回 `-ENOTSUP`。
- 进程可见性：`NXDevice initWithAcceleratorPort:` 先查 `/Library/GPUBundles/nvmtl-allow.txt`（`-name` 拒绝、`!name` 仅 armed 时放行、`*`/`fnmatch` 通配），未列出的进程拿不到设备；进程内测试用 `NX_TEST_PLUGIN` 放行。
- 编译隔离：`nx_compile()` 在 fork 出来的子进程里跑 Mesa brw 编译，子进程崩溃或超时只返回错误，避免 Mesa 内部 trap 打死 WindowServer 这类宿主进程。
- IOSurface：present 用的 surface 从 `IOSurfaceRef` 的物理页/映射导入 BO；具体导入方式参考上游 `plugin/` 的 IOSurface 处理（只读参考，不照抄 Vulkan 部分）。
- `nx_addr { gpu, offset }`：`xe-cmd` 里任何设备地址都先记成对的 BO + 偏移，提交前统一 patch。
- **地址由后端在分配时固定（softpin）**：`nx_bo_gpu_addr()` 返回后端 VA 池分给该 BO 的 48-bit ppGTT 地址，分配后不变；提交时对象带 `EXEC_OBJECT_PINNED` 与 `I915_EXEC_NO_RELOC`，所以 `xe-cmd` 可以在编码时就写入最终 GPU 地址，不存在“内核首次提交才随机分配偏移”的 relocation 流程。

## 4. 同步

- 粒度：`MTLCommandBuffer` 的 `commit` 异步派发到设备级串行 GCD 队列（`NXDevice._execQueue`）；队列上每个 command buffer 依次执行各 encoder，每个 encoder 内部仍是一次 `nx_submit_exec` + `GEM_WAIT`；`waitUntilCompleted` 等状态到 `Completed` / `Error`。
- 状态机：`NotEnqueued → Enqueued → Committed → Scheduled → Completed/Error`，由 `NSCondition` 保护。队列开始处理 command buffer 时进入 `Scheduled` 并唤醒 `waitUntilScheduled`，随后运行 scheduled handlers 和各 encoder。后端 `nx_device` 用递归互斥锁串行化 ioctl 与 VA 池。
- CoreDisplay 的私有 SPI `commitAndWaitUntilSubmitted` 调用 `commit` 并等到 encoder 执行结束。当前后端每个 GPU encoder 都同步执行提交与 `GEM_WAIT`，因此成功返回时 CoreDisplay 可交接已写完的 IOSurface。执行出错时返回 `NO`。
- `MTLFence` 已实现（各 encoder 按顺序同步执行，update/wait 语义自然满足）；`MTLEvent` / `MTLSharedEvent` 与真正的 GPU 异步 fence 仍待实现。
- GPU 侧 barrier / cache 失效：在 `xe-plan` 的依赖阶段插入对应的 `PIPE_CONTROL`（由 `xe-cmd` 打包）。
- **上游在 Intel 上踩过的 Metal 语义坑**（见 [findings.md](findings.md) §6）：
  - 非 WindowServer 进程的 command buffer 若写 IOSurface，`commit` 必须等其完成（否则 WindowServer 会合成到半成品，桌面横纹）；
  - 纹理 barrier 需要刷新 self-read 快照（同一纹理的读写 hazard）；
  - fence 只做本进程内即可；XNU 上的 sync_file/dma-buf 替身是管道 fd，不能跨进程，也不能 `poll`。

## 5. 显示与呈现（present）

- 复用上游上屏链：`XeGfxIntelFB` / `NMIntelFB`（framebuffer）+ `XeGfxAGDC`（给 WindowServer 的 display pipe）。
- 在 `8086:7D51` 上，`XeGfxIntelFB` 将固件配置的 Pipe A 总行列、有效区、同步信号和实测刷新率发布为 `NVRMTiming`。`XeGfxAGDC` 用该属性回答 K5 link 和 plane-scaler 查询。缺少有效属性时返回 `kIOReturnNotFound`。
- 上游在 Arrow Lake-H（7D51）上已经能跑桌面，但帧是**拷贝**上屏（issue #14）；M2 先沿用拷贝路径，flip 之后再说。
- WindowServer 合成走 `native/metal` 的 `NXDevice`；`NXTexture` 在 `IOSurface` 之上建立（`newTextureWithDescriptor:iosurface:plane:`）。

## 6. 日志、调试与缓存

- 日志：`nx_log_msg`（`native/metal/src/NXDevice.mm`），环境变量 `NX_LOG`（如 `NX_LOG=info`、`NX_LOG=all`；`NX_LOG=info` 打印每次提交的 BO 列表与 fence 状态）；默认不输出。
- 着色器缓存：`NX_SHADER_CACHE_DIR=<dir>`（默认 `$DARWIN_USER_CACHE_DIR/org.nativexe.sc`），设 `NX_NO_SHADER_CACHE=1` 或 `NX_DUMP` 关闭。
- 所有环境变量与 boot-arg 风格一致（上游用 `xegfx.*`；这里统一 `NX_` 前缀的环境变量，避免和内核 boot-arg 混淆）。
- 进程内测试：`NX_TEST_PLUGIN=<NXMTLDriver 路径>`（兼容 `NM_TEST_PLUGIN`）——`dlopen` 后直接 `[[NXDevice alloc] initWithAcceleratorPort:]`（服务 `NMXAccel`），
  不装 `/Library/GPUBundles`、不重启 WindowServer 即可跑 `m1_metal_compute`；`NX_TEST_METALLIB=<path>` 可跳过 MSL 源码编译器直接加载 `.metallib`。
- 系统级发现：需要 `kexts/XeGfxAccel/accel/xe/Info.plist` 的 `MetalPluginName` 指向 `../../../Library/GPUBundles/NXMTLDriver`、`MetalPluginClassName` 改为 `NXDevice`（M1 先做进程内；改内核栈属于后续明确任务）。

## 7. 明确不做（初版）

- Vulkan 的任何东西（那是 legacy 路径）。
- 光追、mesh shader、Metal 3 的全部特性、`simdgroup_matrix`（等 XMX/DPAS 路径验证后再开）。
- 其他 GPU 代际（Meteor Lake、Lunar Lake、Arc 独显）与 ARM64。
