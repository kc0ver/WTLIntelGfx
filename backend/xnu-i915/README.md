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

## M1 实现（2026-12-21 真机 PASS）

文件：

| 文件 | 内容 |
|---|---|
| `src/nx_xnu_ioctl.h/.cpp` | `nx_xnu_open`（O_RDWR → 沙盒拒绝时退 O_RDONLY）、`nx_xnu_ioctl`（只读 clone 节点转 `NMXAccel` `'XGDR'` method 0，其余直接 `ioctl(2)`）、`NX_DRM_IOCTL_MMAP/MUNMAP` 结构 |
| `src/nx_backend_xnu.cpp` | `nx_device_open/close`、`nx_bo_alloc/free/map`、`nx_bo_gpu_addr/size`、`nx_submit_exec`（softpin + `I915_EXEC_NO_RELOC` + 末尾 batch + `GEM_WAIT`） |
| `include/uapi/{drm.h,i915_drm.h,drm_mode.h}` | Mesa 26.2.5 `include/drm-uapi` 的 UAPI 头（MIT/BSD 原许可保留），避免 macOS 依赖 libdrm |
| `Makefile` | 构建 `libnxbackend_xnu.a` |

实现要点：

- `nx_device_open`：`GETPARAM(CHIPSET_ID/HAS_EXEC_SOFTPIN)` 后建一次 context；VA 池从 `0x200000` 起、1 MiB 对齐（Tile4 深度/模板 surface 的 ISL 基址对齐要求 1 MiB），分配后 `nx_bo_gpu_addr()` 固定；`nx_bo_free` 在 `GEM_CLOSE` 成功后将 `[gpu_va, va_size)` 归还 `std::map` 双向合并 free-list，末尾相邻空闲段直接回退 `next_va`。
- `nx_bo_map`：`GEM_MMAP_OFFSET(I915_MMAP_OFFSET_WC)` → 对同一 fd 发 `'N' 0x40`；`nx_bo_map_wb`：`I915_MMAP_OFFSET_WB`（`shm` staging BO 专用，冷映射快 ~2×、无 `clflush` GPU 读取一致）；`nx_bo_free` 复用已映射 `WC` BO（上限 `128` 项 / `192 MiB` / 单项 `<= 16 MiB`），淘汰或关闭时发 `'N' 0x41` 再 `GEM_CLOSE`。`nx_bo_flink`/`nx_bo_open_flink` 走 `'N' 0x44/0x45`（`XeGfx.kext` 侧直接调 `drm_gem_flink_ioctl`/`drm_gem_open_ioctl`），支持 `renderD128` 与 `'XGDR'` 跨进程零拷贝共享（外来 BO 标记 `foreign=true`）。所有 `vm_map` 变更 ioctl（`MMAP`/`MUNMAP`/`GEM_CREATE`/`GEM_USERPTR`/`GEM_CLOSE`/`MMAP_OFFSET`/`GEM_FLINK`/`GEM_OPEN`）统一由进程级 `g_nx_vm_lock` 串行化（严格位于 `d->lock` 内层），规避 `XeGfx 0.0.48` `xg_vm_map_ranges` 并发 UAF。
- `nx_submit_exec`：`bos[]` 最后一项是 batch；命令从 `s->cmd` 拷进 batch BO，`EXECBUFFER2` 的 `flags = engine | I915_EXEC_NO_RELOC`、`rsvd1 = ctx_id`，随后 `GEM_WAIT`（5 s）。
- timeline syncobj（P2.4，`8086:7D51` 真机 PASS）：`nx_device_open` 探测 `I915_PARAM_HAS_EXEC_TIMELINE_FENCES` 与 `DRM_CAP_SYNCOBJ_TIMELINE`；支持时提供 `nx_timeline_create/destroy/wait/query`，并在 `nx_submit_async` 通过 `I915_EXEC_USE_EXTENSIONS` 挂载 `DRM_I915_GEM_EXECBUFFER_EXT_TIMELINE_FENCES`（支持跨引擎 `RENDER → BLT` 依赖与无 `GEM_WAIT` 等待）。
- 线程安全（2026-12-25 更新）：`nx_device` 的递归 `pthread_mutex_t` 仅保护 `next_va` / `free_va` 分配回收、`bo->map` 惰性映射与 `EXECBUFFER2` 提交串行化；`GEM_CREATE` / `GEM_USERPTR` / `GEM_CLOSE` / `MUNMAP` / `GEM_WAIT` 均在锁外执行，避免 GPU 等待阻塞 WindowServer 主线程的资源分配与导入。
- WindowServer 完成标记：`nx_xnu_ws_surface_mark` / `nx_ws_surface_mark` 复用 `'XGDR'` 连接的 selector 1（`in[2] = { surface_id, pending }`），与 `XeGfxAccel` 的 `debug.nvaccel_surface_gpu_on` 配合。
- `NX_RING_RENDER/COMPUTE → I915_EXEC_RENDER`，`NX_RING_COPY → I915_EXEC_BLT`。v1 不给 BO 加 `EXEC_OBJECT_WRITE`（接口没有写标记），同步 `GEM_WAIT` 后读回。
- accelerator port：`NXDevice -initWithAcceleratorPort:` 保存 port 并交给 `nx_device_open`（M2 再用于 IOSurface / present）。

验证：

```bash
make -C backend/xnu-i915
# 需要已加载 XeGfx 内核栈（NMXAccel + /dev/dri/renderD128）：
NX_OUT=... bash tests/build_m1.sh
$NX_OUT/m1_backend_submit
```

`m1_backend_submit` 用同一套 `nx_backend.h` 接口做 `MI_STORE_DWORD_IMM` 读回（期望 `0x4e580001`）；`m1_metal_compute` 跑完整 Metal compute（见 `tests/README.md`）。

**真机结果（2026-12-21，0x7D51）**：`m1_backend_submit` 输出 `readback: 0x4e580001 ok`、`submit_wait: ok`（退出码 0）；`m1_metal_compute` 通过 backend 提交 compute 并读回 `0 of 1024 wrong`。详见 `docs/native/m1-run.md`。

## M1 之后（未做）

- present（M2）：沿用上游上屏链；Arrow Lake-H（7D51）当前拷贝上屏（上游 issue #14）。
- 真正的异步 fence / 资源写标记（M3/M4）：接口再扩；当前 `nx_submit_exec` 仍在内部 `GEM_WAIT`，命令缓冲的异步提交由 Metal 侧串行队列实现。

## 不要做的

- 不要改 `shim/`、`xkpi/`、`kexts/`：能跑的内核栈先别动。
- 不要再引入 Vulkan / ANV：`plugin/`、`translator/` 是 legacy，只读参考。
- 第一版不要碰 sync_file / dma-buf fd：上游用管道 fd 做替身（`'N' 0x42/0x43` 搬运 fence），不能跨进程共享、不能 `poll()`、不能 merge。
  v1 同步提交用 `GEM_WAIT` 即可，M3 做异步再评估。

## 会踩到的点（上游已验证）

- 单批 BO 上限：`nx_submit_async` 支持最多 `512` 个 BO（`<= 128` 走栈数组，`> 128` 动态分配；已在 `8086:7D51` 实测 `256/300/384/512` 均 `OK`）。
- 沙盒：WindowServer 不能直接开 `/dev/dri`，必须走 accelerator 的 IOKit 通道；且转发校验“调用者 == 打开 DRM 实例的进程”。
- 缓存模式：`GEM_MMAP_OFFSET` 用 `I915_MMAP_OFFSET_WC`；XNU 下映射只支持 WB/WC/UC，GTT 被拒。
- `OSKextRequestResource` 不读 aux KC 里的 Resources，所以 GuC 固件是链进 kext 的——不用动。
- 内存：核显共享系统内存；`MTLStorageModeShared/Private` 都是普通 GEM BO。
- 上游一致性教训（`CHANGELOG.md`）：非 WindowServer 进程写 IOSurface 的命令缓冲区必须在 commit 时等待完成，否则桌面横纹；
  纹理 barrier 要刷新 self-read 快照（见 findings §6）。都是 `NXCommandBuffer` 的语义，不改内核。