# backend/ — 提交后端（接口 + 两个实现）

`include/nx_backend.h` 是 `native/` 到内核的唯一出口：BO 分配、映射、提交、等待。

| 目录 | 平台 | 用途 | 状态 |
|---|---|---|---|
| `linux-i915/` | Linux + i915 | M0 验证 harness：裸 `DRM_IOCTL_I915_GEM_*`，不依赖 XNU / libdrm | **可编译**：softpin 探针（`MI_STORE_DWORD_IMM` + 读回校验），compute 待 M0 后半段 |
| `xnu-i915/` | macOS + WTLIntelGfx 的 i915-on-XNU | M1 起：对接 `shim/`、`xkpi/`、`kexts/XeGfxAccel`，自写薄层 `nx_xnu_ioctl`（`'N' 0x40` + `'XGDR'`） | **真机 PASS（2026-12-21，0x7D51）**：`nx_backend.h` 的 open/alloc/map/submit；`m1_backend_submit` 读回 `0x4e580001` |

## 接口约定（v1，同步）

- `nx_device_open(node, err, errlen)`：`node` 为 `NULL` 时用 `/dev/dri/renderD128`。
- `nx_bo_alloc(d, size, err, errlen)` / `nx_bo_free(d, bo)` / `nx_bo_map(bo)` / `nx_bo_map_wb(bo)` / `nx_bo_gpu_addr(bo)` / `nx_bo_size(bo)`。
- `nx_bo_import_host(d, addr, size, err, errlen)`（M2）：把调用进程一段**页对齐、页大小整数倍**的用户内存直接包成 BO
  （`I915_GEM_USERPTR`，`flags=0`；XNU shim 上 `I915_USERPTR_UNSYNCHRONIZED` 返回 `ENOTSUPP`）。
  典型用法是 IOSurface 的页：GPU 写入后 CPU / WindowServer 直接可见，释放时不会 munmap 调用方的页。
- `nx_bo_flink(d, bo, &name, err, errlen)` / `nx_bo_open_flink(d, name, min_size, err, errlen)`（M4）：XNU 上经 `'N' 0x44/0x45` 跨进程零拷贝共享 GEM BO；外来 BO 释放时仅 `GEM_CLOSE` 并回收 ppGTT VA（不 munmap、不入复用池）。
- `nx_device_has_timeline(d)` / `nx_timeline_create` / `nx_timeline_destroy` / `nx_timeline_wait` / `nx_timeline_query`（M4 P2.4）：XNU 上基于 `DRM_IOCTL_SYNCOBJ_*` 与 `DRM_I915_GEM_EXECBUFFER_EXT_TIMELINE_FENCES`，支持跨引擎（`RENDER → BLT`）GPU 依赖链与无 `GEM_WAIT` 完成等待。
- `nx_submit_exec(d, &nx_submit{ cmd, cmd_dwords, bos, n_bos, ring }, err, errlen)`：**提交并等待完成**（第一版同步；`GEM_WAIT` 期间不持设备锁，可选 `exec_us`/`wait_us` 输出耗时）；`nx_submit_async` + `nx_wait_handle` 将 `EXECBUFFER2` 提交与 `GEM_WAIT` 拆分，供 Metal 侧双队列（`_execQueue`/`_waitQueue`）与多槽状态池异步流水线复用。
- `nx_ws_surface_mark(surface_id, pending)`：XNU 上通过 `'XGDR'` selector 1 向 `XeGfxAccel` 报告 WindowServer 对某 `IOSurface` 的写入开始/完成（`surface_id=0` 为探测，受 `debug.nvaccel_surface_gpu_on` 控制）。
- 错误：返回 `0` 或负 `-errno`。

## 命名与 BO 索引

`nx_submit.bos` 的顺序就是命令流里 BO 的编号：`xe-cmd` 写命令时用 `(bo_index, offset)` 记地址，后端在提交前用 `nx_bo_gpu_addr(bos[i])` 回填。
Linux 的 `i915_gem_exec_object2` 数组就是这个顺序；XNU 侧沿用 i915 的同一套 ioctl，所以语义一致。

## softpin（唯一提交路径）

- `nx_bo_alloc` 时后端从自己的 ppGTT VA 池分一个 48-bit 地址（页对齐、互不重叠、不复用已释放地址，直到设备关闭），`nx_bo_gpu_addr()` 返回它并且**不再变化**。
- `nx_submit_exec` 用 `EXEC_OBJECT_PINNED | EXEC_OBJECT_SUPPORTS_48B_ADDRESS`（`bo_writable` 非 NULL 时按字节数组标记 `EXEC_OBJECT_WRITE`，否则当 `has_write_mask=1` 时按 `bo_write_mask` 位掩码标记，未指定时兼容旧行为除末尾 batch 外全写；`n_bos` 上限 256），
  `eb.flags = engine | I915_EXEC_NO_RELOC`，`eb.rsvd1 = ctx_id`。
- batch 必须放在 `bos[]` 的最后一项（i915 的约定）；`cmd_dwords` 是 batch 的 dword 数。
- `nx_ring` → 引擎位：`RENDER`/`COMPUTE` → Render（`1<<0`，GPGPU 走 render 引擎），`COPY` → BLT（`3<<0`）。
- 为什么不用 relocation：Tiger Lake 之后的 i915 拒绝 relocations，XNU 上也没有 pread/pwrite 与 mmap(2)。配方见 [docs/native/findings.md](../docs/native/findings.md) §2，参考实现是 `backend/linux-i915` 和上游 `tools/xgprobe.c`。
