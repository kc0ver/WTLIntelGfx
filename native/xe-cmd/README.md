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

单颜色目标可使用 alpha 混合、独立 RGB/alpha 方程、常量混合色和颜色写掩码。索引绘制通过 `3DSTATE_INDEX_BUFFER` 和带扩展参数的 `3DPRIMITIVE` 提交 16/32 位索引及基顶点、基实例。

## 文件

| 文件 | 内容 |
|---|---|
| `include/nx_cmd.h` | `nx_cmd_buf` 的基础接口 + M2 的 `nx_cmd_state_mem` / `nx_cmd_render_target` / `nx_cmd_pipeline_3d` / `nx_cmd_draw_3d` / `nx_cmd_render_draw` / `nx_cmd_render_end` |
| `src/nx_cmd_buffer.cpp` | 动态数组 + `nx_cmd_noop` / `nx_cmd_batch_end`（**已实现**） |
| `src/nx_state_compute.cpp` | M1：compute 状态包（`PIPE_CONTROL` → `STATE_BASE_ADDRESS` → `PIPELINE_SELECT(GPGPU)` → `CFE_STATE` → `COMPUTE_WALKER` → 尾部 flush） |
| `src/nx_state_render.cpp` | M2：3D render pass 全量状态序列（见下） |
| `CMakeLists.txt` | 占位构建（本模块目前不依赖 Mesa；实际由 `native/metal/build.sh` 编译） |

## M2 的 3D 状态序列（`nx_cmd_render_draw`）

`PIPE_CONTROL` → `PIPELINE_SELECT(3D)` → `STATE_BASE_ADDRESS` → 失效 PC →
`3DSTATE_BINDING_TABLE_POOL_ALLOC` → `MI_LOAD_REGISTER_IMM(L3ALLOC)` → 4× `3DSTATE_URB_ALLOC_*` →
`3DSTATE_CONSTANT_ALL` / `MULTISAMPLE` / `SAMPLE_MASK` → `3DSTATE_VS/HS/TE/DS/STREAMOUT/GS` →
`3DSTATE_CLIP/SF/RASTER/SBE/WM/PS/PS_EXTRA` → blend / CC 指针 + `WM_DEPTH_STENCIL` / `DEPTH_BOUNDS` →
viewport / scissor 指针 → `3DSTATE_VERTEX_ELEMENTS` + `VF_STATISTICS/VF_SGVS/VF_SGVS_2/VF_INSTANCING/VF/VF_TOPOLOGY` →
`3DSTATE_BINDING_TABLE_POINTERS_VS/HS/DS/GS/PS` → `3DSTATE_DRAWING_RECTANGLE` →
`3DSTATE_PRIMITIVE_REPLICATION` → ISL depth/stencil/HiZ 空状态 → `3DPRIMITIVE` → 尾部 `PIPE_CONTROL`
（RT/depth/HDC/untyped + `DCFlush`/`TileCacheFlush`/`FlushLLC`/`L3FabricFlush`）。

状态内存（`nx_cmd_state_mem`，16 KB 页对齐 BO）布局：surface state `0x0`、CC_VIEWPORT `0x40`、
BLEND_STATE `0x80`（entry `0x84`）、COLOR_CALC_STATE `0x100`、SCISSOR_RECT `0x140`、
SF_CLIP_VIEWPORT `0x180`、绑定表 `0x1000`（entry[0] = 0）。RT surface state 由 ISL `isl_surf_fill_state_s` 生成
（`isl_view.swizzle = ISL_SWIZZLE_IDENTITY`）。

M3 离屏绘制可通过 `nx_cmd_draw_3d` 提供一块顶点缓冲、按 VS 输入顺序排列的 Float 属性，
以及一张 FS 采样纹理和 min/mag 过滤模式。VF 发出缓冲与元素状态，SBE 按 VS VUE 槽重排
FS 输入。采样纹理的 surface state 位于 `0x1c0`（绑定表 entry[1]），sampler state 位于 `0x200`。
VS 常量缓冲使用 `0x1100` 处的独立绑定表，FS 常量缓冲使用 PS 绑定表的 entry[2] 起。
命令层为各常量缓冲生成 ISL raw buffer surface state，着色器通过对应 BTI 读取。

两个必踩的坑（已修）：`3DSTATE_DRAWING_RECTANGLE` 不设就裁剪到 (0,0)..(0,0)；FS 编译时
`brw_fs_prog_key.nr_color_regions` 为 0 会让 `brw_emit_fb_writes` 走 null RT 丢弃全部像素输出（见 `native/nir-to-xe`）。

## 现在能做什么

`nx_cmd_buf` 的分配、追加、`MI_NOOP`（0x00000000）、`MI_BATCH_BUFFER_END`（0x05000000）；
`nx_cmd_emit_compute`（M1）与 `nx_cmd_render_draw` / `nx_cmd_render_end`（M2，2026-12-22 真机 PASS）。
M2 每次 draw 全量重发状态；增量状态缓存与 `xe-plan` 接入留到 M3/M4。
