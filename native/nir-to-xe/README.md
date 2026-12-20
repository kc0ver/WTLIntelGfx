# native/nir-to-xe — NIR → Xe-LPG ISA（C++ 骨架）

## 吃什么 / 吐什么

- 吃：一个 `nir_shader *`（由 `air-to-nir` 产出）+ `nx_devinfo`（目标设备）。
- 吐：`nx_shader_bin`：Xe-LPG 机器码 + 元数据（SIMD、dispatch width、GRF 数、SLM、surface/sampler/push 常量数量）。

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

## 文件

| 文件 | 内容 |
|---|---|
| `include/nx_compile.h` | `nx_devinfo`、`nx_shader_bin`、`nx_compile()` |
| `src/nx_compile.cpp` | 空实现（`-ENOSYS`） |
| `CMakeLists.txt` | 占位构建 |
