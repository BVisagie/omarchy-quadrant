#!/usr/bin/env bash
# Real Store, helper and PM checks. Isolate inventory, vendor and clock.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
if ! command -v quickshell >/dev/null 2>&1; then
  echo "qs-nvidia: skipped (needs quickshell)"
  exit 0
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/tree"
cp -R components scripts lib "$work/tree/"
cp tests/qs/nvidia.qml "$work/tree/shell.qml"
scripts="$work/tree/scripts"
for helper in system-info disk-info hardware-info.py; do
  printf '#!/bin/sh\necho '\''{"ok":true}'\''\n' > "$scripts/$helper"
done
printf '#!/bin/sh\nexec sleep 30\n' > "$scripts/quadrant-stream"
cat > "$scripts/nvidia-smi" <<'STUB'
#!/usr/bin/env bash
set -eu
printf '%s %s\n' "$2" "${3%%=*}" >> "$QUADRANT_SYS_PATH/vendor"
if [[ $3 == --query-gpu=* ]]; then
  echo '0, Fixture, 0, 3, 10, 50, 0, 120, 400'
else
  echo "$PPID, 7"
fi
STUB
chmod +x "$scripts/nvidia-smi"
python3 - "$scripts" <<'PY'
from pathlib import Path
import sys
from tests.py.helpers import nvidia_fixture
root = Path(sys.argv[1])
nvidia_fixture(root, root / "nvidia-smi").rename(root / "gpu-stats.real")
helper = root / "gpu-nvidia.py"
source = helper.read_text().replace('return time.clock_gettime_ns(time.CLOCK_BOOTTIME) // 1_000_000',
    'return int(os.environ["TEST_MONO"]) if "TEST_MONO" in os.environ else time.clock_gettime_ns(time.CLOCK_BOOTTIME) // 1_000_000')
helper.write_text(source.replace('ts=time.time()', 'ts=int(os.environ["QUADRANT_NVIDIA_BASE_TS"]) + (done - 100000) / 1000'))
PY
cat > "$scripts/gpu-stats" <<'SHIM'
#!/usr/bin/env bash
set -euo pipefail
if [[ $1 == list ]]; then
  echo '{"ok":true,"gpus":[{"card":"card0","vendor":"nvidia","slot":"0000:03:00.0","path":"/sys/class/drm/card0/device"}]}'
  exit
fi
root=$QUADRANT_SYS_PATH
read -r pass < "$root/pass"
echo "$((pass + 1))" > "$root/pass"
printf '%s %s %s\n' "$3" "$4" "$5" >> "$root/requests"
if [[ $QUADRANT_NVIDIA_CASE == history ]]; then
  export TEST_MONO=$((100000 + pass * 2000))
  power=$root/bus/pci/devices/0000:03:00.0/power
  if (( pass == 8 )); then echo suspended > "$power/runtime_status"
  else echo active > "$power/runtime_status"; fi
elif (( pass == 0 )); then
  if [[ $QUADRANT_NVIDIA_CASE == watchdog ]]; then exec sleep 15; fi
  # A stale helper can still write a successful response on SIGTERM.
  trap 'printf '\''%s\n'\'' '\''{"ok":true,"vendor":"nvidia","state":"fresh","monoMs":100000,"nextMs":100000,"quietMs":0,"acquiredMs":100000,"ts":1700000000,"payload":"0,Stale,99,1,2,30,10,500","apps":"42\t7"}'\''; exit' TERM
  while :; do sleep 0.02; done
fi
exec "${BASH_SOURCE[0]%/*}/gpu-stats.real" "$@"
SHIM
chmod +x "$scripts/gpu-stats"
for scenario in history cancel watchdog; do
  root="$work/$scenario"
  mkdir -p "$root/runtime" "$root/state" "$root/bus/pci/devices"
  chmod 700 "$root/runtime"
  cp -R "$scripts/bus/pci/devices/0000:03:00.0" "$root/bus/pci/devices/"
  power="$root/bus/pci/devices/0000:03:00.0/power"
  echo active > "$power/runtime_status"
  echo auto > "$power/control"
  echo 10000 > "$power/autosuspend_delay_ms"
  echo 0 > "$root/pass"
  : > "$root/vendor"
  : > "$root/requests"
  base_ts=$(( $(date +%s) / 10 * 10 - 20 ))
  if ! QT_QPA_PLATFORM=offscreen QT_QPA_PLATFORMTHEME='' XDG_RUNTIME_DIR="$root/runtime" XDG_STATE_HOME="$root/state" \
      QUADRANT_SYS_PATH="$root" QUADRANT_NVIDIA_CASE="$scenario" QUADRANT_NVIDIA_BASE_TS="$base_ts" \
      timeout --kill-after=2s 15 quickshell -p "$work/tree/shell.qml" > "$root/log" 2>&1 \
    || ! rg -q "QNVIDIA ok $scenario" "$root/log" || rg -i 'error|binding loop' "$root/log"; then
    cat "$root/log" "$root/requests" "$root/vendor"
    exit 1
  fi
  if [[ $scenario == history ]]; then
    diff -u <(printf '0000:03:00.0 --query-%s\n' gpu gpu compute-apps) "$root/vendor"
    [[ $(head -n1 "$root/requests") == "0000:03:00.0 summary 0" ]]
    [[ $(sed -n '7p' "$root/requests") == "0000:03:00.0 detail 111000" ]]
  else
    [[ ! -s $root/vendor ]]
  fi
  rg 'QNVIDIA' "$root/log"
done
