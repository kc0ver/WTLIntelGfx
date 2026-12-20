# backend/ — 提交后端（接口 + 两个实现）

`include/nx_backend.h` 是 `native/` 到内核的唯一出口：BO 分配、映射、提交、等待。

| 目录 | 平台 | 用途 | 状态 |
|---|---|---|---|
| `linux-i915/` | Linux + i915 | M0 验证 harness：裸 `DRM_IOCTL_I915_GEM_*`，不依赖 XNU / libdrm | **可编译**（空 batch 提交能跑；compute 待 M0 后半段） |
| `xnu-i915/` | macOS + WTLIntelGfx 的 i915-on-XNU | M1 起：对接 `shim/`、`xkpi/`、`kexts/XeGfxAccel`，沿用上游 libdrm 补丁 | 只有说明（README） |

## 接口约定（v1，同步）

- `nx_device_open(node, err, errlen)`：`node` 为 `NULL` 时用 `/dev/dri/renderD128`。
- `nx_bo_alloc(d, size, err, errlen)` / `nx_bo_free(d, bo)` / `nx_bo_map(bo)` / `nx_bo_gpu_addr(bo)` / `nx_bo_size(bo)`。
- `nx_submit_exec(d, &nx_submit{ cmd, cmd_dwords, bos, n_bos, ring }, err, errlen)`：**提交并等待完成**（第一版同步）。
  之后 M3 再加 fence：`out_fence_fd` + `nx_sync_wait`。
- 错误：返回 `0` 或负 `-errno`。

## 命名与 BO 索引

`nx_submit.bos` 的顺序就是命令流里 BO 的编号：`xe-cmd` 写命令时用 `(bo_index, offset)` 记地址，后端在提交前用 `nx_bo_gpu_addr(bos[i])` 回填。
Linux 的 `i915_gem_exec_object2` 数组就是这个顺序；XNU 侧沿用 i915 的同一套 ioctl，所以语义一致。
