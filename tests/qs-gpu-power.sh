#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
if ! command -v quickshell >/dev/null 2>&1; then
  echo "qs-gpu-power: skipped (needs quickshell)"
  exit 0
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/tree" "$work/runtime" "$work/state"
cp -r components scripts lib Service.qml "$work/tree/"
cp tests/qs/gpu-power.qml "$work/tree/shell.qml"
for card in card0 card1; do
  dev="$work/sys/class/drm/$card/device"
  mkdir -p "$dev/power" "$dev/hwmon/hwmon0"
  printf '4800000\n' > "$dev/hwmon/hwmon0/power1_average"
  printf 'active\n' > "$dev/power/runtime_status"
  printf 'auto\n' > "$dev/power/control"
  printf '5000\n' > "$dev/power/autosuspend_delay_ms"
  printf '37\n' > "$dev/gpu_busy_percent"
done
printf '65\n' > "$work/sys/class/drm/card1/device/gpu_busy_percent"
# Inventory is injected by the harness; no discovery touches host GPU inputs.
for helper in system-info disk-info; do
  printf '#!/usr/bin/env bash\nprintf '\''{"ok":true}\\n'\''\n' > "$work/tree/scripts/$helper"
done
mv "$work/tree/scripts/gpu-stats" "$work/tree/scripts/gpu-stats.real"
cat > "$work/tree/scripts/gpu-stats" <<'SH'
#!/usr/bin/env bash
if [[ $1 == list ]]; then printf '{"ok":true,"gpus":[]}\n'
else
  if [[ -f $QUADRANT_SYS_PATH/monitoring && $(< "$QUADRANT_SYS_PATH/monitoring") == overview ]]; then
    printf '%s\n' "$*" >> "$QUADRANT_SYS_PATH/vendor-requests"
  fi
  if [[ -s $QUADRANT_SYS_PATH/sleep-helper ]]; then
    sleep 30
  fi
  exec "${BASH_SOURCE[0]%/*}/gpu-stats.real" "$@"
fi
SH
chmod +x "$work/tree/scripts/"{system-info,disk-info,gpu-stats}
if ! QT_QPA_PLATFORM=offscreen QT_QPA_PLATFORMTHEME="" XDG_STATE_HOME="$work/state" XDG_RUNTIME_DIR="$work/runtime" \
  QUADRANT_SYS_PATH="$work/sys" QUADRANT_PROC_PATH="$work/proc" \
  timeout --kill-after=2s 60 quickshell -p "$work/tree/shell.qml" > "$work/log" 2>&1; then
  cat "$work/log"
  exit 1
fi
if ! rg -q 'QGPUPOWER ok' "$work/log" || rg -v 'FileView.*Write of .*quadrant-control.*failed: Unknown error' "$work/log" | rg -iq 'error|referenceerror|typeerror|binding loop'; then
  cat "$work/log"
  exit 1
fi
[[ -s $work/sys/monitoring && ! -s $work/sys/vendor-requests ]] || { echo "unexpected GPU helper during Hardware viewing"; exit 1; }
rg 'QGPUPOWER' "$work/log"
echo "qs-gpu-power: ok"
