import QtQuick
import Quickshell
import Quickshell.Io
import "../lib/index.mjs" as Model
import "." as Components

// Quadrant's single data store. The shell creates one as the plugin's
// service (Service.qml) and every bar widget copy — one per monitor —
// binds to it, so the sampler, the GPU pollers, the 60 s and 1 h history
// and the persisted history file exist exactly once. A widget that cannot
// reach the service after its startup retries embeds its own copy.
//
// The store never touches the bar: widgets push their settings and tell
// it which tabs and segments are being looked at (setViewer), and it
// scales the on-demand samplers to that. All derivations are pure
// functions under lib/; this file is wiring and state.
Item {
  id: store

  // Injected by the shell for the service (PluginShellApi, manifest);
  // set by the widget for an embedded copy.
  property var shell: null
  property var runCommand: null
  property bool embedded: false
  // Standalone/embedded/test stores start ready; Service.qml sets this to
  // false until the first bar widget delivers saved settings.
  property bool settingsReady: true

  readonly property var processApps: appResolver
  Components.ProcessApps {
    id: appResolver
    active: store.openPanels > 0 && (store.cpuTabViewers > 0 || store.memTabViewers > 0
      || store.diskTabViewers > 0 || store.netTabViewers > 0 || store.gpuTabViewers > 0)
    nativeAppLibrary: store.shell && store.shell.appLibrary ? store.shell.appLibrary : null
  }

  readonly property string moduleName: "dev.bvisagie.quadrant"

  function localPath(rel) {
    return decodeURIComponent(String(Qt.resolvedUrl("../" + rel)).replace(/^file:\/\//, ""))
  }

  readonly property string streamScript: localPath("scripts/quadrant-stream")
  readonly property string gpuStatsScript: localPath("scripts/gpu-stats")
  readonly property string diskInfoScript: localPath("scripts/disk-info")
  readonly property string sysInfoScript: localPath("scripts/system-info")
  readonly property string hardwareInfoScript: localPath("scripts/hardware-info.py")

  // ---- settings --------------------------------------------------------
  // `settingsRaw` is the inline shell.json entry as the shell injects it
  // into the widgets; a change made from the panel is applied through
  // `pendingSettings` until the shell delivers the written entry back.
  property var settingsRaw: ({})
  property var pendingSettings: null
  readonly property var cfg: {
    var merged = {}
    var k
    var raw = store.settingsRaw
    if (raw && typeof raw === "object") for (k in raw) merged[k] = raw[k]
    var pending = store.pendingSettings
    if (pending && typeof pending === "object") for (k in pending) merged[k] = pending[k]
    return Model.readSettings(merged)
  }
  readonly property var segmentsSetting: cfg.segments
  readonly property var barOrder: cfg.barOrder
  readonly property string barStyle: cfg.barStyle
  readonly property int barGraphWidth: cfg.barGraphWidth
  readonly property int barIntervalMs: cfg.barIntervalMs
  readonly property int streamIntervalMs: idle ? Math.max(barIntervalMs, 5000) : barIntervalMs
  readonly property int panelIntervalMs: cfg.panelIntervalMs
  // Enough for a minute at the fastest supported cadence (250 ms), even
  // after switching to slower collection. Timestamps trim the actual span.
  readonly property int historyLimit: 242
  readonly property int processCount: cfg.processCount
  readonly property string networkInterface: cfg.networkInterface
  readonly property string gpuDevice: cfg.gpuDevice
  readonly property string gpuDeviceId: cfg.gpuDeviceId
  readonly property string integratedGpuDevice: cfg.integratedGpuDevice
  readonly property string integratedGpuDeviceId: cfg.integratedGpuDeviceId
  readonly property bool diskFallbackWithoutGpu: cfg.diskFallbackWithoutGpu
  readonly property string diskDevice: cfg.diskDevice
  readonly property string diskDeviceId: cfg.diskDeviceId
  readonly property string barPaletteMode: cfg.barPalette
  readonly property string barLabelsMode: cfg.barLabels
  readonly property string rateUnit: cfg.rateUnit
  readonly property string temperatureUnit: cfg.temperatureUnit

  onCfgChanged: {
    if (!cfg.amdBackgroundHistory) amdBgSuppressed = false
    if (gpuListReady && sysInfoReady) reconcileGpuTopology()
    Qt.callLater(migrateDevicePins)
  }

  function migrateDevicePins() {
    var patch = Model.devicePinMigration(cfg, gpuTopologyReady && !gpuListFailed ? gpus : null, diskInfo)
    if (Object.keys(patch).length > 0) persistSettings(patch)
  }

  function applySettings(raw) {
    var incoming = raw && typeof raw === "object" ? raw : {}
    // Compare confirmed shell entries, before optimistic writes or an
    // inventory result can rewrite the old compatibility name. A policy
    // edit clears its unchanged ID through the same typed writer.
    var reset = Model.devicePolicyResetPatch(Model.readSettings(settingsRaw), Model.readSettings(incoming))
    settingsRaw = incoming
    settingsReady = true
    pendingSettings = null
    pendingSettingsTimer.stop()
    if (Object.keys(reset).length > 0) persistSettings(reset)
  }

  // Persist a partial settings object through the shell's in-process
  // writer (full typed entry; unknown keys kept, defaults dropped). A
  // shell without the writer falls back to `omarchy bar set --json`.
  function persistSettings(patch) {
    if (!patch || typeof patch !== "object") return
    var merged = {}
    var changes = {}
    var k
    if (pendingSettings) for (k in pendingSettings) merged[k] = pendingSettings[k]
    for (k in patch) {
      if (Object.prototype.hasOwnProperty.call(Model.SETTING_DEFAULTS, k)) {
        changes[k] = patch[k]
        merged[k] = patch[k]
      }
    }
    var next = Model.settingsPatch(settingsRaw, merged)
    var reset = Model.devicePolicyResetPatch(cfg, Model.readSettings(next))
    for (k in reset) {
      changes[k] = reset[k]
      merged[k] = reset[k]
    }
    if (Object.keys(reset).length > 0) next = Model.settingsPatch(next, reset)
    pendingSettings = merged
    pendingSettingsTimer.restart()
    if (shell && typeof shell.updateEntryInline === "function") {
      try {
        var changed = shell.updateEntryInline(moduleName, next)
        if (changed === false) {
          // Nothing to write: the file already holds these values.
          pendingSettings = null
          pendingSettingsTimer.stop()
        }
        return
      } catch (e) {
        // fall through to the CLI path
      }
    }
    if (typeof runCommand !== "function") return
    for (k in changes) {
      if (!Object.prototype.hasOwnProperty.call(changes, k)) continue
      if (!/^[A-Za-z][A-Za-z0-9]*$/.test(k)) continue
      var value = Object.prototype.hasOwnProperty.call(next, k) ? next[k] : Model.SETTING_DEFAULTS[k]
      runCommand("omarchy bar set " + shellQuote(moduleName) + " " + k + " "
                 + shellQuote(JSON.stringify(value)) + " --json")
    }
  }

  function shellQuote(v) {
    return "'" + String(v).replace(/'/g, "'\\''") + "'"
  }

  // An optimistic value that the shell never confirmed (write refused,
  // file unchanged) must not outlive the file.
  Timer {
    id: pendingSettingsTimer
    interval: 4000
    repeat: false
    onTriggered: store.pendingSettings = null
  }

  function segmentEnabled(name) {
    return effectiveBarSegments.indexOf(name) !== -1
  }

  function setBarSegment(name, enabled) {
    persistSettings(Model.barSegmentPatch(cfg, name, enabled,
      gpuTopologyReady && !discreteGpuAvailable && !gpuListFailed))
  }

  // ---- viewers ---------------------------------------------------------
  // Each widget copy reports what is on screen; the store only runs the
  // on-demand samplers somebody is looking at.
  property var viewers: ({})
  property int gpuSegmentViewers: 0
  property int gpuTabViewers: 0
  property int gpuPowerViewers: 0
  property bool updatingViewers: false
  property int cpuTabViewers: 0
  property int memTabViewers: 0
  property int diskTabViewers: 0
  property int netTabViewers: 0
  property int hardwareTabViewers: 0
  property int openPanels: 0
  property int expandedProcessViewers: 0
  property bool idle: false
  property bool sessionLocked: false

  function setViewer(id, state) {
    var next = {}
    for (var k in viewers) if (k !== id) next[k] = viewers[k]
    if (state && typeof state === "object") next[id] = state
    viewers = next
    recomputeViewers()
  }

  function clearViewer(id) {
    setViewer(id, null)
  }

  function recomputeViewers() {
    var seg = 0, gpuTab = 0, gpuPower = 0, cpuTab = 0, memTab = 0, diskTab = 0, netTab = 0, hardwareTab = 0, open = 0, expanded = 0
    var total = 0, active = 0, lockedCount = 0
    for (var k in viewers) {
      var v = viewers[k]
      if (!v) continue
      total++
      if (!v.idle) active++
      if (v.locked) lockedCount++
      if (v.gpuSegment) seg++
      if (v.gpuTab) gpuTab++
      if (v.open && v.cpuTab) cpuTab++
      if (v.open && v.memTab) memTab++
      if (v.open && v.diskTab) diskTab++
      if (v.netTab) netTab++
      if (v.open && v.hardwareTab) {
        hardwareTab++
        if (v.gpuPower) gpuPower++
      }
      if (v.open) open++
      if (v.open && v.expandedProcesses && (v.cpuTab || v.memTab || v.diskTab)) expanded++
    }
    var prevStreamInterval = streamIntervalMs
    updatingViewers = true
    gpuSegmentViewers = seg
    gpuTabViewers = gpuTab
    gpuPowerViewers = gpuPower
    cpuTabViewers = cpuTab
    memTabViewers = memTab
    diskTabViewers = diskTab
    netTabViewers = netTab
    hardwareTabViewers = hardwareTab
    expandedProcessViewers = expanded
    openPanels = open
    idle = total > 0 && active === 0 && open === 0
    sessionLocked = total > 0 && lockedCount === total && open === 0
    updatingViewers = false
    updateGpuControl()
    reconcileGpuHelpers()
    reconcileNvidia()
    if (streamIntervalMs !== prevStreamInterval) restartStream()
  }

  // Private, leased control is the common demand decision for all AMD readers.
  readonly property string gpuControlDirectory: Quickshell.env("XDG_RUNTIME_DIR")
    + "/quadrant-control." + Quickshell.processId + "." + Date.now().toString(36) + Math.random().toString(36).slice(2)
  readonly property string gpuControlPath: gpuControlDirectory + "/control"
  property bool gpuControlReady: false
  property bool gpuStoreReady: false
  property bool gpuControlWriteFailed: false
  property double gpuControlLastLeaseExpiryMs: 0
  property double gpuControlPendingExpiryMs: 0
  property int gpuControlPublishedDemand: 0
  property bool gpuControlPublishedIntegrated: false
  property string gpuControlPublishedSignature: ""
  property int gpuControlPendingDemand: 0
  property bool gpuControlPendingIntegrated: false
  property string gpuControlPendingSignature: ""
  property bool streamGpuDisabled: false
  property bool restartingStream: false
  readonly property bool gpuControlNeeded: !!((gpu && (gpu.vendor === "amd" || gpu.vendor === "intel"))
    || (integratedGpu && integratedGpu.vendor === "amd"))
  readonly property bool integratedControlWanted: !!(integratedGpu && integratedGpu.vendor === "amd"
    && !sameAmdDevice && cpuTabViewers > 0)
  onGpuControlNeededChanged: if (gpuStoreReady) ensureGpuControlDirectory()
  onCpuTabViewersChanged: if (!updatingViewers) reconcileGpuHelpers()
  property int gpuControlGeneration: 1
  property string gpuControlLastSignature: ""
  property double gpuPolicyNowMs: 0
  property string gpuControlError: ""
  property double amdBgNotBeforeMs: 0
  property double amdLastAttemptMs: 0
  property int amdLastBgIntervalMs: 10000
  property bool amdBgGuardPending: false
  property bool amdBgSuppressed: false
  property int amdHelperHoldGeneration: 0
  // Hardware needs stream watts only. Keep DRM process sampling separate.
  readonly property bool amdDemand: gpuSegmentViewers > 0 || gpuTabViewers > 0 || gpuPowerViewers > 0
  readonly property bool sameAmdDevice: !!(gpu && integratedGpu && gpu.vendor === "amd"
    && integratedGpu.vendor === "amd" && gpu.deviceId === integratedGpu.deviceId && gpu.path === integratedGpu.path)
  readonly property bool amdLiveDemand: amdDemand || (sameAmdDevice && cpuTabViewers > 0)
  readonly property bool amdBackgroundWanted: settingsReady && !sessionLocked && !amdLiveDemand
    && cfg.amdBackgroundHistory && !!(gpu && gpu.vendor === "amd")
  readonly property int amdControlDemand: amdLiveDemand ? 1 : amdBackgroundWanted ? 2 : 0
  readonly property string gpuControlSignature: Model.gpuControlSignature(gpu,
    integratedGpu && integratedGpu.vendor === "amd" && !sameAmdDevice ? integratedGpu : null,
    amdControlDemand, integratedControlWanted)
  onGpuControlSignatureChanged: if (!updatingViewers) updateGpuControl()

  function hasActiveStaleLease() {
    if (!(gpuControlLastLeaseExpiryMs > 0)) return false
    var nowMs = currentGpuTimeMs()
    return !(nowMs > 0) || nowMs <= gpuControlLastLeaseExpiryMs
  }

  function disableStreamGpuOnStaleLease(allowRestart) {
    if (!hasActiveStaleLease()) return
    if (!streamGpuDisabled) {
      streamGpuDisabled = true
      if (allowRestart !== false && !restartingStream && streamProc.running) restartStream()
    }
  }

  function hasOutstandingAmdHelper() {
    return !!(gpu && gpu.vendor === "amd"
      && discreteGpuProc.collecting
      && discreteGpuProc.activeDeviceKey === Model.gpuRuntimeKey(gpu))
  }

  function invalidateGpuClock() {
    gpuPolicyNowMs = 0
    if (gpu && gpu.vendor === "amd") amdBgGuardPending = true
    writeGpuControl()
  }

  function recordAmdAttempt(attemptMs, deadlineMs, allowRestart) {
    if (!gpu || gpu.vendor !== "amd") return
    var attempt = Math.floor(Number(attemptMs) || 0)
    var deadline = Math.floor(Number(deadlineMs) || 0)
    var changed = false
    if (attempt > amdLastAttemptMs) {
      amdLastAttemptMs = attempt
      changed = true
    }
    var minFromAttempt = amdLastAttemptMs > 0 ? amdLastAttemptMs + Math.max(amdLastBgIntervalMs, 10000) : 0
    var targetDeadline = Math.max(deadline, minFromAttempt)
    if (targetDeadline > amdBgNotBeforeMs) {
      amdBgNotBeforeMs = targetDeadline
      changed = true
    }
    if (changed) writeGpuControl(allowRestart)
  }

  function writeGpuControl(allowRestart) {
    ensureGpuControlDirectory()
    if (!gpuControlReady) return false
    if (!gpuControlNeeded) {
      // Revoke the last device immediately when switching to NVIDIA/none;
      // its control file then needs no periodic writes.
      gpuControlPendingExpiryMs = 0
      gpuControlPendingDemand = 0
      gpuControlPendingIntegrated = false
      gpuControlPendingSignature = ""
      try {
        gpuControlFile.setText("")
      } catch (e) {
        gpuControlWriteFailed = true
        gpuControlError = "GPU collection control is unavailable"
      }
      if (gpuControlWriteFailed) {
        disableStreamGpuOnStaleLease(allowRestart)
        return false
      }
      return true
    }
    var nowMs = currentGpuTimeMs()
    if (!(nowMs > 0)) {
      // Without a valid boot clock we cannot mint a leased file; actively
      // revoke any prior control file on disk so readers fail closed.
      if (hasActiveStaleLease() || amdBgGuardPending) {
        gpuControlPendingExpiryMs = 0
        gpuControlPendingDemand = 0
        gpuControlPendingIntegrated = false
        gpuControlPendingSignature = ""
        try {
          gpuControlFile.setText("")
        } catch (e) {
          gpuControlWriteFailed = true
          gpuControlError = "GPU collection control is unavailable"
        }
        if (gpuControlWriteFailed) disableStreamGpuOnStaleLease(allowRestart)
      }
      return false
    }
    var expires = Math.floor(nowMs) + 6000
    var helperHold = !amdBgGuardPending && amdControlDemand === 2 && hasOutstandingAmdHelper()
    var effectiveDemand = amdBgGuardPending || helperHold ? 0 : amdControlDemand
    if (helperHold) amdHelperHoldGeneration = gpuControlGeneration
    else if (amdBgGuardPending || amdControlDemand !== 2) amdHelperHoldGeneration = 0
    gpuControlPendingExpiryMs = expires
    gpuControlPendingDemand = effectiveDemand
    gpuControlPendingIntegrated = integratedControlWanted
    gpuControlPendingSignature = gpuControlSignature
    try {
      gpuControlFile.setText(Model.gpuControlText(gpuControlGeneration, expires,
        gpu, integratedGpu && integratedGpu.vendor === "amd" && !sameAmdDevice ? integratedGpu : null,
        effectiveDemand, integratedControlWanted, amdBgNotBeforeMs, amdLastAttemptMs))
    } catch (e) {
      gpuControlWriteFailed = true
      gpuControlError = "GPU collection control is unavailable"
    }
    if (gpuControlWriteFailed) {
      var restrictive = effectiveDemand < gpuControlPublishedDemand
        || (gpuControlPublishedIntegrated && !integratedControlWanted)
        || (gpuControlPublishedSignature !== "" && gpuControlSignature !== gpuControlPublishedSignature)
      if (restrictive) disableStreamGpuOnStaleLease(allowRestart)
      return false
    }
    return true
  }

  function updateGpuControl() {
    if (gpuControlSignature !== gpuControlLastSignature) {
      var previous = Model.safeJson(gpuControlLastSignature)
      var prevDemand = previous ? (previous[6] === true ? 1 : Number(previous[6]) || 0) : 0
      gpuControlLastSignature = gpuControlSignature
      gpuControlGeneration++
      discreteDrmPrev = null
      discreteDrmSnap = null
      igpuDrmPrev = null
      gpuProcessRows = []
      if (gpu && gpu.vendor === "amd") {
        clearAmdHelper()
        if (amdControlDemand === 1) {
          amdCollectionState = "waiting"
        } else {
          amdCollectionState = "held"
          if (amdControlDemand === 2 && amdLastAttemptMs > 0) {
            var target = amdLastAttemptMs + Math.max(amdLastBgIntervalMs, 10000)
            if (target > amdBgNotBeforeMs) amdBgNotBeforeMs = target
          }
        }
      }
      if (!amdDemand) {
        discreteGpuProc.stop()
        if (prevDemand > 0 && amdControlDemand === 0) markGpuGap(Date.now() / 1000)
      }
      if (cpuTabViewers === 0) igpuProc.stop()
      reconcileGpuHelpers()
    }
    writeGpuControl()
  }

  function ensureGpuControlDirectory() {
    if (gpuStoreReady && gpuControlNeeded && !gpuControlReady && !gpuControlDirProc.running && !gpuControlRetry.running)
      gpuControlDirProc.running = true
  }
  Process {
    id: gpuControlDirProc
    command: ["mkdir", "-m", "700", "--", store.gpuControlDirectory]
    onExited: function (code) {
      if (code === 0) {
        store.gpuControlReady = true
        policyUptime.reload()
      } else {
        store.gpuControlError = "GPU collection control is unavailable"
        gpuControlRetry.restart()
      }
    }
  }
  Timer {
    id: gpuControlRetry
    interval: 2000
    onTriggered: {
      if (store.gpuControlNeeded && !store.gpuControlReady && !gpuControlDirProc.running)
        gpuControlDirProc.running = true
    }
  }
  ElapsedTimer { id: gpuPolicyElapsed }
  function currentGpuTimeMs() {
    return gpuPolicyNowMs > 0 ? gpuPolicyNowMs + gpuPolicyElapsed.elapsedMs() : 0
  }
  FileView {
    id: gpuControlFile
    path: store.gpuControlPath
    atomicWrites: true
    blockWrites: true
    printErrors: false
    onSaved: {
      store.gpuControlWriteFailed = false
      store.gpuControlError = ""
      store.gpuControlLastLeaseExpiryMs = store.gpuControlPendingExpiryMs
      store.gpuControlPublishedDemand = store.gpuControlPendingDemand
      store.gpuControlPublishedIntegrated = store.gpuControlPendingIntegrated
      store.gpuControlPublishedSignature = store.gpuControlPendingSignature
      if (store.streamGpuDisabled) {
        store.streamGpuDisabled = false
        Qt.callLater(store.restartStream)
      }
    }
    onSaveFailed: {
      store.gpuControlWriteFailed = true
      store.gpuControlError = "GPU collection control is unavailable"
    }
  }
  FileView {
    id: policyUptime
    path: store.gpuControlNeeded ? (Quickshell.env("QUADRANT_UPTIME_PATH") || "/proc/uptime") : ""
    printErrors: false
    onLoaded: {
      var raw = text().trim().split(/\s+/)[0] || ""
      var valid = /^(?:0|[1-9][0-9]*)\.[0-9]{2}$/.test(raw)
      var value = valid ? Math.round(Number(raw) * 1000) : 0
      if (isFinite(value) && value > 0) {
        gpuPolicyElapsed.restartMs()
        store.gpuPolicyNowMs = value
        if (store.amdBgGuardPending) {
          var nowMs = Math.floor(value)
          store.amdLastAttemptMs = Math.max(store.amdLastAttemptMs, nowMs)
          store.amdBgNotBeforeMs = Math.max(store.amdBgNotBeforeMs, nowMs + Math.max(store.amdLastBgIntervalMs, 10000))
          store.amdBgGuardPending = false
        }
        if (store.gpuControlLastLeaseExpiryMs > 0 && value > store.gpuControlLastLeaseExpiryMs) {
          store.gpuControlLastLeaseExpiryMs = 0
          store.gpuControlPublishedDemand = 0
          store.gpuControlPublishedIntegrated = false
          store.gpuControlPublishedSignature = ""
          if (store.streamGpuDisabled) {
            store.streamGpuDisabled = false
            Qt.callLater(store.restartStream)
          }
        }
        store.updateGpuControl()
      } else {
        store.invalidateGpuClock()
      }
    }
    onLoadFailed: store.invalidateGpuClock()
  }
  Timer {
    interval: 1000
    running: store.gpuControlReady && store.gpuControlNeeded
    repeat: true
    onTriggered: policyUptime.reload()
  }

  property var amdStreamReading: null
  property var amdHeldReading: null
  property double gpuGapMs: 0
  property double gpuGapAt: 0
  function clearAmdHelper() {
    if (discreteGpuLive && gpu && gpu.vendor === "amd"
        && (!discreteGpuLive.path || discreteGpuLive.path === gpu.path)
        && (!amdHeldReading || discreteGpuLive.acquiredMs > amdHeldReading.acquiredMs))
      amdHeldReading = discreteGpuLive
    discreteGpuLive = null
  }
  onAmdCollectionStateChanged: {
    if (amdCollectionState !== "fresh") { clearAmdHelper(); discreteGpuProc.stop() }
    if (!updatingViewers) reconcileGpuHelpers()
  }
  property string amdCollectionState: "waiting"
  property string amdPowerState: "unknown"
  property string amdHelperError: ""
  property string integratedGpuCollectionState: "waiting"
  property string integratedGpuPowerState: "unavailable"
  property double integratedGpuAcquiredMs: 0
  property var gpuSourceSequences: ({})
  property double lastGpuHistoryMs: 0
  readonly property string gpuCollectionText: nvidiaSelected
    ? Model.nvidiaReadingLabel(nvidiaCollectionState, nvidiaPm, nvidiaGpu, nvidiaNowMs)
    : gpu && gpu.vendor === "amd"
    ? Model.gpuReadingLabel(amdCollectionState, amdPowerState,
        gpuLive ? gpuLive.acquiredMs : 0, gpuPolicyNowMs, Math.max(6000, (gpuTabViewers > 0 && discreteGpuLive ? panelIntervalMs : barIntervalMs) * 3))
        + (gpuControlError ? " · " + gpuControlError : "")
        + (amdHelperError ? " · " + amdHelperError : "") : ""
  readonly property string integratedGpuCollectionText: integratedGpu && integratedGpu.vendor === "amd"
    ? Model.gpuReadingLabel(integratedGpuCollectionState, integratedGpuPowerState,
        integratedGpuAcquiredMs, gpuPolicyNowMs, Math.max(6000, panelIntervalMs * 3)) : ""

  function recordGpuLongGap(hourAt) {
    if (!gpu) return
    gpuLong = adoptLoaded("gpu", gpuSeriesIdentity, gpu.card)
    if (gpuLong.length === 0) {
      var bucket = Math.floor(hourAt / longBucketS) * longBucketS
      pendingLiveGapBucket = Math.max(pendingLiveGapBucket, bucket)
      if (!gpuHistoryLoadSettled) pendingSavedGapBucket = Math.max(pendingSavedGapBucket, bucket)
      return
    }
    gpuLong = Model.pushBucketGap(gpuLong, hourAt, longBucketS, longWindowS)
  }

  function pushGpuLongPoint(point, ts) {
    if (!gpu) return
    var base = adoptLoaded("gpu", gpuSeriesIdentity, gpu.card)
    var start = Math.floor(ts / longBucketS) * longBucketS
    var liveGap = pendingLiveGapBucket
    pendingLiveGapBucket = -1
    if (liveGap >= 0 && base.length > 0 && liveGap >= base[base.length - 1].t && liveGap <= start)
      base = Model.pushBucketGap(base, liveGap, longBucketS, longWindowS)
    var next = Model.pushBucket(base, point, ts, longBucketS, longWindowS)
    if (liveGap >= 0 && next.length === 1 && next[0].t === start && liveGap <= start && next[0].gap !== 1)
      next[0] = Object.assign({}, next[0], { bb: 1 })
    gpuLong = next
  }

  function markGpuGap(ts, observedMs) {
    if (!gpu || gpu.vendor !== "amd") return
    var mono = observedMs > 0 ? observedMs : currentGpuTimeMs()
    var minuteAt = ts, hourAt = ts
    // A newer helper may be handled before this queued stream observation.
    // Clamp that gap without hiding a real wall-clock rollback observed at
    // advancing boot time. Equal boot times can share /proc/uptime's tick.
    if (mono > 0 && mono <= lastGpuHistoryMs) {
      if (gpuHistory.length) minuteAt = Math.max(ts, gpuHistory[gpuHistory.length - 1].t)
      if (gpuLong.length) hourAt = Math.max(ts, gpuLong[gpuLong.length - 1].t)
    }
    var gapAt = Math.max(minuteAt, hourAt)
    if (mono > gpuGapMs) gpuGapAt = gapAt
    else if (mono === gpuGapMs) gpuGapAt = Math.max(gpuGapAt, gapAt)
    gpuGapMs = Math.max(gpuGapMs, mono)
    lastGpuHistoryMs = Math.max(lastGpuHistoryMs, mono)
    gpuHistory = Model.pushHistoryGap(gpuHistory, minuteAt, 60, historyLimit * 3)
    recordGpuLongGap(hourAt)
  }

  function acceptAmdStream(reading, observedAt, observedMs, rawReading) {
    if (!gpu || gpu.vendor !== "amd") return
    if (!reading) {
      // Distinguish an in-flight packet from a prior generation/device handoff
      // from a genuine missing/expired/invalid control fail-closed response.
      if (rawReading && rawReading.kind === "amd"
          && (rawReading.generation !== gpuControlGeneration || rawReading.path !== gpu.path)) {
        amdCollectionState = amdDemand ? "waiting" : "held"
        return
      }
      amdCollectionState = amdDemand ? "waiting" : "held"
      if (amdControlDemand > 0) markGpuGap(observedAt || Date.now() / 1000, observedMs)
      return
    }
    if (reading.generation !== gpuControlGeneration || reading.path !== gpu.path) {
      amdCollectionState = amdDemand ? "waiting" : "held"
      return
    }
    var reportedInterval = reading.bgIntervalMs > 0 ? reading.bgIntervalMs : (reading.intervalMs > 0 ? reading.intervalMs : 0)
    if (reportedInterval > 0) {
      var prevInterval = amdLastBgIntervalMs
      amdLastBgIntervalMs = reportedInterval
      if (reportedInterval > prevInterval && amdLastAttemptMs > 0)
        recordAmdAttempt(amdLastAttemptMs, amdLastAttemptMs + reportedInterval)
    }
    if (reading.nextBgMs > 0 || (reading.acquiredMs > 0 && (reading.state === "fresh" || reading.state === "background" || reading.state === "failed")))
      recordAmdAttempt(reading.acquiredMs > 0 ? reading.acquiredMs : 0, reading.nextBgMs > 0 ? reading.nextBgMs : 0)

    if (reading.state === "cooldown") {
      amdHelperHoldGeneration = 0
      amdPowerState = reading.pm
      amdBgSuppressed = false
      if (!amdDemand) amdCollectionState = "held"
      return
    }
    if (reading.state === "background") {
      amdHelperHoldGeneration = 0
      if (!Model.gpuReadingAfterGap(reading, gpuGapMs, gpuGapAt)) return
      amdPowerState = reading.pm
      amdBgSuppressed = false
      if (!amdDemand) amdCollectionState = "held"
      if (!(reading.acquiredAt > 0) || !(reading.acquiredMs > 0) || !reading.sequence) {
        markGpuGap(observedAt || Date.now() / 1000, observedMs)
        return
      }
      var bgHasBusy = reading.busy !== null && reading.busy !== undefined
      var bgVramPct = Model.gpuVramPct(reading)
      if (bgHasBusy || bgVramPct !== null)
        recordAmdHistory(reading, reading.sequence, Math.max(reading.intervalMs || 10000, streamIntervalMs))
      else
        markGpuGap(observedAt || Date.now() / 1000, observedMs)
      return
    }
    if (reading.state === "fresh") {
      if (!Model.gpuReadingAfterGap(reading, gpuGapMs, gpuGapAt)) return
      amdCollectionState = "fresh"
      amdPowerState = reading.pm
      if (reading.bgEligible === false && cfg.amdBackgroundHistory) amdBgSuppressed = true
      else if (reading.bgEligible === true) amdBgSuppressed = false
      if (sameAmdDevice && cpuTabViewers > 0) {
        integratedGpuCollectionState = reading.state
        integratedGpuPowerState = reading.pm
      }
      if (reading.acquiredAt > 0 && reading.acquiredMs > 0) {
        amdStreamReading = reading
        if (sameAmdDevice && cpuTabViewers > 0) { integratedGpuLive = reading; integratedGpuAcquiredMs = reading.acquiredMs }
        var hasBusy = reading.busy !== null && reading.busy !== undefined
        if (hasBusy || Model.gpuVramPct(reading) !== null) recordAmdHistory(reading, reading.sequence, 0)
      } else {
        discreteDrmPrev = null
        discreteDrmSnap = null
        gpuProcessRows = []
        markGpuGap(observedAt || Date.now() / 1000, observedMs)
      }
      return
    }
    if (reading.state === "held") {
      if (reading.bgReason === "pm" && cfg.amdBackgroundHistory) amdBgSuppressed = true
      amdCollectionState = "held"
      amdPowerState = reading.pm
      discreteDrmPrev = null
      discreteDrmSnap = null
      gpuProcessRows = []
      // Temporary demand=0 published while an in-flight helper settles is a
      // cooldown hold, not suppression; preserve the current histogram bucket.
      if (reading.bgReason !== "pm" && amdControlDemand === 2 && !amdBgGuardPending
          && amdHelperHoldGeneration === reading.generation)
        return
      markGpuGap(observedAt || Date.now() / 1000, observedMs)
      return
    }
    amdCollectionState = (reading.state === "sleeping" || reading.state === "transitioning") ? reading.state : "failed"
    amdPowerState = reading.pm
    if (sameAmdDevice && cpuTabViewers > 0) {
      integratedGpuCollectionState = amdCollectionState
      integratedGpuPowerState = reading.pm
    }
    discreteDrmPrev = null
    discreteDrmSnap = null
    gpuProcessRows = []
    markGpuGap(observedAt || Date.now() / 1000, observedMs)
  }

  function recordAmdHistory(reading, sequence, backgroundIntervalMs) {
    if (!sequence || !Model.gpuReadingAfterGap(reading, gpuGapMs, gpuGapAt)) return
    var source = sequence.indexOf("helper:") === 0 ? "helper" : "stream"
    if (gpuSourceSequences[source] === sequence || reading.acquiredMs < lastGpuHistoryMs) return
    var busyVal = reading.busy !== null && reading.busy !== undefined ? reading.busy : null
    var vramVal = Model.gpuVramPct(reading)
    if (busyVal === null && vramVal === null) return
    var sequences = Object.assign({}, gpuSourceSequences)
    sequences[source] = sequence
    gpuSourceSequences = sequences
    lastGpuHistoryMs = reading.acquiredMs
    var finePoint = { b: busyVal, v: vramVal }
    var longPoint = { b: busyVal, v: vramVal }
    var bgMs = Number(backgroundIntervalMs) || 0
    if (bgMs > 0) {
      finePoint._cadenceS = bgMs / 1000
      if (bgMs > 17000) longPoint._cadenceS = bgMs / 1000
    }
    gpuHistory = Model.pushTimedWindow(gpuHistory, finePoint, reading.acquiredAt, 60, historyLimit * 3)
    pushGpuLongPoint(longPoint, reading.acquiredAt)
  }

  // ---- derived bar lists -----------------------------------------------
  readonly property var effectiveBarSegments: Model.effectiveSegments(
    segmentsSetting, gpuTopologyReady, discreteGpuAvailable, diskFallbackWithoutGpu, gpuListFailed !== true, barOrder)
  readonly property var visibleBarCells: Model.visibleBarCells(effectiveBarSegments, discreteGpuAvailable, diskAvailable, cpuTempAvailable)
  // Latched so one failed read cannot make the temperature cell flicker.
  property bool cpuTempAvailable: false

  // ---- stream state ----------------------------------------------------
  property var sample: null
  property var prevSample: null
  property bool streamLive: false
  readonly property int streamProcessId: Number(streamProc.processId || 0)
  property double lastSampleAtMs: 0
  property double streamStartedAtMs: 0
  property string streamError: ""
  property var cpuPct: null
  property var coreUsage: ({})
  property var memComp: null
  property var swapRate: ({ inKBs: 0, outKBs: 0 })
  property var ifaceRates: null
  property var cpuHistory: []
  property var memHistory: []
  property var pressureHistory: []
  property var gpuHistory: []
  property var netHistory: []
  property var diskHistory: []
  property var tempHistory: []   // bar trend only; never saved
  property var diskRateList: null
  property var diskRates: null
  readonly property var cpuFreqMhz: sample && sample.cpuFreqMhz !== undefined ? sample.cpuFreqMhz : null
  readonly property bool diskAvailable: sample !== null && sample.disk && sample.disk.length > 0

  // ---- identity --------------------------------------------------------
  property var sysInfo: null
  property bool sysInfoReady: false
  property var diskInfo: null
  property bool diskInfoReady: false
  property string diskInfoError: ""
  property var prevDiskCounters: null
  property string prevDiskTarget: ""

  // ---- GPU state -------------------------------------------------------
  property var rawGpus: []
  property var rawDetectedGpus: []
  readonly property var detectedGpus: Model.reconcileGpuTopology(rawDetectedGpus, sysInfo, integratedGpuDevice, integratedGpuDeviceId).gpus
  property var gpus: []
  property var discreteGpus: []
  property var integratedGpus: []
  property var gpu: null
  property var integratedGpu: null
  property bool gpuListReady: false
  property bool gpuListFailed: false
  property bool gpuTopologyReady: false
  property var nvidiaGpu: null
  property var discreteGpuLive: null
  property var discreteDrmPrev: null
  property var discreteDrmSnap: null
  property var gpuProcessRows: []
  property var nvidiaApps: []
  // Per-process GPU rows for the GPU tab: DRM busy share + resident
  // memory (AMD/Intel) or compute-app memory (NVIDIA, memory only).
  readonly property var gpuRows: {
    var raw = []
    var i
    if (nvidiaSelected) {
      for (i = 0; i < nvidiaApps.length; i++)
        raw.push({ pid: nvidiaApps[i].pid, comm: nvidiaApps[i].comm, value: 0,
                   vram: Model.nvidiaMiBToBytes(nvidiaApps[i].memUsedM) || 0 })
    } else {
      for (i = 0; i < gpuProcessRows.length; i++)
        raw.push({ pid: gpuProcessRows[i].pid, comm: gpuProcessRows[i].comm, value: gpuProcessRows[i].busy,
                   vram: gpuProcessRows[i].dedicated + gpuProcessRows[i].shared })
    }
    return Model.rankGpuRows(raw, processCount)
  }

  property var igpuDrmPrev: null
  property string gpuDetectionError: ""
  property string gpuDeviceWarning: ""
  readonly property string integratedGpuWarning: {
    if (!gpuTopologyReady || gpuListFailed) return ""
    if (!integratedGpuDeviceId && (integratedGpuDevice === "auto" || integratedGpuDevice === "none")) return ""
    if (integratedGpu) return ""
    return "Pinned integrated GPU " + (integratedGpuDeviceId || integratedGpuDevice) + " is not available"
  }
  property var integratedGpuLive: null
  property string integratedGpuError: ""

  readonly property bool discreteGpuAvailable: gpuTopologyReady && gpu !== null && gpuListFailed !== true
  readonly property bool nvidiaSelected: gpu !== null && gpu.vendor === "nvidia"
  // Legacy index zero is safe only when both DRM and PCI scans agree
  // there is a single NVIDIA display device.
  readonly property string nvidiaTarget: {
    if (!nvidiaSelected) return ""
    if (gpu.deviceId) return gpu.deviceId
    return !gpu.slot && discreteGpus.filter(function (g) { return g.vendor === "nvidia" }).length === 1 ? "0" : ""
  }
  readonly property bool igpuSampleable: {
    if (!integratedGpu) return false
    var v = integratedGpu.vendor
    return v === "amd" || v === "intel"
  }
  // The stream carries AMD busy from sysfs; DRM sampling is needed for
  // Intel cards, for AMD cards whose sysfs lacks gpu_busy_percent, and —
  // while the GPU tab is open — for per-process rows on either.
  readonly property bool drmSampleable: {
    if (!gpu || !gpu.path) return false
    if (gpu.vendor === "intel") return true
    if (gpu.vendor === "amd") {
      if (amdCollectionState !== "fresh") return false
      return !!amdStreamReading && (amdStreamReading.busy === null || amdStreamReading.busy === undefined)
    }
    return false
  }
  // Committed helper demand properties reconciled atomically so sequential
  // viewer assignments cannot cause intermediate timer restarts or clear DRM baselines.
  property bool discretePollWanted: false
  property bool igpuPollWanted: false
  function computeDiscretePollWanted() {
    if (!gpu || !gpu.path) return false
    if (gpu.vendor !== "amd" && gpu.vendor !== "intel") return false
    if (gpu.vendor === "amd" && amdCollectionState !== "fresh") return false
    if (gpuTabViewers > 0) return true
    return drmSampleable && gpuSegmentViewers > 0
  }
  function reconcileGpuHelpers() {
    var nextDiscrete = computeDiscretePollWanted()
    var nextIgpu = igpuSampleable && cpuTabViewers > 0
    if (nextDiscrete !== discretePollWanted) {
      discretePollWanted = nextDiscrete
      if (!nextDiscrete) {
        discreteGpuProc.stop()
        discreteDrmPrev = null
        discreteDrmSnap = null
        gpuProcessRows = []
        if (gpu && gpu.vendor === "amd") clearAmdHelper()
      }
    }
    if (nextIgpu !== igpuPollWanted) {
      igpuPollWanted = nextIgpu
      if (!nextIgpu) {
        igpuProc.stop()
        igpuDrmPrev = null
        if (integratedGpu && integratedGpu.vendor === "amd") integratedGpuCollectionState = "held"
      }
    }
  }
  onIgpuSampleableChanged: if (!updatingViewers) reconcileGpuHelpers()
  onGpuChanged: if (!updatingViewers) reconcileGpuHelpers()

  // GPU segment value: { pct, estimated } or null. The stream's sysfs
  // busy wins; the DRM overlay only stands in when the stream has none.
  readonly property var gpuDisplay: {
    if (!gpu) return null
    if (gpu.vendor === "nvidia") {
      if (gpuLive && gpuLive.utilPct !== null) return ({ pct: gpuLive.utilPct, estimated: false })
      return null
    }
    var g = gpu.vendor === "amd" ? gpuLive : sample ? sample.gpu : null
    if (g && g.busy !== null && g.busy !== undefined) return ({ pct: g.busy, estimated: false })
    var extra = discreteGpuLive
    if (extra && extra.busy !== null && extra.busy !== undefined)
      return ({ pct: extra.busy, estimated: extra.busySource !== "drm" && extra.busySource !== "sysfs" })
    if (g && g.kind === "intel" && g.freqCurMhz !== null && g.freqMaxMhz !== null && g.freqMaxMhz > 0)
      return ({ pct: Model.clamp(100 * g.freqCurMhz / g.freqMaxMhz, 0, 100), estimated: true })
    if (extra && extra.freqEstimate !== null && extra.freqEstimate !== undefined)
      return ({ pct: extra.freqEstimate, estimated: true })
    return null
  }
  // Live GPU object for VRAM: nvidia rows, else the DRM overlay, else the stream.
  readonly property var gpuLive: {
    if (!gpu) return null
    if (gpu.vendor === "nvidia") return nvidiaCollectionState === "fresh" && nvidiaMode ? nvidiaGpu : null
    if (gpu.vendor === "amd") {
      var reading = amdStreamReading && (!amdStreamReading.path || amdStreamReading.path === gpu.path) ? amdStreamReading : null
      if (discreteGpuLive && (!discreteGpuLive.path || discreteGpuLive.path === gpu.path)
          && (!reading || discreteGpuLive.acquiredMs > reading.acquiredMs)) reading = discreteGpuLive
      if (amdHeldReading && (!amdHeldReading.path || amdHeldReading.path === gpu.path)
          && (!reading || amdHeldReading.acquiredMs > reading.acquiredMs)) reading = amdHeldReading
      return reading
    }
    if (discreteGpuLive) return discreteGpuLive
    return sample ? sample.gpu : null
  }

  readonly property var gpuDetailLive: gpu && gpu.vendor === "amd" ? discreteGpuLive : gpuLive
  readonly property string gpuDetailAge: gpu && gpu.vendor === "amd" && discreteGpuLive && discreteGpuLive.acquiredMs > 0 && gpuPolicyNowMs > 0
    ? "last read " + Math.floor(Math.max(0, gpuPolicyNowMs - discreteGpuLive.acquiredMs) / 1000) + "s ago" : ""

  // ---- disk / interface selection --------------------------------------
  // Resolve name and identity together. Independent bindings can briefly
  // pair a new inventory with the old name while QML propagates updates.
  readonly property var diskSelection: {
    if (!diskInfoReady) return ({ name: "", disk: null, tag: "" })
    var disks = diskInfo && diskInfo.disks ? diskInfo.disks : []
    var mounts = diskInfo && diskInfo.mounts ? diskInfo.mounts : []
    var backing = diskInfo && diskInfo.backing ? diskInfo.backing : {}
    var name = Model.pickDisk(disks, mounts, diskRateList, cfg.diskDevice, backing, cfg.diskDeviceId) || ""
    var disk = null
    for (var i = 0; i < disks.length; i++) if (disks[i].name === name) { disk = disks[i]; break }
    return ({ name: name, disk: disk, tag: Model.diskHistoryTag(disk, name) })
  }
  readonly property string effectiveDisk: diskSelection.name
  readonly property var selectedDisk: diskSelection.disk
  readonly property string diskIdentity: diskSelection.tag
  readonly property string diskRuntimeKey: effectiveDisk ? diskIdentity + ":" + effectiveDisk : ""
  property string diskSeriesIdentity: ""
  property string gpuSeriesIdentity: ""
  property string gpuSeriesVendor: ""
  readonly property bool pinnedDisk: diskDeviceId !== "" || (diskDevice !== "auto" && diskDevice !== "")
  readonly property string diskDeviceError: {
    if (!pinnedDisk || !diskInfoReady) return ""
    if (diskDeviceId) return effectiveDisk ? "" : "Pinned disk " + diskDeviceId + " is not available"
    var backing = diskInfo && diskInfo.backing ? diskInfo.backing : {}
    var disks = diskInfo && diskInfo.disks ? diskInfo.disks : []
    var name = Model.resolveBackingDisk(diskDevice, backing)
    if (Model.diskNamePresent(name, disks, diskRateList)) return ""
    if (Model.diskNamePresent(diskDevice, disks, diskRateList)) return ""
    return "Pinned disk " + diskDevice + " is not available"
  }
  readonly property string effectiveInterface: {
    if (networkInterface !== "auto" && networkInterface !== "") return networkInterface
    return sample ? Model.pickInterface(sample.r4, sample.r6, sample.net) : ""
  }
  readonly property bool pinnedInterface: networkInterface !== "auto" && networkInterface !== ""
  readonly property bool effectiveInterfaceAvailable: {
    if (!sample || effectiveInterface === "") return false
    for (var i = 0; i < sample.net.length; i++)
      if (sample.net[i].n === effectiveInterface) return true
    return false
  }
  readonly property string networkInterfaceError: {
    if (!pinnedInterface || !sample || effectiveInterfaceAvailable) return ""
    return "Pinned interface " + networkInterface + " is not available"
  }

  // History follows one interface and one disk; a switch starts fresh.
  onEffectiveInterfaceChanged: {
    netHistory = []
    netLong = []
    ifaceRates = null
    resetNetRows()
    if (netSampleWanted) pollNet()
  }
  onDiskRuntimeKeyChanged: { diskRates = null; prevDiskTarget = "" }
  onStreamLiveChanged: if (!streamLive) { prevDiskCounters = null; diskRates = null }
  onDiskIdentityChanged: {
    if (!diskIdentity) return
    if (diskSeriesIdentity !== diskIdentity) { diskHistory = []; diskLong = [] }
    diskSeriesIdentity = diskIdentity
  }

  // ---- stream wiring ---------------------------------------------------
  function handleSample(line) {
    var s = Model.parseStreamLine(line)
    if (!s) return
    handleParsedSample(s)
  }

  function handleParsedSample(s) {
    var rawGpu = s.gpu
    if (s.gpu && (!gpu || s.gpu.kind !== gpu.vendor || s.gpu.generation !== gpuControlGeneration || s.gpu.path !== gpu.path)) {
      s = Object.assign({}, s, { gpu: null })
    }
    var dt = prevSample ? s.ts - prevSample.ts : 0
    var pct = Model.cpuDelta(prevSample ? prevSample.cpu : null, s.cpu)
    cpuPct = pct
    var usage = {}
    if (prevSample && prevSample.cpuCores && s.cpuCores) {
      var coreDeltas = Model.cpuCoreDeltas(prevSample.cpuCores, s.cpuCores, prevSample.cpuCoreIds, s.cpuCoreIds)
      for (var c = 0; c < coreDeltas.length; c++) usage[coreDeltas[c].id] = coreDeltas[c].busy
    }
    coreUsage = usage
    var comp = Model.memComposition(s.mem)
    memComp = comp
    swapRate = Model.swapRates(prevSample ? prevSample.vm : null, s.vm, dt)
    var rates = Model.netRates(prevSample ? prevSample.net : null, s.net, dt)
    var ir = null
    for (var i = 0; i < rates.length; i++) {
      if (rates[i].name === effectiveInterface) { ir = rates[i]; break }
    }
    ifaceRates = ir
    if (pct) {
      var cpuPoint = { u: pct.user, s: pct.system, io: pct.iowait, st: pct.steal }
      cpuHistory = Model.pushTimedWindow(cpuHistory, cpuPoint, s.ts, 60, historyLimit)
      cpuLong = Model.pushBucket(adoptLoaded("cpu", ""), cpuPoint, s.ts, longBucketS, longWindowS)
    }
    // System PSI remains independent of availability and device selection.
    var psi = s.psi || {}
    var pressure = { cs10: psi.cs10, ms10: psi.ms10, mf10: psi.mf10, is10: psi.is10, if10: psi.if10 }
    pressureHistory = Model.pushTimedWindow(pressureHistory, pressure, s.ts, 60, historyLimit)
    pressureLong = Model.pushBucket(adoptLoaded("pressure", ""), pressure, s.ts, longBucketS, longWindowS)
    if (comp) {
      var memPoint = { u: comp.usedPct }
      memHistory = Model.pushTimedWindow(memHistory, memPoint, s.ts, 60, historyLimit)
      memLong = Model.pushBucket(adoptLoaded("mem", ""), memPoint, s.ts, longBucketS, longWindowS)
    }
    if (ir) {
      var netPoint = { rx: ir.rxBps, tx: ir.txBps }
      netHistory = Model.pushTimedWindow(netHistory, netPoint, s.ts, 60, historyLimit)
      netLong = Model.pushBucket(adoptLoaded("net", effectiveInterface), netPoint, s.ts, longBucketS, longWindowS)
    }
    var elapsed = prevSample && prevSample.uptimeS > 0 ? s.uptimeS - prevSample.uptimeS : 0
    var continuous = elapsed > 0 && elapsed <= Model.graphGapSeconds(streamIntervalMs / 1000, false)
    var dRates = Model.diskRates(prevDiskCounters, s.disk, continuous ? elapsed : 0)
    diskRateList = dRates
    var chosen = effectiveDisk
    var dr = null
    if (prevDiskCounters && prevDiskTarget === diskRuntimeKey && prevDiskCounters.some(function (d) { return d.n === chosen })) {
      for (var d = 0; d < dRates.length; d++) {
        if (dRates[d].name === chosen) { dr = dRates[d]; break }
      }
    }
    diskRates = dr
    if (dr) {
      var diskPoint = { r: dr.readBps, w: dr.writeBps, b: dr.utilPct }
      diskHistory = Model.pushTimedWindow(diskHistory, diskPoint, s.ts, 60, historyLimit)
      if (diskInfo)
        diskLong = Model.pushBucket(adoptLoaded("disk", diskIdentity, chosen), diskPoint, s.ts, longBucketS, longWindowS)
    }
    prevDiskCounters = s.disk
    prevDiskTarget = diskRuntimeKey
    if (s.tempC !== null) cpuTempAvailable = true
    // Null readings stay in the trend as gaps rather than freezing it.
    if (cpuTempAvailable) tempHistory = Model.pushTimedWindow(tempHistory, { c: s.tempC }, s.ts, 60, historyLimit)
    prevSample = s
    sample = s
    streamLive = true
    lastSampleAtMs = Date.now()
    streamError = ""
    if (gpu && gpu.vendor === "amd") acceptAmdStream(s.gpu, s.ts, s.uptimeS * 1000, rawGpu)
    else if (nvidiaSelected) observeNvidiaTime(s.uptimeS * 1000)
    else recordGpuHistory(s.ts)
    historyDirty = true
  }

  // Only Intel still uses the stream clock for polled GPU history.
  property double gpuSampleAtMs: 0
  readonly property bool gpuStreamFresh: {
    var g = sample ? sample.gpu : null
    return !!(g && g.busy !== null && g.busy !== undefined)
  }
  readonly property bool gpuPollFresh: gpuSampleAtMs > 0 && (Date.now() - gpuSampleAtMs) <= Math.max(6000, panelIntervalMs * 3)

  function recordGpuHistory(ts) {
    var disp = gpuDisplay
    if (!disp || !gpu || gpu.vendor !== "intel") return
    var fresh = gpuStreamFresh || (Date.now() - gpuSampleAtMs) <= Math.max(6000, panelIntervalMs * 3)
    if (!fresh) return
    var vramSource = gpuStreamFresh && sample.gpu && sample.gpu.vramTotal ? sample.gpu : gpuLive
    var point = { b: disp.pct, v: Model.gpuVramPct(vramSource) }
    gpuHistory = Model.pushTimedWindow(gpuHistory, point, ts, 60, historyLimit)
    gpuLong = Model.pushBucket(adoptLoaded("gpu", gpuSeriesIdentity, gpu.card), point, ts, longBucketS, longWindowS)
  }

  function prepareAmdStreamRestart() {
    if (!gpu || gpu.vendor !== "amd") return
    var nowMs = currentGpuTimeMs()
    if (nowMs > 0) {
      if (amdControlDemand > 0 || gpuControlLastLeaseExpiryMs > 0)
        recordAmdAttempt(nowMs, nowMs + Math.max(amdLastBgIntervalMs, 10000), false)
      else
        writeGpuControl(false)
    } else {
      amdBgGuardPending = true
      writeGpuControl(false)
      policyUptime.reload()
    }
    // Demand-independent stale-lease safeguard: if writing the latest control
    // failed while a prior lease may still be valid on disk, launch the
    // replacement without --control so non-GPU metrics continue safely.
    if (gpuControlWriteFailed && hasActiveStaleLease())
      streamGpuDisabled = true
  }

  function restartStream() {
    // Initial settings/topology bindings can fire before the process starts.
    // Only a live process will emit the exit that consumes this flag.
    if (streamProc.running) {
      restartingStream = true
      try {
        prepareAmdStreamRestart()
      } finally {
        restartingStream = false
      }
      streamProc.intentionalStop = true
    }
    streamProc.running = false
    streamLive = false
    streamRelaunchTimer.restart()
  }

  onStreamIntervalMsChanged: if (!updatingViewers) restartStream()


  Process {
    id: streamProc
    property bool intentionalStop: false
    command: {
      if (store.streamGpuDisabled) return [store.streamScript, String(store.streamIntervalMs)]
      return [store.streamScript, String(store.streamIntervalMs), "--control", store.gpuControlPath]
    }
    running: true
    stdout: SplitParser {
      onRead: function (line) {
        var data = Model.parseStreamLine(line)
        if (!data) return
        store.handleParsedSample(data)
      }
    }
    onRunningChanged: if (running) {
      intentionalStop = false
      streamKillTimer.stop()
      store.streamStartedAtMs = Date.now()
    }
    onExited: function (exitCode) {
      streamKillTimer.stop()
      store.streamLive = false
      if (streamProc.intentionalStop) {
        streamProc.intentionalStop = false
      } else {
        store.prepareAmdStreamRestart()
        if (store.streamError === "")
          store.streamError = "System sampler exited with code " + exitCode
        streamCrashTimer.restart()
      }
    }
  }

  // A live Process can still wedge on a kernel read. Missing ticks keep
  // the last-good data on screen and relaunch the sampler: SIGTERM so its
  // EXIT trap removes the FIFO directory, SIGKILL only if it is stuck.
  Timer {
    id: streamWatchdog
    interval: Math.max(2000, store.streamIntervalMs * 3)
    repeat: true
    running: true
    onTriggered: {
      if (!streamProc.running) return
      var reference = store.lastSampleAtMs > store.streamStartedAtMs ? store.lastSampleAtMs : store.streamStartedAtMs
      if (reference > 0 && Date.now() - reference <= interval) return
      store.prepareAmdStreamRestart()
      store.streamLive = false
      store.streamError = "System sampler stopped producing data; restarting"
      streamProc.signal(15)
      streamKillTimer.restart()
    }
  }
  Timer {
    id: streamKillTimer
    interval: 1500
    repeat: false
    onTriggered: if (streamProc.running) streamProc.signal(9)
  }
  Timer {
    id: streamRelaunchTimer
    interval: 250
    repeat: false
    onTriggered: streamProc.running = true
  }
  Timer {
    id: streamCrashTimer
    interval: 2000
    repeat: false
    onTriggered: streamProc.running = true
  }

  // ---- GPU topology ----------------------------------------------------
  function reconcileGpuTopology() {
    if (!gpuListReady || !sysInfoReady) {
      gpuTopologyReady = false
      return
    }
    if (gpuListFailed) {
      gpus = []
      discreteGpus = []
      integratedGpus = []
      setIntegratedGpu(null)
      setGpu(null)
      gpuDeviceWarning = ""
      gpuTopologyReady = true
      return
    }
    var topo = Model.reconcileGpuTopology(rawGpus, sysInfo, integratedGpuDevice, integratedGpuDeviceId)
    gpus = topo.gpus
    discreteGpus = topo.discreteGpus
    integratedGpus = topo.integratedGpus
    setIntegratedGpu(topo.integratedGpu)
    gpuDeviceWarning = Model.gpuDevicePinMessage(topo.gpus, gpuDevice, gpuDeviceId)
    setGpu(Model.pickGpu(topo.discreteGpus, gpuDevice, gpuDeviceId))
    gpuTopologyReady = true
  }

  // A names-only rebuild keeps live readings. A new runtime target clears
  // polls and baselines; history follows the stable hardware tag.
  function setGpu(next) {
    if (Model.gpuIdentityEqual(gpu, next)) {
      gpu = next
      return
    }
    if (nvidiaSelected) {
      holdNvidia("held")
      invalidateNvidia()
    }
    // Clear outgoing helper and stream readings BEFORE changing
    // amdCollectionState so its synchronous handler cannot retain the
    // previous card's reading in amdHeldReading.
    discreteGpuProc.stop()
    discreteGpuLive = null
    discreteDrmPrev = null
    discreteDrmSnap = null
    gpuProcessRows = []
    nvidiaGpu = null
    nvidiaPm = ""
    nvidiaCollectionState = "waiting"
    amdStreamReading = null
    amdHeldReading = null
    gpuGapMs = 0
    gpuGapAt = 0
    amdBgNotBeforeMs = 0
    amdLastAttemptMs = 0
    amdLastBgIntervalMs = 10000
    amdBgGuardPending = false
    amdBgSuppressed = false
    amdHelperHoldGeneration = 0
    amdCollectionState = "waiting"
    amdPowerState = "unknown"
    amdHelperError = ""
    gpuSourceSequences = ({})
    lastGpuHistoryMs = 0
    gpu = next
    var tag = Model.gpuHistoryTag(next)
    if (tag) {
      if (gpuSeriesIdentity !== tag || (gpuSeriesVendor !== "" && next && gpuSeriesVendor !== next.vendor)) {
        gpuHistory = []
        gpuLong = []
        pendingLiveGapBucket = -1
        pendingSavedGapBucket = -1
      }
      gpuSeriesIdentity = tag
      gpuSeriesVendor = next ? next.vendor : ""
    }
    clearNvidiaRows()
    gpuSampleAtMs = 0
    // A previous stream/poll result may still be in flight. Invalidate
    // only its GPU data; CPU, memory and network keep their baselines.
    if (sample && sample.gpu) {
      var clean = {}
      for (var k in sample) clean[k] = sample[k]
      clean.gpu = null
      sample = clean
    }
    updateGpuControl()
    reconcileGpuHelpers()
  }

  function setIntegratedGpu(next) {
    if (Model.gpuIdentityEqual(integratedGpu, next)) { integratedGpu = next; return }
    integratedGpu = next
    integratedGpuLive = null
    integratedGpuError = ""
    igpuDrmPrev = null
    integratedGpuAcquiredMs = 0
    integratedGpuCollectionState = "waiting"
    updateGpuControl()
    reconcileGpuHelpers()
    if (igpuPollWanted) pollIgpu()
  }

  function selectGpu(value) {
    if (value === "auto") { persistSettings({ gpuDevice: "auto", gpuDeviceId: "" }); return }
    var chosen = Model.pickGpu(discreteGpus, value, Model.normalizeGpuDeviceId(value))
    if (chosen) persistSettings({ gpuDevice: chosen.card, gpuDeviceId: chosen.deviceId || "" })
  }

  function selectIntegratedGpu(value) {
    if (value === "auto" || value === "none") {
      persistSettings({ integratedGpuDevice: value, integratedGpuDeviceId: "" })
      return
    }
    var chosen = Model.pickGpu(gpus, value, Model.normalizeGpuDeviceId(value))
    if (chosen) persistSettings({ integratedGpuDevice: chosen.card, integratedGpuDeviceId: chosen.deviceId || "" })
  }

  // Once the stream reports sysfs busy for an AMD card the DRM overlay is
  // no longer the source of truth; drop it so it cannot go stale.
  onDrmSampleableChanged: {
    if (!drmSampleable && gpuTabViewers === 0) discreteGpuLive = null
    if (!updatingViewers) reconcileGpuHelpers()
  }

  function applyGpuList(text) {
    var data = Model.safeJson(text)
    if (!data || data.ok !== true || !Array.isArray(data.gpus)) {
      failGpuList((data && data.error)
        ? "GPU detection failed: " + String(data.error)
        : "GPU detection returned invalid output")
      return
    }
    if (nvidiaSelected) invalidateNvidia()
    rawGpus = Model.normalizeGpuList(data)
    rawDetectedGpus = Model.normalizeGpuInventory(data)
    gpuListFailed = false
    gpuListReady = true
    gpuDetectionError = ""
    reconcileGpuTopology()
    Qt.callLater(migrateDevicePins)
  }

  function failGpuList(message) {
    gpuDetectionError = message
    // A refresh failure says nothing about whether a known card vanished.
    // Keep even a successful empty inventory; only startup failure marks
    // topology unavailable. A later successful list can remove hardware.
    if (gpuListReady && !gpuListFailed) return
    rawGpus = []
    rawDetectedGpus = []
    gpuListFailed = true
    gpuListReady = true
    reconcileGpuTopology()
  }

  function refreshGpuList() {
    if (gpuListProc.run() && nvidiaSelected) invalidateNvidia()
  }

  function refreshHardware() {
    appResolver.refreshIcons()
    refreshSysInfo()
    refreshDiskInfo()
    refreshGpuList()
    refreshHardwareDetails()
  }

  Components.Sampler {
    id: gpuListProc
    onSettled: if (store.nvidiaPending) Qt.callLater(store.startNvidia)
    command: [store.gpuStatsScript, "list"]
    timeoutMs: 10000
    onResult: function (text) { store.applyGpuList(text) }
    onFailed: function (message) {
      store.failGpuList("GPU detection " + message)
    }
  }

  // ---- hardware identity (one-shot, re-run on R) -----------------------
  function applySysInfo(text) {
    var data = Model.safeJson(text)
    if (data && data.ok === true) sysInfo = Model.parseSystemInfo(data)
    sysInfoReady = true
    reconcileGpuTopology()
    Qt.callLater(migrateDevicePins)
  }

  function refreshSysInfo() {
    sysInfoProc.run()
  }

  Components.Sampler {
    id: sysInfoProc
    command: [store.sysInfoScript]
    timeoutMs: 10000
    onResult: function (text) { store.applySysInfo(text) }
    onFailed: function () {
      if (store.sysInfoReady) return
      store.sysInfoReady = true
      store.reconcileGpuTopology()
    }
  }

  function applyDiskInfo(text) {
    var data = Model.safeJson(text)
    if (!data || data.ok !== true) {
      diskInfoError = (data && data.error)
        ? "Disk detection failed: " + String(data.error)
        : "Disk detection returned invalid output"
      diskInfoReady = true
      return
    }
    diskInfo = Model.parseDiskInfo(data)
    diskInfoReady = true
    prevDiskCounters = null
    diskInfoError = ""
    Qt.callLater(migrateDevicePins)
  }

  function refreshDiskInfo() {
    diskInfoProc.run()
  }

  // While a Drives tab is open only df and the NVMe temperatures are
  // re-read; the device walk stays a startup / R job.
  function applyDiskUsage(text) {
    var usage = Model.parseDiskUsage(Model.safeJson(text))
    if (!usage) return
    if (diskInfo) diskInfo = Model.mergeDiskUsage(diskInfo, usage)
  }

  function pollDiskUsage() {
    if (diskTabViewers === 0) return
    if (!diskInfo) { diskInfoProc.run(); return }
    diskUsageProc.run()
  }

  Timer {
    id: diskUsageTimer
    interval: store.panelIntervalMs
    repeat: true
    running: store.diskTabViewers > 0
    onRunningChanged: if (running) store.pollDiskUsage()
    onTriggered: store.pollDiskUsage()
  }

  Components.Sampler {
    id: diskUsageProc
    command: [store.diskInfoScript, "usage"]
    onResult: function (text) { store.applyDiskUsage(text) }
  }

  // ---- extra hardware details -----------------------------------------
  // One serialized helper serves all monitors. Inventory is startup / R;
  // only visible Hardware details or CPU package watts request live reads.
  property var hardwareInventory: null
  property var hardwareReadings: null
  property var peripheralCache: ({})
  property bool refreshPeripherals: false
  property var packageReadings: []
  property var energyPrevious: null
  property bool hardwareReady: false
  property string hardwareInventoryError: ""
  property string hardwareSampleError: ""
  readonly property string hardwareError: [hardwareInventoryError, hardwareSampleError].filter(function (s) { return s !== "" }).join(" · ")
  readonly property bool hardwareAvailable: (hardwareInventory !== null && (hardwareInventory.sensors.length > 0
    || hardwareInventory.batteries.length > 0 || hardwareInventory.packages.length > 0))
    || detectedGpus.length > 1 || detectedGpus.some(function (g) { return g.telemetryAvailable === false })
    || Model.gpuPowerCapable(gpu, integratedGpu) || cfg.sensorId !== "" || hardwareError !== ""
  // CPU shows a total only when every package can be read. Hardware retains
  // individual denied counters for diagnosis; R refreshes access hints.
  readonly property bool cpuPackagePowerAvailable: hardwareInventory !== null && hardwareInventory.packages.length > 0
    && hardwareInventory.packages.every(function (p) { return p.readable === true })
  readonly property bool hardwareWanted: hardwareTabViewers > 0 || (cpuTabViewers > 0
    && cpuPackagePowerAvailable)
  readonly property string hardwareDemandMode: hardwareTabViewers > 0 ? "sample" : "power"
  property int hardwareGeneration: 0
  property int hardwareDemandEpoch: 0
  property bool hardwareInventoryPending: false
  property bool hardwarePollPending: false
  property string hardwareCommandMode: "list"

  function hardwareContext(mode) {
    return String(hardwareGeneration) + (mode === "list" ? "" : ":" + String(hardwareDemandEpoch))
  }
  function startHardwareRequest() {
    if (hardwareProc.collecting) return
    if (hardwareInventoryPending) hardwareCommandMode = "list"
    else if (hardwareWanted && hardwarePollPending) hardwareCommandMode = hardwareDemandMode
    else return
    if (hardwareProc.run()) {
      if (hardwareCommandMode === "list") hardwareInventoryPending = false
      else hardwarePollPending = false
    }
  }
  function refreshHardwareDetails() {
    hardwareGeneration++
    refreshPeripherals = true
    hardwareInventoryPending = true
    hardwarePollPending = hardwareWanted
    energyPrevious = null
    hardwareReadings = null
    packageReadings = []
    startHardwareRequest()
  }
  function pollHardware() {
    if (!hardwareWanted) return
    hardwarePollPending = true
    startHardwareRequest()
  }
  onHardwareWantedChanged: {
    hardwareDemandEpoch++
    hardwarePollPending = hardwareWanted
    energyPrevious = null
    hardwareReadings = null
    packageReadings = []
    if (hardwareWanted) Qt.callLater(startHardwareRequest)
  }
  onHardwareDemandModeChanged: {
    hardwareDemandEpoch++
    hardwareReadings = null
    if (hardwareWanted) { hardwarePollPending = true; Qt.callLater(startHardwareRequest) }
  }
  function applyHardwareData(text, mode) {
    var data = Model.parseHardware(Model.safeJson(text))
    if (!data || data.mode !== mode) {
      failHardwareData("Hardware helper returned invalid data", mode)
      return
    }
    if (mode !== "power") {
      var result = Model.reconcilePeripherals(peripheralCache, data)
      peripheralCache = result.cache
      if (mode === "sample") refreshPeripherals = false
      hardwareInventory = Model.hardwareInventory(data)
      data.batteries = result.batteries
      hardwareInventoryError = ""
      hardwareReady = true
    }
    if (mode === "list") return
    packageReadings = Model.packagePower(energyPrevious, data, panelIntervalMs / 1000 * 3 + 2)
    energyPrevious = data
    hardwareReadings = mode === "sample" ? data : null
    hardwareSampleError = ""
  }
  function failHardwareData(message, mode) {
    if (mode === "list") { hardwareInventoryError = message; hardwareReady = true }
    else {
      hardwareSampleError = message
      hardwareReadings = null
      packageReadings = []
      energyPrevious = null
    }
  }
  Timer {
    interval: store.panelIntervalMs
    running: store.hardwareWanted
    repeat: true
    onTriggered: store.pollHardware()
  }
  Components.Sampler {
    id: hardwareProc
    objectName: "hardwareSampler"
    command: ["python3", store.hardwareInfoScript, store.hardwareCommandMode].concat(
      store.hardwareCommandMode === "sample" && !store.refreshPeripherals ? Model.peripheralSkips(store.peripheralCache) : [])
    context: store.hardwareContext(store.hardwareCommandMode)
    onSettled: Qt.callLater(store.startHardwareRequest)
    onResult: function (text) {
      var mode = activeCommand[2]
      if (activeContext === store.hardwareContext(mode)) store.applyHardwareData(text, mode)
    }
    onFailed: function (message) {
      var mode = activeCommand[2]
      if (activeContext === store.hardwareContext(mode)) store.failHardwareData("Hardware collection " + message, mode)
    }
  }

  function selectInterface(name) {
    if (typeof name !== "string" || !/^[A-Za-z0-9._@:+-]+$/.test(name)) return
    persistSettings({ networkInterface: name })
  }

  function selectDisk(value) {
    if (value === "auto") { persistSettings({ diskDevice: "auto", diskDeviceId: "" }); return }
    if (!diskInfo) return
    var disk = Model.diskDeviceById(diskInfo.disks, value)
    if (!disk) {
      for (var i = 0; i < diskInfo.disks.length; i++)
        if (diskInfo.disks[i].name === value) { disk = diskInfo.disks[i]; break }
    }
    if (disk) persistSettings({ diskDevice: disk.name, diskDeviceId: disk.deviceId || "" })
  }

  Components.Sampler {
    id: diskInfoProc
    command: [store.diskInfoScript]
    onResult: function (text) { store.applyDiskInfo(text) }
    onFailed: function (message) {
      store.diskInfoReady = true
      if (store.diskInfoError === "") store.diskInfoError = "Disk detection " + message
    }
  }

  // ---- NVIDIA (on demand) ----------------------------------------------
  // One pass per Store. Keep the driver deadline across every selection and
  // viewer change, independently of the shorter-lived display generation.
  readonly property string nvidiaMode: !nvidiaSelected ? "" : gpuTabViewers > 0 ? "detail"
    : gpuSegmentViewers > 0 || gpuPowerViewers > 0 ? "summary" : ""
  property string nvidiaRequestedMode: ""
  property string nvidiaCollectionState: "held"
  property string nvidiaPm: ""
  property bool nvidiaDetailReady: false
  property double nvidiaNextMs: 0
  property double nvidiaNowMs: 0
  property double nvidiaStampMs: 0
  property bool nvidiaGuardPending: false
  property int nvidiaGeneration: 0
  property bool nvidiaBusy: false
  property bool nvidiaPending: false
  readonly property int gpuIntervalMs: nvidiaSelected
    ? (nvidiaGpu ? nvidiaGpu.intervalMs : panelIntervalMs) : barIntervalMs

  ElapsedTimer { id: nvidiaElapsed }
  function observeNvidiaTime(ms) {
    if (!(ms > 0) || !isFinite(ms) || ms < nvidiaStampMs) return
    nvidiaStampMs = ms
    nvidiaElapsed.restartMs()
    nvidiaNowMs = Math.max(nvidiaNowMs, ms)
    expireNvidia()
  }
  function expireNvidia() {
    if (nvidiaCollectionState === "fresh" && nvidiaGpu
        && nvidiaNowMs - nvidiaGpu.acquiredMs > Math.max(6000, 3 * nvidiaGpu.intervalMs))
      holdNvidia("stale")
  }
  Timer {
    interval: 1000
    repeat: true
    running: store.nvidiaSelected && !!store.nvidiaGpu && (!!store.nvidiaMode || store.hardwareTabViewers > 0)
    onTriggered: {
      store.nvidiaNowMs = Math.max(store.nvidiaNowMs, store.nvidiaStampMs + nvidiaElapsed.elapsedMs())
      store.expireNvidia()
    }
  }

  function clearNvidiaRows() {
    nvidiaApps = []
    nvidiaDetailReady = false
  }
  function holdNvidia(state) {
    nvidiaCollectionState = state
    clearNvidiaRows()
    if (!nvidiaSelected) return
    var ts = Date.now() / 1000
    gpuHistory = Model.pushHistoryGap(gpuHistory, ts, 60, historyLimit)
    recordGpuLongGap(ts)
    historyDirty = true
  }
  function invalidateNvidia() {
    nvidiaGeneration++
    if (nvidiaBusy && !nvidiaProc.intentionalStop) nvidiaProc.stop()
    if (nvidiaMode) pollNvidia()
  }
  onNvidiaModeChanged: if (!updatingViewers) reconcileNvidia()
  function reconcileNvidia() {
    if (nvidiaRequestedMode === nvidiaMode) return
    nvidiaRequestedMode = nvidiaMode
    if (nvidiaMode !== "detail") clearNvidiaRows()
    if (!nvidiaMode) holdNvidia("held")
    else if (nvidiaCollectionState === "held") nvidiaCollectionState = "waiting"
    invalidateNvidia()
  }

  function applyNvidia(data, interval) {
    nvidiaPm = data.pm || ""
    if (data.state === "cooldown") {
      // A PM check neither refreshes a sample nor revives one after a gap.
      if (nvidiaCollectionState !== "fresh" && nvidiaCollectionState !== "failed"
          && nvidiaCollectionState !== "timeout" && nvidiaCollectionState !== "stale")
        nvidiaCollectionState = "waiting"
      return
    }
    if (data.state !== "fresh") { holdNvidia(data.state); return }
    var rows = Model.parseNvidiaCsv(data.payload, 8, data.memoryClock === true)
    if (rows.length !== 1 || !Number.isSafeInteger(data.acquiredMs) || data.acquiredMs <= 0
        || data.acquiredMs > data.monoMs || !Number.isFinite(data.ts) || data.ts <= 0
        || (nvidiaGpu && data.acquiredMs <= nvidiaGpu.acquiredMs)) {
      holdNvidia("failed")
      return
    }
    var reading = rows[0]
    reading.acquiredMs = data.acquiredMs
    reading.acquiredAt = data.ts
    reading.intervalMs = interval + data.quietMs
    if (nvidiaNowMs - reading.acquiredMs > Math.max(6000, 3 * reading.intervalMs)) {
      holdNvidia("stale")
      return
    }
    nvidiaGpu = reading
    nvidiaCollectionState = "fresh"
    nvidiaDetailReady = nvidiaMode === "detail" && typeof data.apps === "string"
    nvidiaApps = nvidiaDetailReady ? Model.parseNvidiaApps(data.apps) : []
    var point = { b: reading.utilPct, v: Model.gpuVramPct(reading) }
    gpuHistory = Model.pushTimedWindow(gpuHistory, point, data.ts, 60, historyLimit)
    pushGpuLongPoint(point, data.ts)
    historyDirty = true
  }

  // Coalesce tab-open, viewer, inventory and timer requests in one event
  // turn. While busy, a changed generation will request the latest mode.
  function pollNvidia() {
    if (!nvidiaMode) return
    nvidiaPending = true
    Qt.callLater(startNvidia)
  }
  function startNvidia() {
    if (!nvidiaPending || !nvidiaMode || nvidiaBusy || gpuListProc.collecting) return
    if (nvidiaGuardPending) { nvidiaUptime.reload(); return }
    nvidiaPending = false
    if (!nvidiaTarget) { holdNvidia("unresolved"); return }
    nvidiaProc.reply = ""
    nvidiaProc.failedPass = false
    nvidiaProc.interval = panelIntervalMs
    nvidiaBusy = nvidiaProc.run()
  }
  function finishNvidia() {
    if (!nvidiaBusy || nvidiaProc.collecting) return
    nvidiaBusy = false
    var data = !nvidiaProc.failedPass ? Model.nvidiaReceipt(Model.safeJson(nvidiaProc.reply)) : null
    if (data) {
      observeNvidiaTime(data.monoMs)
      nvidiaNextMs = Math.max(nvidiaNextMs, data.nextMs)
    } else {
      // No trustworthy attempt time. Start the maximum guard at termination,
      // never at launch or a possibly pre-suspend stream observation.
      nvidiaGuardPending = true
    }
    if (nvidiaMode && nvidiaProc.activeContext === String(nvidiaGeneration)) {
      nvidiaPending = false
      if (data) applyNvidia(data, nvidiaProc.interval)
      else holdNvidia("failed")
    }
    if (nvidiaPending) Qt.callLater(startNvidia)
  }
  FileView {
    id: nvidiaUptime
    path: store.nvidiaGuardPending ? "/proc/uptime" : ""
    printErrors: false
    onLoaded: {
      var ms = Math.round(Number(text().split(" ")[0]) * 1000)
      if (!store.nvidiaGuardPending || !Number.isSafeInteger(ms) || ms <= 0) return
      store.observeNvidiaTime(ms)
      store.nvidiaNextMs = Math.max(store.nvidiaNextMs, ms + 60000)
      store.nvidiaGuardPending = false
      if (store.nvidiaPending) Qt.callLater(store.startNvidia)
    }
  }
  Timer {
    interval: store.panelIntervalMs
    repeat: true
    running: !!store.nvidiaMode
    onTriggered: store.pollNvidia()
  }
  Components.Sampler {
    id: nvidiaProc
    property string reply: ""
    property bool failedPass: false
    property int interval: 0
    context: String(store.nvidiaGeneration)
    command: [store.gpuStatsScript, "sample", "nvidia", store.nvidiaTarget, store.nvidiaMode, String(store.nvidiaNextMs)]
    onResult: function (text) { reply = text }
    onFailed: function (message) {
      failedPass = true
      if (running) stop()
    }
    // Wait for both exit and stdout, including intentional stops. A timeout
    // notification alone does not establish when the helper stopped.
    onSettled: Qt.callLater(store.finishNvidia)
  }

  // ---- DRM helpers -----------------------------------------------------
  function applyDrmOverlay(data, which, live) {
    var prev = which === "igpu" ? igpuDrmPrev : discreteDrmPrev
    var snap = Model.parseDrmSnapshot(data && data.drm)
    var busy = Model.drmBusyPercent(prev, snap, procWindowS)
    if (snap) {
      if (which === "igpu") {
        igpuDrmPrev = snap
      } else {
        gpuProcessRows = Model.drmProcessRows(prev, snap, procWindowS)
        discreteDrmPrev = snap
        discreteDrmSnap = snap
      }
    } else {
      if (which === "igpu") {
        igpuDrmPrev = null
      } else {
        gpuProcessRows = []
        discreteDrmPrev = null
        discreteDrmSnap = null
      }
    }
    return Model.mergeGpuLive(live, busy, snap)
  }

  function applyIgpu(text) {
    var data = Model.safeJson(text)
    if (!data || data.ok !== true) {
      integratedGpuError = (data && data.error) ? String(data.error) : "gpu-stats returned bad output"
      return
    }
    if (data.vendor === "amd" && data.state) {
      integratedGpuCollectionState = data.state
      integratedGpuPowerState = data.pm || "unavailable"
      if (data.state !== "fresh") { igpuDrmPrev = null; return }
      if (data.generation !== gpuControlGeneration) return
      if (!(data.ts > 0) || !(data.monoMs > 0) || !isFinite(data.ts) || !isFinite(data.monoMs)) {
        integratedGpuError = "GPU acquisition time is unavailable"
        return
      }
      integratedGpuAcquiredMs = data.monoMs
    }
    var live = null
    if (data.vendor === "intel") live = Model.normalizeIntelGpu(Model.parseKeyValues(data.payload))
    else if (data.vendor === "amd") live = Model.normalizeAmdGpu(Model.parseKeyValues(data.payload))
    if (live) {
      if (data.vendor === "amd") {
        live.generation = data.generation
        live.path = integratedGpu.path
        live.acquiredMs = data.monoMs
      }
      integratedGpuLive = applyDrmOverlay(data, "igpu", live)
      integratedGpuError = ""
      return
    }
    integratedGpuError = "gpu-stats returned no readable iGPU metrics"
  }

  function pollIgpu() {
    if (!igpuSampleable || cpuTabViewers === 0) return
    if (integratedGpu.vendor === "amd" && !gpuControlReady) return
    if (sameAmdDevice) {
      integratedGpuLive = gpuLive
      integratedGpuAcquiredMs = gpuLive ? gpuLive.acquiredMs : 0
      integratedGpuCollectionState = amdCollectionState
      integratedGpuPowerState = amdPowerState
      return
    }
    igpuProc.run()
  }

  Timer {
    id: igpuTimer
    interval: store.panelIntervalMs
    repeat: true
    running: store.igpuPollWanted
    onRunningChanged: if (running) store.pollIgpu()
    onTriggered: store.pollIgpu()
  }

  Components.Sampler {
    id: igpuProc
    context: Model.gpuRuntimeKey(store.integratedGpu) + (store.integratedGpu && store.integratedGpu.vendor === "amd" ? ":" + store.gpuControlGeneration : "")
    command: {
      if (!store.igpuSampleable) return [store.gpuStatsScript, "sample", "intel", "/sys/class/drm"]
      return [store.gpuStatsScript, "sample", store.integratedGpu.vendor, store.integratedGpu.path].concat(store.integratedGpu.vendor === "amd" ? [store.gpuControlPath, String(store.gpuControlGeneration)] : [])
    }
    onResult: function (text) {
      if (activeContext === context && store.cpuTabViewers > 0) store.applyIgpu(text)
    }
    onFailed: function (message) {
      if (activeContext !== context) return
      if (store.integratedGpuError === "") store.integratedGpuError = "gpu-stats " + message
    }
  }

  function hasFreshNativeAmdStream() {
    if (!gpu || gpu.vendor !== "amd" || amdCollectionState !== "fresh" || !amdStreamReading) return false
    if (amdStreamReading.generation !== gpuControlGeneration || amdStreamReading.path !== gpu.path) return false
    if (amdStreamReading.busy === null || amdStreamReading.busy === undefined) return false
    if (!(amdStreamReading.acquiredMs > 0)) return false
    var nowMs = currentGpuTimeMs()
    if (!(nowMs > 0)) return false
    var age = nowMs - amdStreamReading.acquiredMs
    if (age < 0 || age > Math.max(6000, barIntervalMs * 3)) return false
    return true
  }

  function hasReadableAmdFields(live) {
    if (!live || typeof live !== "object") return false
    return live.busy !== null || live.memBusy !== null || live.vramUsed !== null || live.vramTotal !== null
      || live.tempC !== null || live.tempJunctionC !== null || live.powerW !== null
      || live.clockMhz !== null || live.memoryClockMhz !== null
      || (Array.isArray(live.engines) && live.engines.length > 0)
  }

  function clearDiscreteDrmState() {
    clearAmdHelper()
    discreteDrmPrev = null
    discreteDrmSnap = null
    gpuProcessRows = []
  }

  function failAmdHelper(message) {
    amdHelperError = message
    clearDiscreteDrmState()
    if (hasFreshNativeAmdStream()) return
    if (amdCollectionState === "sleeping" || amdCollectionState === "transitioning") return
    amdCollectionState = "failed"
    markGpuGap(Date.now() / 1000)
  }

  function isAmdPmFailure(pm) {
    return typeof pm === "string" && pm !== ""
      && pm !== "active" && pm !== "disabled" && pm !== "unavailable" && pm !== "unsupported"
  }

  function validateAmdHelperReceipt(data, launchMs, settlementMs) {
    if (!data || data.ok !== true || data.vendor !== "amd"
        || typeof data.state !== "string"
        || !/^(fresh|held|sleeping|transitioning|failed)$/.test(data.state))
      return { valid: false, nonTelemetry: false, trustedMono: 0, error: "GPU sample failed" }
    if (data.state === "held" || data.state === "sleeping" || data.state === "transitioning")
      return { valid: true, nonTelemetry: true, trustedMono: 0, state: data.state }
    var monoValid = Number.isSafeInteger(data.monoMs) && data.monoMs > 0
      && (launchMs <= 0 || data.monoMs >= launchMs - 20)
      && (settlementMs <= 0 || data.monoMs <= settlementMs + 1000)
    if (data.state === "failed") {
      var pmValid = typeof data.pm === "string" && data.pm !== ""
      return { valid: true, nonTelemetry: false, trustedMono: monoValid && pmValid ? data.monoMs : 0, state: "failed" }
    }
    if (data.state !== "fresh")
      return { valid: false, nonTelemetry: false, trustedMono: 0, error: "GPU sample failed" }
    if (typeof data.ts !== "number" || !isFinite(data.ts) || !(data.ts > 0) || !monoValid)
      return { valid: false, nonTelemetry: false, trustedMono: 0, error: "GPU acquisition time is unavailable" }
    if (typeof data.payload !== "string")
      return { valid: false, nonTelemetry: false, trustedMono: 0, error: "GPU sample failed" }
    var live = Model.normalizeAmdGpu(Model.parseKeyValues(data.payload))
    var snap = Model.parseDrmSnapshot(data.drm)
    if (!hasReadableAmdFields(live) && !snap)
      return { valid: false, nonTelemetry: false, trustedMono: 0, error: "GPU sample failed" }
    return { valid: true, nonTelemetry: false, trustedMono: data.monoMs, state: "fresh", live: live, snap: snap }
  }

  function applyDiscreteGpu(text, launchMs, settlementMs) {
    var data = Model.safeJson(text)
    if (gpu && gpu.vendor === "intel") {
      if (!data || data.ok !== true || data.vendor !== "intel") {
        discreteGpuLive = null
        discreteDrmPrev = null
        discreteDrmSnap = null
        gpuProcessRows = []
        return
      }
      var intelLive = Model.normalizeIntelGpu(Model.parseKeyValues(data.payload))
      if (!intelLive) intelLive = { kind: "intel" }
      discreteGpuLive = applyDrmOverlay(data, "discrete", intelLive)
      gpuSampleAtMs = Date.now()
      return
    }
    if (!gpu || gpu.vendor !== "amd") return
    if (data && data.ok === true && data.vendor === "amd"
        && data.generation !== undefined && data.generation !== gpuControlGeneration) return
    var effLaunch = launchMs > 0 ? launchMs : 0
    var effSettle = settlementMs > 0 ? settlementMs : Math.floor(currentGpuTimeMs())
    var receipt = validateAmdHelperReceipt(data, effLaunch, effSettle)
    if (!receipt.valid) {
      failAmdHelper(receipt.error)
      return
    }
    if (data.state === "sleeping" || data.state === "transitioning") {
      clearDiscreteDrmState()
      amdCollectionState = data.state
      amdPowerState = data.pm || "unavailable"
      markGpuGap(Date.now() / 1000)
      return
    }
    if (data.state === "failed") {
      if (isAmdPmFailure(data.pm)) {
        clearDiscreteDrmState()
        if (amdCollectionState !== "sleeping" && amdCollectionState !== "transitioning") {
          amdCollectionState = "failed"
          amdPowerState = data.pm
          markGpuGap(Date.now() / 1000)
        }
        return
      }
      failAmdHelper("GPU sample failed")
      return
    }
    if (data.state === "held") {
      clearDiscreteDrmState()
      if (hasFreshNativeAmdStream()) return
      if (amdCollectionState !== "sleeping" && amdCollectionState !== "transitioning") {
        amdCollectionState = "held"
        amdPowerState = data.pm || amdPowerState
        markGpuGap(Date.now() / 1000)
      }
      return
    }
    if (receipt.state !== "fresh" || data.state !== "fresh") {
      failAmdHelper("GPU sample failed")
      return
    }
    if (!Model.gpuReadingAfterGap({ acquiredMs: data.monoMs, acquiredAt: data.ts }, gpuGapMs, gpuGapAt)) return
    var live = receipt.live || { kind: "amd" }
    live = applyDrmOverlay(data, "discrete", live)
    amdCollectionState = "fresh"
    amdPowerState = data.pm || "unavailable"
    amdHelperError = ""
    live.generation = data.generation
    live.path = gpu.path
    live.acquiredAt = data.ts
    live.acquiredMs = data.monoMs
    discreteGpuLive = live
    // Native busy is the primary history feed. Otherwise the DRM helper
    // supplies genuinely acquired points at its own cadence, once each.
    if (!amdStreamReading || amdStreamReading.busy === null || amdStreamReading.busy === undefined)
      recordAmdHistory(live, "helper:" + (data.sequence || data.ts), 0)
    gpuSampleAtMs = Date.now()
  }

  function finishDiscreteGpu() {
    if (discreteGpuProc.collecting) return
    var reply = discreteGpuProc.reply
    var failed = discreteGpuProc.failedPass
    var failMsg = discreteGpuProc.failMessage
    var cancelled = discreteGpuProc.intentionalStop
    var deviceKey = discreteGpuProc.activeDeviceKey
    var launchMs = discreteGpuProc.activeLaunchMs
    var matchesContext = discreteGpuProc.activeContext === discreteGpuProc.context
    var settlementMs = Math.floor(currentGpuTimeMs())

    // Conservative AMD cooldown accounting runs for every settled attempt on
    // the active physical device (including cancelled, timed-out, malformed,
    // and obsolete helpers), sharing one receipt validation with publication.
    if (gpu && gpu.vendor === "amd" && deviceKey === Model.gpuRuntimeKey(gpu)) {
      var data = !failed && !cancelled ? Model.safeJson(reply) : null
      var receipt = data ? validateAmdHelperReceipt(data, launchMs, settlementMs) : { valid: false, nonTelemetry: false, trustedMono: 0 }
      if (!receipt.nonTelemetry) {
        var attemptMs = receipt.trustedMono > 0 ? receipt.trustedMono : settlementMs
        if (attemptMs > 0) {
          recordAmdAttempt(attemptMs, attemptMs + Math.max(amdLastBgIntervalMs, 10000))
        } else {
          amdBgGuardPending = true
          writeGpuControl()
          policyUptime.reload()
        }
      }
      // If background demand was held at 0 while this helper was in flight,
      // republish demand=2 now that settlement cooldown is committed.
      if (amdControlDemand === 2 && !amdBgGuardPending && gpuControlPublishedDemand !== 2)
        writeGpuControl()
    }

    if (cancelled || !matchesContext || !discretePollWanted) return
    if (failed) {
      if (gpu && gpu.vendor === "amd") failAmdHelper("GPU helper " + failMsg)
      else {
        discreteGpuLive = null
        discreteDrmPrev = null
        discreteDrmSnap = null
        gpuProcessRows = []
      }
      return
    }
    applyDiscreteGpu(reply, launchMs, settlementMs)
  }

  function pollDiscreteGpu() {
    if (!discretePollWanted || discreteGpuProc.collecting) return
    if (gpu.vendor === "amd" && !gpuControlReady) return
    discreteGpuProc.reply = ""
    discreteGpuProc.failedPass = false
    discreteGpuProc.failMessage = ""
    discreteGpuProc.activeDeviceKey = Model.gpuRuntimeKey(gpu)
    discreteGpuProc.activeLaunchMs = Math.floor(currentGpuTimeMs())
    discreteGpuProc.run()
  }

  Timer {
    id: discreteGpuTimer
    interval: store.panelIntervalMs
    repeat: true
    running: store.discretePollWanted
    onRunningChanged: if (running) store.pollDiscreteGpu()
    onTriggered: store.pollDiscreteGpu()
  }

  Components.Sampler {
    id: discreteGpuProc
    property string reply: ""
    property bool failedPass: false
    property string failMessage: ""
    property string activeDeviceKey: ""
    property double activeLaunchMs: 0
    context: Model.gpuRuntimeKey(store.gpu) + (store.gpu && store.gpu.vendor === "amd" ? ":" + store.gpuControlGeneration : "")
    command: {
      if (!store.discretePollWanted) return [store.gpuStatsScript, "sample", "intel", "/sys/class/drm"]
      return [store.gpuStatsScript, "sample", store.gpu.vendor, store.gpu.path].concat(store.gpu.vendor === "amd" ? [store.gpuControlPath, String(store.gpuControlGeneration)] : [])
    }
    onResult: function (text) { reply = text }
    onFailed: function (message) {
      if (!failedPass) {
        failedPass = true
        failMessage = message
      }
    }
    onSettled: Qt.callLater(store.finishDiscreteGpu)
  }

  // ---- panel process samplers (on demand) ------------------------------
  // One /proc walk feeds the CPU, Memory and Drives tabs while any of them
  // is open on any monitor; process-net runs while a Network tab is open.
  // Rows keep raw numbers; tabs format them.
  property var procSample: null
  property var cpuRows: []        // { pid, comm, value: machine %, core: one-core %, sortKey, history }
  property var memRows: []        // { pid, comm, value: KiB, pct, kind, sortKey, history }
  property var ioRows: []         // { pid, comm, read, write, value: B/s, sortKey, history }
  // Short per-row trends for the sparklines: the last `sparkLength` values
  // of every row that is currently shown, keyed by pid per metric. Rows
  // that leave the collected roster drop their trend. Group continuity
  // requires a surviving PID:starttime member, not just the same name.
  readonly property int sparkLength: 30
  property var sparkHist: ({ cpu: {}, mem: {}, io: {}, net: {}, gpu: {} })

  function withSpark(metric, rows, mode) {
    var prev = sparkHist[metric] || {}
    var next = {}
    var out = []
    for (var i = 0; i < rows.length; i++) {
      var r = rows[i]
      var key = "r" + Model.processRowKey(r)
      var old = prev[key]
      // Memory candidates and accounting change between compact PSS/mixed
      // and expanded RSS. Those values cannot share one continuous trend.
      var basis = metric === "mem" ? String(mode || "") + ":" + String(r.kind || "unknown") : ""
      var hist = old && old.basis === basis && Model.sameProcessRow(old.row, r) ? old.history.slice() : []
      // Unknown intervals create a gap, never a fabricated idle reading.
      hist.push(r.value === null || r.value === undefined ? null : Number(r.value))
      while (hist.length > sparkLength) hist.shift()
      next[key] = { row: r, history: hist, basis: basis }
      var copy = {}
      for (var k in r) copy[k] = r[k]
      copy.history = hist
      out.push(copy)
    }
    var all = {}
    for (var m in sparkHist) all[m] = sparkHist[m]
    all[metric] = next
    sparkHist = all
    return out
  }
  property var allCpuRows: []
  property var allMemRows: []
  property var allIoRows: []
  property var procStats: null
  property var procMemberIndex: null
  property string procError: ""
  readonly property bool procSampleWanted: openPanels > 0 && (cpuTabViewers > 0 || memTabViewers > 0 || diskTabViewers > 0)
  readonly property bool procExpandedWanted: expandedProcessViewers > 0
  readonly property int procWindowS: Math.max(15, Math.ceil(panelIntervalMs * 3 / 1000))
  property real procLastStartedMs: 0
  property real procLastFinishedMs: 0
  property bool procWarmupAvailable: false

  onProcSampleWantedChanged: {
    procRequestTimer.stop()
    procWarmupTimer.stop()
    procWarmupAvailable = procSampleWanted
    if (procSampleWanted) pollProcesses()
  }
  onProcExpandedWantedChanged: {
    if (!procExpandedWanted) procMemberIndex = null
    if (procSampleWanted) pollProcesses()
  }
  onProcErrorChanged: if (procError !== "") procMemberIndex = null

  function applyProcessSample(text) {
    procLastFinishedMs = Date.now()
    var env = Model.safeJson(text)
    if (!env || env.ok !== true) {
      procError = "process sampler failed: " + ((env && env.error) ? String(env.error) : "bad output")
      return
    }
    if (env.truncated === true) {
      procError = "Process sample exceeds the 1 MiB limit; process coverage is unavailable"
      return
    }
    var parsed = Model.parseProcessSample(env.payload)
    if (!parsed) {
      procError = "process sampler returned bad output"
      return
    }
    if (parsed.skipped) {
      if (procSampleWanted) {
        procRequestTimer.interval = Math.max(1, parsed.retryAfterMs)
        procRequestTimer.restart()
      }
      return
    }
    procSample = parsed
    if ((parsed.mode === "expanded") === procExpandedWanted) procRequestTimer.stop()
    // Publish before the groups so each inspected list resolves the new
    // identities against the same sample, even with multiple viewers.
    procMemberIndex = procExpandedWanted ? Model.processMemberIndex(parsed) : null
    procStats = parsed
    var totalK = sample ? sample.mem.tot : 0
    allCpuRows = withSpark("cpu", Model.processGroups(parsed, "cpu", totalK))
    allMemRows = withSpark("mem", Model.processGroups(parsed, "mem", totalK), parsed.mode)
    allIoRows = withSpark("io", Model.processGroups(parsed, "io", totalK))
    // Compact ordering stays sticky. Expanded views sort/filter full groups
    // locally; no presentation cap can discard a later matching process.
    cpuRows = Model.mergeRoster(cpuRows, allCpuRows.slice(0, processCount), processCount)
    memRows = Model.mergeRoster(memRows, allMemRows.slice(0, processCount), processCount)
    ioRows = Model.mergeRoster(ioRows, allIoRows.filter(function (r) { return r.value > 0 }).slice(0, processCount), processCount)
    procError = ""
    if (parsed.dt > 0 || parsed.rateState === "unavailable") {
      procWarmupAvailable = false
      procWarmupTimer.stop()
    } else if (procSampleWanted && procWarmupAvailable) {
      procWarmupAvailable = false
      procWarmupTimer.interval = Math.max(1, 500 - (Date.now() - procLastStartedMs))
      procWarmupTimer.restart()
    }
    Qt.callLater(reconcileProcessMode)
  }

  function reconcileProcessMode() {
    if (procSampleWanted && procError === "" && procSample && (procSample.mode === "expanded") !== procExpandedWanted)
      pollProcesses()
  }

  function pollProcesses() {
    if (!procSampleWanted || procSampler.collecting) return
    // Completion is after the helper's counter timestamp. Waiting from
    // here also covers process-launch jitter around the 400 ms boundary.
    var remaining = 400 - (Date.now() - Math.max(procLastStartedMs, procLastFinishedMs))
    if (remaining > 0) {
      procRequestTimer.interval = Math.ceil(remaining)
      procRequestTimer.restart()
      return
    }
    procRequestTimer.stop()
    // Build from current viewer state here: a QML command binding can
    // still hold its previous value inside a dependency's change handler.
    var args = [localPath("scripts/process-sample"), String(processCount), "--window", String(procWindowS)]
    if (procExpandedWanted) args.push("--expanded")
    procSampler.command = args
    if (procSampler.run()) procLastStartedMs = Date.now()
  }

  Timer {
    id: procTimer
    interval: store.panelIntervalMs
    repeat: true
    running: store.procSampleWanted
    onTriggered: store.pollProcesses()
  }

  Timer {
    id: procRequestTimer
    repeat: false
    onTriggered: store.pollProcesses()
  }

  Timer {
    id: procWarmupTimer
    repeat: false
    onTriggered: store.pollProcesses()
  }

  Components.Sampler {
    id: procSampler
    timeoutMs: Math.max(6000, store.panelIntervalMs * 3)
    onResult: function (text) { store.applyProcessSample(text) }
    onSettled: Qt.callLater(store.reconcileProcessMode)
    onFailed: function (message) {
      if (store.procError === "") store.procError = "process sampler " + message
    }
  }

  property var netRows: []        // { pid, comm, rx, tx, value, sortKey }; pid 0 = Other traffic
  property string netError: ""
  property var netPrevSockets: null
  property var netPrevIf: null
  property real netPrevTs: 0
  readonly property bool netSampleWanted: netTabViewers > 0 && effectiveInterface !== "" && networkInterfaceError === ""

  function resetNetRows() {
    netPrevSockets = null
    netPrevIf = null
    netPrevTs = 0
    netRows = []
    netError = ""
  }

  onNetworkInterfaceErrorChanged: if (networkInterfaceError !== "") resetNetRows()

  function applyNetSample(text) {
    var env = Model.safeJson(text)
    if (!env || env.ok !== true) {
      netError = "network sampler failed: " + ((env && env.error) ? String(env.error) : "bad output")
      return
    }
    if (env.truncated === true) {
      netPrevSockets = null
      netPrevIf = null
      netPrevTs = 0
      netRows = []
      netError = "Traffic sample exceeds the 1 MiB limit; process attribution is unavailable"
      return
    }
    var sockets = Model.parseSs(env.payload)
    var currIf = { rx: env.ifRx, tx: env.ifTx }
    var dt = netPrevTs > 0 ? env.ts - netPrevTs : 0
    var result = Model.computeNetAppRows(netPrevSockets, sockets, netPrevIf, currIf, dt, env.addrs)
    var limit = processCount
    var mapped = []
    for (var i = 0; i < result.rows.length; i++) {
      var r = result.rows[i]
      mapped.push({ pid: r.pid, comm: r.comm, rx: r.rxBps, tx: r.txBps, value: r.rxBps + r.txBps, sortKey: r.sortKey })
    }
    // The catch-all row is keyed strictly on pid 0; a process literally
    // named "Other traffic" keeps its own pid and cannot collide with it.
    mapped.push({ pid: 0, comm: "", rx: result.other.rxBps, tx: result.other.txBps,
                  value: result.other.rxBps + result.other.txBps, sortKey: result.other.rxBps + result.other.txBps })
    netRows = withSpark("net", Model.mergeRoster(netRows, mapped, limit + 1))
    netPrevSockets = sockets
    netPrevIf = currIf
    netPrevTs = env.ts
    netError = ""
  }

  function pollNet() {
    if (!netSampleWanted) return
    netSampler.run()
  }

  Timer {
    id: netTimer
    interval: store.panelIntervalMs
    repeat: true
    running: store.netSampleWanted
    onRunningChanged: if (running) store.pollNet()
    onTriggered: store.pollNet()
  }

  Components.Sampler {
    id: netSampler
    command: [store.localPath("scripts/process-net"), store.effectiveInterface]
    timeoutMs: Math.max(7000, store.panelIntervalMs * 3)
    onResult: function (text) { store.applyNetSample(text) }
    onFailed: function (message) {
      if (store.netError === "") store.netError = "network sampler " + message
    }
  }

  // ---- long history + persistence --------------------------------------
  // 10 s mean buckets over one hour, per series, written to one file under
  // $XDG_STATE_HOME so a shell restart does not wipe the graphs. gpu, net
  // and disk series are tagged with the device they were recorded for and
  // only adopted when it still matches.
  readonly property int longBucketS: 10
  readonly property int longWindowS: 3600
  property int saveIntervalMs: 30000
  property var cpuLong: []
  property var memLong: []
  property var pressureLong: []
  property var gpuLong: []
  property var netLong: []
  property var diskLong: []
  property var loadedHistory: null
  property bool gpuHistoryLoadSettled: false
  property double pendingLiveGapBucket: -1
  property double pendingSavedGapBucket: -1
  property double bootTime: 0
  property bool bootTimeReady: false
  property bool historyDirty: false
  readonly property string stateDir: {
    var xdg = Quickshell.env("XDG_STATE_HOME")
    var base = xdg && xdg !== "" ? xdg : Quickshell.env("HOME") + "/.local/state"
    return base + "/" + moduleName
  }
  readonly property string historyPath: stateDir + "/history.json"

  // Loaded buckets for `series` are glued in front of the live buckets the
  // first time that series is pushed with a matching tag; after that the
  // live array is returned unchanged.
  function adoptLoaded(series, tag, legacyName) {
    var live = series === "cpu" ? cpuLong : series === "mem" ? memLong
             : series === "pressure" ? pressureLong : series === "gpu" ? gpuLong : series === "net" ? netLong : diskLong
    var loaded = loadedHistory
    if (!loaded || !loaded.series || !loaded.series[series]) return live
    // Do not consume device history while identity is still in flight.
    // In particular, a rate-only automatic disk choice is provisional.
    if (series === "disk" && (!diskInfo || !diskInfoReady || !bootTimeReady)) return live
    if (series === "gpu" && (!gpuTopologyReady || !gpu || !bootTimeReady)) return live
    var next = {}
    for (var k in loaded.series) if (k !== series) next[k] = loaded.series[k]
    loadedHistory = { series: next, tags: loaded.tags, version: loaded.version, saved: loaded.saved }
    if (series === "gpu") gpuHistoryLoadSettled = true
    var savedGap = series === "gpu" ? pendingSavedGapBucket : -1
    if (series === "gpu") pendingSavedGapBucket = -1
    if (!Model.historySeriesMatches(loaded, series, String(tag || ""), String(legacyName || ""), bootTime)) return live
    var savedSeries = loaded.series[series]
    var merged = Model.mergeBuckets(savedSeries, live)
    if (series === "gpu" && savedGap >= 0 && merged.length > 0) {
      if (live.length === 0) {
        merged = Model.pushBucketGap(merged, savedGap, longBucketS, longWindowS)
      } else if (savedGap < live[0].t) {
        for (var i = 0; i < merged.length; i++) {
          if (merged[i].t === live[0].t && merged[i].gap !== 1) {
            merged = merged.slice()
            merged[i] = Object.assign({}, merged[i], { bb: 1 })
            break
          }
        }
      } else if (savedGap === live[0].t) {
        var hadMeasuredCoincident = savedSeries.some(function (b) { return b.t === live[0].t && b.gap !== 1 && b.n > 0 })
        if (hadMeasuredCoincident) {
          for (var j = 0; j < merged.length; j++) {
            if (merged[j].t === live[0].t) {
              merged = merged.slice()
              var updated = Object.assign({}, merged[j], { gap: 1 })
              delete updated.bb
              delete updated.ba
              delete updated._gapAfter
              merged[j] = updated
              break
            }
          }
        }
      }
    }
    return merged
  }

  function applyHistoryFile(text) {
    var parsed = Model.loadHistoryFile(Model.safeJson(text), Date.now() / 1000, longWindowS, longBucketS)
    if (!parsed || !parsed.any) {
      gpuHistoryLoadSettled = true
      pendingSavedGapBucket = -1
      return
    }
    loadedHistory = parsed
    if (!parsed.series.gpu || parsed.series.gpu.length === 0) {
      gpuHistoryLoadSettled = true
      pendingSavedGapBucket = -1
    }
  }

  function saveHistory() {
    if (!historyDirty) return
    historyDirty = false
    cpuLong = adoptLoaded("cpu", "")
    memLong = adoptLoaded("mem", "")
    pressureLong = adoptLoaded("pressure", "")
    netLong = adoptLoaded("net", effectiveInterface)
    if (gpu) gpuLong = adoptLoaded("gpu", gpuSeriesIdentity, gpu.card)
    if (effectiveDisk) diskLong = adoptLoaded("disk", diskIdentity, effectiveDisk)
    var payload = Model.historyFilePayload(
      { cpu: cpuLong, mem: memLong, pressure: pressureLong, gpu: gpuLong, net: netLong, disk: diskLong },
      { gpu: gpuSeriesIdentity, iface: effectiveInterface, disk: diskSeriesIdentity },
      Date.now() / 1000)
    // Stable, unresolved history can wait for an absent device. Never
    // refresh the save time of unverified kernel-name history: doing so
    // would make data from an earlier boot look current.
    if (loadedHistory && loadedHistory.version === 2) {
      var names = ["gpu", "disk"]
      for (var i = 0; i < names.length; i++) {
        var name = names[i]
        var pending = loadedHistory.series[name]
        if (payload[name].length === 0 && pending && /^(pci:|by-id:)/.test(loadedHistory.tags[name])) {
          payload[name] = pending
          payload.tags[name] = loadedHistory.tags[name]
        }
      }
    }
    try {
      historyFile.setText(JSON.stringify(payload))
    } catch (e) {
      // State dir missing or unwritable: the graphs still work, they just
      // start empty after a restart.
    }
  }

  FileView {
    path: "/proc/stat"
    printErrors: false
    onLoaded: { store.bootTime = Model.parseBootTime(text()); store.bootTimeReady = true }
    onLoadFailed: store.bootTimeReady = true
  }

  FileView {
    id: historyFile
    path: store.historyPath
    atomicWrites: true
    printErrors: false
    onLoaded: store.applyHistoryFile(text())
    onLoadFailed: {
      store.gpuHistoryLoadSettled = true
      store.pendingSavedGapBucket = -1
    }
  }

  Process {
    id: stateDirProc
    command: ["mkdir", "-p", store.stateDir]
    running: true
  }

  Timer {
    id: historySaveTimer
    interval: store.saveIntervalMs
    repeat: true
    running: store.streamLive
    onTriggered: store.saveHistory()
  }

  // Identity runs once at startup (and again on R); the stream and the
  // on-demand pollers start themselves.
  Component.onCompleted: {
    gpuStoreReady = true
    ensureGpuControlDirectory()
    gpuListProc.run()
    sysInfoProc.run()
    diskInfoProc.run()
    refreshHardwareDetails()
  }

  Component.onDestruction: {
    saveHistory()
    if (gpuControlReady) Quickshell.execDetached(["rm", "-rf", gpuControlDirectory])
  }
}
