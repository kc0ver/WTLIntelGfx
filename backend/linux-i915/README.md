# backend/linux-i915 — M0 验证 harness

在 Linux 上、不碰 XNU，用裸 i915 ioctl 把提交路径跑通。同一台 Arc 130T（`8086:7D51`）笔记本引导 Linux 即可。

## 前置

- Linux 内核 ≥ 6.9（i915 对 Arrow Lake-H 7D51 的完整支持），走 **i915** 驱动（不是 `xe`）——和 WTLIntelGfx 的 i915-on-XNU 保持同一套提交 ABI。
- `/dev/dri/renderD128` 存在，用户在 `render` 组（或 root）。
- 只需要内核 uapi 头（`/usr/include/drm/i915_drm.h`）+ g++；**不依赖 libdrm**（骨架直接 `ioctl`）。

## 构建 / 运行

```bash
cd backend/linux-i915
make
./nx_i915_probe            # 或 ./nx_i915_probe /dev/dri/renderD128
```

期望输出：打印 `DRM_I915_PARAM_REVISION` 等参数，然后提交 `MI_NOOP*8 + MI_BATCH_BUFFER_END`，打印 `submit_wait: ok`。

## 文件

| 文件 | 内容 |
|---|---|
| `src/i915_device.h/.cpp` | `nx::I915Device`：open、getparam、GEM create/mmap/close、`submit_wait`（execbuffer2 + GEM_WAIT） |
| `src/main.cpp` | 探针：打开设备 → 打印参数 → 提交空 batch → 退出码 0/1 |

## 接下来（M0 后半段）

1. 把 `I915Device` 按 `backend/include/nx_backend.h` 包一层 C 接口（`nx_device_open` 等）。
2. `nx_submit_exec` 支持多 BO + 地址回填（`drm_i915_gem_exec_object2` 数组 + `offset`）。
3. `nx_ring` 映射到引擎：`I915_EXEC_RENDER`、compute 引擎（`I915_EXEC_RENDER` / engine class，按 i915 头文件为准）、`I915_EXEC_BLT`。
4. 跑 `tests/` 里的 `m0_compute_fill`（genxml 打包 compute 状态 + 读回校验）。
