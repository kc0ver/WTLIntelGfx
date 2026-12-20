# native/metal — Metal 设备插件（ObjC++ 骨架）

替代上游 `plugin/`（legacy，Metal→Vulkan）的 Metal 设备层。

## 吃什么 / 吐什么

- 吃：Metal API 调用（`MTLDevice`、`MTLCommandQueue`、`MTLCommandBuffer`、encoders、resources、`MTLLibrary` 的 `.metallib`）。
- 吐：着色器交给 `air-to-nir` → `nir-to-xe`；每帧的状态交给 `xe-plan` → `xe-cmd` → `backend`（`nx_backend.h`）。

## 加载方式（沿用上游思路，M1 落地）

- 构建产物是一个 bundle（`NXMTLDriver`），安装到 `/Library/GPUBundles/` 下（目录名与 Info.plist 见上游 `tools/install.sh`、`build/build_plugin.sh`，M1 时照做）。
- 入口类 `NXDevice` 继承 `MTLIOAccelDevice`，实现 `<MTLDevice, MTLDeviceSPI>`；macOS 通过 `-initWithAcceleratorPort:` 创建它。
- accelerator port 交给 `backend/xnu-i915`（`nx_device_open`）。
- WindowServer 沙盒下 `/dev/dri` 打不开，按上游补丁的做法走 accelerator 的 IOKit user client（见 `backend/xnu-i915/README.md`）。

## 文件

| 文件 | 内容 |
|---|---|
| `src/NXMetal.h` | `MTLIOAccelDevice` 的最小声明 + `NXDevice` / `NXCommandQueue` / `NXCommandBuffer` 的 @interface |
| `src/NXDevice.mm` | `+load`、`-initWithAcceleratorPort:`、`name`、`newCommandQueue`（骨架） |
| `src/NXCommandQueue.mm` | `NXCommandQueue` 空壳 |
| `src/NXCommandBuffer.mm` | `NXCommandBuffer` 空壳（`commit` / `waitUntilCompleted` 的 TODO） |
| `build.sh` | 用 `xcrun clang++` 编译 bundle 的占位脚本（M1 前不保证链接） |

## TODO（按里程碑）

- M1：`MTLDevice` / `MTLCommandQueue` / `MTLCommandBuffer` / `MTLComputeCommandEncoder` / `MTLBuffer` / `MTLLibrary` 的最小实现；`NXShaderCache`。
- M2：`MTLRenderCommandEncoder`（clear / draw）、`NXTexture` 绑定 IOSurface、present。
- M3：顶点缓冲、索引、纹理、采样器、混合、深度/模板、blit encoder。
- 全程：NSError 统一用 `NXErrorDomain`（见 `docs/native/conventions.md`）。
