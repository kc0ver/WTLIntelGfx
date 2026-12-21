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
