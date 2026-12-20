# native/xe-cmd — genxml 命令流（骨架）

## 吃什么 / 吐什么

- 吃：`xe-plan` 的计划（管线、surface、绑定表、绘制/派发参数、BO 列表）。
- 吐：一段 dword 命令流（`nx_cmd_buf`）——直接喂给 `nx_submit_exec` 的 `cmd / cmd_dwords`。

## 原则

- 所有状态包的字段布局**只用 Mesa `src/intel/genxml/` 生成的 `genX_*_pack()` 与结构体**，不手写寄存器位域。
- genxml 的 gen 版本按 `nx_devinfo` 选（Xe-LPG / graphics 12.70 那一代）。
- 设备地址一律先记成 `(bo_index, offset)`，提交前按 BO 的 GPU 地址统一 patch。

## 命令类别（M0 → M3 逐步补齐）

| 阶段 | 内容 |
|---|---|
| 通用 | `STATE_BASE_ADDRESS`、`PIPELINE_SELECT`、`MI_*`、`PIPE_CONTROL`（barrier） |
| compute（M0） | `MEDIA_VFE_STATE`、`MEDIA_CURBE_LOAD`、`MEDIA_INTERFACE_DESCRIPTOR_LOAD`、`GPGPU_WALKER` |
| 3D（M2） | `3DSTATE_VS/HS/DS/GS/PS`、`3DSTATE_VF*`、`3DSTATE_VERTEX_ELEMENTS`、`3DSTATE_VERTEX_BUFFERS`、`3DSTATE_INDEX_BUFFER`、surface state / 绑定表、`3DSTATE_SAMPLER_STATE_POINTERS_*`、`3DSTATE_BLEND_STATE_POINTERS`、`3DSTATE_CC_STATE_POINTERS`、`3DSTATE_DEPTH_STENCIL_STATE_POINTERS`、`3DSTATE_*_RT`、`3DPRIMITIVE` |
| 布局（M4） | Tile4 / CCS 的 surface state |

参考实现：ANV 的 `genX_pipeline.c` / `genX_gfx_state.c` 发出的状态序列可以逐字节对照。

## 文件

| 文件 | 内容 |
|---|---|
| `include/nx_cmd.h` | `nx_cmd_buf` 的基础接口 |
| `src/nx_cmd_buffer.cpp` | 动态数组 + `nx_cmd_noop` / `nx_cmd_batch_end`（**已实现**） |
| `CMakeLists.txt` | 占位构建（本模块目前不依赖 Mesa） |

## 现在能做什么

`nx_cmd_buf` 的分配、追加、`MI_NOOP`（0x00000000）、`MI_BATCH_BUFFER_END`（0x05000000）。
genxml 的 `nx_state_*.cpp` 与地址回填在 M0 里加。
