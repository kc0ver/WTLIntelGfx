# native/air-to-nir — AIR → NIR（C++ 骨架）

## 吃什么 / 吐什么

- 吃：`.metallib` 里的 AIR 模块（当前目标：AIR 2.9）与入口点反射信息。
- 吐：每个入口点一个 Mesa `nir_shader *`（`struct nir_shader` 由调用方持有）。

## 接口

见 `include/nx_air.h`：`nx_air_parse` → `nx_air_module` → 枚举入口点 → `nx_air_to_nir`。

## 要做的映射（M1 起逐步补齐）

| AIR / MSL | NIR |
|---|---|
| ALU / 比较 / 类型转换 | 对应的 `nir_op`（float/int 分开） |
| 纹理 / 图像 采样、写 | `nir_tex` / `nir_image_*`，sampler 与 texture 分开两个变量 |
| `threadgroup` 变量 | shared 变量（`nir_variable` 带 `NIR_VAR_SHARED`）→ `nir_lower_shared` 一节按 Mesa 的变量模式 |
| `simdgroup` 操作 | subgroup ops（`nir_intrinsic_*_subgroup_*`） |
| 原子操作 | `nir_intrinsic_atomic_*` |
| stage in / out、builtin | `nir_variable`（输入输出）+ `nir_lower_io` |
| buffer / argument buffer 绑定 | uniform / storage 变量 + 显式绑定号；uniform buffer 拆成 NIR 的 UBO 成员访问 |
| push 常量 | 一块 uniform 变量（Metal 的 setBytes / push constants） |

## 实现顺序（M1）

1. 容器解析：metallib 头、入口点、每入口的 AIR 段（`nx_air_parse`）。
2. compute 入口点：无参数 → 带 buffer 参数（`buffer(0)`）→ `stage_in` 不涉及。
3. 用 Mesa 的 `nir_builder` / 直接构造 NIR；`nir_print` dump 出来对照。
4. 之后是 vertex / fragment 的 stage in/out 与纹理/采样器。

## 参考与许可

- 思路可参考 NativeMetal 的 `cpp/air-to-nir`（先确认许可证再决定是否复用）。
- `translator/`（metal2vulkan，LGPL-3.0）是 legacy：AIR 容器的解析思路可看，**代码不搬**。
- 本目录代码 BSD-2-Clause。

## 文件

| 文件 | 内容 |
|---|---|
| `include/nx_air.h` | 对外接口 |
| `src/air_reader.cpp` | 容器解析（空实现） |
| `src/air_to_nir.cpp` | AIR → NIR（空实现） |
| `CMakeLists.txt` | 占位构建 |
