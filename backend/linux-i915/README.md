# backend/linux-i915 — M0 验证 harness

在 Linux 上、不碰 XNU，用裸 i915 ioctl 把提交路径跑通。同一台 Arc 130T（`8086:7D51`）笔记本引导 Linux 即可。
提交配方与 XNU 上的 `tools/xgprobe.c`（XeGfx 在 i915-on-XNU 跑通的第一个用户态客户端）**逐步对齐**，只有 mmap 不同（Linux 直接用 `mmap(2)`）：
改为 softpin 之后，这里跑通的 batch 可以原样搬到 `backend/xnu-i915`。

## 前置

- Linux 内核 ≥ 6.9（i915 对 Arrow Lake-H 7D51 的完整支持），走 **i915** 驱动（不是 `xe`）——和 WTLIntelGfx 的 i915-on-XNU 保持同一套提交 ABI。
- `/dev/dri/renderD128` 存在，用户在 `render` 组（或 root）。
- 只需要内核 uapi 头（`/usr/include/drm/i915_drm.h`）+ g++（C++20）；**不依赖 libdrm**。

## 构建 / 运行

```bash
cd backend/linux-i915
make
./nx_i915_probe            # 或 ./nx_i915_probe /dev/dri/renderD128
```

## 探针做什么

1. `open` → `I915_PARAM_CHIPSET_ID`（期望 `0x7d51`）、`I915_PARAM_REVISION`、`I915_PARAM_HAS_EXEC_SOFTPIN`；
2. `DRM_IOCTL_I915_QUERY` / `DRM_I915_QUERY_ENGINE_INFO` 枚举引擎（至少要有 `class 0 (render)`）；
3. `GEM_CONTEXT_CREATE` 建 context；`GEM_CREATE` 建两个 4 KB BO（target 在 `0x200000`、batch 在 `0x100000`）；
4. `GEM_MMAP_OFFSET`（`I915_MMAP_OFFSET_WC`）+ `mmap(2)` 映射；
5. batch：`MI_STORE_DWORD_IMM(target, 0x4e580001)` + `MI_BATCH_BUFFER_END`（6 个 dword）；
6. `EXECBUFFER2`：对象表 `{ target: PINNED|48B|WRITE, batch: PINNED|48B }`（batch 最后），
   `flags = I915_EXEC_RENDER | I915_EXEC_NO_RELOC`，`rsvd1 = ctx`，`batch_len = 24`；
7. `GEM_WAIT`（batch，2 s），然后 CPU 读回 `target[0]` 比对。

## 期望输出（0x7D51 真机）

**2026-12-20 已在 0x7D51 真机验证通过**：`softpin : 1`、`revision : 0x3`、render/copy/video/video-enhance 引擎、`readback : 0x4e580001 ok`、`submit_wait: ok`，退出码 0。完整日志见 [docs/native/m0-run.md](../../docs/native/m0-run.md)。

```
chipset    : 0x7d51  (Arc 130T / Arrow Lake-H)
revision   : 0x3
softpin    : 1
engine     : class 0 (render) instance 0
engine     : class 1 (copy) instance 0
engine     : class 2 (video) instance 0
engine     : class 2 (video) instance 1
engine     : class 3 (video-enhance) instance 0
engine     : class 4 (other) instance 0
readback   : 0x4e580001 ok
submit_wait: ok
```

退出码 0 仅当 `softpin = 1`、有 render 引擎、读回值等于 `0x4e580001`。任何一步失败打印 `nx_i915_probe: …` 到 stderr 并返回 1。
（在没有 GPU 节点的机器上会在第 1 步报 `open /dev/dri/renderD128: No such file or directory`，属预期。）

## 文件

| 文件 | 内容 |
|---|---|
| `src/i915_device.h/.cpp` | `nx::I915Device`：`open`、`get_param`、`bo_create`、`bo_map`（`GEM_MMAP_OFFSET` + `mmap`）、`bo_unmap`、`bo_close`、`query_engines`、`context_create/destroy`、`exec_softpin`、`wait` |
| `src/main.cpp` | 探针：参数 / 引擎 → context → BO → batch → softpin exec → wait → 读回校验（对应 `tests/README.md` 的 `m0_submit`） |

## 接下来（M0 后半段）

1. 把 `I915Device` 按 `backend/include/nx_backend.h` 包一层 C 接口（`nx_device_open` 等）；`nx_bo_alloc` 管 VA 池，`nx_bo_gpu_addr` 返回固定地址。
2. `nx_submit_exec` 接多 BO（`ExecBo` 数组 + `EXEC_OBJECT_WRITE` 标记，batch 放最后）。
3. `nx_ring` 映射到引擎：`RENDER`/`COMPUTE` → `Engine::Render`（GPGPU 走 render 引擎），`COPY` → `Engine::Copy`（BLT）；Video / VideoEnhance 留给 M3 之后的异步队列。
4. 跑 `tests/` 里的 `m0_compute_fill`（genxml 打包 compute 状态 + 读回校验）。
