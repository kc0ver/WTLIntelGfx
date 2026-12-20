# 约定

## 命名与目录

| 项 | 约定 |
|---|---|
| 目录 | 小写连字符：`air-to-nir`、`nir-to-xe`、`xe-cmd`、`xe-plan`、`linux-i915` |
| 头文件 | 放 `include/`，以 `nx_` / `nx_<模块>.h` 命名；`#pragma once` |
| 实现 | 放 `src/`，`.c` / `.cpp` / `.mm` |
| C 函数 | `nx_` 前缀；结构体 `nx_xxx`；枚举 `NX_XXX_*`；宏 `NX_*` |
| ObjC 类 | `NX` 前缀：`NXDevice`、`NXCommandQueue`、`NXCommandBuffer`、`NXBuffer`、`NXTexture`、`NXShaderLibrary`…（不沿用 `NVMTL*`） |
| 内部函数 | `static` / `nx__`（双下划线表示模块内部） |

## 文件头

每个新源文件第一行：

```c
/* SPDX-License-Identifier: BSD-2-Clause */
```

（ObjC 用 `// SPDX-License-Identifier: BSD-2-Clause`。）

## 错误处理

- C 接口返回 `int`：`0` 成功，负值为 `-errno`（例如 `-ENOSYS` 表示骨架未实现，`-EINVAL`、`-ENOMEM`、`-EIO`）。
- 需要文字信息的地方传 `char *err, size_t errlen`，写一行人类可读的原因。
- 不 `abort()`、不 `assert()` 处理外部输入；断言只用于内部不变量。
- ObjC 侧：失败返回 `nil` 并填 `NSError **`（`NXErrorDomain`）。

## 日志

- `nx_log(NX_LOG_INFO, "...")`、`nx_trace(...)`；由环境变量 `NX_LOG` 控制（`NX_LOG=info`、`NX_LOG=plan,cmd`、`NX_LOG=all`）。
- 默认静默；热路径里先用 `if (nx_log_enabled(level))` 守卫再格式化。

## 内存

- 谁的 `alloc` 谁 `free`；`nx_*_destroy` 接受 `NULL`。
- `native/` 内部不做隐式全局分配；每个 encoder 对象持有自己的 arena（第一版）。
- 传给 `nx_bo` 的指针在 `nx_bo_free` 后失效。

## Metal 语义

- 只有 `native/metal` 可以 `#import <Metal/Metal.h>`；其它模块只见 NIR / 自己的结构体。
- `native/metal` 里禁止出现 `vk*`、`Vk*`、`nvk_*`、`NVMTL*` 标识符。

## 提交前

- 改了 `native/xe-cmd` 的接口 → 同步改 `native/xe-cmd/README.md`。
- 新增环境变量 → 记到 `docs/native/architecture.md` 第 6 节。
- 提交信息：`prefix: 一句话`，prefix 用 `native:`、`backend:`、`docs:`、`tests:`、`chore:`。
