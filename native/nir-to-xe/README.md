# native/nir-to-xe — NIR → Xe-LPG ISA（C++ 骨架）

## 吃什么 / 吐什么

- 吃：一个 `nir_shader *`（由 `air-to-nir` 产出）+ `nx_devinfo`（目标设备）。
- 吐：`nx_shader_bin`：Xe-LPG 机器码 + 元数据（SIMD、dispatch width、GRF 数、SLM、surface/sampler/push 常量数量；
  M2 起 VS/FS 另带 `nx_vs_meta` / `nx_ps_meta`，给 `xe-cmd` 打包 `3DSTATE_VS` / `SBE` / `WM` / `PS`）。

## 实现方式

不自己写指令选择。调用 Mesa `intel/compiler` 的 brw 后端（`nir_to_brw` 一系），也就是 ANV / iris 在用的那个编译器；
它直接吃 NIR，输出 Xe-LPG 机器码，正好接在 `air-to-nir` 后面。需要从 Mesa 取的目录见 [../../docs/native/dependencies.md](../../docs/native/dependencies.md)。

大体流程（M0 落地，函数名以锁定的 Mesa 提交为准）：

1. `nx_devinfo_init_arc130t()`：填 `0x7D51`、graphics 12.70、7 Xe-core、112 EU。
2. 每个设备建一次 `struct brw_compiler`（`brw_compiler_create`）。
3. 每个 shader：按 stage 调 `brw_compile_cs` / `brw_compile_vs` / `brw_compile_fs`，拿回二进制和 `prog_data`。
4. 把 `prog_data` 里的 SIMD、dispatch_width、GRF 数、SLM、绑定数量填进 `nx_shader_bin`。
5. 缓存：key = tag（`NXSC-v3|mesa-26.2.5`）+ `sizeof(nx_shader_bin)` + stage + devinfo + `sha256(nir_serialize)`；目录 `NX_SHADER_CACHE_DIR`（默认 `$DARWIN_USER_CACHE_DIR/org.nativexe.sc`，设 `NX_NO_SHADER_CACHE=1` 或 `NX_DUMP` 关闭）。

## 约束

- 不链接 `libLLVM`、不链接 ANV（`src/vulkan/`）。
- 平台无关（Linux harness 与 macOS 插件用同一份代码）。

## 文件（M0/M1 实现）

| 文件 | 内容 |
|---|---|
| `include/nx_compile.h` | `nx_devinfo`、`nx_shader_bin`（含 `nx_vs_meta` / `nx_ps_meta`）、`nx_compile()`、`nx_compile_nir_options()` |
| `src/nx_compile.cpp` | Mesa `brw_compiler_create` / `brw_preprocess_nir` / `brw_nir_lower_cs_intrinsics` / `brw_compile` 适配；M2 起按 stage 走 `brw_compile_vs` / `brw_compile_fs`；`nx_lower_mem_to_inline()` 把直绑 buffer 的 SSBO/UBO 访问改写成 InlineData GPU VA 全局 load/store（仅 compute）；`NX_DUMP` 落盘 NIR/机器码 |
| `CMakeLists.txt` | 占位构建（实际由 `backend/linux-i915/Makefile` 或 `native/metal/build.sh` 编译） |

**M2 实测（2026-12-22 真机）**：VS（`fullscreen_vs` 256B，SIMD8，`uses_vertexid` + `uses_firstvertex`）与
FS（`red_fs` / `green_fs` 112B，SIMD8+SIMD16）经该路径编译并 GPU 出图，`m2_clear` / `m2_triangle` PASS。
两个必踩的坑：FS 的 `brw_fs_prog_key.nr_color_regions` 必须置 1（否则 `brw_emit_fb_writes` 走 `use_null_rt`
丢弃全部 RT 写，PS 只有 96B）；同时设 `params.max_polygons = 1`。M3 多 RT 时要由 pipeline 决定该值。

**M3 离屏子集**：把 AIR 的输入编号转换为 Mesa 的 NIR intrinsic `base`。
VS 用 Mesa 属性槽编号进行紧凑化，FS 用 Mesa varying 槽编号索引 `urb_setup`。
VS 按最终 NIR 的 `load_input.base` 记录 URB 输入槽到 Metal attribute 的映射
`input_metal_index[16]`（`prog_data.inputs_read` 会残留被 DCE 掉的位，不能直接当槽号），
另记录属性掩码和 VUE 输出槽；FS 记录输入槽映射与 `uses_nonperspective_interp_modes`（供 `3DSTATE_CLIP.NonPerspectiveBarycentricEnable` 使用），供命令层配置 VF、CLIP 和 SBE。
系统 CoreDisplay 的 `TextureCopy` 可经 CPU 探针编成 Xe 机器码。

编译前先用 Mesa 的 `nir_lower_continue_constructs()` 规范化 AIR 循环。
`nir_opt_loop` 要求循环体的尾块提供隐式回边，独立的 continue 构造需要先降级。
`native/metal/build-mesa-macos.sh` 还为锁定的 26.2.5 检查实际回边。
遇到 QuartzCore 的提前 continue，循环剥离会跳过这个不适用的形状。

**M3 纹理/采样器/常量绑定**：保留 AIR 的 NIR `load_ubo` 与 `nir_tex_instr`，由 Mesa 编译为按绑定表读取的指令。
编译产物记录 `constant_bti[16]`（Metal buffer 槽 → 阶段 BTI）、`texture_bti[16]`（Metal texture 槽 → BTI）、
`sampler_used_mask`（硬件 sampler 槽）和每个常量槽的最小字节数。FS 的 BTI 0 留给颜色 RT，
使用到的纹理槽按升序占 `color_target_count..`（`nx_ps_meta.color_target_count` 扫描 FS `store_output` `FRAG_RESULT_DATA*` 得出，支持 1 或 2 个 color RT，`>2` 诚实拒绝；`key.nr_color_regions` 同步设为该值），使用到的常量槽随后继续编号（总共最多 31 项）；VS 使用独立绑定表，
常量从 BTI 0 开始。显式 sampler 保留原槽号。AIR 内联 sampler 使用空闲槽，映射记录在 `inline_sampler_slots[]`。
render 阶段的 `load_ubo` / `load_ssbo` / `store_ssbo` 按 Metal buffer 槽统一映射到绑定表 raw buffer surface state（偏移 4 字节对齐）；
纹理槽空间 256（`texture_bti[]` 和 `texture_dimension[]`），支持 1D array、2D 和单 mip 3D 纹理，
采样操作支持 `tex`/`txl`/`txd`/`txb`/`txf`/`txs`/`query_levels`
（`txf`/`txs` 不占 sampler）；compute 的 buffer 槽 ≥ 4 或使用 `num_workgroups` 时改用 InlineData[0..1] 指向的 32 项 GPU VA 指针表（`uses_buffer_table`），`uses_num_workgroups` 将 `num_groups[0..2]` 写入 `InlineData[2..4]`，`uses_barrier` 标记工作组 barrier（供 `nx_cmd_compute` 配置 `NumberOfBarriers`）。

**编译隔离**：`nx_compile()` 把 Mesa brw 编译放进 fork 出来的子进程，子进程崩溃（SIGILL）或超时只返回错误，
不会打死宿主（WindowServer）。`NX_COMPILE_INPROCESS=1` 可退回进程内编译。
数组、阴影、整数/mip 采样、动态描述符索引和可写 render 存储缓冲区待支持。

**M1 实测**：macOS 26 上用 Mesa 26.2.5 静态库编译 `CoreImage/default.metallib` 的 compute 入口点通过；M0 fill shader 仍输出 `336 bytes / SIMD16`；真机 `m1_metal_compute` 经该路径编出 `272 bytes / SIMD16` 并 GPU 执行读回 1024/1024 正确（`docs/native/m1-run.md`）。注意 `nx_compile` 在 `brw_compile` 前必须先 `nir_shader_gather_info` + `brw_preprocess_nir`（见 `docs/native/findings.md` §9.1）。
