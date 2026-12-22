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
5. 缓存：key = sha256(AIR) + devinfo 指纹 + 编译器版本；目录 `NX_SHADER_CACHE`（默认 `~/Library/Caches/NativeXe/shader/`）。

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
VS 记录顶点属性掩码和 VUE 输出槽，FS 记录输入槽映射，供命令层配置 VF 和 SBE。
单张非数组 2D 纹理以 `texture(0)`、`sampler(0)` 绑定，映射到硬件表项 BTI 1、sampler 0（BTI 0 留给 RT）。
系统 CoreDisplay 的 `TextureCopy` 可经 CPU 探针编成 Xe 机器码。

**M3 render 常量缓冲**：保留 AIR 的 NIR `load_ubo`，由 Mesa 编译为按绑定表读取的指令。
VS 的 `buffer(n)` 对应 BTI `n`，FS 对应 BTI `n + 2`。编译产物记录每个 Metal 槽需绑定的最小字节数。
动态描述符索引和可写 render 存储缓冲区待支持。

**M1 实测**：macOS 26 上用 Mesa 26.2.5 静态库编译 `CoreImage/default.metallib` 的 compute 入口点通过；M0 fill shader 仍输出 `336 bytes / SIMD16`；真机 `m1_metal_compute` 经该路径编出 `272 bytes / SIMD16` 并 GPU 执行读回 1024/1024 正确（`docs/native/m1-run.md`）。注意 `nx_compile` 在 `brw_compile` 前必须先 `nir_shader_gather_info` + `brw_preprocess_nir`（见 `docs/native/findings.md` §9.1）。
