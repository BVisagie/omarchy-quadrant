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
cp -R components scripts lib Service.qml "$work/tree/"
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
    if [[ $(< "$QUADRANT_SYS_PATH/sleep-helper") == ignore-term ]]; then
      trap '' TERM
      printf 'ready\n' > "$QUADRANT_SYS_PATH/sleep-helper-ready"
    fi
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

# Verify real clock failure (invalid uptime content and unreadable/missing file)
# invalidates gpuPolicyNowMs, actively revokes the control file, refuses to renew
# a lease on restart, and recovers conservatively when the clock returns.
printf '100.00 0.00\n' > "$work/uptime"
cat > "$work/tree/clock-shell.qml" <<'QML'
import QtQuick
import Quickshell
import Quickshell.Io
import "components" as Components

ShellRoot {
  id: root
  property int phase: 0
  property int ticks: 0
  property int waitUntil: 0
  property string sysRoot: Quickshell.env("QUADRANT_SYS_PATH")
  property string uptimePath: Quickshell.env("QUADRANT_UPTIME_PATH")
  Components.Store {
    id: store
    settingsRaw: ({ barIntervalMs: 250, panelIntervalMs: 500, integratedGpuDevice: "none", amdBackgroundHistory: true })
    saveIntervalMs: 60000
  }
  FileView { id: controlSnap; path: store.gpuControlPath; blockLoading: true; printErrors: false }
  FileView { id: uptimeFile; path: root.uptimePath; atomicWrites: true; blockWrites: true; printErrors: false }
  Process { id: rmProc }
  function check(ok, msg) {
    if (ok) return
    console.error("QGPUCLOCK fail phase=" + phase + " " + msg)
    Qt.quit()
    throw new Error(msg)
  }
  Timer {
    interval: 100
    running: true
    repeat: true
    onTriggered: {
      root.ticks++
      root.check(root.ticks < 120, "clock test deadline exceeded")
      if (root.phase === 0) {
        if (!store.gpuTopologyReady || !store.streamLive) return
        store.setGpu({ card: "card0", vendor: "amd", deviceId: "0000:03:00.0", slot: "0000:03:00.0",
          path: root.sysRoot + "/class/drm/card0/device" })
        root.waitUntil = root.ticks + 12
        root.phase = 1
      } else if (root.phase === 1 && root.ticks >= root.waitUntil && store.gpuControlLastLeaseExpiryMs > 0) {
        controlSnap.reload(); controlSnap.waitForJob()
        root.check(controlSnap.text().trim().split("\t")[3] === "2", "initial demand=2 lease missing")
        // Keep viewer open so gpuControlGeneration stays unchanged when testing the clock guard!
        store.setViewer("v", { open: true, gpuTab: true })
        var nowMs = store.currentGpuTimeMs()
        store.acceptAmdStream({ kind: "amd", state: "fresh", pm: "active", generation: store.gpuControlGeneration,
          path: store.gpu.path, busy: 22, acquiredAt: Date.now() / 1000, acquiredMs: nowMs,
          bgEligible: true, nextBgMs: nowMs + 10000, bgIntervalMs: 10000, sequence: "clk:1" },
          Date.now() / 1000, nowMs)
        store.discreteGpuLive = { kind: "amd", path: store.gpu.path, tempJunctionC: 60, acquiredMs: nowMs }
        root.check(store.amdCollectionState === "fresh" && store.gpuCollectionText.indexOf("Live") === 0
          && store.gpuDetailAge.indexOf("last read ") === 0, "expected Live and detail age before clock failure")
        // Single-decimal uptime (100.0) must be rejected consistently with gpu-policy.sh!
        uptimeFile.setText("100.0 0.00\n")
        root.waitUntil = root.ticks + 14
        root.phase = 2
      } else if (root.phase === 2 && root.ticks >= root.waitUntil) {
        controlSnap.reload(); controlSnap.waitForJob()
        root.check(store.gpuPolicyNowMs === 0 && store.amdBgGuardPending === true && controlSnap.text() === "",
          "invalid single-decimal uptime did not invalidate clock and revoke control: " + controlSnap.text())
        // Re-seed a retained detail reading while clock is unavailable to genuinely exercise gpuDetailAge's clock guard.
        store.discreteGpuLive = { kind: "amd", path: store.gpu.path, tempJunctionC: 60, acquiredMs: 100000 }
        root.check(store.gpuDetailAge === "",
          "gpuDetailAge reported misleading age while clock unavailable: " + store.gpuDetailAge)
        // Verify generation STILL matches amdStreamReading so hasFreshNativeAmdStream() reaches the clock guard!
        root.check(store.amdStreamReading && store.amdStreamReading.generation === store.gpuControlGeneration,
          "clock test generation drifted before helper failure check")
        store.amdCollectionState = "fresh"
        store.applyDiscreteGpu("not-json")
        root.check(store.amdCollectionState === "failed" && store.gpuCollectionText.indexOf("Live") < 0,
          "helper failure with unavailable clock kept fresh/Live state: " + store.amdCollectionState + " / " + store.gpuCollectionText)
        store.clearViewer("v")
        store.restartStream()
        controlSnap.reload(); controlSnap.waitForJob()
        root.check(controlSnap.text() === "" && store.gpuControlLastLeaseExpiryMs === 0,
          "restart renewed lease during invalid clock")
        uptimeFile.setText("110.00 0.00\n")
        root.waitUntil = root.ticks + 14
        root.phase = 3
      } else if (root.phase === 3 && root.ticks >= root.waitUntil) {
        controlSnap.reload(); controlSnap.waitForJob()
        var cols = controlSnap.text().trim().split("\t")
        root.check(store.gpuPolicyNowMs === 110000 && store.amdBgGuardPending === false && cols[3] === "2" && Number(cols[9]) >= 120000,
          "clock recovery did not restore demand=2 with conservative deadline: " + controlSnap.text())
        rmProc.command = ["rm", "-f", "--", root.uptimePath]
        rmProc.running = true
        root.waitUntil = root.ticks + 15
        root.phase = 4
      } else if (root.phase === 4 && root.ticks >= root.waitUntil && !rmProc.running) {
        controlSnap.reload(); controlSnap.waitForJob()
        root.check(store.gpuPolicyNowMs === 0 && store.amdBgGuardPending === true && controlSnap.text() === "",
          "missing uptime file (onLoadFailed) did not invalidate clock and revoke control: " + controlSnap.text())
        console.log("QGPUCLOCK ok")
        Qt.quit()
      }
    }
  }
}
QML
if ! QT_QPA_PLATFORM=offscreen QT_QPA_PLATFORMTHEME="" XDG_STATE_HOME="$work/state" XDG_RUNTIME_DIR="$work/runtime" \
  QUADRANT_SYS_PATH="$work/sys" QUADRANT_PROC_PATH="$work/proc" QUADRANT_UPTIME_PATH="$work/uptime" \
  timeout --kill-after=2s 20 quickshell -p "$work/tree/clock-shell.qml" > "$work/clock.log" 2>&1; then
  cat "$work/clock.log"
  exit 1
fi
if ! rg -q 'QGPUCLOCK ok' "$work/clock.log" || rg -iq 'error|referenceerror|typeerror|binding loop' "$work/clock.log"; then
  cat "$work/clock.log"
  exit 1
fi
rg 'QGPUCLOCK' "$work/clock.log"
echo "qs-gpu-power: ok"
