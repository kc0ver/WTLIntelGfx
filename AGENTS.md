# AGENTS.md

- 目标设备只有一个：Intel Arc 130T（`8086:7D51`，Arrow Lake-H，Xe-LPG+）。不要顺手加别的 GPU。
- 新代码只放在 `native/`、`backend/`、`tests/`、`tools/nx/`、`docs/native/`。`shim/`、`xkpi/`、`kexts/` 是上游内核栈，除非任务明确要求，否则不改。
- `native/` 下禁止出现 Vulkan、metal2vulkan、SPIR-V 依赖；`plugin/`、`translator/` 是 legacy，只读参考，不引用、不修改。
- 命名：C/ObjC 函数 `nx_` / `NX_`，ObjC 类 `NX*`，宏 `NX_*`；头文件在 `include/`，实现在 `src/`。
- 每个新源文件第一行 `SPDX-License-Identifier: BSD-2-Clause`。
- 动手前先读 `docs/native/findings.md`、`docs/native/architecture.md` 和 `docs/native/milestones.md`；改接口要同步改对应 `README.md`。
- 提交路径只有一条：i915 softpin（`EXEC_OBJECT_PINNED|SUPPORTS_48B_ADDRESS`）+ `I915_EXEC_NO_RELOC` + context，配方见 `docs/native/findings.md` §2；`backend/linux-i915` 就是它的参考实现。
- 复用 UniXNU/NativeMetal 的代码时保留 `SPDX-License-Identifier`（`cpp/air-to-nir` 是 BSD-2-Clause-Patent），并统一 Mesa 提交与 `-DHAVE_FUNC_ATTRIBUTE_PACKED=1`。
- 目前唯一可构建的东西是 `backend/linux-i915`（Linux + i915 的机器上 `make`）。其它组件的 `CMakeLists.txt` 只是占位。
- 不要编造 Mesa / genxml 的 API 签名；拿不准就写 `TODO`，以锁定的 Mesa 源码为准。
