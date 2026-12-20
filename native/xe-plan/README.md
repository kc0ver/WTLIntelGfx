# native/xe-plan — Metal 状态 → 计划（骨架）

## 吃什么 / 吐什么

- 吃：`native/metal` 的编码器收集到的 Metal 状态：管线（`NXRenderPipeline` / `NXComputePipeline`）、
  绑定（buffer / texture / sampler）、render pass 的 load / store / clear / resolve、绘制或派发参数。
- 吐：`nx_plan`——有序的 op 列表（clear / dispatch / draw / copy / barrier），每条 op 带着它需要的状态块和 BO 列表，
  交给 `xe-cmd` 打包成命令流。

## 关键决定

- **第一版每次 draw / dispatch 重发全量状态**（先对再快，M4 再做增量状态缓存）。
- 对应 NativeMetal 的 `metal-plan`，但 Intel 是 immediate-mode 架构：不存在 GMEM 分块，也没有 UBWC。
  这里要做的是把 Metal 的 render pass 塌平成 `3DSTATE_*` 状态序列，把“load / store action”翻译成 clear / resolve / 无操作。
- 地址：op 里引用 BO 用 `(bo_index, offset)`，不要在这里写死 GPU 地址。
- 同步：`nx_plan_barrier` 在 M2 之后映射到 `PIPE_CONTROL`（由 `xe-cmd` 打包）。

## Metal → 计划的对应（M1 / M2 逐步落地）

| Metal | 计划 |
|---|---|
| `MTLComputeCommandEncoder` dispatch | `NX_PLAN_OP_DISPATCH`（管线 + 绑定表 + 线程组/网格尺寸） |
| render pass 的 clear（load action = Clear） | `NX_PLAN_OP_CLEAR` |
| `drawPrimitives:*` / `drawIndexedPrimitives:*` | `NX_PLAN_OP_DRAW` |
| `MTLBlitCommandEncoder` 的 copy / fill | `NX_PLAN_OP_COPY` |
| `MTLFence` / 资源 hazard | `NX_PLAN_OP_BARRIER` |

## 文件

| 文件 | 内容 |
|---|---|
| `include/nx_plan.h` | `nx_plan` 与 op 种类（骨架） |
| `src/nx_plan.cpp` | `nx_plan_create` / `nx_plan_destroy`（已实现），其余 TODO |
| `CMakeLists.txt` | 占位构建 |
