# 调研笔记：可以从前人代码直接借用的东西

> 2026-12-20。读了 WTLIntelGfx 自身（`tools/xgprobe.c`、`shim/`、`xkpi/`、`CHANGELOG.md`、`docs/HOW-IT-WORKS.md`、`userland/patches/libdrm-*.patch`）
> 和 UniXNU 的 `NativeMetal`、`AirNir`、`LLM-Docs` 三个仓库。每条按「发现了什么 → 对哪个模块有用 → 要注意什么」记。
> 这里的结论来自读代码与仓库文档；**2026-12-20 仅 `backend/linux-i915` 的 `nx_i915_probe` 在 0x7D51 真机 Linux 上实测通过**（见 [m0-run.md](m0-run.md)），其余结论还没有在 0x7D51 的 macOS 26 上跑过，标了“需真机确认”的以实测为准。

## 1. AIR → NIR：复用 UniXNU/NativeMetal 的 `cpp/air-to-nir`

**发现**：UniXNU/NativeMetal（https://github.com/UniXNU/NativeMetal ，仓库根 `LICENSE` 为 BSD-2-Clause-Patent）的 `cpp/air-to-nir/`
不是一个空壳，而是一个已经跑在主线驱动里的完整 AIR 2.9 → Mesa NIR 编译器：

| 文件 | 行数 | 作用 |
|---|---|---|
| `src/mtlb_parser.cpp` | 500 | 直接解析 `.metallib`（MTLB + FAT32 0xcafebabe 切片，SHA-256 校验） |
| `src/bitcode_reader.cpp` | 2159 | 自带的零 libLLVM LLVM Bitstream/Bitcode 读取器（专为 AIR 2.4–2.9 写） |
| `src/air_metadata.cpp` | 649 | `!air.vertex` / `!air.fragment` / `!air.kernel`、绑定、采样器、function constants 元数据 |
| `src/air_to_nir.cpp` | 15661 | AIR → NIR：ALU、FP16、纹理/图像、原子、barrier、subgroup/quad、CFG（DAG 平坦化 + 循环）、argument buffer、VFT 内联 |
| `src/air_to_nir_cabi.cpp` | 2941 | C ABI（`include/air_to_nir/air_to_nir_cabi.h`）+ 反射结构 `NmAirReflection`（绑定、IO 槽、UBO range、采样器预取、内联采样器） |
| `src/ir3_pipeline.cpp` | 13078 | Adreno 740 IR3 后端（**不要**） |
| `src/air_cache.cpp` | 1467 | 磁盘管线缓存（键含 chip_id、编译器版本、AIR SHA-256 等） |

它自己的 README 记录了在 macOS 27.3 系统 `.metallib` 上的验证数据：308 个去重 blob 里 267 个有效 MTLB、15,638 个入口 shader，
11,353 通过（72.6%；拒绝的都是 imageblock、tessellation patchCoord、bfloat16、光追等“诚实不支持”）；核心桌面框架
SkyLight 33/33、CoreImage 60/60、RenderBox 74/74、QuartzCore 194/194（非 imageblock）、MediaCoreUI 12/12。

**移植成本低的原因**：`air_to_nir.cpp` 里只有 21 处提到 `ir3`（`grep -c ir3`），主要是把 `ir3_get_compiler_options()` 传给
`nir_builder_init_simple_shader()` 以及两个带 `_nir_bindless_resource_ir3_indices` 的结构；`bitcode_reader.cpp`、`air_metadata.cpp`、
`mtlb_parser.cpp` 里是 0 处。也就是说 15k 行 AIR 语义基本是“通用 NIR 生成器”，换掉 shader-compiler options、去掉
`air_to_nir_internal.hpp` 里的 `freedreno/*` include，再写一个返回 `nir_shader *` 的薄函数就是我们的 `native/air-to-nir`。

**两个坑（必须处理）**：

- **Mesa 提交要统一**：NativeMetal 锁的是 `85fda3b36405bcaea8bffc64aa4f2651dc90770d`，上游 `userland/BUILD.md` 记录的是
  `bffd91947efc1932da99aca69fc540d6d4201b0c`。`air-to-nir` 产出的 `nir_shader` 要直接喂给 `native/nir-to-xe` 的 Mesa
  `intel/compiler`，两边必须用**同一份** Mesa 源码与同一套编译宏。
- **`HAVE_FUNC_ATTRIBUTE_PACKED=1`**：NativeMetal 的 README 专门写了这条：release 版 `libnir.a` 带
  `-DHAVE_FUNC_ATTRIBUTE_PACKED -DNDEBUG` 编译，任何包含 `compiler/nir/nir.h` 的编译单元不定义它，
  `sizeof(nir_instr_type)` 会从 1 变 4，运行期悄悄踩坏 NIR 结构体。`air_to_nir_internal.hpp` 里有 `static_assert` 守着。

**不要拿错东西**：`UniXNU/AirNir` 这个独立 kit 里的 `Frontend.cpp` 只有 12 个直线算术指令（LLM-Docs 的 bundle contract 文档原话），
只能当容器解析参考；要复用的是 NativeMetal 的 `cpp/air-to-nir`。

**许可**：BSD-2-Clause-Patent，保留 `SPDX-License-Identifier` 与版权声明即可，与我们的 BSD-2-Clause 兼容。

## 2. XNU 上提交的“标准答案”：`tools/xgprobe.c`

**发现**：上游 `tools/xgprobe.c` 是 XeGfx 在 i915-on-XNU 上跑通的第一个用户态客户端，每个引擎都跑过一条 store-dword 的
softpin batch。它给出的配方就是我们要在 `backend/xnu-i915` 里重写的那套，现在 `backend/linux-i915` 也已经改成同一条路径：

1. `open("/dev/dri/renderD128", O_RDWR|O_CLOEXEC)`；`DRM_IOCTL_I915_GETPARAM` 读 `CHIPSET_ID`、`REVISION`、`HAS_EXEC_SOFTPIN`；
   `DRM_IOCTL_I915_QUERY` + `DRM_I915_QUERY_ENGINE_INFO`（两遍：先问长度再取数据）枚举引擎。
2. `DRM_IOCTL_I915_GEM_CREATE` 建 BO。
3. 映射：`DRM_IOCTL_I915_GEM_MMAP_OFFSET`（`flags = I915_MMAP_OFFSET_WC`）拿 fake offset；
   Linux 上 `mmap(2)`；**XNU 上换成 `'N' 0x40` ioctl（结构见第 3 节）**。
4. `DRM_IOCTL_I915_GEM_CONTEXT_CREATE` 建上下文（`ctx_id` 填进 `execbuffer2.rsvd1`）。
5. `DRM_IOCTL_I915_GEM_EXECBUFFER2`，**softpin**：
   - 对象表里最后一个必须是 batch；
   - 每个 `drm_i915_gem_exec_object2`：`offset` = 用户态选定的固定 48-bit 虚拟地址，`flags = EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS`（被写的对象再加 `EXEC_OBJECT_WRITE`）；
   - `eb.flags = ring | I915_EXEC_NO_RELOC`；`eb.batch_len` 是 batch 的实际字节数。
   - xgprobe 用 `BATCH_VA = 0x100000`、`TARGET_VA = 0x200000`，batch 是 `MI_STORE_DWORD_IMM(0x10000002)` + 64-bit 地址 + 值 + `MI_BATCH_BUFFER_END(0x05000000)`。
6. `DRM_IOCTL_I915_GEM_WAIT`（2 s）；在 CPU 映射里读回 target 校验。

**为什么必须这样**（`docs/HOW-IT-WORKS.md`）：
- XNU 的 kext 不能给设备节点实现 `mmap(2)`，GEM 只能走 `'N' 0x40/0x41`；映射类型只支持 WB / WC / UC，**GTT 类型被拒**；关闭节点会带走映射。
- Tiger Lake 之后的 i915 拒绝 `pread` / `pwrite` 和 relocations，所以“映射写 batch + softpin + NO_RELOC”是唯一路径。

**对我们的影响**：`nx_backend.h` 的语义已经对上——`nx_bo_gpu_addr()` 就是后端从自己的 VA 池分给 BO 的固定 ppGTT 地址
（分配时确定，提交时 `EXEC_OBJECT_PINNED`）；`xe-cmd` 用它回填命令里的地址；不再有“第一次提交由内核随机分配偏移”这回事。

## 3. WindowServer 沙盒：补丁版 libdrm + `'XGDR'` user client

**发现**：上游两个 libdrm 补丁已经把“沙盒里怎么 ioctl”做完了：

- `userland/patches/libdrm-macos.patch`：`drm_mmap()` 宏改成 `drmNmxMmap()` → 对 DRM 节点发 `'N' 0x40`（`struct nmx_drm_mmap { u64 offset, size; u32 prot, flags; u64 addr(out); }`），
  `'N' 0x41` 解除映射（`struct nmx_drm_munmap { u64 addr, size; }`）。内核侧是 `xkpi/src/i915/xg_i915_map.c`：按 fake offset 找到 GEM 对象，pin 页，
  用 `IOMemoryDescriptor` 映射进调用进程；UNIX 返回 `ENOTTY` 时退回普通 `mmap`（给 drm-shim 用）。
- `userland/patches/libdrm-xegfx.patch`：`drmIoctl()` 先过 `drmXeGfxIoctl()`；`drmXeGfxRawIoctl()` 发现 fd 是**只读的 clone 节点**
  （`st_rdev` 带 `0x800000` instance 位、`O_RDONLY`）时，把 ioctl 转给 `NMXAccel` 服务的 `'XGDR'` user client：
  `IOServiceOpen(IOServiceMatching("NMXAccel"), mach_task_self(), 0x58474452, &conn)`，
  `IOConnectCallScalarMethod(conn, 0, in[3] = { minor, request, 指向参数缓冲区的用户指针 }, &out /* errno */)`（EINTR/EAGAIN 重试）。
  `drmXeGfxOpen()` 在 `O_RDWR` 被 `EPERM/EACCES` 拒绝时退回 `O_RDONLY`。
  内核侧 `IOAccelXeGfxDRMClient`（`kexts/XeGfxAccel/accel/nvrm-accel.cpp`）调 `XeGfxResident` 的 `xgDrmIoctl` →
  `xg_fd_remote_ioctl()`（`shim/src/xnu/xg_fd.cpp`）：校验 `xg_fd_inst_owner(inst) == proc_selfpid()`（**必须是打开这个 DRM 实例的同一进程**），
  按 `IOCPARM_LEN` copyin/copyout，走正常 ioctl 分发。
- 所以 `backend/xnu-i915` **不用改内核**：要么链接打过补丁的 libdrm（`userland/scripts/build_libdrm.sh` 的产物，安装位置 `/Library/GPUBundles/nvmtl/libdrm.2.dylib`），
  要么照抄 `xf86drm_xegfx.c` 那 ~40 行（`IOServiceOpen` + `IOConnectCallScalarMethod`），把每个 `ioctl(fd, ...)` 换成 `drmXeGfxRawIoctl(fd, ...)`。
  注意打开的 fd 必须是 O_RDONLY 的实例节点才会触发转发；O_RDWR 的正常进程直接 `ioctl(2)`。
- 映射：XNU 上 `DRM_IOCTL_I915_GEM_MMAP_OFFSET` 正常返回 fake offset，然后对同一个 fd 发 `'N' 0x40`（走 `drmXeGfxRawIoctl` 在 WindowServer 里也能用）。

**fence / dma-buf 的现状**：kext 造不出 fd，上游在 libdrm 里用管道读端做 sync_file / dma-buf 的替身（按 inode 识别），
内核侧再用 `'N' 0x42/0x43` 在 syncobj 与 BO 的 pending fence 之间搬运（`xkpi/src/i915/xg_drm_sync.c`）。限制：不能跨进程共享、`poll()` 不能等、不能合并。
**我们的 v1 同步提交（提交 + `GEM_WAIT`）完全不碰 fence fd，M1/M2 继续这样；等 M3 做异步再评估。**

## 4. 不装系统测插件：`NM_TEST_PLUGIN` 模式

**发现**：上游 `userland/tools/mtlprobe.m` / `mtlbench.m` 有一个进程内测试入口：

```c
const char *plugin = getenv("NM_TEST_PLUGIN");          // 指向 NVMTLDriver 构件的路径
dlopen(plugin, RTLD_NOW | RTLD_LOCAL);
io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel"));
id dev = [[NSClassFromString(@"NVMTLDevice") alloc] initWithAcceleratorPort:svc];  // 直接把服务的 port 传进去
```

不经过 `MTLCopyAllDevices`、不碰 `/Library/GPUBundles`、不重启 WindowServer；`mtlprobe` 会编译一个 MSL `kernel void fill(...)` 填 buffer 并 CPU 校验
（正好可以直接当 `m1_device` / `m1_metal_compute` 用，把类名换成 `NXDevice`）。`mtlbench` 另有 `MTLBENCH_PRIVATE=1`（用 Private 纹理代替 IOSurface，隔离拷贝开销）和 `MTLBENCH_PITCH=1`（奇数 pitch）。

**系统发现**靠 `kexts/XeGfxAccel/accel/xe/Info.plist`：`MetalPluginClassName = NVMTLDevice`、
`MetalPluginName = ../../../Library/GPUBundles/NVMTLDriver`（相对路径）；`nvrm-accel.cpp` 里还有一段“无头保护”：accelerator 起来时先把
`MetalPluginName` 摘掉，等 framebuffer 发布（或 `sysctl -w debug.nvaccelfb=1`）才放回去，没放回去之前 Metal 看不到插件。
我们的原生插件要换这两个键（`NXMTLDriver` / `NXDevice`），并确认这段保护对测试机的影响。

## 5. Metal 私有 SPI 检查表（来自 UniXNU LLM-Docs）

`LLM-Docs/native-metal/MACOS_METAL_BUNDLE_CONTRACT.md`（macOS 27.3 arm64e 实测）列了桌面与系统框架**实际**会调的选择器，做 `native/metal` 时逐条对照：

| 选择器 | 说明 |
|---|---|
| `newLinearTextureWithDescriptor:offset:bytesPerRow:bytesPerImage:` | WindowServer 高频调用（如 BGRA8Unorm 线性纹理） |
| `requiredLinearTextureBytesPerRowForDescriptor:` | AppKit / TextEdit 查询线性行跨度对齐 |
| `newTextureWithDescriptor:iosurface:plane:` | 零拷贝导入 IOSurface（BGRA8、RGBA16F、双平面 YCbCr `420v/420f/x420/P010`） |
| `-[MTLCommandBuffer userDictionary]` | 必须返回非 `nil` 的 `NSMutableDictionary`，返回 nil 会让 WindowServer / MPS 崩 |
| `-[MTLFunction bitCodeHash]` | 返回 32 字节稳定摘要（`const void *`） |
| `-[MTLDevice gpuCoreCount]` | 核心数（MPSCore 查询） |
| `setGPUPriority:` / `setBackgroundGPUPriority:` / `setResponsibleProcess:` / `makeAliasable` | IOGPU 兼容桩 |
| `supportsFamily:` | 如实上报；不要虚报未实现的能力 |

另外客户端用 `conformsToProtocol:` 判类型，需要声明 19 个协议：`MTLBuffer`、`MTLTexture`、`MTLLibrary`、`MTLFunction`、`MTLComputePipelineState`、
`MTLRenderPipelineState`、`MTLSamplerState`、`MTLDepthStencilState`、`MTLEvent`、`MTLSharedEvent`、`MTLFence`、`MTLCommandQueue`、
`MTLCommandBuffer`、`MTLCommandEncoder`、`MTLComputeCommandEncoder`、`MTLRenderCommandEncoder`、`MTLBlitCommandEncoder`、`MTLHeap`、`MTLBinaryArchive`。

**注意**：那份文档是 macOS 27.3 / arm64e 的（主类继承 `IOGPUMetalDevice`、还要 TrustCache 等）；我们是 macOS 26 / x86_64，
以上游 `plugin/` 为准（`NVMTLDevice : MTLIOAccelDevice`），SPI 表当检查表用，具体签名以 26 SDK 编译时校验（需真机确认）。

## 6. 上游在 Intel 上踩过的 Metal 语义坑（读 `CHANGELOG.md`）

- **IOSurface 一致性（I-119）**：除 WindowServer 外，凡是渲染/写 IOSurface 的命令缓冲区，commit 时必须等它完成，否则应用写 IOSurface 还没跑完
  WindowServer 就合成了，桌面出现横向条纹。写 64 到 `/Library/GPUBundles/nvmtl/xe-live` 可实时关闭做 A/B（关掉后几秒内复现）。
  → 我们的 `NXCommandBuffer commit` 从 M2 起就要有“非 WindowServer 进程：写了 IOSurface 就同步等完成”的语义。
- **纹理 barrier 要刷新 self-read 快照**：一条测试机（Core Ultra 5 225H）上的渲染坏点靠这个修好；写 8192 到 `xe-live` 可切换。
  → 做 framebuffer fetch / 同一纹理读写 hazard 时记得这个先例（M3）。
- **heap 纹理保留 swizzle、buffer 记录 memory type（I-120）**：否则 Dock 图标变黄块。→ 资源描述要传递并保留这些属性。
- **统一内存上报**：`NVMTL_XE_UNIFIED=1`（nvrm610.conf）让 Intel 设备报 unified memory，默认关；N-302 是开着跑 WindowServer 的。→ 原生驱动可以直接如实上报统一内存（需真机确认 WindowServer 行为）。
- **Vulkan 路径的 IOSurface 是每进程私有一份、每次 GPU 写完拷出**（`mtlbench.m` 注释原话）。`newTextureWithDescriptor:iosurface:plane:` 直接包 IOSurface
  是我们相对 metal2vulkan 的天然优势（M2 先照上游拷贝上屏，M4 再做直扫/零拷贝）。
- 显示侧：上游在 7D51 上桌面靠拷贝上屏（issue #14）；`XeGfxIntelFB` 已经做硬件光标、eDP AUX 读 EDID、刷新率测量。这些都不归 `native/` 管，沿用即可。

## 7. NativeMetal 的骨架与方法论（可以整段借鉴）

`NativeMetal` 的分层：`objc/NativeAdrenoMetalV2`（ObjC++ 薄前端）→ `cpp/air-to-nir`（AIR→NIR→IR3）→ `rust/native-metal-v2-ffi`
（repr(C) 批量计划）→ `rust/metal-plan`（渲染通道/GMEM/冒险追踪/驻留/栅栏规划）→ `cpp/pm4-a740`（锁 Mesa XML 的 PM4 发射器）→
`rust/backend-xnu-adreno` + `rust/backend-linux-msm`（同一套核心两个后端）。和我们的 `native/metal → air-to-nir → xe-plan → xe-cmd → xnu-i915 / linux-i915`
一一对应；差别是 Xe 是 immediate-mode（没有 GMEM/UBWC，只有 3DSTATE 状态序列 + PIPE_CONTROL）。

值得照搬的工程做法（详见 `LLM-Docs/native-metal/README.md` 的“七项前置工程契约”和 `TODO_TRACKER.md`）：

- 计划层与后端隔离，只用不透明 token（资源、GPU 地址、fence）和带版本/长度/校验的按相对偏移序列化的批次，不传裸指针；
- 命令写入统一过有界 writer（写前检查最坏包长，不可切分时明确报错），单测开 ASan/UBSan；
- 资源租约 + GPU 完成事件驱动统一退休（提交失败、GPU reset、WindowServer 重启都能作废批次）；
- 测试结果分七类：`pass` / `pixel_mismatch` / `sync_mismatch` / `missing` / `unsupported` / `fault` / `hang`，没跑或跳过的不得算 pass；
- Linux 后端先做硬件验证（`backend-linux-msm` ↔ 我们的 `backend/linux-i915`），XNU 后端只在接口层替换；
- 着色器缓存 + 离线预编译种子包（NativeMetal 的 `.nmir3` 缓存和 `air-cache-*.nmpack` 种子包）→ 对应我们的 `NX_SHADER_CACHE`；
- `TODO_TRACKER.md` 里有大量“已确认负结果”，做到 M3/M4 之前值得再翻一遍。

## 8. 对 NativeXe 的直接影响

**已做（本次提交）**

- `backend/linux-i915` 改成第 2 节的 softpin 配方：context、`GEM_MMAP_OFFSET(WC)` + `mmap`、`EXEC_OBJECT_PINNED|48B|WRITE`、batch 最后、
  `I915_EXEC_NO_RELOC`、`GEM_WAIT`、CPU 读回校验；探针输出对应 `tests/README.md` 的 `m0_submit`。
- 本文件与 `architecture.md` / `milestones.md` / `dependencies.md` / `upstream-map.md` / `backend/xnu-i915/README.md` / `native/air-to-nir/README.md` 同步更新。

**下一步**

1. `native/air-to-nir`：以 NativeMetal `cpp/air-to-nir` 为底，统一 Mesa 提交（含 `HAVE_FUNC_ATTRIBUTE_PACKED=1`），去掉 ir3，输出 `nir_shader *` + 反射。
2. `backend/xnu-i915`：按第 2、3 节实现 `nx_backend.h`（映射 `'N' 0x40`、ioctl 走 `drmXeGfxRawIoctl` 或补丁 libdrm）；先拿独立测试进程验证，再谈 WindowServer。
3. M1 冒烟：改 `mtlprobe.m` 用 `NM_TEST_PLUGIN` 加载 `NXMTLDriver`（`NXDevice`），不装系统跑通 compute。
4. 需要真机确认的：macOS 26 x86_64 上私有 SPI 的确切签名；`NMXAccel` 的 `MetalPluginName` 无头保护行为。`I915_PARAM_HAS_EXEC_SOFTPIN` 已在 7D51 Linux i915 上确认为 `1`，`display version 14.00` 也已由 i915 启动日志确认（见 [m0-run.md](m0-run.md)）。


## 9. M1 实现记录（2026-12-21）

**目标设备**：本机 `8086:7D51` / macOS 26.7.3（25G342）/ x86_64。

### 9.1 Mesa 在 macOS 上的最小构建

- 源码：`mesa-26.2.5.tar.xz`（`archive.mesa3d.org`），解压到 `/tmp/mesa-26.2.5`；配置最小的 NIR + Intel compiler + genxml + isl 静态库。
- 本机系统 Python 是 3.9，但 Meson 要求 ≥ 3.10；用 `uv python install 3.12` + `uv pip install --target ... meson ninja mako packaging` 解决。
- Mesa 的驱动门控导致 `-Dgallium-drivers= -Dvulkan-drivers=` 时 `with_any_intel` 和 `with_gfx_compute` 为假，只会生成 `nir_stub.c` 的 `libnir.a`。`native/metal/build-mesa-macos.sh` 在构建用的 Mesa 源码副本里把这两处门控改成恒真（不改本仓库内核栈），然后构建 `libnir.a` / `libintel_compiler*.a` / `libisl*.a` 等。
- macOS 上不要加 `-DHAVE_ENDIAN_H=1`（没有 `<endian.h>`）；不要 `-Wl,-all_load`（ISL 的 `libisl_per_hw_ver*.a` 之间有重复符号），按普通顺序链接即可解析。
- 编译宏与 M0/Linux 相同：`-DHAVE_FUNC_ATTRIBUTE_PACKED=1 -DUTIL_ARCH_LITTLE_ENDIAN=1 -DUTIL_ARCH_BIG_ENDIAN=0 -DNDEBUG`；`air-to-nir` 与 `nir-to-xe` 必须用同一份 Mesa 头文件与静态库。
- `brw_compile()` 之前必须先 `nir_shader_gather_info()` + `brw_preprocess_nir()`（系统值、变量拷贝、vars-to-SSA、mem-access lowering 等），然后在 `brw_nir_lower_cs_intrinsics()` 之后再进 `brw_compile()`；否则 AIR 产生的 `load_local_invocation_id` / `load_workgroup_size` / `load_deref` 会让 `brw_from_nir_emit_intrinsic()` 命中 `UNREACHABLE`（实测 SIGILL）。M0 的 NIR 全是直接 global load，掩住了这一步。

### 9.2 AIR → NIR 移植（native/air-to-nir）

- 以 UniXNU/NativeMetal `cpp/air-to-nir` 的 `mtlb_parser.cpp`、`bitcode_reader.cpp`、`air_metadata.cpp`、`air_to_nir.cpp` + 头文件为底（保留 BSD-2-Clause-Patent 文件头），去掉 `ir3_pipeline.cpp` / `air_cache.cpp` / C ABI 胶水。
- 改动点：`AirToNirLowerer` 不再持 `ir3_compiler *`，改持 `const nir_shader_compiler_options *`（由 `nx_compile_nir_options()` 从 Intel `brw_compiler_create()` 取）；`_nir_build_bindless_resource_ir3` 在 M1 不启用 bindless，占位返回 0 并在 `run()` 拒绝 `bindless=true`。
- M1 只开 compute entry：`nx_air_to_nir_ex()` 用 `nx_air_options.local_size` 覆盖 workgroup size（缺省沿用 AIR `reqd_workgroup_size`），`allow_fp16=false`、`bindless=false`、`single_sample=true`。
- `nx_air_module` 持有 `.metallib` 字节副本，`MtlbArchive` 指针指向它；入口点名字来自 MTLB 表，metadata 名字做精确匹配（MPL `func_name` 可能和 MTLB `name` 不同，找不到时只在单入口时回退）。

### 9.3 直绑 buffer 的 M1 路径（不存在绑定表）

- 非 bindless 的 `device T [[buffer(k)]]` / `constant T [[buffer(k)]]` 在 NativeMetal lowering 里生成 `nir_load_ssbo/store_ssbo/load_ubo`，descriptor index = Metal buffer index。
- M1 没做 surface state / 绑定表：`nx_compile()` 在 `brw_preprocess_nir` 前调用 `nx_lower_mem_to_inline()`，把 `load_ssbo/store_ssbo/load_ubo` 改写成 `InlineData[2k..2k+1]` 里的 64-bit GPU VA + `load_global/store_global`（k < 4，对应 8 个 inline dword）；非恒定 descriptor 或 k ≥ 4 返回 `-ENOTSUP`。
- Metal 侧 `NXComputeCommandEncoder setBuffer:offset:atIndex:` 把 `nx_bo_gpu_addr(buffer)+offset` 填进 `nx_cmd_compute.inline_data[]`；dispatch 时把网格除以 threadsPerThreadgroup 得到 num_groups，首次 dispatch 的线程组尺寸会触发 pipeline 按该 local_size 重编译（默认先按 64×1×1 编译以暴露编译错误）。
- M1 不支持 `setBytes:length:atIndex:` / 纹理 / 采样器 / bindless；这些留到后续里程碑。

### 9.4 Metal 插件（native/metal）

- `NXDevice : MTLIOAccelDevice <MTLDevice, MTLDeviceSPI>`；`-initWithAcceleratorPort:` 调 super 后 `nx_device_open(NULL)` 打开 `/dev/dri/renderD128`（失败返回 nil）。
- `newLibraryWithSource:options:error:`：调 `MTLIOAccelDevice` super 的源码编译器得到 Apple library → 取 `libraryDataContents`（MTLB 容器）→ `nx_air_parse()`；与上游 `plugin/NVMTLDevice.m` 同法但只取 AIR 数据，不依赖 Vulkan。
- `newLibraryWithData/URL/File` 直接解析 `.metallib`（便于用 `NX_TEST_METALLIB` 离线调试）。
- 第一版同步提交：`commit` 里逐个 encoder 生成命令、`nx_submit_exec`（内部 `EXEC_WAIT`），状态直接到 `Completed`；`waitUntilCompleted` 是空操作；`userDictionary` 惰性创建非 nil `NSMutableDictionary`。
- 在进程内用 `NX_TEST_PLUGIN=<NXMTLDriver>` 冒烟（`dlopen` + `NSClassFromString(@"NXDevice")` + `NMXAccel` service port）；系统级发现需要改 `XeGfxAccel` Info.plist 的 `MetalPluginName/ClassName`。

### 9.5 验证结果（2026-12-21 真机）

- **CPU 侧**：`nx_air_parse` 解析系统 `CoreImage/default.metallib`；`nx_air_to_nir_ex` + `nx_compile` 把 `convert_rgb8_to_rgba8_buffer` 编成 Xe-LPG（`1376 bytes / SIMD16 / threads 4 / GRF 128 / SLM 0`），`convert_rgb8_to_rgba8_texture` 也编出 `2592 bytes`；M0 fill shader 在本机 macOS Mesa 构建上仍为 `336 bytes / SIMD16`。
- **backend/xnu-i915 真机**：加载 XeGfx 后 `/dev/dri/renderD128` 可用；`m1_backend_submit` 输出 `readback: 0x4e580001 ok`、`submit_wait: ok`（退出码 0）。
- **Metal compute 真机**：`NX_TEST_PLUGIN=/tmp/NativeXe-build/metal/NXMTLDriver NX_LOG=info m1_metal_compute` 输出：
  - 系统 `MTLIOAccelDevice newLibraryWithSource:` 生成 MTLB 3904 字节 → `nx_air_parse` 1 个入口点；
  - pipeline `fill` 编出 `272 bytes / simd=16 / threads=4 / grf=128 / slm=0 / ls=64x1x1`；
  - `submit: ring=render groups=16x1x1 cmd=88 dwords`，BO 列表 `code=0x100000`、`buffer=0x110000`、`batch=0x120000`，`GEM_WAIT ok`；
  - `command buffer status 4`、`0 of 1024 wrong`、`m1_metal_compute: PASS`；连续 3 次通过。
- **额外踩坑**：系统 Metal 源码编译器在 `_MTLGetMTLCompilerLLVMVersionForDevice` 里向设备对象发私有 SPI `featureProfile`（以及 `doubleFPConfig`/`halfFPConfig`/`singleFPConfig` 等），缺失会抛 `NSInvalidArgumentException`；NXDevice 已补齐返回 `featureProfile=10002` 等。
- **系统级 `m1_device` 真机（2026-12-21）**：`kexts/XeGfxAccel/accel/xe/Info.plist` 切到 `MetalPluginName=../../../Library/GPUBundles/NXMTLDriver`、`MetalPluginClassName=NXDevice`；`tools/nx/install-m1-plugin.sh` 备份并重签 `/Library/Extensions/XeGfxAccel.kext`、安装 `/Library/GPUBundles/NXMTLDriver.bundle`、重建 AuxKC。重启后 `sudo bash /Users/xiake/Desktop/xegfx/package/scripts/arm-gpu.sh --no-ws`，不设 `NX_TEST_PLUGIN` 运行 `out/m1_metal_compute` 输出 `Metal devices: 1`、`Intel Arc 130T (NativeXe) | registryID 0x7d51 | lowPower 0 | headless 0`、`m1_device: PASS`、`m1_metal_compute: PASS`（`0 of 1024 wrong`）。注意 `xegfx-arm.sh` 未安装到 `/usr/local/bin`，需用完整路径。
- **待验证**：WindowServer 沙盒下 `'XGDR'` 转发通路（M2）。

## 10. 上屏（WindowServer）实测记录（2026-12-22）

在装好最新插件、`arm-gpu.sh --no-ws` 武装加速器后重启 WindowServer，三次尝试的崩溃点依次前移：

| 尝试 | 崩溃点 | 结论 |
|---|---|---|
| 1 | `QuartzCore CA::OGL::MetalContext::create_fragment_shader` abort（日志 `Metal failed to specialize fragment function`） | QuartzCore 用 `MTLFunctionDescriptor` 做函数特化，必须实现 `newFunctionWithDescriptor:error:` |
| 1（guard 生效后） | `CoreDisplay_CreateDisplayForCGXDisplayDevice` 断言 | 加速器已 armed 但白名单拒绝 WindowServer 时，CoreDisplay 直接断言——不能把“拒绝”当作安全回退 |
| 2 | `SkyLight layer_blit_byte_ARGB8_RGB8` SIGSEGV（软件合成路径） | 同上，仍是设备被拒状态下的回退崩溃 |
| 3 | `CoreDisplay::DisplaySurface::GetMTLTexture` 抛 ObjC 异常（`SurfaceColorFill` → `GetNextSurface`） | GPUPass 管线与两个函数常量已通过，剩下的是显示 surface 取 MTLTexture 这一步 |

其它实测结论：

- **函数常量**：`MTLFunctionConstantValues` 的内容只能靠私有 `newIndexedConstantArray` / `newNamedConstantArray` 取
  （元素类分别是 `MTLIndexedConstantValue` / `MTLNamedConstantValue`，ivar 为 `_index`/`_name`、`_dataType`、`_data`）。
  命名常量要用 AIR 的 `!air.function_constants` 里的 `user_name` 建索引映射。
- **QuartzCore 着色器覆盖面**：`QuartzCore.framework/Resources/default.metallib` 有 180 个入口点；补齐
  `txf`/`txs`、256 号纹理槽（QuartzCore 用到 192/194）、`load_ssbo` 与 compute 指针表后，150 个可编成 Xe 机器码；
  剩下 16 个是 imageblock 内核（AIR lowering 需要 bindless），14 个在 brw 编译期 `__builtin_trap`。
- **崩溃循环会引发内核 panic**：连续崩溃后出现 `pmap_recycle_page` 内核 panic（`Retired/Kernel-*.panic`）。
  最初用 `org.nativexe.onscreenwatch`（LaunchDaemon）在**首次**崩溃时 disarm + `kmutil unload -b org.watchthelight.XeGfxAccel`；
  2026-12-23 证实 `kmutil unload` 在 NMXAccel 正被 WindowServer 使用时会导致内核死锁
  （`NMXAccel::terminate(kIOServiceSynchronous): THREAD_TIMED_OUT`），脚本已改为只把白名单写成 `-WindowServer`
  （不再 `kmutil unload` / 改 sysctl），见 §13。
- **诊断手段**：`nx_fail`、函数常量/编译错误和 IOSurface 导入失败写 os_log（前缀 `NativeXe:`）。
  `NXProtocolStub.mm` 的 catch-all stub 在安装成功时按类和选择器记录一次。
  `log show --predicate 'eventMessage CONTAINS "NativeXe"'` 可看到这些诊断。

详见 [m3-handoff.md](m3-handoff.md)。

## 11. M3 离屏：linear mip 布局与 LOD 采样（2026-12-22）

**ISL linear 2D mip 布局**（Arc 130T / gfx 12.70，`isl_surf_init_s` + `ISL_TILING_LINEAR_BIT`）：
- 所有 mip 级共用同一个 `row_pitch_B`，它覆盖对齐后的整条 mip 链宽度；`init.row_pitch_B` 一旦传入 ISL 就按它排版，
  所以 Metal 侧必须用**同一份** ISL 布局（`nx_cmd_texture_layout()`），不能按 level 0 的 `align64(w*bpp)` 算。
- 实测 8×8 BGRA8 4 级：`row_pitch=256`、`size_B=4096`，各级偏移 `L0=0`、`L1=2048`（x=0,y=8）、
  `L2=2176`（x=32,y=8）、`L3=3200`（x=32,y=12）；64×64 BGRA8 7 级：`row_pitch=256`、
  `L1=16384`、`L2=16512`（x=32）、`L3=20608`、`L4=22656`、`L5=23680`、`L6=24704`。
  即 L0 在 (0,0)，L1 在 L0 下方（y 按 `image_align_el.h=4` 对齐），L2 起在 x=32 处向下堆叠。
- `isl_surf_fill_state_s` 对采样 surface 写 `MIPCountLOD = view.levels - 1`、`SurfaceMinLOD = view.base_level`、
  `MipTailStartLOD = surf.miptail_start_level`（linear 无 miptail，等于 levels）；RT 把 `MIPCountLOD` 当渲染 LOD，
  所以渲染目标视图固定 `view.levels = 1, base_level = 0`，底层 `isl_surf` 仍用完整级数（否则行距对不上）。
- sampler state 的 `MipModeFilter` / `MinLOD` / `MaxLOD` / `TextureLODBias` 对应 Metal 的
  mipFilter / lodMinClamp / lodMaxClamp / lodBias，`LODPreClampMode = CLAMP_MODE_OGL`。

**真机验证（`m3_mipmap`，连续 3 次 PASS）**：
- `sample(s, uv, level(n))` 走 `nir_texop_txl`，四级 solid 颜色逐级采样正确；
- `lodMinClamp = lodMaxClamp = 0.5` + `mipFilter = linear` 的三线性混合得到 R≈G≈128（红/绿各 50%），
  `lodMinClamp = lodMaxClamp = 2` 精确取到 level 2；
- `mipFilter = NotMipmapped`（`MIPFILTER_NONE`）时采样只取 level 0；
- `get_num_mip_levels()` 走 `nir_texop_query_levels`，不占 sampler 槽，返回级数正确；
- CPU box filter `(a+b+c+d+2)>>2` 生成的 `generateMipmapsForTexture:` 结果与预期逐字节一致（8×8 四象限 → 1×1 为 `0xff808080`）。

## 12. M3 异步提交与后端锁（2026-12-22）

- 设计：`NXDevice` 持设备级串行 GCD 队列 `_execQueue`；`commit` 在锁内把状态置为 `Committed` 后 `dispatch_async`
  到该队列并立即返回；队列 block 执行 `nx_run`：`Scheduled`（取走并调用 scheduled handlers）→ 依次执行所有 encoder
  （每个 encoder 内部仍同步提交并 `GEM_WAIT`）→ 写 `Completed`/`Error`（取走 completed handlers）→ 锁外调用 completed handlers
  → `broadcast` 唤醒等待者。先调用 handler 再唤醒 `waitUntilCompleted`，保证等待返回时完成回调已执行
  （`m3_fence_multiencoder` 依赖此顺序）。
- 状态与 `error` 由 `NSCondition` 保护；`enqueue` 置 `Enqueued`；`addScheduledHandler:` 在状态 ≥ `Scheduled` 时立即调用，
  `addCompletedHandler:` 在 `Completed`/`Error` 时立即调用；`blitCommandEncoder` 在已 `commit` 后返回 nil。
- 后端 `xnu-i915` 的 `nx_device` 加递归 `pthread_mutex_t`，`nx_bo_alloc` / `nx_bo_import_host` / `nx_bo_free` / `nx_bo_map`
  与 `nx_submit_exec`（含 `GEM_WAIT`）全部加锁；递归锁允许 `nx_submit_exec` 内部再次进入 `nx_bo_map`，VA 池分配在并发提交下安全。
- 真机验证（`m3_async_submit`，连续 3 次 PASS）：completed handler 在信号量上阻塞 2 s 时 `commit` 立即返回
  （同步实现会超时失败）；scheduled handler 看到 `Scheduled`、completed handler 看到 `Completed`；
  两个未等待的 command buffer 依次执行（结果 0→1→2→3）；`enqueue` 状态为 `Enqueued`、完成后补加的 completed handler 立即被调用；
  空 compute encoder 使 command buffer 进入 `Error` 且 error 非空、completed handler 仍被调用、后续 command buffer 正常完成。
- 全量回归（同批）：`m3_tex_draw`、`m3_blit_constants`、`m3_indexed_blend`、`m3_depth_stencil`、`m3_texture_sampler`、
  `m3_fence_multiencoder`、`m3_onscreen_compat`、`m3_mipmap`、`m2_clear`、`m2_triangle`、`m1_metal_compute` 全部 PASS。
- 限制：GPU 侧仍是一次 `nx_submit_exec` + `GEM_WAIT`（设备级串行队列保证顺序），`MTLEvent` / `MTLSharedEvent`
  与真正的异步 GPU fence 尚未实现；`commit` 后写 IOSurface 的结果需 `waitUntilCompleted` 后才可见。

## 13. M3 上屏重试：GetMTLTexture 通过，commitAndWaitUntilSubmitted 挂死（2026-12-23）

**IOSurface 导入（GetMTLTexture）已通过**：
- WindowServer 的显示 surface 为 2880×1800 BGRA8（`IOSurfaceAllocSize=20828160`，`bpr=11520`），
  `GEM_USERPTR` 只应 pin 平面实际需要的 `bpr * surfaceHeight`（20736000，页对齐后 20738048），不能用
  `IOSurfaceGetAllocSize`（多出的尾部 padding 会让 `mincore` 越界失败）。
- 2026-12-23 00:15 干净重试日志：`WindowServer[4278] NativeXe: texture import iosurface 2880x1800 bpr=11520
  alloc=20828160 va=0x400000`，`GetMTLTexture` 成功；22:39 的 `GetMTLTexture` 异常不再出现。

**新阻塞点：CoreDisplay `SurfaceColorFill` 调用私有 SPI `commitAndWaitUntilSubmitted`**：
- `CoreDisplay::MetalDevice::SurfaceColorFill` 在 `endEncoding` 后调用 `[cb commitAndWaitUntilSubmitted]`
  （返回 BOOL）；若返回 NO 才调用 `[cb waitUntilScheduled]`。
- `NXCommandBuffer` 未实现 `commitAndWaitUntilSubmitted`，被 `NXProtocolStub.mm` 的 catch-all stub 兜底成
  返回 0 的 no-op（未 commit）；随后 `waitUntilScheduled` 等待一个永远不会 commit 的命令缓冲，WindowServer
  主线程永久阻塞。
- Stackshot/spin 证据（`WindowServer_2026-12-23-001707_xiakes-MacBook-Pro.userspace_watchdog_timeout.spin`）：
  `ws_main_thread` 12 个采样全在 `CoreDisplay + 937287`（`SurfaceColorFill`）→ `NXMTLDriver + 43978`
  （符号化 `-[NXCommandBuffer waitUntilScheduled] + 74`）→ `libsystem_kernel.dylib + 14098`（`__psynch_cvwait`）；
  watchdog 40 s 后杀 WindowServer（`WindowServer-2026-12-23-001617.ips`、`001707.ips`），随后 4669/5052 重复同样挂死。
- 已独立核对系统二进制的调用顺序和挂死栈的命令缓冲等待位置。修复后的 `commitAndWaitUntilSubmitted`
  先 commit 再等执行结束，确保成功返回时 IOSurface 可以交接；`nx_run` 进入 `Scheduled` 时立即广播。
  `m3_submit_state` 在旧插件复现漏唤醒，在新构建通过。上屏待复测，详见 [M3 交接](m3-handoff.md)。

**看护脚本导致的第一次卡死（00:01）**：
- 旧 `onscreen-watch.sh` 在主动重启 WindowServer 时误判崩溃并执行 `kmutil unload -b org.watchthelight.XeGfxAccel`；
  NMXAccel 正被使用，内核日志 `NMXAccel[0x100000c02]::terminate(kIOServiceSynchronous): THREAD_TIMED_OUT.
  Attempting to auto-resolve your deadlock. PLEASE FIX!`，系统卡死。
- NMXAccel 拆除期间 `GEM_USERPTR(20738048)` 返回 EIO（`nx_bo_import_host: GEM_USERPTR(20738048): Input/output error`），
  CoreDisplay 创建纹理失败并抛异常（`WindowServer-2026-12-23-000124.ips`）；这是拆除竞态，不是 IOSurface 导入本身的问题。
- 已修脚本：去掉 `kmutil unload` 与 sysctl disarm。非预期 PID 变化或连续三次查不到 PID 时写 allow-list
  `-WindowServer`；`NX_WATCH_EXPECT_RESTART=1` 跳过第一次 PID 变化。连续缺失和恢复由模拟 PID 序列验证。

## 14. M3 离屏修复：URB 容量、顶点输入槽与 m3_quartzcore（2026-12-23 晚）

- **URB 容量必须用 GuC HWCONFIG 的实际值**：`backend/xnu-i915` 的 `nx_device_urb_size_kb()` 查
  `DRM_I915_QUERY_HWCONFIG_BLOB` 的 key 68（Mesa `INTEL_HWCONFIG_URB_SIZE_PER_SLICE_IN_KB`），
  本机 `0x7D51` 报告 **480 KiB**，而 Mesa 静态 devinfo 的 `urb.size` 默认是 768 KiB。
  Xe-LPG（`verx10 == 125`）的 `get_l3_list()` 返回 `empty_l3_list`，`dev.l3 == NULL`，
  `intel_get_urb_config()` 回退到 `devinfo->urb.size`；`nx_cmd_draw_3d` 把 `urb_devinfo.urb.size = state->urb_size_kb`
  传入即可让 `3DSTATE_URB_ALLOC_VS`（`VSNumberofURBEntries`/起始地址）与硬件一致。
  此前 1/2 行 URB 切换时配置超容量，`m3_quartzcore` 的 `Xgc` 绘制会 i915 GPU HANG / `GEM_WAIT` 超时。
  修复后 `m3_urb_transition`（交替 2/6 varying）连续 4 帧 PASS。
- **VS 顶点输入槽按最终 NIR 的 `load_input.base` 排布**：Mesa `brw_nir_lower_vs_inputs()` 会把活跃输入压缩为连续槽，
  `3DSTATE_VERTEX_ELEMENTS` 的第 i 个元素必须对应 `base == i` 的 Metal attribute。`prog_data.inputs_read`
  可能残留被 DCE 掉的输入位（例：loc 2 未用、loc 0/1/3 活跃时按 4 个槽排元素，使 loc 3 颜色落到槽 3，
  而着色器读 `base=2` 得到全 0）。`nx_vs_meta` 增加 `input_metal_index[16]`，从最终 NIR 的 `load_input`
  （`location - VERT_ATTRIB_GENERIC0`）提取；`NXDevice` 与 `NXRender` 按其映射 `_vertexAttributes` 与
  `nx_cmd_draw_3d.attributes`。修复后 `m3_quartzcore` 中心绿色正确（`0xff00ff00`）。
- **m3_quartzcore “红背景缺失”是测试配置问题，不是驱动差异**：用 QuartzCore 自己的 CPU 参考
  `[root renderInContext:ctx]` 渲染同一图层树（`opaque=YES` + `setNeedsDisplay` + `CGColorCreateGenericRGB`），
  得到 `corner=ff000000 center=ff00f900`，与驱动输出逐位一致；`opaque=NO` 时两边都是
  `corner=ffff2600 center=ff00f900`。原因：`opaque=YES` 且没有自定义绘制时 CA 会创建空的 backing store
  并跳过 backgroundColor 填充；GenericRGB 颜色经 CA 色彩空间转换后也不是精确的 `0xffff0000`/`0xff00ff00`。
  测试改用 sRGB 颜色（`kCGColorSpaceSRGB`）并去掉 `root.opaque = YES` 后，驱动输出
  `corner=0xffff0000 center=0xff00ff00`，连续 3 次 PASS。
- **`NXCommandBuffer` 附带修复**：`renderCommandEncoderWithDescriptor:label:` 原来显式返回 `nil`，
  `computeCommandEncoder` / `blitCommandEncoder` 补 `_encoders` 惰性初始化，compute encoder 检查已提交状态。
- **警告：不要用 GEM_USERPTR 实现 `newBufferWithBytesNoCopy` 的零拷贝**。把
  `newBufferWithBytesNoCopy` 改成 `nx_bo_import_host`（pin 调用方页）后，多次运行 `m3_quartzcore` 后系统出现
  `panic: pmap_recycle_page: page ... is referenced @pmap.c:1511`（panic 线程在 WindowServer 的 `munmap`，
  而看护日志确认 WindowServer `mapped=0`，从未加载 NXMTLDriver）。已回退为拷贝实现；在验证 XNU i915 shim 的
  userptr 释放路径之前不要启用。

## 15. M3 上屏花屏根因与 fix20 实测（2026-12-24 晚）

- **8×8 均匀色块花屏根因**：QuartzCore 内容层着色器 `fixed_frag_lpf_cpf` 使用非透视插值
  （`INTERP_MODE_NOPERSPECTIVE`，`3DSTATE_WM.BarycentricInterpolationMode = 0x8`）。对照 Mesa 26.2.5
  `src/intel/vulkan/genX_gfx_state.c:1614` 与 `src/intel/compiler/brw/brw_from_nir.cpp:1994`，
  启用线性插值时硬件要求 **`3DSTATE_CLIP.NonPerspectiveBarycentricEnable = true`**，而
  `native/xe-cmd/src/nx_state_render.cpp` 漏设了该位。
  独立对照测试（透视 vs 非透视、有无纹理、有无 `txb`）证实：透视插值 `A_persp_tex` 四象限完全正确，
  而非透视插值（哪怕无纹理仅输出 UV）全部碎成 8×8 均匀色块。
- **修复**：`nx_ps_meta` 增加 `uses_nonperspective_interp_modes`（`nx_compile.h` / `nx_compile.cpp` 透传
  `prog_data.uses_nonperspective_interp_modes`），`nx_state_render.cpp` 在 `3DSTATE_CLIP` 置
  `clip.NonPerspectiveBarycentricEnable = d->pipe.ps.uses_nonperspective_interp_modes != 0 || (d->pipe.ps.barycentric_interp_modes & 0x38u) != 0`。
- **离屏验证（`out/m3-fix20`）**：`CARenderer` 渲染带 1px 棋盘 + 8px 网格 + 渐变的 `CGImage` `layer.contents`
  （相对原始 pattern 垂直翻转逐像素比对，`block8_unif` 全部由 93–99% 降为 `0.0%`）：
  `64×64` `0/4096`、`256×256`（自有/子层/IOSurface）均 `0/65536`、`1024×1024` `0/1048576`、
  `2880×1800`（自有/IOSurface）均 `0/5184000`。M3 套件 11/12 PASS（`m3_tex_draw` 旧用例仍按
  `bytesPerImage < bpr*h` 断言失败，与 `NXTexture.mm` 放宽 2D `bytesPerImage` 校验的既有改动冲突）。
- **真机上屏验证（`m3-fix20`）**：WindowServer（`pid=10633`）加载 `NXMTLDriver`，`agdc=1 stage=7 fb=1`、
  `vbl_hit=488 vbl_miss=0`、`flips=0`、无 `NativeXe` 报错；用户确认**加速正常启动、液态玻璃正常、无 8×8 花屏色块**。
  `capture-panel.sh` 抓取 `panel.GFczDh` 为 `identical`（384×384 `distinct=789`）。
- **当前剩余阻塞**：
  - **性能差**：实测帧率仅 **~1–3 fps**，WindowServer 占用 **98.2% CPU**（RSS 784 MB）。原因：每笔 draw / compute dispatch
    独立分配释放 `batch`/`state` BO、全量重发 3D 状态并同步 `GEM_WAIT`（后端在 `GEM_WAIT` 期间持设备锁），加上拷贝上屏
    （`flips=0`）与 `texture import iosurface` 高频 `os_log`（~32 条/10s）。
  - **长跑 panic（未解）**：fix19 武装运行约 39.6 分钟后在 `IOSurfaceRootUserClient::release_surface` 触发
    `pmap_recycle_page: page 0x180016000 is referenced @pmap.c:1511`（`Kernel-2026-12-24-092302.panic`）。
    本机缺失 `~/src/xe-src` 无法重编 `XeGfx.kext`；读源码发现 `shim/src/fbsd/xg_vm.c` 的
    `vm_fault_quick_hold_pages()` 在新旧 hold 重叠哪怕 1 页时，仅增加旧 `XG_RUN_USER.ref_count` 而不转移 hold 归属，
    会导致旧 `IOMemoryDescriptor` 在其余页退出 `xg_vm_runs` 后仍锁死整段物理页（待恢复 `xe-src` 或对比 `i915_gem_userptr.c` 证实）。
  - **潜在越界（待修）**：`native/metal/src/NXCommandBuffer.mm` 的 `!bin.uses_buffer_table` 分支循环 `i = 0..7`，
    若 `_hasBytes[4..7]` 置位会越界写 `cs.inline_data[8]`。

## 16. M3 性能优化与当前桌面现状（m3-fix31 → m3-fix35，2026-12-25）

截至 2026-12-25 01:02，开发阶段暂停于 `m3-fix35`（已安装并运行于真机 `8086:7D51` / macOS 26.7.3，`debug.xegfx_stage=7`、`debug.nvaccelfb=1`、`debug.nvaccel_iop_zcflip=1`、`debug.nvaccel_surface_gpu_on=1`）。

### 16.1 关键实验与演进（已验证）

1. **锁屏梯形/竖线伪影回归与修复（`m3-fix31` → `m3-fix33`）**：
   - `m3-fix31` 将 `3DSTATE_URB_ALLOC_*` 移入 `if (!skip_ps)`，但 `urb.size[MESA_SHADER_VERTEX]` 随 draw 变化（`d->pipe.vs.urb_entry_size`），导致批内切换 VS 时 URB 分配错乱出现梯形/竖线伪影。
   - `m3-fix33` 将 `3DSTATE_URB_ALLOC_*` 移回 `if (!skip_ps)` 之外（保留常量的 `L3ALLOC` 在内），真机确认伪影消失。
   - 后续若要再次跳过重复发射，必须仅在 `d->pipe.vs.urb_entry_size` 与上一笔 draw 一致时跳过。
2. **通用 64 项 IOSurface 缓存引发 2 分钟内核 panic（`m3-fix32` → `m3-fix33`）**：
   - `m3-fix32` 引入 64 项 / 512 MiB 通用 `NXSurfaceBO` LRU 缓存，将客户端临时 `IOSurface` 经 `GEM_USERPTR` 长期 pin 住。因 XNU 缺失 `mmu_notifier`（`shim/include/linux/mmu_notifier.h`），运行约 2 分钟即触发 `pmap_recycle_page: page 0x180014000 is referenced @pmap.c:1511`（`/Library/Logs/DiagnosticReports/Kernel-2026-12-25-000110.panic`，栈在 `WindowServer` `vm_map_copy_adjust_to_target`）。
   - `m3-fix33` 移除该通用缓存后，未再在 2 分钟内复现该 panic。
3. **锁拆分 + `'XGDR'` `wsmark` + `exec_us`/`wait_us` 拆解（`m3-fix34`）**：
   - 已安装的 `XeGfxAccel.kext`（`0.9`，比仓库 `kexts/XeGfxAccel/` 更新）已内置 `'XGDR'` selector `1`（`nvSurfMark(uint32_t sid, bool pending)`，受 `debug.nvaccel_surface_gpu_on != 0` 与 `proc_selfname == "WindowServer"` 门控）及 selector `13`（`nvSurfMarkSeq`）。
   - 窄化 `backend/xnu-i915` 的 `d->lock` 仅保护 `next_va`、`bo->map` 与 `EXECBUFFER2` 提交，将 `GEM_CREATE` / `GEM_USERPTR` / `GEM_CLOSE` / `MUNMAP` / `GEM_WAIT` 移至锁外。
   - 接入 `nx_ws_surface_mark` 后，`debug.nvaccel_surface_gpu_on=1` 下 `batch-stat` 暴露出核心瓶颈：**每笔批处理约一半耗时（5.2–6.7 ms）卡在 `EXECBUFFER2` 内部**（`avg_us=10701–11614, exec=5169–6670, wait=4920–5518`）。
4. **`EXECBUFFER2` 基准实测（`nx_exec_bench`）与 `m3-fix35` 三项优化**：
   - 基准测量证明复用与新建 `GEM_USERPTR` 差异达 **77×**：复用 `2×20MB + 35×256KB USERPTR` 均值 `exec=171 µs`；每帧新建 `2×20MB USERPTR + 35 GEM` 为 `13,194 µs`（约 6.6 ms / 20 MB surface）；全量新建为 `18,862 µs`。
   - **优化 1（定向 RenderTarget `IOSurface` 缓存）**：仅缓存 WindowServer 的 `MTLTextureUsageRenderTarget` `IOSurface`（上限 **8 项 / 192 MiB**），绝不缓存仅 `ShaderRead` 的客户端临时窗口 surface；提供 1 秒轮询热关开关 `/Library/XeGfx/nosurfpin`。
   - **优化 2（双队列异步完成 + 3 槽 scratch ring）**：`backend` 拆分 `nx_submit_async()` / `nx_wait_handle()`；`NXDevice` 增加串行 `_waitQueue` 与 `NX_RENDER_SCRATCH_SLOTS = 3` 渲染槽，末尾纯渲染批在 `_execQueue` 提交后交由 `_waitQueue` 执行 `GEM_WAIT`、释放槽位、更新 `wsmark` 与 `Completed` 回调（遇到 blit/compute/event/快照回退前先排空 `_waitQueue`）。
   - **优化 3（`compute_average_luma` 离线修复）**：复现确认 `brw_compile_cs` 在 `nir_intrinsic_load_num_workgroups` 上触发 `SIGILL`（Mesa 26.2.5 `brw_from_nir.cpp:4609` 仅在 mesh/task 支持该 intrinsic）。已在 `nx_lower_mem_to_inline()` 降级到 `InlineData[2..4]`（强制 `uses_buffer_table=1`），并在 `nx_state_compute.cpp` 补齐 `slm_bytes` → `SharedLocalMemorySize` 与 `uses_barrier` → `NumberOfBarriers = BARRIER_SIZE_B1`（`BarrierEnable = false`）。离线真机执行 `compute_average_luma`（`default.metallib`）读回结果逐分量正确：`group0=group1=expected=(64.25, 128.50, 192.75, 256.00)`。

### 16.2 真机测量数据（`m3-fix35`，2026-12-25 00:55–01:02）

- **性能与队列统计**：
  - `m3-fix35` 刚启动时（`pid=14368`）：`batch-stat` 均值 `avg_us=4384–16974 (exec=1545–3025, wait=1441–6251)`，轻负载约 `20–25 draws / 31–35 BOs` 时 `exec` 降至 `1.5–1.9 ms`、`wait` `1.4–1.9 ms`；`rt-surf-stat: hits=449 misses=51 (89.8%) held=8 bytes=20MB`。
  - 重启后（`pid=15272`，含用户测试地图/系统信息/Dock/滚网页）：`batch-stat` 区间 `avg_us=2733–14315 (exec=1048–6985, wait=942–4958)`（启动编译期 `max_us=669001`）；01:01:01 记录一次 `r_slice=6`。
  - **RT 缓存抖动观察**：`pid=15272` 在 00:57:45–00:58:59 期间 `rt-surf-stat` 的 `misses` 从 `99` 飙升至 `4889`（`held=8 bytes=16–49MB`），随后稳定不再增长（`misses` 停留在 `4901`，`hits` 从 `1611` 升至 `5599`），说明 8 项上限在多窗口/重绘场景下会产生淘汰抖动。
  - `sysctl` 累计（01:02）：`debug.nvaccel_surface_gpu_timeouts=3`，`debug.nvaccel_iop_xe_stats: surf=5 mark_us=9445(max=201121) flip_us=6(max=7661) latch_us=4306 dt_us=33330 cache=41355/15 async=21933 drop=0 fail=0`。
- **用户真机主观体验（`m3-fix35`）**：
  - 鼠标拂过 Dock 栏流畅性有明显进步，输入法不再卡顿；
  - 滚网页和拖窗口有微小进步，但距离稳定日用 60 Hz 仍有差距。

### 16.3 当前未解决问题（暂停点，供下次接手）

1. **打开「地图」App 仍导致 WindowServer `SIGABRT`**：
   - 最新崩溃报告 `/Library/Logs/DiagnosticReports/WindowServer-2026-12-25-005538.ips`（与修复前 `003316.ips`/`003414.ips` 完全一致）：`COREANIMATION` `function=compute_average_luma`，栈顶 `CA::OGL::MetalContext::get_compute_pipeline`。
   - 统一日志显示崩溃前一刻（`00:55:37.301`）仅打印 `newFunctionWithDescriptor: class=MTLFunctionDescriptor name=compute_average_luma specialized=- constants=0`，随后**无** `NativeXe` 编译失败日志即退出。说明离线单测通过但 WindowServer 实际调用路径（可能是不同的 dispatch/pipeline 创建路径或参数条件）仍失败，下次需在 `newComputePipelineState` 与 `compute_average_luma` 调用链补诊断日志定位。
2. **拖动「系统信息」窗口存在视觉暂留**：窗口部分内容停留在旧位置（残影），具体成因尚未定位（可能与局部脏区更新、`wsmark` 同步时机、RT 缓存复用或 `zcflip` 脏区/交换缓冲有关，**未验证**）。
3. **「终端」客户端区域与「系统信息」左侧栏文字缺失**：已知未修（此前按要求暂缓），待后续参考上游 `samwu07/xegfx-thinkbook14plus-mtl` 的 `memoryBarrierWithScope:` / `textureBarrier` 快照刷新及 `bytesPerRow % 32` 线性视图对齐方案排查。
4. **帧率仍未稳定 60 Hz**：当前仍受限于 `exec_us`（未缓存的 `ShaderRead` 客户端 IOSurface 每次仍走 `GEM_USERPTR`）及 `wait_us`（GPU 执行与状态包冗余），且 `held=8` 的 RT 缓存在窗口切换时存在 miss 抖动。
5. **M3 稳定性门槛未闭环**：`m3-fix35` 尚未完成 ≥ 1 小时无 panic、无 WindowServer 崩溃连续运行验收。

## 17. `m3-fix36` 离线根因修复与优化（2026-12-25 上午）

本轮基于 `m3-fix35` 崩溃报告、系统 `QuartzCore` 反汇编、`WindowServer[15272]` 统一日志遥测及 Mesa 26.2.5 源码完成四项修复/优化（均已零警告构建至 `out/m3-fix36` 并通过选择器自检与 `m3_submit_state`，**尚未装机/重启 WindowServer 实测**）：

1. **「地图」`compute_average_luma` 崩溃根因（已反汇编实证）+ `NXCommandBuffer.mm` 泄漏/边界修复**：
   - `lldb` 反汇编系统 `QuartzCore` 的 `CA::OGL::MetalContext::get_compute_pipeline`（`0x7ff810284c6d`）确认其直接调用 2 参数 `newComputePipelineStateWithDescriptor:error:`；`NXDevice` 未实现该方法（及 `completionHandler:` 重载），落入 `_MTLDevice` 父类静默返回 `nil` 且 `*err = nil`，与 `WindowServer-2026-12-25-005538.ips`（`details=["function=compute_average_luma","(null)"]`，1.6 ms 内无编译错误日志即崩溃）完全吻合。
   - 已在 `native/metal/src/NXDevice.mm` 补齐 `newComputePipelineStateWithDescriptor:error:` 与 `newComputePipelineStateWithDescriptor:completionHandler:`。
   - 在 `native/metal/src/NXCommandBuffer.mm` 补齐两处错误路径遗漏的 `free_byte_bos()`，并为 `bos[n_bos++] = table_bo` 增加 `< 92` 边界守卫（`!bin.uses_buffer_table` 分支的 `i >= 4` `-ENOTSUP` 检查原已存在）。
2. **`IOSurfaceID` 别名与跨 encoder 屏障追踪**：
   - `native/metal/src/NXRender.mm` 的 `aliasesTarget` 原先仅比较 `IOSurfaceRef` 指针相等；`nx_render_batch` 的 `bo_was_written` / `bo_was_read` 原先仅比较 `nx_bo *`。当同一 `IOSurfaceID` 经两个不同 `nx_bo *`（如缓存的 RT 与未缓存的 `ShaderRead` 视图）别名时，会漏刷自采样快照或漏发 `nx_cmd_render_barrier`。现已在 `nx_render_batch` 增加 `bo_sid[]`，同时按 `nx_bo *` 与 `IOSurfaceID` 判定别名与 RAW/WAR 依赖。
3. **RT `IOSurface` 缓存扩容 + `3DSTATE_URB_ALLOC_*` 条件去重**：
   - 从 `WindowServer[15272]` 统一日志（`00:58:09–00:58:48`）确认 `rt-surf-stat` 出现连续 4,000 次 0% 命中 miss（`hits` 卡死在 `1383`、`misses` 从 `617` 升至 `4617`），而缓存占用仅 `16–36 MB`（远低于 `192 MiB` 上限），瓶颈是 **8 项数量上限**。已在 `native/metal/src/NXTexture.mm` 将数量上限从 `8` 扩至 `32`，保持 `192 MiB` 字节上限、仅缓存 `MTLTextureUsageRenderTarget`（不缓存客户端临时 `ShaderRead` surface）及 `/Library/XeGfx/nosurfpin` 热关不变。
   - 在 `native/xe-cmd/include/nx_cmd.h`、`native/xe-cmd/src/nx_state_render.cpp` 与 `NXRender.mm` 新增 `NX_CMD_DRAW_SKIP_URB_ALLOC`，仅在批内 `VS urb_entry_size` 与上一笔一致时跳过重复发射 `3DSTATE_URB_ALLOC_*`（`intel_get_urb_config` 仅依赖设备 `urb.size` 与 `vs.urb_entry_size`），避免重现 `m3-fix31` 的梯形/竖线伪影。
4. **`memoryBarrierWithScope:` 实现与线性纹理视图对齐放宽**：
   - `WindowServer[15272]` 统一日志（`00:55:52.180`）实证 `-[NXRenderCommandEncoder memoryBarrierWithScope:afterStages:beforeStages:]` 此前落入 `NXProtocolStub` no-op；已在 `NXRender.mm` 实现 `memoryBarrierWithScope:afterStages:beforeStages:`、`memoryBarrierWithResources:count:afterStages:beforeStages:` 与 `textureBarrier`（通过 `_pendingBarrier` 在下一笔 draw 前保证刷新/屏障生效）。
   - 对照 Mesa 26.2.5 `src/intel/isl/isl.c`（2877–2903 行）确认非 display 线性表面只需按元素大小对齐（采样纹理为 1B），已在 `NXTexture.mm` 将 `newLinearTextureWithDescriptor:` 的 `bytesPerRow` 校验从 `% 64` 放宽至 `% 32`（仍由 `isl_surf_init_s` 做最终硬件校验）。

**验证**：`out/m3-fix36` 零警告构建通过；5 个新增选择器均确认为类自身实现（`own=1`）；`m3_submit_state: PASS`。真机 GPU 回归与 WindowServer 上屏复测待用户确认后执行。

## 18. `m3-fix36` → `m3-fix39` 真机验证、打点数据与死锁记录（2026-12-25 上午）

1. **`m3-fix36` 真机结果（`WindowServer[5359]`）**：
   - 12/12 M3 离屏回归全 PASS；`compute_average_luma` descriptor 管线创建真机 PASS（`maxThreads=112 simd=16 slm=0`）。
   - 打开「地图」**不再崩溃**，拖动「系统信息」视觉暂留**基本消失**。
   - `rt-surf-stat` 命中率由 `23–48%` 升至 **`99.6%`**（`hits=8966 misses=34 held=32 bytes=183MB`）。
   - 会话唯一错误（506 次）为 `missing compute texture at index 0`，伴随 `protocol stub installed: -[NXTexture newTextureViewWithPixelFormat:textureType:levels:slices:]`；`QuartzCore` 反汇编确认 `calculate_average_luma` 正是用该 selector 创建纹理视图后绑定到 `setTexture:atIndex:0`。
   - 终端与系统信息左侧栏文字仍未恢复（`tex-stat` 见 `1400x760 fmt=1` `A8Unorm` 纹理，待后续专项排查）。
2. **`m3-fix37` 真机结果（`WindowServer[9515]`）**：
   - 在 `NXMetal.h` / `NXTexture.mm` 实现零拷贝 `newTextureViewWithPixelFormat:` 与 `newTextureViewWithPixelFormat:textureType:levels:slices:`（同 bpp 格式重解释 + 线性单级 mip 视图）。
   - 506 次 `missing compute texture` 与 `newTextureView` stub **全部归零**；0 条 `NativeXe: error:`；`rt-surf-stat` 命中率 `97.1–98.6%`。
   - 用户确认**地图与 Dock 背景恢复正常**（地图瓦片受网络服务器限制未下载，暂不排查）；但开启后仍较卡。
3. **`m3-fix38` 分项打点实测（`WindowServer[12283]`）**：
   - 轻负载（`d=3.4 bo=14.8`）：`avg=1669(enc=58 exec=1410 q=45 wait=200)`、`urb=57%`、`upF=1.0(1.3MB)`、`upC=1.5(30.0MB)`
   - 常规（`d=20.9 bo=32.2`）：`avg=3352(enc=124 exec=970 q=1431 wait=918)`、`urb=84%`、`upF=0.8(6.9MB)`、`upC=2.3(39.6MB)`
   - 重负载（`d=28.3 bo=43.3`）：`avg=10605(enc=227 exec=3524 q=2884 wait=4167)`、`urb=73%`、`upF=1.4(19.6MB)`、`upC=2.0(39.5MB)`
   - 重负载（`d=24.0 bo=38.5`）：`avg=10908(enc=202 exec=3603 q=2864 wait=4370)`、`urb=65%`、`upF=1.5(21.0MB)`、`upC=2.0(39.6MB)`
   - 结论：**`enc`（CPU 编码 + ISL）仅占 2–4%**，`urb` 去重命中 57–88%；真正的大头是 **`exec`（`upF` 未缓存 `ShaderRead` `GEM_USERPTR`，1.3–21 MB 耗 1.4–3.6 ms）** 与 **`wait`（GPU 执行 0.9–4.4 ms，连带 `q` 排队 1.4–4.4 ms）**。
4. **`m3-fix39` 崩溃/死锁根因与 `m3-fix40` 修复**：
   - `m3-fix39`（只读 `ShaderRead` 客户端 `IOSurface` 走 `GEM_CREATE` WC `shmem` staging + `IOSurfaceGetSeed` 脏检查）连续两次在重启 `WindowServer` 后秒级冻结（`Kernel-2026-12-25-101717.panic`、`Retired/Kernel-2026-12-25-103117.panic`）。
   - 第二次复测抓到了 `WindowServer-2026-12-25-102457.ips`：**根因并非内核死锁或 `shmem` 机制，而是 `NXTexture.mm` 的 `-O2` ARC 递归 `os_unfair_lock` bug**（`_os_unfair_lock_recursive_abort`：`-[NXSurfaceBO dealloc]` ← `-[NXTexture initWithDevice:descriptor:iosurface:plane:]`）。当 `seed` 变化时在持有 `_shmSurfCacheLock` 的情况下执行 `[cache removeObjectAtIndex:i]`，`e` 后续不再使用导致 ARC 在锁内提前释放触发 `dealloc` 重入同一把锁，`WindowServer` 异常死亡后才引发二次 `mp_kdp_enter()` 整机冻结。
   - 已回退系统 bundle 至 `m3-fix38`（`76fa2485...`，备份 `backup-m1-plugin-20261225-102329`）。
   - 已在 **`m3-fix40`** 用 `(__bridge_retained CFTypeRef)` 在锁内手动持引用、**锁外 `CFRelease`** 修复该递归锁（并加固 `_shmSurfCache` / `_rtSurfCache` 移至队首和淘汰路径），`out/m3-fix40` 零警告构建通过。

## 19. `m3-fix40` → `m3-fix46` 性能调优、画面回归与回退记录（2026-12-25 午）

1. **`m3-fix40` → `m3-fix42`（`shm` staging 优化与无效剪包回退）**：
   - `m3-fix40` 修复递归锁后实机跑出 `shm-stat`，但暴露出大客户端 `IOSurface`（如 `2880×1580` `17.4 MB`）CPU 读取仅 `1.0–2.1 GB/s`（`avg_cp=17.1 ms`，`recopy=2944/2946`），阻塞 `WindowServer` 主线程。
   - `m3-fix41` 加入 SSE2 `movntdq`（`nx_stream_copy_wc()`）、拆分 `shm-stat`（`lock/cp/ul`）、`>= 4 ms` 两次即触发 `shm-bypass` 回退 `USERPTR` 并修正 `upC` 计数。实测 `d=24.0` 时 `upF=0.5 (8.7 MB)`。
   - `m3-fix42` 尝试跳过 `if (!skip_ps)` 常量包与 per-draw `VFCacheInvalidationEnable`，离线 12 项全过但实机锁屏/Finder 出现黑块且无帧率收益，已完全回退；保留的 `< 4 MiB` `wantShmStage` 截断后来发现把几乎所有 2x Retina 窗口挡出缓存，导致 `upF` 涨回 `1.5 (21.0 MB)`。
2. **`m3-fix43` → `m3-fix45`（`copyPs` 定位、回退与 `shm` 策略修复）**：
   - `m3-fix43` 补齐硬件纹理 `swizzle`（`has_swizzle`/`swizzle[4]`）与 `wait-top:` 打点，发现重负载每批执行 `cp=8.0–22.7` 次全屏 `2880×1800` `copyPs` 拷贝；确认 `A8Unorm`、自定义 `swizzle`（0 次）、`replaceRegion dropped:`（0 次）均非终端/系统信息文字缺失根因。
   - `m3-fix44` 实现单槽增量 dirty-rect `copyPs`，将 `wait-top` `avg_wait` 从 `7174 µs` 降至 `5747 µs`（-20%）、轻负载 `wait` 降 58%、拷贝面积减半（`41.4 → 19.7 Mpix`），但用户报告上半屏出现 Antigravity 窗口水平截断残影，且访达左上角高光闪烁与锁屏回车背景加深仍存在。
   - **`m3-fix45`（当前装机与 `HEAD` 基线，12/12 离屏 PASS，实机稳定运行 34 分钟 0 panic）**：
     - 回退 `m3-fix43` 多级 mip GPU `copyPs` 与 `m3-fix44` 局部 dirty-rect `copyPs`（仅保留单级 RT 整幅 GPU `copyPs`）；
     - `wantShmStage` 上限放宽至 `< 24 MiB`，改为首次 `miss` 记 1（保留静止窗口走 `seed skip`）、`recopy >= 4 ms` 1 次即旁路到 `USERPTR`。
     - 实机 `WindowServer[22759]`：`upF` 从 `1.5 (21.0 MB)` 回落至 `0.5 (8.7 MB)`、`exec=2.7–3.2 ms`、`rt-surf-stat` 命中率 `99.6%`（`held=20 bytes=141MB`）、`drop=0 fail=0`、0 条 `NativeXe: error:`。
     - 实测发现上述三个画面问题（视觉暂留、访达左上角高光闪烁、锁屏回车背景加深）在 `m3-fix45` 上**依然存在**，说明真凶不在这两项 `copyPs` 改动中；另发现 Electron 轮转 > 25 个 `17.4 MB` surface 会顶出 `_shmSlowSids[16]` 环形表。
3. **`m3-fix46`（实验性改动 → 实机冻结 → 已完整回退）**：
   - 改动内容：① 将 `nx_cmd_render_barrier` / 批内尾部 `PIPE_CONTROL` 改为 2 步 End-of-Pipe（`CS_STALL | RT | Depth | DepthStall | HDC | Untyped | TileCache | DC | PostSync=WriteImmediateData` 写 `state_bo + 0x1A00`，`bo_writable[0]=1`，再单独发 `TextureCacheInvalidation`）；② 在 `NXCommandBuffer.mm` 将 `Scheduled` 广播延后至 `nx_executeEncoders` 之后；③ `_shmSlowSids` 扩至 64 槽。
   - 离线 12/12 M3 测试全 PASS，但装机重启 `WindowServer[29128]`（`starts=8`, `enableAccelerator call #19`, `uptime≈2h06m`）约 12 秒后（`12:37:15.868`）全机硬冻结，重启后生成 `Retired/Kernel-2026-12-25-125113.panic`（`mp_kdp_enter() NMI pending on cpus: 0 1`，与 `101717`/`103117` 同款签名）。
   - **处置**：已将系统 `/Library/GPUBundles/NXMTLDriver.bundle` 与仓库源码一并回退至 `m3-fix45`（`ff9424d2640b7a9143162f7524877d194d617a2936d4aafd7df96b32a2086604`，备份 `/Library/XeGfx/backup-m1-plugin-20261225-123657`）。后续若再测试 2 步 `PIPE_CONTROL`，须拆开单变量并在干净重启（`starts=1`）下验证，避免在 `state_bo` 上置 `bo_writable` 或同时改动 `Scheduled` 时机。
4. **内核与只读边界确认**：
   - 本机无匹配 `XeGfx 0.0.48` / `XeGfxIntelFB 0.10.4` / `XeGfxAccel 0.9` 的内核源码树（`/Library/Developer/KDKs/` 为空）；鼠标指针切换破碎源于 `XeGfxIntelFB` 单缓冲 `fCurKva` 原地覆盖，暂不在 `native/` 范围内。

## 20. 热关二分、`m3-fix47` → `m3-fix49` 三个桌面 bug 彻底修复与 `WeTypeSettings` 定位（2026-12-25 午后）

1. **评估外部分析并实证 macOS 26.7.3 现状**：
   - `CASetDebugOption` / `CAGetDebugOptionEnvVariableName` 存在，`CA_FORCE_TRIPLE_BUFFERED_LATENCY` 索引为 `191`；`CAWindowServerDisplay` 的 `beginExternalUpdate:usingSoftwareRenderer:` 与 `finishExternalUpdate:withFlags:debugInfo:` 存在。
   - `Private` 离屏颜色 RT 默认开 Tile4 已在 `NXTexture.mm` 默认开启（`s_tile4=true`）；`_snapshotCache` 匹配键仅 `(fmt, w, h, levels)` 且 `levels==1` 统一建为 Tile4，并未发生“linear/Tile4 互相踢出”。
   - `batch-stat` 中的 `q_us` 实测证实为串行 `_waitQueue` 等待上一批 `GEM_WAIT` 的阻塞时间：`wsmark=1` 时 `q=2807 + wait=4331 = 7138 µs`，`wsmark=0` 时 `q=49 + wait=7799 = 7848 µs`。
2. **热关二分结果（干净开机 `WindowServer[3045]`, `starts=1`, `m3-fix45`）**：
   - 依次热关 `noshmseed` → `noshmstage` → `nosurfpin` → `debug.nvaccel_surface_gpu_on=0`；
   - 访达左上角白色 Liquid Glass 高光闪烁在 `noshmseed`、`noshmstage` 下依然存在（视频抽帧确认左侧竖线逐帧断裂/消失/出现），`nosurfpin` 下闪烁边框更长；
   - 在 `noshmseed=1` + `noshmstage=1` + `wsmark=0` 全关时，最小化 Antigravity 仍出现严重锯齿阶梯状视觉暂留（排除 `shm` 与 `wsmark`）；
   - 锁屏回车瞬间背景加深在 `noshmseed`/`noshmstage` 下暂时未现，但随后在 `m3-fix47` + `noshmstage=1` 下复现。
3. **`m3-fix47`（单变量拆分 `PIPE_CONTROL` Flush/Invalidate）**：
   - 仅修改 `native/xe-cmd/src/nx_state_render.cpp` 的 `nx_pipe_control()`：当同时含 Flush 与 Invalidate 位时，拆为两条 `PIPE_CONTROL`（`CS_STALL` + Flush + `DCFlushEnable` + `TileCacheFlushEnable` → 单独 Invalidate），不改 `PostSync` / `DepthStallEnable` / `state_bo` / `Scheduled`。
   - 12/12 M3 离屏 PASS，`WindowServer[9246]`（`starts=2`）稳定运行 0 冻结（排除 `m3-fix46` 冻结源于拆分 2 步 `PIPE_CONTROL`），但三个桌面画面问题均未解决。
4. **`m3-fix48`（真凶定位：移除 `NXRender.mm` 单 encoder 64-draw 静默丢弃）**：
   - 排查发现 `NXRender.mm:335` 硬锁 `_numDraws >= 64` 并静默 `return nullptr` 丢弃第 65+ 笔 draw（`jobs[65]` 同步截断），而真机 `batch-stat` 均值已达 `d=55.0`。
   - 放宽单 encoder 上限至 `2048`、`jobs` 超 64 走堆上 RAII 分配，并添加 `draw-gt64:` / `draw-drop:` 日志；12/12 M3 离屏 PASS。
   - 实机铁证：`WindowServer[11153]` 1 分钟内命中 **`draw-gt64:` 16+ 次**（`label=com.apple.coreanimation.assembly-encoder`），`0` 条 `draw-drop:`、`0` 条 `NativeXe: error:`。
   - 干净重启（`WindowServer[3650]`, `starts=1`, 默认开启 `shm` 缓存 + `wsmark=1`）下，**用户确认全部 3 个桌面画面 bug（上半屏视觉暂留、访达左上角高光闪烁、锁屏回车背景加深）均彻底恢复**，`timeouts=0`、`drop=0 fail=0`、`rt-surf-stat=98.4%`、`dt_us=16673`。
   - **注**：`m3-fix48` 首次验证期（`noshmstage=1` 仍开启，导致客户端窗口全走 `GEM_USERPTR`）于 `15:46:45` 发生 `Kernel-2026-12-25-154645.panic`（`WeTypeInstaller` `execve` → `vm_map_create_with_page_shift` → `Metadata` zone page fault）；恢复默认 `shm` 缓存后待 ≥ 1 小时稳定性验证。
5. **`WeTypeSettings` 空白定位与 `m3-fix49`**：
   - 微信输入法设置进程 `WeTypeSettings` 基于 `FlutterMacOS`，原报错 `not allow-listed` → `Could not acquire Metal device`；
   - 在 `/Library/GPUBundles/nvmtl-allow.txt` 放行 `!WeTypeSettings` 后成功建纹理，唯一报错为 `unsupported vertex format 13 (MTLVertexFormatUShort2)`（缺失文字 UV 属性，导致界面有背景/按钮/红点但无文字）；
   - `m3-fix49` 在 `nx_cmd.h` / `nx_state_render.cpp` / `NXDevice.mm` 新增 `NX_VERTEX_USHORT2`（`ISL_FORMAT_R16G16_UINT` + `VFCOMP_STORE_1_INT`），12/12 M3 离屏 PASS，重开 `WeTypeSettings[7515]` 后 `0` 条 `NativeXe: error:`。
6. **后续止血与 `m3-fix50` / `m3-fix51` 实测**：
   - `m3-fix50` 将 `_shmSlowSids` / `_shmSlowStrikes` 从 16 槽扩至 128 槽（`NXMetal.h` / `NXTexture.mm`），12/12 M3 离屏 PASS；
   - `m3-fix51` 新增 `native/metal/src/NXCaPacing.mm`（仅 `WindowServer` 生效），通过 `CASetDebugOption` 开启 `CA_FORCE_TRIPLE_BUFFERED_LATENCY`（`idx=191`，支持 `/Library/XeGfx/notriplebuf` 1 秒热关）并挂载 `CAWindowServerDisplay` 更新统计（不加 `dispatch_sync(_execQueue)`）。12/12 M3 离屏 PASS，实机 `WindowServer[9665]`（`starts=2`）日志确认 `idx=191 -> ON`、`drop=0 fail=0`、`0` 条 `NativeXe: error:`、`rt-surf-stat=98.5%`、`dt_us=16680`；用户确认流畅度**有一定改善**，且 3 个桌面画面 bug 均保持正常。
   - **反汇编确认 `SkyLight` 的 `"Intel"` 检测**：`SLSGetCAMetalDevice()` 要求 `hw.optional.avx2_0 == 1`、`MTLCopyAllDevices().count == 1` 且 **`device.name` 包含 `"Intel"`**（绝不能删除 `"Intel"`）；`CompositorMetal::new_compositor` 用 `rangeOfString:@"Intel"` 置内部标志 `this+0xb0`（`@"NVIDIA"` → `this+0xb1`），仅在 `surface_is_detachable`、`MetalCompositeDetachedIOSurface`（`0xb0`）与 `MetalTiledBacking::PrepareForUse`（`0xb1`）三处使用。
7. **`Kernel-2026-12-25-162905.panic` 根因与 `shm` 拷贝基线**：
   - `Retired/Kernel-2026-12-25-162905.panic`（`WindowServer[9665]`，`m3-fix51`，约 10 分钟）：`zone_require failed: invalid zone index 966 (expected: VM map copies) @zalloc.c:1420`，调用栈为 `i915_gem_execbuffer2_ioctl -> eb_lookup_vmas -> i915_gem_object_userptr_submit_init -> i915_gem_userptr_get_pages -> linux_alloc_kmem -> xg_bsd_kmem_alloc_contig -> xg_vm_run_alloc -> xg_vm_x_alloc -> IOBufferMemoryDescriptor::inTaskWithPhysicalMask -> IOGeneralMemoryDescriptor::prepare -> wireVirtual -> mach_memory_entry_map_size -> vm_named_entry_to_vm_object`。
   - 根因：`XeGfx 0.0.48` 每次 `GEM_USERPTR` 未缓存/失效页提交均经 `IOBufferMemoryDescriptor` 触发重型内核页表/内存区操作；`shm-bypass` 把 12+ 张 `2880×1580`（`17.4 MB`）客户端 `IOSurface` 旁路回 `GEM_USERPTR` 是直接诱因。
   - **CPU RAM 基线实测**（Ultra 5 225H，`17.36 MiB`）：`memcpy` **`0.749 ms` (22.6 GB/s)**、`avx2_nt` `0.973 ms`、`sse2_nt` `1.022 ms`、`avx2_wb` `1.444 ms`、`rep_movsb` `2.092 ms`。
   - **真机 `XeGfx 0.0.48` `WC` vs `WB` BO 实测（`arm-gpu.sh --no-ws`，`17.36 MiB` = `2880×1580×4`）**：
     - **`XeGfx` 原生支持 `I915_MMAP_OFFSET_WB`（`flag=2`）**；**无 `clflush` GPU 读取一致性实测 PASS**（`MI_COPY_MEM_MEM` 读回 `WB + CPU store` 与 `WB + SSE2 NT` 均精确匹配）。
     - **热态（已 fault）拷入吞吐**：`IOSurf -> WC` `sse2_nt` `1.301 ms`（13.0 GB/s）、`IOSurf -> WB` `sse2_nt` `1.332 ms`（12.7 GB/s）；`WC`/`WB` 读回（stride 64B）均为 `0.85–0.87 ms`（19.5–19.9 GB/s，说明两者在 XNU 实际读带宽接近）。
     - **冷态（新建 BO 首次 `GEM_CREATE` + `NX_DRM_IOCTL_MMAP` + 首次写 fault）才是 `shm-stat` `9–41 ms` 真凶**：
       - `WC sse2_nt`：`alloc=0.02–33.3 ms`、`map=112.2–203.2 ms`、`1st=11.3–26.9 ms`、`2nd=1.41–5.78 ms`；
       - `WB sse2_nt`：`alloc=24.8–38.0 ms`、`map=52.1–71.4 ms`（**快 ~2×**）、`1st=10.9–12.5 ms`、`2nd=1.17–1.48 ms`（**稳定 12–14 GB/s**）。
     - 连锁因果：`_shmFreeBOs` 仅 16 槽 / `64 MiB`（最多容纳 3 张 `17.4 MiB` BO），Electron 轮转大窗口时持续淘汰并冷建/冷映射 BO，导致 `1st` fault 达 `11–38 ms`，进而触发 `shm-bypass` 把大窗口踢回 `GEM_USERPTR`，最终撞上 `Kernel-2026-12-25-162905.panic`。
   - **`m3-fix52` & `m3-fix53` 实机验证（`WindowServer[5830]`, `starts=1`, `iop_ok=4832`）**：
     - 12/12 M3 离屏回归全 PASS (`TOTAL_FAIL=0`)；`0` 条 `NativeXe: error:`、`0` 条 `draw-drop:`、`wsmark: disabled`（`debug.nvaccel_surface_gpu_on=0`）。
     - `newTiledTextureWithDescriptor:offset:bytesPerRow:` 不再走 catch-all stub，且 `0` 条 rejected/refused（零拷贝线性视图生效）。
     - `m3-fix53`（`nx_bo_map_wb` + `_shmFreeBOs` 64 槽 / `384 MiB` + 仅 `reused` 计入 `shm-bypass`）：`shm` 生效期 `upF` 降至 **`0.0–0.2 MB`**、`exec` 降至 **`1.2–1.6 ms`**（`q=31–98 µs`）；但 Electron `2880×1580`/`2880×1690`（`17.4–18.6 MB`）真实客户端 `IOSurface` 即使在热态 `WB` BO 上且 `lock=4–7 µs`/`ul=3–7 µs`，拷贝本身仍耗 **`cp=7.1–15.5 ms`（尖峰 `54–59 ms`）**（远慢于自建 CPU `IOSurface` 的 `1.33 ms`），触发 `shm-bypass -> USERPTR` 后 `upF` 回到 `0.5 (8.7 MB)`、`exec` 回到 `3.2–4.2 ms`。
     - 移除 64-draw 上限后重负载批达 `d=91–121`（触发 256 slice 切批 `r=160/0/40/0`），`cp=10.7–26.5`（`50–87 Mpix`）驱动 `wait=10.8–11.8 ms`、`enc=5.3–7.1 ms`。
     - **文字缺失排查**：截图确认「系统信息」右侧正文正常、仅左侧栏缺字（蓝条和滚动条正常）；「终端」标题栏正常、透明客户区可见模糊后的背景但无文字。已通过 GPU 独立探针 `test_a8_blend` **排除** `A8Unorm` 采样（`0x80000000` 精确）与 `ONE,ONE`/`ONE,1-SA`/`0,SA`/`0,1-SA` 混合（6/6 精确），通过 `test_rg8_tile4_fb` **排除** `RG8Unorm` `t3` 采样（`0xff408000` 精确）；`Finder` 同样 `not allow-listed` 但左侧栏正常。
   - **`m3-fix54` 实机验证（`WindowServer[9394]`, `starts=2`, `iop_ok=25018`, 12/12 M3 PASS）**：
     - 回归**增量 dirty-rect `copyPs`**（带 `/Library/XeGfx/nodirtycopy` 1 秒热关）：同场景（`px=35.3M`）`copy_kpix` 从 **`15.4M → 7.4M`（-52%）**、`lin_kpix` 从 **`16.3M → 8.2M`（-50%）**、`cp` 从 `4.0 → 2.5`、`wait` 从 `6.4–7.6 ms → 5.0–5.8 ms`；轻负载（`d=17.6`）降至 `avg=2.15 ms / wait=0.92 ms / cp=0.6 (0.6M)`。未见残影/闪烁回归。
     - `shm-bypass:` 确认 Electron `2880×1580` `IOSurface` **`bpr=11520`（exact `2880×4`）、`sa=0`、`da=0`**（完全 64B 对齐，排除对齐惩罚）。
     - `pipe-stat:`（带 `spec=`）捕获打开「终端」/「系统信息」时的新增变体：`BsltXc`、`Tc33Xc_Isrc`、`Tc33Xc_IsrcCcl`、`TimgXcn_IsrcFbx`、`TmuaXcn_IsrcFbx_Isqr`、`TimgXc_IsrgN1Oc3mtc3nlnlnl`、`TmuaXc_IsrgN1Oc3mtc3nlnlnl_Isqr`、`TcimXc_Ialp`；并确认 `fixed_frag_lpf_cpf` 60 个函数常量全部为标量 `bool`/`uchar` 及 `uchar4`（59/60）、`uchar2`（61/62）。
   - **`m3-fix55` 实机验证（`WindowServer[13660]`, `starts=3`, 12/12 M3 PASS）**：
     - 修复 `-[NXDevice newBufferWithBytesNoCopy:length:options:deallocator:]` 仅做一次性拷贝且丢弃 `deallocator` 的真实 bug：在 `NXBuffer` 保存 `_hostPtr` / `_hostLen` / `_hostDealloc`，`-contents` 返回 `_hostPtr`，并在 `didModifyRange:` 与渲染前通过 `nx_syncFromHost:` 回灌变更字节（零 `GEM_USERPTR`）。
     - **实机铁证**：上线即命中 `nocopy-resync(tex)` **16+ 次**（`8 KB–368 KB` 原地改写），`enc` 仅增 `+50–80 µs`（`216–301 → 317–367 µs`），`0` 条 `NativeXe: error:`。但「终端」客户区与「系统信息」左侧栏文字**仍未恢复**（保留该修复防过期纹理/泄漏）。
   - **`m3-fix56` / `m3-fix57` 实机定位根因（「终端」客户区与「系统信息」左侧栏缺失文字彻底破案）**：
     - 通过临时热开关 `/Library/XeGfx/nostallskip` 排除 `batch_flags`（`NO_END_STALL` / `NO_FABRIC_FLUSH` / `SKIP_SBA_BTPA` / `NO_PIPELINE_SELECT` / `SKIP_URB_ALLOC`）。
     - 通过 `/Library/XeGfx/tracedraw` 锁定「终端」客户区唯一缺失层：`TR-D[0]: spec=TimgXcn_Isrc t=[3:f115/1754x934/t0/s47/sh0/o0/sw0 9:f80/32x32/t0/s0/sh0/o0/sw0]`（`MTLPixelFormatRGBA16Float`）。
     - 通过 `/Library/XeGfx/tracesurf` 直接采样 `WindowServer` 收到的终端 `IOSurface`（`1792x934`, `f=115`, `4cc=0x52476841 / RGhA`）：无论走 `shm`（`sid=321` `sh=1`）还是 `USERPTR`（`sid=300` `sh=0`），均是**全零**（`nz=0 nza=0 q=0x0 c=0x0 fnz=0x0@0,0`）。
     - **真正根因**：`/Library/GPUBundles/nvmtl-allow.txt` 仅放行 `!WindowServer`，导致 `Terminal` 和 `System Information` 都拿到 `not allow-listed: no device`，在 macOS 26 上回退至残缺软件 `OGL` CoreAnimation 路径（`System Information` 日志实锤 `[com.apple.coreanimation:OGL] unhandled combiner function: 11`）。
     - 在 `/Library/GPUBundles/nvmtl-allow.txt` 放行 `!Terminal` 和 `!System Information` 后（无需重启 `WindowServer`），终端 `IOSurface` 立即变为 `nz=64/64 nza=64/64`（`q=0x3c0032c631853105`, `fnz=0x3c003ad13acc3aca@110,58`），`System Information` 的 `OGL` 报错完全消失，终端文字恢复正常。
   - **`m3-fix58` 实机修复（12/12 M3 PASS，原子替换安装未重启 `WindowServer[4915]`）**：
     - **启动卡 11–28s 根因（`sample 7490` 铁证）**：[`native/nir-to-xe/src/nx_compile.cpp`](../../native/nir-to-xe/src/nx_compile.cpp) 原先在 `fork()` + `poll()` 等待子进程期间持有单全局 `compile_mutex`，`dispatch_async_pipeline` 编译 `fixed_frag_lpf_cpf`（`Xgc`，13 纹理）时把前台 `CA::CG::Queue`（主线程 `CABackingStoreGetFrontTexture` 同步等待）阻塞在 `__psynch_mutexwait`（823/823 样本）。
     - **修复**：
       1. `nx_compile.cpp`：单全局锁改为 **4 槽并发限流**（仅在 `pipe()+fork()` 瞬间加 `fork_mutex`），并新增基于 `nir_serialize` + SHA-256 的**按 UID 隔离原子磁盘着色器缓存**（`O_NOFOLLOW`、`0700` 目录、`0600` 文件、构建时间戳与 `sizeof(nx_shader_bin)` 校验，`NX_NO_SHADER_CACHE=1` 或 `NX_DUMP` 可禁用）。
       2. `NXTexture.mm` / `NXMetal.h`：`_shmSlowSids` 记录 `(w, h, bpr, fmt)`，`IOSurfaceID` 被不同尺寸/格式复用时自动清除旧 bypass 记录（此前 Electron `2880x1580` 的 `sid=47` bypass 会污染后续终端复用的 `1754x934 RGBA16Float`）。
       3. `NXRender.mm`：清理临时 `nostallskip`/`tracedraw`/`tracesurf` 诊断代码，保留 `>= 200ms` 的 `slow-compile:` 耗时日志。
     - **实机验证**：`Terminal[8726]` 管线就绪从 `11.4–14.2s` 降至 **`0.50s`**（热启动 `Terminal[8926]` **`0.28s`**）；`System Information[8728]` 从 `28.2s` 降至 **`0.37s`**（热启动 `System Information[8974]` `0.14–0.83s`）；`slow-compile` **0 条**，磁盘缓存命中 56 个 `.bin`，`WindowServer[4915]` `r=200/0/0/0` 持续稳定。
     - **已知小现象**：新进程冷启动首帧因 QuartzCore 异步创建管线（及首次加载 metallib / `air_to_nir`），仍会短暂闪一下空白/缺字状态（<0.3s）后恢复。
   - 待办：修复 `-[NXSurfaceBO dealloc]` 未等 GPU 退休即回收 raw `nx_bo *` 至 `_shmFreeBOs` 的竞态；调查真实 Electron `IOSurface` 读取慢（`2.4 GB/s` vs 自建 `12.7 GB/s`）以减少 `shm-bypass -> GEM_USERPTR`；`backend/xnu-i915` ppGTT VA coalescing free-list；`m3_desktop` 与 ≥ 1 小时稳定性验收。

## 21. 破局诊断与 `m3-fix59` 实测（2026-12-25 晚）

在 `m3-fix58` 装机后 `18:39:49` 再次发生 `Retired/Kernel-2026-12-25-183949.panic`（`pmap_recycle_page: page 0x180026000 is referenced @pmap.c:1511`，`Antigravity Helper` `_mmap`，前置日志为 `shm-bypass -> USERPTR`）。随后通过横向对比 `UniXNU/NativeMetal`、`NullMoth/nvidia-macos-driver`（本仓库只读 `plugin/NVMTLObjects.m`）、`WTLIntelGfx`/`ArrowWhatever` 及离线定量探针，定位出真正的架构瓶颈：

### 21.1 全员放开（`!*`）实验与 `SecurityAgent` / `stitched` 发现

- **纯 `!*` 失败根因**：`SecurityAgent`（登录窗口）被放行后，报两条 `[com.apple.renderbox:error] precondition failure:` 与 `-[NXTexture setPurgeableState:]` stub，随即在 `LoginUIKit` → `AvatarKit -[AVTView initWithFrame:options:]` → `VFX` → `objc_msgSend` 处 `SIGSEGV`（`0x18`，`SecurityAgent-2026-12-25-185101.ips`）；两次崩溃均在 **227–229 ms 后**带走 `WindowServer`（`3503`/`3626` 无 `.ips`），触发 `onscreen-watch.sh` 熔断写入 `-WindowServer`（无新 panic）。
- **`-SecurityAgent` + `!*` 成功进入加速桌面**（`WindowServer[4303]`）：共 24 种进程加载 `NXMTLDriver`（`SecurityAgent` 拒绝 1 次）；非致命日志缺口集中在 `iconservicesagent` / `Spotlight`（`newTextureWithDescriptor failed: fmt=90 66x66/258x258 usage=0x7 storage=1`、`_outerGorS`/`_innerGorS`/`_conv3x3sym`/`_asgDown*`/`_lanczosUp*` `function not found`、`compute encoder without dispatch`）及 `VTDecoderXPCService` / `efilogin-helper`（`error: not implemented (M1)`）。
- **捕获新崩溃点**：`WindowServer-2026-12-25-190726.ips`（`WindowServer[4303]`）在 `CoreImage CI::StitchableFunctionDAGDescriptor::compile` → `-[_MTLDevice newLibraryWithStitchedDescriptor:error:]` → `createStitchingScriptHash` 处空指针 `SIGSEGV`（`0x0`）。

### 21.2 跨进程 `IOSurface` 7.6× 悬崖根因（已定量证实）

- 排除 `kIOSurfaceCacheMode`（自建 `2880×1578` 默认/Copyback/WriteCombine/Inhibit 四模式 `sse2_nt` 均为 `1.31–1.52 ms` / `11.2–12.9 GB/s`）。
- 跨进程 `fork()` 探针（子进程创建并写入 `2880×1578` `17.4 MB`，父进程 `IOSurfaceLookup` + `sse2_nt`）直接坐实：
  - 每次重新 `IOSurfaceLookup` + `CFRelease`：`7.18–7.91 ms`（`2.1–2.4 GB/s`，每次 unmap 并重触发 4,440 次 minor fault）；
  - 保留 1 份 `IOSurfaceRef`：`holder` 后每次 `IOSurfaceLookup` **复用同一虚拟地址（`same=1`）**，耗时降至 **`1.04–1.37 ms`（`12.4–16.3 GB/s`，快 7.6×）**。
- 对应根因正是 `NXTexture.mm` 原先 `hit->_surface = NULL; /* 不 hold 客户端 IOSurfaceRef */`。

### 21.3 `sysctl` 状态修正与 SLPC `gt_min` A/B 实测

- **零拷贝翻页已在工作**：当前 `sysctl -a` 显示 `debug.nvaccel_iop_zc_flips: 9552`（`cache_hit=9546 / miss=6`），此前日志中的 `flips=0` 是旧统计字段。
- **GPU 频率采样**：忙碌时可冲到 `2200 MHz`，帧间睡进 `RC6 (0 MHz)`。
- **相同负载 `gt_min` A/B（`d=24.5 bo=38.5 px=37.7/10.4M cp=4.0(9.9M) upF=0.5(8.7MB) upC=2.0(39.6MB)`）**：
  - `gt_min=800`：`wait=5714–5906 µs`、`wait-top=7742–8096 µs`、`avg=9851–10631 µs`；
  - `gt_min=2000`：**`wait=4090–4321 µs`（-28%）**、`wait-top=6505–7164 µs`（-14%）、`avg=7756–9805 µs`；`exec` 仍为 `3606–5394 µs`（纯 `GEM_USERPTR`）。

### 21.4 `m3-fix59` 改动与实机结果（12/12 M3 离屏 PASS，备份 `/Library/XeGfx/backup-m1-plugin-20261225-191859`）

- 改动：
  1. `native/metal/src/NXTexture.mm`：`_shmSurfCache` 改为 `CFRetain(surface)` 保活映射（`needRecopy` 时将旧 `NXSurfaceBO` 的 `CFRelease` 延后至 `sse2_nt` 后且锁外执行）；`-[NXSurfaceBO dealloc]` 中 `_isShmem` `nx_bo *` 经 `dispatch_async(dev->_waitQueue, ...)` 延后回收/释放，杜绝 GPU 采样未结束即被复用覆盖。
  2. `native/metal/src/NXDevice.mm`：实现 `newLibraryWithStitchedDescriptor:error:` 与 `completionHandler:`，返回 `nil` + `NSError`（防止 `CoreImage` 崩溃）。
- 实机（`WindowServer[8290]`，`-SecurityAgent` + `!*`，`19:19:50` 后 **0 错误 / 0 崩溃 / 0 panic**）：
  - `shm-bypass` `2880×1580` `cp` 从 `7.6–31.0 ms`（`m3-fix58`）降至 **`4.4–5.8 ms`**；
  - 被踢回 `USERPTR` 前，`batch-stat` `exec` 从 `3.95–4.84 ms` 降至 **`2.59–3.12 ms`**，`avg` 从 `9.85–10.63 ms` 降至 **`6.49–8.57 ms`**；
  - `gt_min=2000` 复测 `wait=4.13–4.47 ms`；
  - **关键结论**：`4.4–5.8 ms` 仍刚好超过 `shm-bypass` 的 `4.0 ms` 阈值，导致 `sid` 在首次 recopy 后仍被踢回 `GEM_USERPTR`（每帧多吃 `3.6–5.9 ms` `exec` + 必爆 panic）。`m3-fix60` 应默认关闭 `shm-bypass -> GEM_USERPTR` 并移除 `nx_compile.cpp` `kTag` 中的 `__DATE__|__TIME__`（本次重编插件导致磁盘缓存全部失效、`Xgc` 重编耗时 `11.7s`）。
- 完整后续执行单已固化至 [breakthrough-plan.md](breakthrough-plan.md)。

### 21.5 `m3-fix60` 实机验证——正式突破死区（2026-12-25 19:29，12/12 M3 PASS，备份 `/Library/XeGfx/backup-m1-plugin-20261225-192624`）

- 改动：
  1. `native/metal/src/NXTexture.mm`：默认关闭 `shm-bypass -> GEM_USERPTR`（仅 `/Library/XeGfx/allowshmbypass` 存在时开启），保留限频 `shm-slow(kept):` 日志；`_shmSurfCache` 字节上限由 `192 MiB` 提至 `256 MiB`；`shm-stat:` 提前至第 `50` / `200` 次及之后每 `500` 次打印。
  2. `native/nir-to-xe/src/nx_compile.cpp`：缓存 key 改为 `NXSC-v2|mesa-26.2.5`（移除 `__DATE__|__TIME__`），补齐 `st.st_size` 校验、`EINTR` 重试、`pipe()/fork()` 回退存缓存与 `nir_serialize(..., false)`。
- 实机（`WindowServer[10378]`，`-SecurityAgent` + `!*`，`debug.nvaccel_iop_zc_flips=26073/26073`）：
  - **`error:`、`draw-drop:`、`shm-bypass:` 均为 `0`**；无崩溃、无 panic；
  - **`upF` 彻底归零**：`batch-stat` 稳定 `upF=0.0(0.0MB)`（偶发 `0.1–0.2 / 0.1MB` 微小非 shm 表面）；
  - **`exec` 骤降 65–75%**：同负载 `d=24.5 bo=38.5 cp=4.0(9.9M)` 由 `3947–5394 µs`（`m3-fix58`）降至 **`1151–1541 µs`**；`avg` 由 `9851–10631 µs` 降至 **`5791–7381 µs`**（轻负载 `avg=2021 µs`、`exec=991 µs`、`wait=991 µs`）；
  - **`shm-stat` 稳态拷贝 `2.38 ms`（16.7 MB ≈ 7.0 GB/s）**：`tot=200` 时 `avg(cp)=3881 µs`，`tot=500` 时降至 `2982 µs`（`hits=448 recopy=448 miss=52 reuse=464 byp=0 held=32 bytes=242MB`），折算后 300 次稳态均值 **`2382 µs`**；`shm-slow(kept)` 仅登录初期出现 6 次（`n=5`, `cp=3976 µs`）。
  - 当前批耗时结构已彻底反转：`wait` 占 ~78%（`5.86 / 7.38 ms`），下一步 P1（`d->next_va` 回收、评估 `gt_min` 升频、`m3_desktop`、≥1 小时稳定性）与 P2（`vram_tag` / `I915_EXEC_BLT` 搬离 `copyPs`）均可直接带来线性收益。

### 21.6 P1.1–P1.3 进展：`m3-fix60` 稳态、`gt_min` 三档实测与 `m3-fix61` VA 回收（2026-12-25 19:33）

- **`m3-fix60` 6 分钟稳态（`tests/m3_desktop.sh` 即时验收 PASS，`WindowServer[10378]`）**：
  - `rt-surf-stat: hits=4977 misses=23 (99.5%) held=23 bytes=142MB`；
  - `shm-stat: hits=4414(skip=0 recopy=4414) miss=86 reuse=4458 byp=0 held=14 bytes=242MB avg(lock=11 cp=2601 ul=8)us avg=17.2MB`（连续 4,500 次 `17.2 MB` 拷贝均值 **`2.60 ms`**、`byp=0`）；
  - `batch-stat`: 同负载 `d=24.5 bo=38.5 cp=4.0(9.9M)` 稳定 **`exec=983–1275 µs`**（首次压破 1 ms）、**`avg=5232–6157 µs`**（较 `m3-fix58` `9.85–10.63 ms` **砍半**）、`upF=0.0(0.0MB)`、`0 error / 0 draw-drop / 0 shm-bypass / 0 panic`。
  - **新线索**：`skip=0 recopy=4414` 说明客户端 `seed` 几乎每次绑定都在变，主线程仍有 `2.60 ms` 同步拷贝开销（P2 切 `vram_tag` / `I915_EXEC_BLT` 的核心目标）。
- **`gt_min` 三档同负载 A/B（`m3-fix60`，`d=24.5 bo=38.5 cp=4.0(9.9M) upF=0.0`）**：
  - `800 MHz`：`wait=6370 µs`、`avg=8128 µs`、`max=13613 µs`；
  - `1600 MHz`：`wait=4707–5005 µs`（-24%）、`avg=6494–6605 µs`（-20%）、`max=10587–13532 µs`；
  - `2000 MHz`：**`wait=4196–4400 µs`（-33%）**、**`avg=5736–5989 µs`（-29%）**、**`max=9404–10706 µs`**（远低于 60 Hz 帧预算 `16.6 ms`）。
- **`m3-fix61`（已编译通过 12/12 M3 离屏回归，待装机）**：
  - `backend/xnu-i915/src/nx_backend_xnu.cpp`：`d->next_va` 单调 bump allocator 替换为 `std::map<uint64_t, uint64_t> free_va` 双向合并回收 free-list（`1 MiB` 对齐，末尾相邻空闲段直接回退 `next_va`，`GEM_CLOSE` 成功后归还 VA）；`nx_device` 改用 `new`/`delete` 构造。
- **`tests/m3_desktop.sh`**：已落地，支持即时检查与 `--duration 3600` 1 小时连续稳定性验收。

### 21.7 P2 离线探针：`GEM_FLINK` 受限、`I915_EXEC_BLT` 真机像素精确（2026-12-25 19:47）

- **能力探针（`renderD128`）**：
  - 3 个引擎可用：`class=0`（RENDER）、`class=1`（COPY/BLT，`HAS_BLT=1`）、`class=4`（COMPUTE）；`HAS_EXEC_FENCE=1`；
  - `DRM_IOCTL_GEM_FLINK` 返回 `EACCES`，`/dev/dri/card0` 亦为 `EACCES`。**结论**：纯用户态跨进程 `vram_tag` + `GEM_FLINK` 不可用，需内核侧开放或导出 `IOSurface -> GEM` 映射（不阻塞 M3）。
- **`I915_EXEC_BLT`（`GFX125_XY_BLOCK_COPY_BLT`）真机基准与验收**：
  - 必踩坑：`I915_EXEC_BLT` batch 长度**必须 8 字节对齐**，否则 `EXECBUFFER2` 返回 `-EINVAL`。
  - 热态 `2880×1800` BGRA8（`20 MB`）：`LIN->LIN` `exec=50 µs, wait=1050 µs`（`bad=0`）；`LIN->Tile4` `exec=96 µs, wait=1115 µs`；`Tile4->LIN` `exec=29 µs, wait=1087 µs`；`Tile4->Tile4` `exec=35 µs, wait=1074 µs`；`LIN->Tile4` `10 MB`（`2880×900`）`exec=45 µs, wait=641 µs`。
  - **对比**：`WindowServer` 当前 `copyPs`（`cp=4.0(9.9M)`）理论下界约 `4 × 641 µs ≈ 2.56 ms`，占 `wait=4.2–4.8 ms` 的一半以上。
- **`native/xe-cmd/src/nx_state_blt.cpp` + `tests/m3_blt_copy.cpp`**：已实现 `nx_cmd_blt_copy` / `nx_cmd_blt_end` 并真机 **PASS**（`LIN->LIN`、`LIN->Tile4->LIN`、`Tile4->Tile4 777×555` 子矩形均 `bad=0`，越界与 `bpp=3` 拒绝）；已接入 `NXBlit.mm` 作为 `>= 64 KiB` 单级 2D Tile4 拷贝硬件加速路径（失败自动回退 CPU）。
- **`MTLPixelFormatRGB10A2Unorm (90)` 补齐**：`Spotlight[13202]` 打开「应用程序」无图标的直接日志是 `newTextureWithDescriptor failed: fmt=90 258x258 usage=0x7 storage=1` + `compute encoder without dispatch`（此前只支持 `BGR10A2Unorm (94)`）；已在 `nx_cmd.h` / `nx_state_render.cpp` / `NXTexture.mm` 补齐 `NX_CMD_FMT_RGB10A2`（`ISL_FORMAT_R10G10B10A2_UNORM`），并先在 `/Library/GPUBundles/nvmtl-allow.txt` 临时排除 `-Spotlight` / `-iconservicesagent`。`out/m3-fix62` 离线构建与 `m3_onscreen_compat` / `m3_quartzcore` PASS（待 1 小时验收结束后装机复测）。

### 21.8 M3 结项实测记录（`m3-fix61`，2026-12-25 19:37–20:04）

- 按用户决策在连续运行 **~27 分钟**（`19:37:45 → 20:04:43`，原定 60 分钟提前结项）后判定 M3 通过：
  - `WindowServer[12975]` 全程存活（`stage=7 agdc=1 fb=1`），`iop_ok=70757`、`zc_flips=70757`（期间推进 **+37,119 帧**，`cache=70745/12`）；
  - `drop=0`、`fail=0`、`timeouts=0`、`error:/draw-drop:/shm-bypass:` 均为 **`0`**、无新增 `.ips` / `.panic`；
  - `rt-surf-stat: hits=35470 misses=30 (99.9%) held=29 bytes=174MB`；
  - `shm-stat: hits=34495(skip=0 recopy=34495) miss=505 reuse=34957 byp=0 held=14 bytes=242MB avg(lock=10 cp=2342 ul=19)us avg=17.3MB`（**35,000 次 `17.3 MB` 客户端拷贝均值 `2.34 ms`、`byp=0`、`upF=0.0(0.0MB)`**）；
  - `batch-stat`: `avg=5.89–6.93 ms`、`exec=1.35–1.58 ms`、`max=11.08–17.50 ms`、`r=200/0/0/0`。

## 22. M4 起步：`m3-fix62` 图标验证与 `m4-fix63` 2×2 MiB BT 窗口 + 多脏区 `copyPs`（2026-12-25）

### 22.1 `m3-fix62`（`RGB10A2Unorm (90)`）实机验证

- 装机并移除白名单中的 `-Spotlight`（仍保留 `-SecurityAgent`、`-iconservicesagent`）后，用户确认 Spotlight「应用程序」图标已正常显示，`fmt=90` 报错归零。
- 残留 1 条非致命日志：`Spotlight[20527]` `error: NativeXe: compute encoder without dispatch`（[`native/metal/src/NXCommandBuffer.mm:471`](../../native/metal/src/NXCommandBuffer.mm) 把合法空 compute encoder 当 `-EINVAL` 返回，导致 `CoreSceneUnderstanding` / `Vision` 报错），待下一步单独修复。

### 22.2 `m4-fix63` 实机验证（12/12 M3 PASS + 320-draw 窗口边界与多脏区探针 PASS）

- 改动（备份 `/Library/XeGfx/backup-m1-plugin-20261225-201457` 为 `m3-fix62`）：
  1. `native/metal/src/NXMetal.h` + `NXRender.mm`：`NX_RENDER_STATE_SLICES` 从 `256` 提至 `512`（`4 MiB`）。核查 `gen125_pack.h` 后发现 `PointertoPSBindingTable` / `PointertoVSBindingTable` 仅编码偏移 bit `[5..20]`（最大 `2 MiB` 窗口），故把 `4 MiB` 池划分为 **2 × 2 MiB BT 窗口**（`apply_state_slice` + `batch->state_win`），跨到第 256 个切片仅重发 `SBA` + `BTPA`，不改 `nx_state_render.cpp` 的 `pool_size <= 2 MiB` 硬件校验。
  2. `native/metal/src/NXRender.mm`：`copyPs` 脏区从单一包围盒升级为最多 8 个矩形的列表（`sumArea * 10 < bboxArea * 7` 时拆分多笔 scissor 拷贝，热开关 `/Library/XeGfx/nodirtylist`）。
  3. `native/metal/src/NXRender.mm`：用 `tex_meta_bo[32]` 替代 `O(job_nbos × 256)` 嵌套纹理元数据扫描。
- 实机对比（`WindowServer[22188]`，同为 `gt_min=800`、`m3_desktop.sh` 即时验收 **PASS**、`0 error / 0 draw-drop / 0 shm-bypass`、`zc_flips=85184/85184`、无新增 `.ips` / `.panic`）：
  - **常规负载**（`d=24.5–25.0 bo=38.5 cp=4.0–4.5(9.9M)`）：
    - 登录后短时（`20:18:50–55`）：`avg=5311–5378 µs`、`enc=195–202 µs`、`exec=929–973 µs`、`wait=4351–4373 µs`、`max=11926–12133 µs`（登录瞬间曾出现 1 次 `282738 µs` 尖峰）。
    - 回落稳态（`20:19:18–32`）：`avg=6267–6908 µs`、`enc=371–401 µs`、`exec=1306–1482 µs`、`wait=4879–5554 µs`（说明刚登录时的低值含 CPU/GPU 短时睿频因素，稳态与 `m3-fix62` 持平）。
  - **重载场景**（`d=84–97`）：
    - `r`：`153/0/47/0` → **`200/0/0/0`**（**消除 `slice` 中途同步 flush**；仅 `d=111.1 bo=71.7` 触发 `r=181/19/0/0` 的 `NX_RENDER_BATCH_MAX_BOS=256` 限制）
    - `enc`：`4262–7950 µs` → **`648–805 µs`**（**-81%～-90%**）
    - `wait`：`9051 µs`（`d=96.9`, `cp=7.1(18.0M)`）→ **`4751–5516 µs`**（`d=93.6–95.2`, `cp=13.2–14.0(9.4–10.8M)`，**-39%～-48%**）
  - **`wait-top:` 新线索**：`fixed_frag_lpf_cpf` 批次占 `71.2M` 线性像素（`14.4` 倍全屏）+ `copyPs` **`19.8M` 像素（整整 `4.0` 次全屏拷贝）**；`d=25.0` 的 `tile_kpix=10.4M` 中 `copyPs=9.9M` 占了 **95%**。
  - `rt-surf-stat: hits=978 misses=22 (97.8%)`、`shm-stat: hits=1925(skip=0 recopy=1925) miss=75 reuse=1948 byp=0 avg(cp=2245)us avg=17.0MB`。

### 22.3 `m4-fix64` + `gt_min=2000` 实机与 `copy-who:` 定位（2026-12-25 20:37）

- 改动（备份 `/Library/XeGfx/backup-m1-plugin-20261225-203632` 为 `m4-fix63`；12/12 M3 PASS）：
  1. `backend/xnu-i915/src/nx_backend_xnu.cpp` + `native/metal/src/NXMetal.h`：`NX_RENDER_BATCH_MAX_BOS` / `nx_submit_async` 上限 `256 → 512`（探针实测 `8086:7D51` `EXECBUFFER2` 对 `256/300/384/512` 均 `OK (wait=0)`）。
  2. `native/metal/src/NXRender.mm`：每 500 次 `copyPs` 打印 1 行 `copy-who:`。
- 实机（`WindowServer[26688]`，`debug.xegfx_gt_min=2000`、`debug.xegfx_gt_act=2000`、`m3_desktop.sh` **PASS**、`0 error / 0 draw-drop / 0 shm-bypass`、`zc_flips=96372/96372`）：
  - `d=24.7 bo=37.8 cp=4.1(8.7M)`：`avg=5115 µs`（`enc=322 exec=1184 wait=3876 max=11360`），较 `gt_min=800` 的 `6961–7824 µs` 下降 **27%～35%**；轻场景 `d=24.8` 降至 **`avg=2854 µs`（`wait=1802 µs`）**。
- **`copy-who:` 实锤（采样 19/19 全为 `fixed_frag_lpf_cpf`）**：
  - `n=3501/6501/8501`：`snap=0 ds=0`，`js=(22,84 32x32)` / `(576,572 32x32)` 却整屏拷贝 `2880×1800`（**5,062× 过拷贝**）；
  - `n=501`：`snap=1 ds=1`，`js=(1416,1588 48x48)` 却整屏拷贝 `2880×1800`（**2,250× 过拷贝**）；
  - `n=1001`：`snap=0 ds=0`，`js=(2286,92 32x16)` 却整屏拷贝 `2880×192`（**1,080× 过拷贝**）；
  - `n=3001/7501`：`snap=1 ds=1`，脏区 `(0,38 52x54)` 与 `js=(2830,40 50x50)` **完全不相交**仍触发 `copyPs`；
  - `n=8001`：`js=(312,398 1754x998)` 却整屏拷贝 `2880×1800`（**2.96× 过拷贝**）。
- **结论**：下一轮 `m4-fix65` 直接落地 `64×64` **懒同步脏瓦片位图**（`dirtyRow[64]`，按 `reads_target` 的 `expand(scissor, 64px)` 按需同步并仅清除已拷贝瓦片位，热开关 `/Library/XeGfx/nolazysnap`），可把上述几十到几千倍的 `copyPs` 过拷贝一网打尽且对模糊半径 `<= 64 px` 仍 100% 精确。

### 22.4 `m4-fix65` 实机验证——`64×64` 懒同步脏瓦片位图（2026-12-25 20:42）

- 改动（备份 `/Library/XeGfx/backup-m1-plugin-20261225-204059` 为 `m4-fix64`）：
  - `native/metal/src/NXRender.mm`：引入 `uint64_t dirtyRow[64]`（覆盖 `<= 4096×4096` RT 的 `64×64` 像素瓦片），每次 `reads_target` 仅同步 `viewport ∩ scissor ± 64px` 内的脏瓦片并**仅清除实际拷贝瓦片的脏位**；热关开关 `/Library/XeGfx/nolazysnap`。
- 离线验证：**12/12 M3 PASS**（`TOTAL_FAIL=0`）+ `test_m4_win_dirty` **PASS** + `test_m4_lazy_snap` **PASS**（左角同步不误清右角脏位、右角懒同步、远端清屏按需同步、重脏左角后右角跳过拷贝）。
- 实机验证（`WindowServer[28123]`，`debug.xegfx_gt_min=2000`、`m3_desktop.sh` **PASS**、`0 error / 0 draw-drop / 0 shm-bypass`、`zc_flips=103199/103199`、全部批次 `r=200/0/0/0`）：
  - **登录界面**（`d=14.8`）：`cp` 从 `4.7–5.0M` → **`0.0M`**（`js=(1306,1608 4x32)` 仅拷 `64×64`，**-1,265×**）；`wait` 从 `1587–1718 µs` → **`279–298 µs`（-83%）**；`avg` 从 `2870–3456 µs` → **`1170–1583 µs`（-54%～-66%）**。
  - **桌面常规**（`d=23.9–28.4`）：`cp` 从 `8.7–9.9M` → **`1.4–5.8M`（-33%～-84%）**；`wait` 低至 **`1580–2882 µs`**（`d=24.6`: `avg=2861 µs`、`wait=1580 µs`；`d=28.0`: `avg=4239 µs`、`wait=2882 µs`）。
  - **`wait-top:`**（`fixed_frag_lpf_cpf:50(74.5M)`）：`cp` 从 `18.9–21.3M` → **`13.0–14.6M`**，`avg_wait` 从 `6905–8480 µs` → **`5837–6683 µs`**。
  - **`copy-who:` 实测缩减**：`js=(22,84 32x32)` → `128×192`（-211×）；`js=(68,84 32x32)` → `128×64`（-633×）；`js=(41,973 255x48)` → `384×192`（-72.5×）；`js=(0,40 50x50)` → `128×192`（-22.5×）。
  - 其余大头：主窗口 `Antigravity`（`2880×1578`）自身 `reads_target` 触发合法的 `2880×1664–1728` 拷贝；以及重负载 `d=63–70` 下 `Tile4` 绘制自身占 `58–66M` 像素（`copyPs` 仅 `5.2–6.6M`）。

### 22.5 `Kernel-2026-12-25-204605.panic` 与 Dock 菜单无模糊反馈（2026-12-25 20:46）

- **用户现象**：
  1. `m4-fix65` 体感有提升，但在交互动画（Dock 菜单等）下仍达不到稳定 60 Hz；`wait-top:` 在 `20:44:17–34` 录得 `px=546–649M` 线性像素 + `cp=28–37(37–42M)`，`avg_wait=26–35 ms`（`28–38 Hz`），`20:44:39` 出现 `max=320 ms` 尖峰。
  2. 截图反馈：Dock 右键菜单（`选项 / 显示最近使用的项目 / 打开`）呈透明玻璃但**背景岩石清晰无模糊**（`Dock` 进程无 `NativeXe` 报错；因随即发生 panic，尚未用 `nolazysnap` 对比确认是否与 `kSnapPad=64` 有关）。
- **Panic 根因（`Kernel-2026-12-25-204605.panic`）**：
  - `WindowServer[28123]` 在内核态触发 `page fault`（`Probabilistic GZAlloc: VM map nodes use-after-free`）：
    `xg_fd_remote_ioctl → xg_fd_dev_ioctl → xg_map_ioctl → xg_vm_x_map_user → xg_vm_map_ranges → IOMemoryDescriptor::createMappingInTask → _vm_map_reference → _vm_fault → _vm_map_maybe_serial_id`。
  - 与 `WindowServer_2026-12-25-201200_xiakes-MacBook-Pro.cpu_resource.diag` 抓到的 **`nx_bo_map_flag` (`NX_DRM_IOCTL_MMAP`) 占 `NXMTLDriver` 77% CPU 采样**是同一条 `XeGfx 0.0.48` 内核映射路径。
  - 安全网正常生效：重启后保持软件模式（`/Library/XeGfx/autostart.disabled` 完好）。
- **后续方向**：
  - **用户态缓解 `xg_map_ioctl` panic**：在 `native/metal` / `backend` 增加已映射 BO 复用池（保留 `bo->map` 少做或不做热路径 `NX_DRM_IOCTL_MMAP` / `MUNMAP`），并在重载测试下验证 `mmap`/`munmap` 次数骤降；
  - 排查 Dock 菜单无模糊（用户已确认此前版本就存在，非 `m4-fix65` `kSnapPad=64` 引入）；
  - 排查 `20:44:17–34` 交互动画下 `fixed_frag_lpf_cpf` 暴涨至 `546–668M` 像素。

### 22.6 `m4-fix66`：修复 `nx_bo_free` 未加锁 `MUNMAP` 竞态 + 后端 `WC` BO 池 + `freeBOs[16]` 栈溢出（2026-12-25，软件模式已离线构建，待武装后回归）

- **查获 2 个真实并发/内存 Bug**：
  1. `backend/xnu-i915/src/nx_backend_xnu.cpp`：`nx_bo_free` 在释放 `d->lock` 后**无锁调用 `NX_DRM_IOCTL_MUNMAP`**，与主线程持 `d->lock` 调用的 `NX_DRM_IOCTL_MMAP` 并发修改 `WindowServer` 的 `vm_map`，直接命中 `XeGfx 0.0.48` `xg_vm_map_ranges` 的 `VM map nodes` UAF。
  2. `native/metal/src/NXDevice.mm:213`：`dealloc` 局部数组仍为 `nx_bo *freeBOs[16]`，而 `_shmFreeCount` 上限已扩到 `64`，存在栈溢出隐患。
- **修复**：
  1. `nx_backend_xnu.cpp`：新增进程级 `g_nx_vm_lock`（严格位于 `d->lock` 内层），串行化 `MMAP`/`MUNMAP`/`MMAP_OFFSET`/`GEM_CREATE`/`GEM_USERPTR`/`GEM_CLOSE`。
  2. `nx_backend_xnu.cpp` + `backend/xnu-i915/README.md`：新增已映射 `WC` BO 复用池（`128` 项 / `192 MiB` / 单项 `<= 16 MiB`，`<= 64 KiB` 按 2 的幂分桶，跟踪 `bo->map_flag` 杜绝 `WC/WB` 错配，并输出限频 `vm-stat:` 日志）。
  3. `NXMetal.h` / `NXDevice.mm` / `NXTexture.mm`：统一定义 `NX_SHM_FREE_MAX = 128` 并加越界夹紧，修复栈溢出并扩大 `shm` `WB` 复用槽位（仍受 `384 MiB` 上限约束）。
- **验证状态**：已在软件安全模式下离线编译通过（`out/m4-fix66/metal/NXMTLDriver`）；因当前 `XeGfx` 未加载，12/12 M3 硬件回归与 `vm-stat:` 实测待下次武装后执行。

### 22.7 `m4-fix66` 真机验证——`exec` 骤降 ~60%、`pool_hit=87.9%`（2026-12-25 20:58）

- **离线硬件回归**（`arm-gpu.sh --no-ws`，`stage 7`、`heads_piped=16`、`zcflip=1`）：
  - **12/12 M3 PASS**（`TOTAL_FAIL=0`）+ `test_m4_win_dirty` **PASS** + `test_m4_lazy_snap` **PASS** + `stress_vm_pool` **PASS**（4 线程 × 300 次 = 1,200 次并发 alloc/map/write/free，未达 `mmap=50` 日志阈值）。
- **实机验证**（`WindowServer[3254]`，备份 `/Library/XeGfx/backup-m1-plugin-20261225-205532` 为 `m4-fix65`，默认 `debug.xegfx_gt_min=800`）：
  - **`vm-stat:`**：`mmap=200 munmap=0 remap=0 pool_hit=1454 pool_miss=200 evict=0 held=17 bytes=5MB`（**87.9% 复用命中率**，仅占 `5 MB`，登录首分钟后续未再触达 `mmap=500`）。
  - **`exec` 骤降 ~60%**：`m4-fix63/64/65` 的 `1150–1540 µs` → **`446–564 µs`**（`g_nx_vm_lock` + `bo_pool` 消除了热路径 `MMAP`/`MUNMAP`/`GEM_CLOSE` 争抢）。
  - **默认 `gt_min=800` 下 `avg`**：
    - 登录（`d=14.8`）：**`1000 µs`**（`exec=510 wait=423 max=1619`）；
    - 桌面（`d=24.4–29.8`）：**`3046–4594 µs`**（`exec=446–501`；`20:57:57` 偶发 1 次 `1170 ms` 登录期尖峰后即回落至 `11–24 ms`）。
  - `rt-surf-stat: hits=479 misses=21 (95.8%)`、`shm-stat: hits=164(skip=0 recopy=164) miss=36 reuse=177 byp=0`、`r=200/0/0/0`、`zc_flips=589/589`、`timeouts=0`、`0 error / 0 draw-drop / 0 shm-bypass`。

### 22.8 `Kernel-2026-12-25-211023.panic`——跨进程 `XeGfx 0.0.48` `VM map` UAF（2026-12-25 21:10）

- **时间线**：`m4-fix66` 运行约 13 分钟后（`20:57:31 → 21:10:23`）发生 panic；`21:08:03` 刚放行 `com.apple.SafariPlatformSupport.Helper`，`21:08:22` 刚放行 `WeChatAppEx`。
- **堆栈**：`kernel_task`（CPU 12）在 `_machine_switch_context + 0x16b` 触发 page fault；`Probabilistic GZAlloc Report`: **`Zone: maps` / `Submap: VM` / `use-after-free (medium confidence)`**。
- **与 `204605.panic` 及历史 panic 的共性**：
  - `204605.panic`：`Zone: VM map nodes` (`use-after-free`)，堆栈直指 `XeGfx 0.0.48` `xg_map_ioctl → xg_vm_map_ranges → IOMemoryDescriptor::createMappingInTask → _vm_map_reference`。
  - `211023.panic`：`Zone: maps` (`use-after-free`)，同属 `VM` 子表损坏。
  - `183949` / `162905` / `044156` / `210300` 均指向 `XeGfx 0.0.48` 的 `vm_map` / `vm.perma` / `pmap_recycle_page` / `xg_vm_x_alloc` 内存安全缺陷。
- **结论**：`m4-fix66` 的 `g_nx_vm_lock` 仅能串行化**单进程内**（如 `WindowServer`）的 `MMAP`/`MUNMAP`，**无法阻止 `!*` 下多个进程同时进出 `XeGfx 0.0.48` `xg_vm_map_ranges` 引发跨进程 `vm_map` UAF**；当前最直接的稳定性止血是**收紧白名单**（不再用 `!*`），真正根治需匹配本机的 `XeGfx` 内核源码树。
- 安全网正常工作：重启后保持软件安全模式（`/Library/XeGfx/autostart.disabled` 生效）。

### 22.9 白名单收紧与 `m4-fix67` 离线构建（2026-12-25，待武装后回归）

- **白名单止血**：原 `!*` 已备份至 `/Library/XeGfx/nvmtl-allow.txt.bak-m4-allopen`，`/Library/GPUBundles/nvmtl-allow.txt` 已恢复为最小白名单：`!WindowServer`、`!Terminal`、`!System Information`。
- **`m4-fix67`（P2.3 第一刀，离线构建通过）**：
  - `native/xe-cmd/src/nx_state_render.cpp`：批内非首笔（`NX_CMD_DRAW_NO_PIPELINE_SELECT`）跳过不变的 9 个固定功能包（`CONSTANT_ALL`（当 `rt.mocs==0`）、`MULTISAMPLE`、`SAMPLE_MASK`、`HS/TE/DS/STREAMOUT/GS`、`RASTER`）；且仅在同时带 `NO_PIPELINE_SELECT` 与 `SKIP_URB_ALLOC` 时跳过 `intel_get_urb_config`、`3DSTATE_URB_ALLOC_*` 与 `3DSTATE_SF`。
  - `native/xe-cmd/README.md`：同步上述 `batch_flags` 语义说明。
  - `native/metal/src/NXRender.mm`：移除临时 `copy-who:` 定位日志。
- **验证状态**：`out/m4-fix67/metal/NXMTLDriver` 已在软件安全模式下编译通过；因保持软件模式未加载 `XeGfx`，**未安装、未跑 12/12 M3 硬件回归**。

### 22.10 `m4-fix67` 实机 A/B 回归——随机闪烁黑/彩色块，已回退至 `m4-fix66`（2026-12-25 21:20–21:29）

- `m4-fix67` 通过 15/15 离线硬件回归后上屏（`WindowServer[3045]`，`gt_min=2000`）：
  - 性能创项目新高（`enc=139–247 µs`、`exec=372–447 µs`、`avg=1.61–3.55 ms`、`pool_hit=34603/35575` = **97.3%**）；
  - **视觉回归**：出现随机闪烁的黑色/彩色矩形块。
  - **二分隔离**：
    1. `sudo touch /Library/XeGfx/nolazysnap` 后色块仍存在 → **排除 `m4-fix65` `64×64` 懒同步脏瓦片**；
    2. 临时回退至 `m4-fix66`（`WindowServer[5170]`，备份 `/Library/XeGfx/backup-m1-plugin-20261225-m4-fix67`）后**色块立即消失** → **锁定回归在 `m4-fix67` 的 `nx_state_render.cpp` 跳过 `3DSTATE_*` 包**（后续若再做 P2.3，须逐包二分排查 `CONSTANT_ALL`/`MULTISAMPLE`/`SAMPLE_MASK`/`HS..GS`/`RASTER`/`SF`）。
- **「系统信息」`Metal 2` → `Metal: 支持` 原因**：收紧白名单漏掉了 `system_profiler`；补回 `!system_profiler` 后 `system_profiler SPDisplaysDataType` 立即恢复显示 `Metal Support: Metal 2`。
- **结论**：已回滚 `native/xe-cmd/src/nx_state_render.cpp` 与 `native/xe-cmd/README.md` 至 `m4-fix66`（保留 `NXRender.mm` 移除 `copy-who:` 的清理），当前实机 **`m4-fix66` + `gt_min=2000` + `!WindowServer`/`!Terminal`/`!System Information`/`!system_profiler`** 为最新黄金基线（`d=26–126` `avg=2.51–4.91 ms`、`exec=422–600 µs`、零色块、零 error）。

### 22.11 `m4-fix68` 热切换二分锁定罪魁 & `m4-fix69` 固化安全跳过集合（2026-12-25 21:33–21:41）

- **二分设计**（`m4-fix68`，单次重启 `WindowServer[6917]`，1 秒热读 `/Library/XeGfx/` 开关）：
  - Group 1（默认开，`noskipgeom` 关）：`3DSTATE_HS/TE/DS/STREAMOUT/GS` → **安全（完全干净无色块）**；
  - Group 2（`skipms` 开）：`3DSTATE_MULTISAMPLE` + `3DSTATE_SAMPLE_MASK` → **罪魁！**（`touch skipms` 后立刻出现随机闪烁色块，`rm -f skipms` 后立刻消失）；
  - Group 3（`skiprast` 开）：`3DSTATE_RASTER` → **安全（无色块，体感略流畅）**；
  - Group 4（`skipconst` 开）：`3DSTATE_CONSTANT_ALL`（当 `d->rt.mocs == 0`）→ **安全（无色块）**；
  - Group 5（`skipsf` 开）：`intel_get_urb_config` + `3DSTATE_SF`（当 `skip_urb`）→ **安全（无色块）**。
- **叠加验证**：Group 1 + 3 + 4 + 5 全部开启（仅保留 `MULTISAMPLE` + `SAMPLE_MASK` 这 4 DW / draw）时**完全无色块**。
  - `WindowServer[6917]` 实时采样：`enc=310–563 µs`、`exec=473–622 µs`、`vm-stat: pool_hit=18812/19778`（95.1%）、`zc_flips=17807/17807`、零 panic / 零 crash。
- **`m4-fix69`**：移除所有临时 `access("/Library/XeGfx/...")` 热切换开关，永久保留安全跳过集合（Group 1 + 3 + 4 + 5），并永久保留每笔发射 `3DSTATE_MULTISAMPLE` + `3DSTATE_SAMPLE_MASK`（仅 4 DW）。
  - 15/15 硬件回归全绿（`12/12 M3` + `test_m4_win_dirty` + `test_m4_lazy_snap` + `stress_vm_pool`，`out/m4-fix69/metal/NXMTLDriver` 构建 sha256 `066454dc...`，装机签名后 `94dacad5...`）。
  - 实机验证（`WindowServer[9698]`，`gt_min=2000`，备份 `/Library/XeGfx/backup-m1-plugin-20261225-214428-m4-fix68`）：**零色块**，桌面 `d=23.5–42.4` `enc=166–306 µs`（偶发 `484 µs`）、`exec=386–571 µs`、`avg=2.79–4.07 ms`、`vm-stat: pool_hit=6490/6986`（**92.9%**）、`rt-surf-stat=96.0%`、`shm-stat: hits=471(skip=0) byp=0 avg_cp=1.94 ms`、`r=200/0/0/0`、`0 error / 0 draw-drop / 0 shm-bypass`。
  - 后续若需深究为何跳过 `MULTISAMPLE`/`SAMPLE_MASK` 会在 `8086:7D51` 触发色块，可单独拆分二者或检查其是否充当 `NX_CMD_DRAW_NO_END_STALL` 下的隐式管线同步/状态锁存。

### 22.12 `m4-fix70..m4-fix80`：`iconservicesagent` 全链路 GPU 化、`CutIndex` 彻底修复图标破碎与 `08:21` panic（2026-12-26）

- **`m4-fix70`–`m4-fix79` 关键补齐**：
  - `m4-fix70`：`backend` 新增 `nx_bo_flink` / `nx_bo_open_flink`（XNU `'N' 0x44/0x45` 跨进程零拷贝共享 GEM BO，外来 BO 标记 `foreign=true`）；
  - `m4-fix71`–`m4-fix72`：Apple stitcher 桥接、`newBinaryArchiveWithDescriptor:` 防护、补齐 `bitCodeHash`/`label`/`externFunctionNames`；
  - `m4-fix73`：补齐 `newRenderPipelineStateWithDescriptor:options:reflection:error:` 及 2 个 `completionHandler` 重载，允许禁用 `colorAttachments[1..7]`；
  - `m4-fix74`：最小 2-RT MRT（`nx_ps_meta.color_target_count`、`kOffSurface1 = 0x1A40`、`BLEND_STATE_ENTRY[1]`、`SURFTYPE_NULL` 回退），磁盘着色器缓存升至 `NXSC-v3|mesa-26.2.5`；
  - `m4-fix75`–`m4-fix76`：`nx_air_linked_fn` / `MTLLinkedFunctions`（收集 `functions`/`privateFunctions`/`groups`）+ `specializedName` 别名（`881 → 0` 未解析 `custom_fn`）；
  - `m4-fix77`：`fragmentFunction == nil` 仅模板管线自动合成并缓存 `nx_empty_fs`（`240 → 0` 失败）；
  - `m4-fix78`–`m4-fix79`：补齐 `RT1` barrier/flush 跟踪并修正 `(hasDepth && hasStencil)` → `hasStencil` flush。
- **`m4-fix80`（图标破碎根因修复）**：
  - `native/xe-cmd/src/nx_state_render.cpp` `GFX125_3DSTATE_VF` 此前未启用 `IndexedDrawCutIndexEnable` / `CutIndex`；Metal 索引 `TriangleStrip`/`LineStrip` 始终使用 primitive restart（UInt16 `0xffff`、UInt32 `0xffffffff`），导致每段 strip 结束符被当成顶点拉出 rogue 三角形。开启后 5 张真实 `1024×1024` 图标（App Store / Safari / Terminal / Passwords / Calendar）与 `rb80_a.png` 全部无瑕疵。
  - **实机验证**（`WindowServer[1808]`、`gt_min=2000`、`zcflip=1`、白名单含 `!Spotlight` / `!iconservicesagent`，装机签名 sha256 `07b79dab...`）：
    - 用户确认：**图标不再破碎、Apps 面板日历已出现、性能略好于前版**；
    - `debug.nvaccel_iop_ok: 2473`（`h4`），采样批次全部 `r=200/0/0/0`；
    - `batch-stat`：轻载 `avg=1187us`（`max=3997us`），常规 `avg=2287–3884us`，重负载 `d=72–80 avg=5132–5554us max=20818–35048us upC=1.7–3.3(34.2–39.6MB)`；
    - `shm-stat`：`hits=174(skip=2 recopy=164 flink=8/4) miss=26 reuse=168 byp=0 held=23 bytes=245MB avg(lock=10 cp=4072 ul=8)us max=85551us(2880x1578 f=80) avg=16.8MB`——流畅度瓶颈仍在 `Antigravity Helper` 未进白名单导致的 `2880×1578` CPU `recopy` 与 `upC=34–39MB/batch`；
    - `iconservicesagent`：`0` `NativeXe: error:`、`0` `TextureIOError`、`0` `foreign-fn:`，5 分钟仅 `2` 次 `precondition failure`；
    - `Spotlight`：仍有 `3` 次 `compute encoder without dispatch`；
    - `XeGfx` 4 KiB quarantine：`ev=507,904 bad=0 leaked=0`（前一启动 `ev=2,650,112 bad=0 leaked=0`）。
- **新增内核 panic 线索（`08:21:26`）**：
  - `Kernel-2026-12-26-082126.panic`：`pmap_enter_options + 0x941` page fault（`CR2: 0xffffff8053731678`, `pid 1158: Antigravity Helper`, uptime `749s`），**发生时 `WindowServer` 未启用 GPU 加速（`iop_ok=0`）**，仅 `XeGfx 0.0.48` 加载且 `iconservicesagent` / 离线测试运行；
  - 结合 `230915` / `215406`（`pmap_recycle_page: page 0x1800xxxxx is referenced`）与 `211023`（`Zone: maps use-after-free`），而 4 KiB quarantine `bad=0`，问题指向非 4 KiB 池路径（重点排查 `wtl-scratch` `xg_vm.c` `vm_fault_quick_hold_pages()` 重叠 hold / `pmap` 映射生命周期）。

### 22.13 `m4-fix87` 离线推进与内核/同步核查（2026-12-26，软件安全模式未装机）

- **当前机器状态**：`/Library/GPUBundles/nvmtl-allow.txt` 含 `2026-12-26 09:39:57` crash guard（`-WindowServer`），`XeGfx` kext 未加载（仅 `XeGfxIntelFB 0.10.6` 与 `XeGfxAGDC 0.1.1`），`09:40` 两次 `WindowServer` 崩溃均在 `CoreDisplay_CreateDisplayForCGXDisplayDevice`（armed 后被 `-WindowServer` 拒绝的已知断言）。工作区原有未提交改动：`backend/xnu-i915/src/nx_backend_xnu.cpp`（`I915_GEM_CREATE_EXT_SET_PAT(3)`）与 `native/metal/src/NXRender.mm`（`dirtyRow` 连续 bit run 切分与最小面积合并）。
- **`m4-fix87` 改动（零警告构建至 `out/m4-fix87/metal/NXMTLDriver`，尚未装机实测）**：
  1. **P2.3 Compute / BLT 持久化复用池**（`NXMetal.h` / `NXDevice.mm` / `NXCommandBuffer.mm` / `NXBlit.mm`）：新增 `_computeStateBO`（64 KiB）、`_computeTableBO`（4 KiB）、`_computeBytesBO`（8×4 KiB）、`_computeBatchBO`（16 KiB 起按需扩容）与 `_computeCmdBuf`，消除每次 compute dispatch 与 `I915_EXEC_BLT` copy 的 `nx_bo_alloc`/`nx_bo_map`/`nx_bo_free` 与 `nx_cmd_create`/`destroy`；compute `bos[]` 从 `96` 扩至 `128` 并将静默丢弃改为 `-ENOMEM`。
  2. **P2.1 / P2.4 细节修复**（`NXCommandBuffer.mm` / `NXDevice.mm`）：`nx_ws_mark_pending` 与 `nx_vram_tag_publish` 补齐 2-RT MRT `colorTexture1`（发布前跳过已为 `_isFlink` 的外来 BO）；`NXSharedEvent nx_setSignaledValue:` 通知回调改为传回锁内快照 `_signaledValue`；`nx_state_blt.cpp` 将 `src_x + width` 等边界判断改为减法防 `uint32_t` 溢出。
  3. **CPU-only 离线回归 `tests/m4_offline_checks.cpp`**：无需 `XeGfx`，用 Mesa `gen125_pack.h` 验证 render 不变量（`full=257 dw → skipped=128 dw, -50%`；`MULTISAMPLE`/`SAMPLE_MASK` 必发；`NonPerspectiveBarycentricEnable`；`CutIndex` `0xffff`/`0xffffffff`；2-RT MRT `BT[1]=0x1a40` 与 null `SURFTYPE_NULL`；非法参数拒绝）、BLT 8B 对齐与溢出拒绝、compute 命令流与 `dirtyRow` run 切分/溢出覆盖。
- **离线验证**：`out/m4-fix87/metal/NXMTLDriver` 构建成功；`m4_offline_checks: PASS`；`m3_submit_state: PASS`。
- **只读核查结论**：
  - **P2.4（syncobj / timeline fence）**：`shim/src/xnu/xg_fd.cpp:125-170` 已实现 `DRM_IOCTL_SYNCOBJ_WAIT` / `DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT` 的 `CLOCK_MONOTONIC` → `ktime` 时钟重基准，且 `backend/xnu-i915/include/uapi/i915_drm.h:1355` 含 `DRM_I915_GEM_EXECBUFFER_EXT_TIMELINE_FENCES`；下次武装后可先探测 `I915_PARAM_HAS_EXEC_TIMELINE_FENCES` / `DRM_CAP_SYNCOBJ_TIMELINE` 再设计接入。
  - **P2.5（`xg_vm.c`）**：仓库只读 `shim/src/fbsd/xg_vm.c:1794-1838` 证实 `vm_fault_quick_hold_pages()` 在页重叠时仅给旧 run `ref_count++` 而不转移 hold 归属，导致旧 `IOMemoryDescriptor` 整段长驻 wired（与 `pmap_recycle_page` / `pmap_enter_options` panic 一致）。
  - **P3**：`native/` 中已无 `not implemented (M1)` 报错路径；`Spotlight` 的 `compute encoder without dispatch` 因 `m3_submit_state` 与 `m3_async_submit` 明确断言报错而暂保留。

### 22.14 真机 `--no-ws` 验证、`m4-fix88` P2.4 Timeline Syncobj 落地（2026-12-26 16:15）

- **能力实测（`arm-gpu.sh --no-ws`，`stage=7 agdc=1 fb=1 heads_piped=16`，`tests/m4_caps_probe.cpp`）**：
  - `I915_PARAM_CHIPSET_ID = 0x7D51 (32081)`、`HAS_EXEC_SOFTPIN = 1`、`HAS_EXEC_FENCE = 1`、`HAS_EXEC_TIMELINE_FENCES = 1`；
  - `DRM_CAP_SYNCOBJ = 1`、`DRM_CAP_SYNCOBJ_TIMELINE = 1`、`SYNCOBJ_TIMELINE_WAIT(signaled) = OK`；
  - `GEM_CREATE_EXT_SET_PAT(3) = OK`、`NX_DRM_IOCTL_GEM_FLINK('N', 0x44) = OK`。
- **P2.4 探针实测（`tests/m4_timeline_probe.cpp`）**：
  - `I915_EXECBUFFER_EXT_TIMELINE_FENCES` + `SYNCOBJ_TIMELINE_WAIT`（无 `GEM_WAIT`）：`pt=1..4` 读回全 `OK`（稳态 `exec=15–47 µs`、`wait=100–212 µs`），`SYNCOBJ_QUERY = 4`；
  - 跨引擎依赖 `RENDER(signal 5) → BLT(wait 5, signal 6)` 读回 `0xbbbb0006`（`PASS`）。
- **`m4-fix88` 改动（零警告构建至 `out/m4-fix88/metal/NXMTLDriver`，尚未装机重启 `WindowServer`）**：
  - `backend/include/nx_backend.h` / `backend/xnu-i915/src/nx_backend_xnu.cpp`：新增 `nx_device_has_timeline` / `nx_timeline_create/destroy/wait/query` 与 `nx_submit.{wait_timeline,wait_value,signal_timeline,signal_value}`（zero-init 安全，挂载 `I915_EXEC_USE_EXTENSIONS` + `TIMELINE_FENCES`）。
  - `native/metal/src/{NXMetal.h,NXDevice.mm,NXRender.mm}`：`NXDevice` 持有 `_renderTimeline` / `_renderTimelineSeq`，异步 render batch 提交触发递增 seq，`_waitQueue` 优先走 `nx_timeline_wait`（不支持时回退 `nx_wait_handle`）。
- **真机回归结果（全部 `TOTAL_FAIL=0`）**：
  - `m4-fix87`：12/12 M3 GPU 回归 **PASS**、`m3_blt_copy` **PASS**（`LIN->LIN` / `LIN->Tile4` / `Tile4->LIN` / `Tile4->Tile4 777×555` 全 `bad=0`）。
  - `m4-fix88`：`m4_backend_timeline` **PASS**（`RENDER->BLT wait=128us q=2 readback=0xbbbb0002`）、12/12 M3 GPU 回归 **PASS**。
- **尚未执行**：进一步 P2.3 逐包二分跳过不变 `3DSTATE_*`、P3 `SecurityAgent` 与 §4 剩余 UI 问题排查。
- **真机上屏验证（`m4-fix88`，`WindowServer[5322]`，2026-12-26 16:20–16:21，备份 `/Library/XeGfx/backup-m1-plugin-20261226-161626`，签名 sha256 `3d546557...`）**：
  - `m3_desktop: PASS`（`stage=7 agdc=1 fb=1 heads_piped=16 gt_min=2200 wsmark=1 iop_ok=965 zc_flips=965 timeouts=0 drop=0 fail=0`）；
  - `WindowServer`：`0 error / 0 draw-drop / 0 shm-bypass / 0 timeline fallback / 0 crash / 0 panic`，全部采样批次 `r=200/0/0/0`、`upF=0.0(0.0MB)`；
  - 稳态（`d=25.2–29.8 bo=39.0–44.1 px=30.5–37.7/6.1–8.0M cp=4.3–4.7(5.5–7.3M)`）：`enc=292–455 µs`、`exec=398–491 µs`、`wait=2722–3431 µs`、`q=2181–2868 µs`（`wsmark=1` 下 `q+wait=5977 µs`，较同 `wsmark=1` 基线 `7138 µs` 快 ~16%；`max=7.76–8.86 ms`，远低于 60 Hz 预算）、`wait-top=5260–5824 µs`、`rt-surf-stat=98.0%`（`held=20 bytes=141MB`）、`shm-stat: hits=380 byp=0 avg(lock=9 cp=3030 ul=6)us`；
  - 非 `WindowServer` 日志：仅已知 2 次 `Spotlight[5588]: compute encoder without dispatch`，`iconservicesagent` 0 error。

### 22.15 `m4-fix89` P2.2b：`copyPs` vs `BLT` 实测、批内 `dirtyRow` 复用与 `Bpld`/`Bdrk` 线索（2026-12-26 16:36）

- **`copyPs` vs `I915_EXEC_BLT` 真机基准（`tests/m4_copy_bench.m`，`8086:7D51`）**：
  - `2880×1800 ×1`: `copyPs=2330 µs`、`BLT=1410 µs`（0.61×，仅单张冷全屏 `BLT` 更快）；
  - `2880×1800 ×3`: `copyPs=2916 µs`、`BLT=3473 µs`（1.19×）；
  - `2880×1578 ×1`: `copyPs=1397 µs`、`BLT=1515 µs`（1.08×）；
  - `384×192 ×4`: `copyPs=451 µs`、`BLT=858 µs`（1.90×）；
  - `128×192 ×4`: `copyPs=421 µs`、`BLT=715 µs`（1.70×）。
  - 结论：未将批内 `copyPs` 切到 `BLT`。
- **`m4-fix89` 改动（提交 `96f41d9`，12/12 M3 + `m4_batch_snap` PASS，装机 `WindowServer[9827]` `sha256 ae7f1558...`，备份 `/Library/XeGfx/backup-m1-plugin-20261226-163514`）**：
  1. `nx_render_batch` 新增批内跨 encoder `dirtyRow` 复用（按 `_bo`/`sid`/`level`/`targetSnapshot->_bo`/`w`/`h` 校验，中间无 `reads_target` encoder 同步更新脏位；热开关 `/Library/XeGfx/nobatchsnap`）；
  2. 不相交 `copyTiles[]` 循环对 `ci + 1 < nCopy` 置 `NX_CMD_DRAW_NO_END_STALL`。
- **实机数据（`WindowServer[9827]`，`gt_min=2200`、`wsmark=1`、`zc_flips=17334/17334`、0 error / 0 crash / 0 panic）**：
  - 稳态（`d=25.4–26.0 bo=39.1–40.0 px=36.7–37.8/7.8–8.0M cp=4.4–4.5(7.0–7.3M)`）：`enc=301–379 µs`、`exec=371–448 µs`、`wait=3301–3382 µs`、`q=2727–2800 µs`、`avg=6445–6616 µs`（较 `m4-fix88` `6901–6944 µs` 快 **~5–7%**），`wait-top=5419–5678 µs`（较 `m4-fix88` `5768–6116 µs` 快 **~5–7%**）。
  - **新线索**：`sk` 仍为 `0.0`，`pipe-stat:` 证实 `fixed_frag_lpf_cpf` 的 `rd=1` 变体为 **`Tm1aBpldXc`/`TmuaBpldXc`/`TcimBdrkXc`/`TmpcXc_Idst`**（QuartzCore 用 self-read 模拟特殊混合模式），下一步可测缩小 `kSnapPad`（当前 `±64 px`）或针对非模糊 `rd=1` 变体优化拷贝面积。
- **另查明 `Antigravity` 软渲染根因**：① Chromium Seatbelt 拦截 `sysctlbyname("debug.xegfx_stage")` 导致 `!Antigravity Helper` 误判未 armed；② Seatbelt 拦截初始化 EGL/Metal（加 `--no-sandbox --use-gl=angle --use-angle=metal --ignore-gpu-blocklist` 后加载成功）；③ ANGLE/Metal `main0`（`stage=0`）在 `nx_compile.cpp:183-190` 报错 `unsupported render buffer access`（`NX_MAX_RENDER_BUFFERS=16` 不足或偏移超限）且缺 `-[NXDevice supportsSampleCount:]`。

### 22.16 `m4-fix90`：ANGLE/Metal 31 buffer 槽位、`supportsSampleCount:` 与 Skia Graphite 诊断（2026-12-26 17:51）

- **改动（提交 `0b5e7e9`，零警告构建至 `out/m4-fix90/metal/NXMTLDriver`）**：
  1. `native/nir-to-xe/include/nx_compile.h`：`NX_MAX_RENDER_BUFFERS` `16 → 31`（匹配 Metal `0..30` buffer 槽位空间，供 ANGLE/Metal 使用）；
  2. `native/xe-cmd/src/nx_state_render.cpp`：`nx_fill_constant_surfaces()` 改为紧凑打包已使用的常量 surface state（每阶段上限仍 16 个，`NX_CMD_RENDER_SLICE_STRIDE=8192` 不变）；
  3. `native/nir-to-xe/src/nx_compile.cpp`：缓存标签升至 `NXSC-v4|mesa-26.2.5`，并补充 `unsupported render buffer access` 详细字段诊断；
  4. `native/metal/src/NXDevice.mm`：补齐 `supportsSampleCount:` 与 `supportsTextureSampleCount:`（`return sampleCount == 1;`）。
- **验证与装机（17:46 正常重启后已重新 `--no-ws` 武装，`WindowServer[204]` 暂未重启）**：
  - `m4_offline_checks`: **PASS**；
  - 12/12 M3 GPU 回归 + `m4_batch_snap`: **`TOTAL_FAIL=0`**；
  - 已装机 `/Library/GPUBundles/NXMTLDriver.bundle`（签名 sha256 `7230d7b7...`，备份 `/Library/XeGfx/backup-m1-plugin-20261226-175030`），白名单已恢复 6 项。
- **隔离 `Antigravity` ANGLE/Metal 实测（`--no-sandbox --use-gl=angle --use-angle=metal --ignore-gpu-blocklist`）**：
  - **`unsupported render buffer access` 彻底消失**：Skia Graphite/Dawn 成功导入 `128×128` IOSurface、编出 `render pipeline: vs=512B ps=464B`；
  - 默认启用 Skia Graphite 时唯一新阻塞是 Dawn 无条件创建 4× MSAA（`fmt=80`/`fmt=260` `type=4 sample=4` 纹理 + `unsupported render pipeline configuration`）；
  - 追加 `--disable-features=SkiaGraphite` 后 7 秒内 **0 `NativeXe: error:` / 0 `GL error` / GPU Helper CPU `0.0%`**（尚未观察到首帧渲染日志，待重启 `WindowServer` 后用真实窗口确认出画与 `flink` 计数）。

### 22.17 `m4-fix91..92`：打通 Chromium/Electron ANGLE/Metal 硬件加速与 `flink` 零拷贝（2026-12-26 18:08）

- **`m4-fix90` 实机 `WindowServer[3217]` 验证**：
  - 17:55 按标准流程重启 `WindowServer`（`gt_min=2200`、`surface_gpu_on=1`），`m3_desktop: PASS`，稳态 `batch-stat:` `avg=6357(enc=260 exec=394 q=2687 wait=3266) max=7861 px=37.4/7.8M cp=4.5(7.2M)`，0 error / 0 draw-drop / 0 crash；截至 18:08 `iop_ok=18908`。
  - 隔离 `Antigravity` 实测发现 Electron 主进程会重写子进程 `--disable-features`，导致 3 个 Skia Graphite/Dawn 进程先在 4× MSAA 上退出后自动回退到 ANGLE/Metal（`Antigravity Helper`），并暴露 3 个 ANGLE/Metal 阻塞：
    1. `1897×` `NativeXe: unsupported vertex attribute layout or format`（多顶点缓冲）；
    2. `113×` `NativeXe: draw pipeline must match the device and color attachment format`（pipeline 创建失败级联）；
    3. `8×` `NativeXe: missing or invalid fragment sampler at index 0`；
    4. 随后暴露 `5×` `step=2`（`MTLVertexStepFunctionPerInstance`）。
- **`m4-fix91..92` 改动（零警告构建至 `out/m4-fix91/metal/NXMTLDriver`，`sha256: f45b5d43...`，备份 `/Library/XeGfx/backup-m1-plugin-20261226-180317`）**：
  1. `native/xe-cmd/include/nx_cmd.h` & `src/nx_state_render.cpp`：
     - 新增 `NX_CMD_MAX_VERTEX_BUFFERS = 16`、`nx_cmd_vertex_attribute.vb_index`、`nx_cmd_draw_3d.vertex_buffers[]/vertex_buffer_count`、`nx_cmd_vertex_buffer.step_rate`；
     - `nx_emit_vertex_elements()` 发射多条 `GFX125_VERTEX_BUFFER_STATE`（`DWordLength = 4 * vb_count - 1`，槽位 `0..15`，避开 SGVS 槽位 `31`），`3DSTATE_VF_INSTANCING` 按 VB `step_rate` 启用逐实例步进；
     - 新增 `nx_cmd_render_last_error()` 记录 `nx_cmd_render_draw` 关键 `-EINVAL` 行号/原因。
  2. `native/metal/src/NXMetal.h` / `NXDevice.mm` / `NXRender.mm`：
     - 多顶点缓冲去重收集并支持 `MTLVertexStepFunctionPerVertex` 与 `MTLVertexStepFunctionPerInstance`；
     - 缺失 fragment sampler（`nil`）时回退为 Metal 默认 sampler（`nearest` / `clamp_to_edge` / `normalized=1` / **`max_anisotropy=1`**）；
     - 补充顶点布局、pipeline 格式不匹配与 `render emit fail` 详细诊断；`job_bos` 扩至 `128`。
- **验证结果（`8086:7D51` 真机）**：
  - 12/12 M3 GPU 回归 + `m4_batch_snap`：**`TOTAL_FAIL=0`**；
  - 隔离 `Antigravity` ANGLE/Metal 实测（`--user-data-dir=/tmp/ag-gpu-live5 --no-sandbox --use-gl=angle --use-angle=metal --ignore-gpu-blocklist --disable-features=SkiaGraphite`）：
    - **0 `unsupported vertex attribute`、0 `draw pipeline must match`、0 `missing sampler`、0 `step=2`、0 `render command emit failed`、0 `GL error`**（仅剩前 3 个 Skia Graphite 进程回退前的 MSAA 日志）；
    - GPU Helper (`Antigravity Helper[7773]`) CPU 从软渲染 `49–79%` / `m4-fix90` `109.2%` 降至 **`9.3%` (+10s) → `0.0%` (+20s)**，RSS **`70 MB`**；
    - `WindowServer[3217]` `shm-stat:` **`flink` 零拷贝由 `47/46` 升至 `81/68`**（+34 次零拷贝提交，0 error / 0 draw-drop）。
  - 白名单 `/Library/GPUBundles/nvmtl-allow.txt` 已恢复 6 项基线（`SecurityAgent` 排除）。

### 22.18 阶段 A 黑名单模式、`--disable-skia-graphite` 与 `m4-fix93`（2026-12-26 18:36）

- **黑名单模式**：`/Library/GPUBundles/nvmtl-allow.txt` 切换为 `-SecurityAgent` / `Antigravity Helper` / `!*`（备份 `/Library/XeGfx/nvmtl-allow.txt.bak-pre-blacklist`）；`18:30:35` `onscreen-watch.sh` 因 120s 内两次主动重启触发一次误熔断（0 `.ips` 崩溃），已恢复黑名单并重载看护 daemon。
- **消除 `Antigravity` 启动期 3 次 Skia Graphite 崩溃**：
  - 在 `Electron Framework` 二进制字符串中发现独立开关 **`--disable-skia-graphite`**（Electron 主进程会重写子进程 `--disable-features`，但保留 `--disable-skia-graphite`）；
  - 隔离实测（`--no-sandbox --use-gl=angle --use-angle=metal --ignore-gpu-blocklist --disable-skia-graphite`）：**0 次 Graphite/Dawn 启动崩溃、0 `.ips`、0 `NativeXe: error`、0 `GL error`**；
  - 去掉 `--no-sandbox` 实测确认：`allow-listed: device for Antigravity Helper` 通过，但 Seatbelt 拦截 `nx_device_open` 导致 `GLDisplayEGL::Initialize failed`，回落软件 SwiftShader（`99.1%` CPU / `382 MB` RSS）。
- **`m4-fix93` 改动（零警告构建，13/13 GPU 回归 `TOTAL_FAIL=0`，装机备份 `/Library/XeGfx/backup-m1-plugin-20261226-183620`）**：
  1. `native/metal/src/NXMetal.h` / `NXRender.mm`：实现 `-[NXRenderCommandEncoder setFragmentSamplerState:lodMinClamp:lodMaxClamp:atIndex:]`（按 draw 覆写并钳制 `lod_min`/`lod_max` 至 `[0, 14]`）；
  2. `native/metal/src/NXTexture.mm`：实现 `-[NXTexture parentRelativeLevel]` 与 `-[NXTexture parentRelativeSlice]`（返回 `0`）；
  3. `native/metal/src/NXDevice.mm`：`initWithAcceleratorPort:` 后端打开失败同步写 `os_log` 便于排查沙箱拒绝。
- **复测结果（`Antigravity Helper[6108]`，`m4-fix93`）**：
  - **0 `protocol stub`、0 `NativeXe: error`、0 `GL error`、0 崩溃**；
  - `batch-stat:` `n=200 avg=3868–4417 µs(enc=82–121 exec=353–489 q=14–29 wait=2097–4020) max=16429–29091 px=17.0–32.1/0.0M upF=3.1–5.9(11.2–22.4MB) r=200/0/0/0`。
  - 后续性能优化线索：`Antigravity Helper` 当前 `upF=5.9(22.4MB)` + `vm-stat` `mmap=500 pool_miss=500`，可继续排查 ANGLE 上传缓冲/纹理复用以进一步降低 GPU Helper CPU。











