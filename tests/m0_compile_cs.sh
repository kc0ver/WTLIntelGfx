#!/usr/bin/env bash
# M0 验收：NIR -> Xe-LPG ISA（纯 CPU，不需要 GPU 节点）
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
BIN="$HERE/backend/linux-i915/nx_i915_probe"
[ -x "$BIN" ] || { echo "先构建：make -C backend/linux-i915 clean all" >&2; exit 1; }
DUMP=$(mktemp -d /tmp/nx-m0-compile.XXXXXX)
NX_DUMP=${NX_DUMP:-$DUMP} "$BIN" m0_compile_cs
echo "dumps: $DUMP"
