#!/bin/bash
# NativeXe: 删除旧 Metal -> Vulkan 路径（legacy）。
#
# 这些文件在 native-xe 骨架里已冻结，不构建、不依赖；保留只为对照。
# 在新原生路径达到 M2 之前，建议先不删。
#
# 用法（在仓库根目录或任意位置）:
#   tools/nx/prune-legacy.sh --dry-run   # 只打印将删除的路径
#   tools/nx/prune-legacy.sh             # 执行 git rm，并提示 commit
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
cd "$R"

PATHS=(
  translator
  plugin
  build/build_xlate.sh
  build/build_plugin.sh
  userland/BUILD.md
  userland/native-llvm.ini
  userland/native-target.ini
  userland/patches/mesa-macos.patch
  userland/patches/mesa-xegfx.patch
  userland/scripts/build_mesa.sh
  userland/scripts/build_host_clc.sh
  userland/scripts/build_loader.sh
  userland/scripts/vk_chip_matrix_intel.sh
  userland/tools/fill.comp
  userland/tools/vkcoh.c
  userland/tools/vkdraw.c
  userland/tools/vkhost.c
  userland/tools/vkprobe.c
)

if [ "${1:-}" = "--dry-run" ]; then
  echo "will remove (git rm -r):"
  printf '  %s\n' "${PATHS[@]}"
  exit 0
fi

git rm -r --ignore-unmatch --quiet -- "${PATHS[@]}"
echo "removed legacy Vulkan path."
echo "commit with: git commit -m 'chore: prune legacy Vulkan path'"
