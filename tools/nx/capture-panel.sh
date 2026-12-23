# SPDX-License-Identifier: BSD-2-Clause
# Run with bash. Save one XeGfx copy-mode panel/IOSurface pair.
set -euo pipefail

usage() {
    echo "Usage: sudo bash $0 OUTPUT_DIR [X Y]" >&2
    exit 2
}

if [[ $# == 1 ]]; then
    x=0 y=0
elif [[ $# == 3 ]]; then
    x=$2 y=$3
else
    usage
fi
if [[ ! "$x" =~ ^[0-9]{1,4}$ || ! "$y" =~ ^[0-9]{1,4}$ ]]; then
    usage
fi

cap=debug.nvaccel_iop_cap
head_copies=debug.nvaccel_iop_ok_h4
size=$((384 * 384 * 4))
if [[ $(sysctl -n debug.nvaccel_iop_vblsync) != 1 ]]; then
    echo "Panel capture requires the vblank copy path." >&2
    exit 1
fi

# Skip the initial startup copy, which was black in the 01:12 trial.
deadline=$((SECONDS + 30))
while :; do
    copies=$(sysctl -n "$head_copies")
    if ((copies > 0)); then
        break
    fi
    if ((SECONDS >= deadline)); then
        echo "No copy reached the Intel panel within 30 seconds." >&2
        exit 1
    fi
    sleep 0.1
done
if [[ $(sysctl -n "${cap}_arm") != 0 ]]; then
    echo "A panel capture is already pending." >&2
    exit 1
fi

umask 077
mkdir -p "$1"
capture=$(mktemp -d "$1/panel.XXXXXX")
old_x=$(sysctl -n "${cap}_x")
old_y=$(sysctl -n "${cap}_y")
old_delay=$(sysctl -n "${cap}_delay_us")
seq=$(sysctl -n "${cap}_seq")
restore_capture() {
    sysctl -w "${cap}_arm=0" "${cap}_x=$old_x" "${cap}_y=$old_y" \
        "${cap}_delay_us=$old_delay" >/dev/null
}
trap restore_capture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
sysctl -w "${cap}_x=$x" "${cap}_y=$y" "${cap}_delay_us=0" "${cap}_arm=4" >/dev/null

deadline=$((SECONDS + 2))
while ((SECONDS <= deadline)); do
    captured_seq=$(sysctl -n "${cap}_seq")
    if [[ "$captured_seq" != "$seq" ]]; then
        sysctl -b -B "$size" "${cap}buf" > "$capture/panel.bgra"
        sysctl -b -B "$size" "${cap}buf2" > "$capture/source.bgra"
        if [[ $(sysctl -n "${cap}_seq") != "$captured_seq" ||
              $(wc -c < "$capture/panel.bgra") -ne "$size" ||
              $(wc -c < "$capture/source.bgra") -ne "$size" ]]; then
            echo "The panel capture changed or returned incomplete pixel data." >&2
            exit 1
        fi
        if cmp -s "$capture/panel.bgra" "$capture/source.bgra"; then
            comparison=identical
        elif [[ $? == 1 ]]; then
            comparison=different
        else
            echo "Could not compare the panel and IOSurface pixels." >&2
            exit 1
        fi
        {
            printf '384x384 BGRA, requested origin (%s,%s), source delay 0 us\n' "$x" "$y"
            printf 'capture sequence %s, comparison %s\n' "$captured_seq" "$comparison"
            sysctl "$head_copies" debug.nvaccel_iop_vbl_hit debug.nvaccel_iop_vbl_miss
        } > "$capture/status.txt"
        echo "Panel capture: $capture ($comparison)"
        exit 0
    fi
    sleep 0.02
done
echo "No paired panel capture completed during the capture window." >&2
exit 1
