# backend/xnu-i915 — 对接 WTLIntelGfx 的 i915-on-XNU（M1 实现）

这里不重写内核驱动。上游已经在内核里跑通了 i915，这里只记录新驱动要走的接缝。
细节依据：[docs/native/findings.md](../../docs/native/findings.md) §2–§3（读上游 `tools/xgprobe.c`、`docs/HOW-IT-WORKS.md`、两个 libdrm 补丁所得）。

## 上游已经有的（全部沿用，不改）

```
用户态（NXDevice / backend）
   │  ioctl（DRM_IOCTL_I915_GEM_*；WindowServer 沙盒里经 'XGDR' user client 转发）
   ▼
/dev/dri/renderD128 等 devfs 节点（或 NMXAccel 的只读 clone 实例）  shim/（fd、vm、pci、dma、sched…）
drm core / TTM / i915（drm-kmod，经 LinuxKPI）                       xkpi/ + shim/
LinuxKPI（FreeBSD）                                                   shim/
XNU（IOKit / Mach / BSD KPI）
```

- `shim/`：FreeBSD 内核 API 在 XNU 上的实现（`docs/xg_*.md` 有每个区域的说明）。
- `xkpi/`：drm-kmod overlay + `xg_i915_*` 胶水；`xg_i915_map.c` 实现 `'N' 0x40/0x41` 映射。
- `kexts/XeGfxAccel/`：accelerator（`IOAccelerator` family）+ `NMXAccel` 的 `'XGDR'` user client。
- `kexts/XeGfxIntelFB/`、`kexts/NMIntelFB/`、`kexts/XeGfxAGDC/`：framebuffer + AGDC，负责上屏。
- GuC：`compat.linuxkpi.i915_enable_guc=3` 由上游默认打开；Arrow Lake 没有 execlist 提交，必须走 GuC。

## 提交为什么只有一条路

- Tiger Lake 之后的 i915 拒绝 `pread` / `pwrite` 和 relocations；`docs/HOW-IT-WORKS.md` 明确写了这件事。
- XNU 的 kext 不能给设备节点做 `mmap(2)`：GEM 映射只能 `DRM_IOCTL_I915_GEM_MMAP_OFFSET`（`flags = I915_MMAP_OFFSET_WC`）拿 fake offset，
  再对同一个 fd 发 **`'N' 0x40`** ioctl；`'N' 0x41` 解除映射；只支持 WB/WC/UC，**GTT 类型被拒**；关闭节点会带走映射。
  - `'N' 0x40` 参数：`struct nmx_drm_mmap { uint64_t offset, size; uint32_t prot, flags; uint64_t addr /* out */; }`
  - `'N' 0x41` 参数：`struct nmx_drm_munmap { uint64_t addr, size; }`
- 所以提交写成：**softpin + `I915_EXEC_NO_RELOC`**（与 `backend/linux-i915`、上游 `tools/xgprobe.c` 完全一致）：
  1. `GEM_CREATE` 建 BO；
  2. `GEM_MMAP_OFFSET(WC)` → `'N' 0x40` 拿到 CPU 地址；
  3. `GEM_CONTEXT_CREATE` 拿 `ctx_id`；
  4. `GEM_EXECBUFFER2`：对象表最后一项是 batch；每个对象 `offset = nx_bo_gpu_addr()`（后端 VA 池分配的固定 48-bit 地址），
     `flags = EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS`（被写的加 `EXEC_OBJECT_WRITE`）；
     `eb.flags = engine | I915_EXEC_NO_RELOC`；`eb.rsvd1 = ctx_id`；`eb.batch_len = cmd_dwords * 4`；
  5. `GEM_WAIT` 等完成，CPU 读回校验。

## ioctl 怎么发：补丁版 libdrm 或 ~40 行自写

上游 `userland/patches/libdrm-macos.patch` + `libdrm-xegfx.patch` 已经做完，二选一：

1. **链接补丁版 libdrm**（`userland/scripts/build_libdrm.sh` 产物，上游装在 `/Library/GPUBundles/nvmtl/libdrm.2.dylib`）：
   - `drm_mmap()` 已改成 `drmNmxMmap()`（`'N' 0x40`）；`drmXeGfxOpen()` 在 O_RDWR 被拒时退回 O_RDONLY；
   - 所有 `drmIoctl()` 先过 `drmXeGfxRawIoctl()`：发现 fd 是只读 clone 实例（instance 位 `0x800000`、O_RDONLY）时，
     把 ioctl 转给 `NMXAccel` 服务的 `'XGDR'` user client（`0x58474452`）：
     `IOServiceOpen(IOServiceMatching("NMXAccel"), mach_task_self(), 0x58474452, &conn)`，
     `IOConnectCallScalarMethod(conn, 0, in[3] = { minor, request, 指向参数缓冲区的用户指针 }, &out /* = errno */)`（EINTR/EAGAIN 重试）。
   - 内核侧 `IOAccelXeGfxDRMClient` → `xgDrmIoctl` → `xg_fd_remote_ioctl()`：校验调用进程就是打开该 DRM 实例的进程（否则 EBADF），
     按 `IOCPARM_LEN` copyin/copyout 后走正常 ioctl 分发。所以 **`drv` 不用改**，`EXECBUFFER2` / `GEM_WAIT` / `MMAP_OFFSET` 都能过。
2. **不链 libdrm，自写薄层**（推荐放进 `backend/xnu-i915/src/nx_xnu_ioctl.cpp`，约 40 行）：
   `nx_xnu_open()` 先试 O_RDWR，失败退回 O_RDONLY；`nx_xnu_ioctl(fd, req, arg)` 在只读 clone fd 上走上面的 `IOServiceOpen` + `IOConnectCallScalarMethod`，
   其余情况直接 `ioctl(2)`。`nx_bo_map` 在 `GEM_MMAP_OFFSET` 后发 `'N' 0x40`（而不是 `mmap(2)`），`nx_bo_unmap` 发 `'N' 0x41`。

注意：`'N' 0x40 / 0x41` 不在 libdrm 的枚举里，自写层里直接 `_IOWR('N', 0x40, struct nmx_drm_mmap)` / `_IOW('N', 0x41, struct nmx_drm_munmap)`。
上游源码：`shim/` 之外的 `xkpi/src/i915/xg_i915_map.c`、`userland/patches/libdrm-xegfx.patch`（新增文件 `xf86drm_xegfx.c`）、`tools/xgprobe.c`（可编译运行的参考）。

## M1 要做的

1. **实现 `backend/include/nx_backend.h`**（新文件 `src/nx_backend_xnu.cpp` + `src/nx_xnu_ioctl.cpp`）：
   - `nx_device_open`：按上面第 1 或第 2 种方式打开 render node；失败信息写进 `err`；
   - `nx_bo_alloc/free/map/gpu_addr`：`GEM_CREATE` + VA 池挑地址（48-bit、页对齐）+ `GEM_MMAP_OFFSET` + `'N' 0x40` + `GEM_CLOSE`；
   - `nx_submit_exec`：建一次 context（放 `nx_device` 里），`EXECBUFFER2`（softpin + NO_RELOC，batch 最后）+ `GEM_WAIT`；
   - 全部 `ioctl` 走 `nx_xnu_ioctl()`；编译时定义 `NX_XNU`，别把 Linux 的 `mmap(2)` 路径带进来。
2. **accelerator port**：`NXDevice -initWithAcceleratorPort:` 拿到的 port 传给后端（M1 先存着，M2 用于 IOSurface / present）。
3. **进程内冒烟**：参考 `userland/tools/mtlprobe.m` 的 `NM_TEST_PLUGIN` 模式——`dlopen` 插件后直接
   `[[NXDevice alloc] initWithAcceleratorPort:]`（服务 `NMXAccel`），不装系统即可跑 `m1_metal_compute`（见 findings §4）。
4. **present**（M2）：沿用上游上屏链。Arrow Lake-H（7D51）当前是拷贝上屏（上游 issue #14）；先照做，flip 以后再说。

## 不要做的

- 不要改 `shim/`、`xkpi/`、`kexts/`：能跑的内核栈先别动。
- 不要再引入 Vulkan / ANV：`plugin/`、`translator/` 是 legacy，只读参考。
- 第一版不要碰 sync_file / dma-buf fd：上游用管道 fd 做替身（`'N' 0x42/0x43` 搬运 fence），不能跨进程共享、不能 `poll()`、不能 merge。
  v1 同步提交用 `GEM_WAIT` 即可，M3 做异步再评估。

## 会踩到的点（上游已验证）

- 沙盒：WindowServer 不能直接开 `/dev/dri`，必须走 accelerator 的 IOKit 通道；且转发校验“调用者 == 打开 DRM 实例的进程”。
- 缓存模式：`GEM_MMAP_OFFSET` 用 `I915_MMAP_OFFSET_WC`；XNU 下映射只支持 WB/WC/UC，GTT 被拒。
- `OSKextRequestResource` 不读 aux KC 里的 Resources，所以 GuC 固件是链进 kext 的——不用动。
- 内存：核显共享系统内存；`MTLStorageModeShared/Private` 都是普通 GEM BO。
- 上游一致性教训（`CHANGELOG.md`）：非 WindowServer 进程写 IOSurface 的命令缓冲区必须在 commit 时等待完成，否则桌面横纹；
  纹理 barrier 要刷新 self-read 快照（见 findings §6）。都是 `NXCommandBuffer` 的语义，不改内核。