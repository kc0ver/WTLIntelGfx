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

支持 2 个 color render target（`nx_cmd_draw_3d.has_rt1` / `rt1` / `blend1`，`kOffSurface1 = 0x1A40` 与 `BLEND_STATE_ENTRY[1]`，未绑定时回填 `SURFTYPE_NULL`）及 alpha 混合、独立 RGB/alpha 方程、常量混合色和颜色写掩码。索引绘制通过 `3DSTATE_INDEX_BUFFER` 和带扩展参数的 `3DPRIMITIVE` 提交 16/32 位索引及基顶点、基实例，并在 `3DSTATE_VF` 开启 Metal primitive restart（`IndexedDrawCutIndexEnable = true`，`CutIndex = 0xffff` / `0xffffffff`）。

## 文件

| 文件 | 内容 |
|---|---|
| `include/nx_cmd.h` | `nx_cmd_buf` 的基础接口 + M2 的 `nx_cmd_state_mem` / `nx_cmd_render_target` / `nx_cmd_pipeline_3d` / `nx_cmd_draw_3d` / `nx_cmd_render_draw` / `nx_cmd_render_last_error` / `nx_cmd_render_end`，M3 的 `nx_cmd_texture_layout` / `nx_cmd_texture_level` / `nx_cmd_tile4_layout`，以及 P2/M4 Copy 引擎的 `nx_cmd_blt_surface` / `nx_cmd_blt_copy_params` / `nx_cmd_blt_copy` / `nx_cmd_blt_end` |
| `src/nx_cmd_buffer.cpp` | 动态数组 + `nx_cmd_reset` / `nx_cmd_noop` / `nx_cmd_batch_end`（**已实现**） |
| `src/nx_state_compute.cpp` | M1：compute 状态包（`PIPE_CONTROL` → `STATE_BASE_ADDRESS` → `PIPELINE_SELECT(GPGPU)` → `CFE_STATE` → `COMPUTE_WALKER` → 尾部 flush） |
| `src/nx_state_render.cpp` | M2：3D render pass 全量状态序列（见下） |
| `src/nx_state_blt.cpp` | P2/M4：Copy/BLT 引擎（`I915_EXEC_BLT`、`GFX125_XY_BLOCK_COPY_BLT` + `MI_FLUSH_DW` + 8B 对齐结束，支持 linear ↔ Tile4 与子矩形拷贝；须 8B 对齐否则 i915 返回 `-EINVAL`） |
| `CMakeLists.txt` | 占位构建（本模块目前不依赖 Mesa；实际由 `native/metal/build.sh` 编译） |

## M2 的 3D 状态序列（`nx_cmd_render_draw`）

`PIPE_CONTROL` → `PIPELINE_SELECT(3D)` → `STATE_BASE_ADDRESS` → 失效 PC →
`3DSTATE_BINDING_TABLE_POOL_ALLOC` → `MI_LOAD_REGISTER_IMM(L3ALLOC)` → 4× `3DSTATE_URB_ALLOC_*` →
`3DSTATE_CONSTANT_ALL` / `MULTISAMPLE` / `SAMPLE_MASK` → `3DSTATE_VS/HS/TE/DS/STREAMOUT/GS` →
`3DSTATE_CLIP/SF/RASTER/SBE/WM/PS/PS_EXTRA` → blend / CC 指针 + `WM_DEPTH_STENCIL` / `DEPTH_BOUNDS` →
viewport / scissor 指针 → `3DSTATE_VERTEX_ELEMENTS` + `VF_STATISTICS/VF_SGVS/VF_SGVS_2/VF_INSTANCING/VF/VF_TOPOLOGY` →
`3DSTATE_BINDING_TABLE_POINTERS_VS/HS/DS/GS/PS` → `3DSTATE_DRAWING_RECTANGLE` →
`3DSTATE_PRIMITIVE_REPLICATION` → ISL depth/stencil（无附件时为空的 `3DSTATE_DEPTH_BUFFER` /
`3DSTATE_STENCIL_BUFFER` / `3DSTATE_HIER_DEPTH_BUFFER` / `3DSTATE_CLEAR_PARAMS`；有附件时为 Tile4 surface）→
`3DPRIMITIVE` → 尾部 `PIPE_CONTROL`（RT/depth/HDC/untyped + `DCFlush`/`TileCacheFlush`/`FlushLLC`/`L3FabricFlush`）。

状态内存（`nx_cmd_state_mem`，64 KB 页对齐 BO）布局：RT surface state `0x0`、CC_VIEWPORT `0x40`、
BLEND_STATE `0x80`（entry `0x84`）、COLOR_CALC_STATE `0x100`、SCISSOR_RECT `0x140`、
SF_CLIP_VIEWPORT `0x180`、采样纹理 surface state 32×64B `0x200`、sampler state 16×16B `0xa00`、
border color state 16×64B `0xc00`、VS 常量 surface state 16×64B `0x1000`、PS 常量 surface state 16×64B `0x1400`、PS 绑定表 `0x1800`、VS 绑定表 `0x1900`、RT1 surface state `0x1A40`。RT surface state 由 ISL `isl_surf_fill_state_s` 生成
（`isl_view.swizzle = ISL_SWIZZLE_IDENTITY`）。

M3 离屏绘制可通过 `nx_cmd_draw_3d` 提供最多 `NX_CMD_MAX_VERTEX_BUFFERS`（16）块顶点缓冲（`vertex_buffers[]` + `vertex_buffer_count`，`0` 时兼容单块 `vertex_buffer`；支持 `step_rate` 逐实例步进并写入 `3DSTATE_VF_INSTANCING`）、按 VS 输入顺序排列的 Float、UChar4Normalized 或 UShort2 属性（带 `vb_index`）、
最多 16 张 FS 采样纹理（每个槽带 BTI）、最多 16 个 sampler（含 min/mag/mip 过滤、各轴地址模式、
border color、anisotropy、LOD 钳制与 bias）、深度/模板附件与动态状态。
VF 发出缓冲与元素状态。`nx_cmd_vertex_attribute.format` 描述属性格式，UChar4Normalized 使用
`ISL_FORMAT_R8G8B8A8_UNORM`，UShort2 使用 `ISL_FORMAT_R16G16_UINT`（缺失分量填 `VFCOMP_STORE_1_INT`）。SBE 按 VS VUE 槽重排 FS 输入，并为 point coordinate 设置硬件生成位。
缓冲区纹理视图在 `nx_cmd_render_target` 中保留 BO 基址、视图偏移与 BO 大小，surface state 以
ISL 返回的对齐和大小约束该视图。`nx_cmd_volume_layout` 返回单 mip 3D 线性纹理的行距和切片间距。
采样纹理 surface state 从 `0x200` 起按使用顺序紧凑排列，绑定表项由 `texture_bti[slot]` 决定。
`3DSTATE_SAMPLER_STATE_POINTERS_PS` 指向 32 B 对齐的 `0xa00`，每个 `SAMPLER_STATE` 占 4 dwords，槽地址为 `0xa00 + 16*slot`。
`ClampToZero` / `ClampToBorderColor` 使用 `TCM_CLAMP_BORDER` 与 `0xc00 + 64*slot` 处的 border color。
VS/FS 常量缓冲各用独立绑定表，`nx_cmd_constant_buffer.bti` 给出表项；命令层为每个常量缓冲生成
ISL raw buffer surface state（VS 在 `0x1000`，PS 在 `0x1400`），着色器通过对应 BTI 读取。

颜色/采样 surface：`nx_cmd_render_target` 增加 `dim_1d` / `array_len`，格式除 BGRA8/RGBA8 外还支持 `NX_CMD_RT_BGR10A2`（`ISL_FORMAT_B10G10R10A2_UNORM`）、`NX_CMD_FMT_RGB10A2`（`ISL_FORMAT_R10G10B10A2_UNORM`）、`NX_CMD_TEX_R32F`、sRGB 变体与一组 R/RG/RGBA 的 8/16/32 位 unorm/float/uint 格式（整数格式不能做渲染目标）；1D array 走 ISL `ISL_SURF_DIM_1D`（行距由 ISL 计算，128B 对齐）。
采样纹理的 surface state 按使用顺序紧凑编号（不再用 Metal 槽号当偏移），绑定表项仍由 `texture_bti[slot]` 决定；状态内存从 16 KB 扩到 64 KB（`NX_CMD_STATE_MEM_SIZE`），绑定表项数仍受 `BindingTableEntryCount`（5 bit，最多 31 项）限制。`nx_cmd_draw_3d` 支持独立 scissor 矩形（`have_scissor`），未设置时 scissor 等于 viewport。

Mipmap：`nx_cmd_render_target.levels` 给出底层线性 2D surface 的 mip 级数（0/1 = 单级）。
`nx_cmd_texture_layout()` 用 ISL 计算 linear 2D mip 链的总字节数、行距与各级偏移/宽高（`nx_cmd_texture_level`），
Metal 侧按同一份布局分配 BO、读写各级；采样 surface state 用 `init.levels = levels`、`view.levels = levels`
（ISL 写 `MIPCountLOD = levels - 1`、`SurfaceMinLOD = 0`、`MipTailStartLOD = levels`），渲染目标视图固定
`view.levels = 1`、`view.base_level = 0`。sampler state 的 `MipModeFilter` / `MinLOD` / `MaxLOD` / `TextureLODBias`
对应 Metal 的 mipFilter / lodMinClamp / lodMaxClamp / lodBias。

深度/模板：`nx_cmd_depth_stencil` 描述格式（D32F、D16、S8、D32F+S8、D24S8、D16+S8）、
depth/stencil Tile4 基址、深度比较/写使能、各面模板操作/掩码/参考值以及 depth bounds。
`3DSTATE_WM_DEPTH_STENCIL` 在 Gen12+ 直接携带深度/模板动态状态，`3DSTATE_DEPTH_BOUNDS` 携带 bounds；
附件由 ISL `emit_depth_stencil_hiz_s` 发出（暂不启用 HiZ）。深度/模板纹理 BO 由
`nx_cmd_depth_surface_size()` 按同一 ISL 描述计算，基址需 1 MiB 对齐（见 backend VA 对齐）。

三个必踩的坑（已修）：`3DSTATE_DRAWING_RECTANGLE` 不设就裁剪到 (0,0)..(0,0)；FS 编译时
`brw_fs_prog_key.nr_color_regions` 为 0 会让 `brw_emit_fb_writes` 走 null RT 丢弃全部像素输出（见 `native/nir-to-xe`）；
FS 使用非透视插值（`BIM_LINEAR_*` / `uses_nonperspective_interp_modes`）时必须在 `3DSTATE_CLIP` 置
`NonPerspectiveBarycentricEnable = true`，否则硬件重心坐标失效，QuartzCore 内容层与桌面会出现 8×8 均匀色块花屏。

## 现在能做什么

`nx_cmd_buf` 的分配、追加、`MI_NOOP`（0x00000000）、`MI_BATCH_BUFFER_END`（0x05000000）；
`nx_cmd_emit_compute`（M1；M3 补齐 `slm_bytes` → `SharedLocalMemorySize` 与 `uses_barrier` → `NumberOfBarriers = BARRIER_SIZE_B1`、`BarrierEnable = false`，匹配 ANV GFX12.5/12.7）与 `nx_cmd_render_draw` / `nx_cmd_render_end`（M2，2026-12-22 真机 PASS）。
`nx_cmd_render_draw` 支持 `batch_flags`（`NX_CMD_DRAW_NO_FABRIC_FLUSH` 跳过批内非末尾的 DC/Tile/LLC/L3Fabric flush，
`NX_CMD_DRAW_NO_PIPELINE_SELECT` 跳过批内重复的 `PIPELINE_SELECT(3D)`、`L3ALLOC` 与批内不变的固定功能包（`CONSTANT_ALL`（当 `rt.mocs == 0`）、`HS/TE/DS/STREAMOUT/GS`、`RASTER`；注：`3DSTATE_MULTISAMPLE` 与 `3DSTATE_SAMPLE_MASK` 经 `m4-fix68` 真机二分证实跳过会在 `8086:7D51` 触发随机闪烁色块，必须每笔保留发射），
`NX_CMD_DRAW_SKIP_SBA_BTPA` 在共享状态池（`nx_cmd_state_mem.pool_gpu_addr` / `pool_size` / `pool_offset`）
且 `instr_base` / `instr_pages` 覆盖范围未变时跳过重复的 `STATE_BASE_ADDRESS` 与 `BINDING_TABLE_POOL_ALLOC`，
`NX_CMD_DRAW_NO_END_STALL` 在下一笔不采样本 draw 目标时跳过尾部 RT/HDC/Depth/Untyped stall，
`NX_CMD_DRAW_SKIP_URB_ALLOC` 在批内（且带 `NO_PIPELINE_SELECT`）`VS urb_entry_size` 与上一笔相同时跳过 `intel_get_urb_config`、`3DSTATE_URB_ALLOC_*` 与 `3DSTATE_SF`），
共享状态池切片步长为 `NX_CMD_RENDER_SLICE_STRIDE`（8 KB，2 MiB 池可容纳 256 笔 draw）；
跨 encoder 合并时按 RAW/WAR 依赖（含 `IOSurfaceID` 别名）使用 `nx_cmd_render_barrier` 插入轻量 RT/depth/HDC/untyped + texture cache 失效屏障，
并在 `VS urb_entry_size` 变化时重发 `3DSTATE_URB_ALLOC_*`（`VSURBEntryAllocationSize` 随 VS 变化，不能只在批首无条件跳过），
由 `nx_cmd_render_end` 在批末尾统一做完整 flush。
