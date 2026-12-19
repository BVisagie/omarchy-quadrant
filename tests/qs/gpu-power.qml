import QtQuick
import Quickshell
import Quickshell.Io
import "components" as Components
import "lib/index.mjs" as Model

ShellRoot {
  id: harness
  property int phase: 0
  property int ticks: 0
  property int waitUntil: 0
  property int streamPid: 0
  property double heldAt: 0
  property int historyCount: 0
  property int generation: 0
  property int cpuCountBeforeLock: 0
  property double beforeWatchdogNotBefore: 0
  property double beforeHoldBucketT: -1
  property bool sawHeldTickDuringHold: false
  property string lastStreamCmdline: ""
  property string root: Quickshell.env("QUADRANT_SYS_PATH")

  Components.Store {
    id: store
    settingsRaw: ({ barIntervalMs: 250, panelIntervalMs: 500, integratedGpuDevice: "none", amdBackgroundHistory: false })
    saveIntervalMs: 60000
    onSampleChanged: {
      if (sample && sample.gpu && sample.gpu.kind === "amd" && sample.gpu.state === "held"
          && sample.gpu.generation === gpuControlGeneration)
        harness.sawHeldTickDuringHold = true
    }
  }
  Component { id: serviceComponent; Service {} }
  Process { id: chmodProc }
  Process {
    id: cmdlineProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: harness.lastStreamCmdline = text
    }
  }
  function inspectStreamCmdline() {
    if (!(store.streamProcessId > 0)) return
    harness.lastStreamCmdline = ""
    cmdlineProc.command = ["sh", "-c", "tr '\\0' ' ' < /proc/" + store.streamProcessId + "/cmdline"]
    cmdlineProc.running = true
  }
  FileView { id: controlSnap; path: store.gpuControlPath; blockLoading: true; printErrors: false }
  FileView { id: monitoring; path: harness.root + "/monitoring"; blockWrites: true; printErrors: false }
  FileView { id: sleepHelper; path: harness.root + "/sleep-helper"; blockWrites: true; printErrors: false }
  FileView { id: sleepHelperReady; path: harness.root + "/sleep-helper-ready"; blockLoading: true; blockWrites: true; printErrors: false }
  FileView { id: status; path: harness.root + "/class/drm/card0/device/power/runtime_status"; atomicWrites: true; blockWrites: true; printErrors: false }
  FileView { id: status1; path: harness.root + "/class/drm/card1/device/power/runtime_status"; atomicWrites: true; blockWrites: true; printErrors: false }
  FileView { id: busy; path: harness.root + "/class/drm/card0/device/gpu_busy_percent"; atomicWrites: true; blockWrites: true; printErrors: false }

  function checkServiceStartupOptOut() {
    var svc = serviceComponent.createObject(harness)
    check(svc && svc.settingsReady === false, "Service.qml did not defer settingsReady")
    svc.setGpu(target("card0"))
    check(svc.amdControlDemand === 0, "Service started background AMD collection before settings arrived")
    svc.applySettings({ amdBackgroundHistory: false })
    check(svc.settingsReady === true && svc.amdControlDemand === 0, "explicit opt-out started background demand")
    svc.applySettings({ amdBackgroundHistory: true })
    check(svc.amdControlDemand === 2, "Service did not enable background demand after settings arrived")
    svc.destroy()
  }

  function checkAtomicViewerAndHelperIsolation() {
    // 1. Atomic GPU-tab -> Hardware-power transition keeps demand=1, zero generation churn,
    //    no false gap, and immediately stops/clears detail helper state.
    store.setGpu(target("card0"))
    store.setViewer("v", { open: true, gpuTab: true })
    var now = Date.now() / 1000, mono = store.currentGpuTimeMs()
    store.acceptAmdStream({ kind: "amd", state: "fresh", pm: "active", generation: store.gpuControlGeneration,
      path: store.gpu.path, busy: 22, vramUsed: 100, vramTotal: 1000, acquiredAt: now, acquiredMs: mono,
      bgEligible: true, nextBgMs: mono + 10000, bgIntervalMs: 10000, sequence: "iso:1" }, now, mono)
    check(store.discretePollWanted === true, "GPU tab did not request discrete helper")
    store.discreteDrmPrev = { sentinel: 1 }
    store.gpuProcessRows = [{ pid: 10, comm: "app", busy: 5, dedicated: 100, shared: 0 }]
    var genBefore = store.gpuControlGeneration
    var histLenBefore = store.gpuHistory.length
    store.setViewer("v", { open: true, hardwareTab: true, gpuPower: true })
    check(store.gpuControlGeneration === genBefore, "GPU-tab -> Hardware-power bumped generation")
    check(store.gpuHistory.length === histLenBefore, "GPU-tab -> Hardware-power inserted false gap")
    check(store.discretePollWanted === false && store.gpuProcessRows.length === 0 && store.discreteDrmPrev === null,
      "GPU-tab -> Hardware-power left detail helper/DRM state active")

    // 2. Helper failure / malformed payload / drm:null isolation when native stream is fresh.
    store.setViewer("v", { open: true, gpuTab: true })
    var mono2 = store.currentGpuTimeMs()
    store.acceptAmdStream({ kind: "amd", state: "fresh", pm: "active", generation: store.gpuControlGeneration,
      path: store.gpu.path, busy: 30, vramUsed: 200, vramTotal: 1000, acquiredAt: now + 1, acquiredMs: mono2,
      bgEligible: true, nextBgMs: mono2 + 10000, bgIntervalMs: 10000, sequence: "iso:2" }, now + 1, mono2)
    store.gpuProcessRows = [{ pid: 10, comm: "stale", busy: 5, dedicated: 100, shared: 0 }]
    store.discreteDrmPrev = { sentinel: 2 }
    // drm:null on fresh helper must clear stale DRM rows while keeping native stream fresh!
    store.applyDiscreteGpu(JSON.stringify({ ok: true, vendor: "amd", state: "fresh", pm: "active",
      generation: store.gpuControlGeneration, monoMs: mono2, ts: now + 1, payload: "gpu_busy_percent=30", drm: null }))
    check(store.gpuProcessRows.length === 0 && store.discreteDrmPrev === null && store.amdCollectionState === "fresh",
      "drm:null retained stale DRM rows")
    // Malformed / unknown / non-string state / invalid JSON / future & past helper timestamps must be rejected identically for display and history.
    var gapBefore = store.gpuGapMs
    var lastHistBefore = store.lastGpuHistoryMs
    for (var bad of ["not-json", JSON.stringify({ ok: true, vendor: "amd", state: "bogus" }),
                     JSON.stringify({ ok: true, vendor: "amd", state: ["failed"], pm: "active", generation: store.gpuControlGeneration, monoMs: Math.floor(mono2), ts: now + 1, payload: "gpu_busy_percent=99" }),
                     JSON.stringify({ ok: true, vendor: "amd", state: "fresh", generation: store.gpuControlGeneration, monoMs: mono2, ts: now + 1, payload: "" }),
                     JSON.stringify({ ok: true, vendor: "amd", state: "fresh", pm: "active", generation: store.gpuControlGeneration, monoMs: Math.floor(mono2) + 300000, ts: now + 300, payload: "gpu_busy_percent=99" }),
                     JSON.stringify({ ok: true, vendor: "amd", state: "fresh", pm: "active", generation: store.gpuControlGeneration, monoMs: Math.floor(mono2) - 500, ts: now + 1, payload: "gpu_busy_percent=99" })]) {
      store.applyDiscreteGpu(bad, Math.floor(mono2), Math.floor(mono2))
      check(store.amdCollectionState === "fresh" && store.gpuGapMs === gapBefore, "helper failure clobbered fresh native stream")
      check(store.gpuDisplay && store.gpuDisplay.pct === 30 && store.discreteGpuLive === null, "rejected helper leaked into live display")
      check(store.lastGpuHistoryMs === lastHistBefore, "rejected helper advanced history watermark")
    }
    // Switching AMD cards must never leak the outgoing card's helper reading into amdHeldReading.
    store.applyDiscreteGpu(JSON.stringify({ ok: true, vendor: "amd", state: "fresh", pm: "active",
      generation: store.gpuControlGeneration, monoMs: Math.floor(mono2), ts: now + 1, payload: "gpu_busy_percent=99" }), Math.floor(mono2) - 10, Math.floor(mono2))
    check(store.discreteGpuLive && store.discreteGpuLive.busy === 99, "valid helper reading did not apply")
    store.setGpu(target("card1"))
    check(store.amdHeldReading === null && store.discreteGpuLive === null && store.gpuLive === null,
      "switching AMD cards leaked previous card helper reading")
    store.setGpu(target("card0"))
    // Explicit sleeping state must survive a late helper failure.
    store.acceptAmdStream({ kind: "amd", state: "sleeping", pm: "suspended", generation: store.gpuControlGeneration,
      path: store.gpu.path }, now + 2, mono2 + 1000)
    check(store.amdCollectionState === "sleeping", "sleeping did not stick")
    store.applyDiscreteGpu("not-json")
    check(store.amdCollectionState === "sleeping", "late helper failure overwrote sleeping state")

    // 3. Intel stateless helper receipt still works without a state field.
    var amdTarget = store.gpu
    store.setGpu({ card: "card0", vendor: "intel", deviceId: "0000:00:02.0", slot: "0000:00:02.0", path: root + "/class/drm/card0/device" })
    store.applyDiscreteGpu(JSON.stringify({ ok: true, vendor: "intel", ts: now + 3, payload: "gt_cur_freq_mhz=600\ngt_max_freq_mhz=1200\n", drm: null }))
    check(store.discreteGpuLive && store.discreteGpuLive.freqCurMhz === 600, "Intel stateless helper broke")
    store.setGpu(amdTarget)
    store.clearViewer("v")
  }

  function checkAllHistoryLoadOrders() {
    var savedGpu = store.gpu
    var card = Object.assign({}, target("card0"), { pciId: "1002:744c" })
    store.setGpu(card)
    var tag = Model.gpuHistoryTag(card)
    var base = Math.floor(Date.now() / 10000) * 10 - 100
    var mono = store.currentGpuTimeMs()
    function resetState() {
      store.gpuHistory = []; store.gpuLong = []; store.loadedHistory = null
      store.gpuHistoryLoadSettled = false; store.pendingLiveGapBucket = -1; store.pendingSavedGapBucket = -1
      store.gpuSourceSequences = ({}); store.lastGpuHistoryMs = 0; store.gpuGapMs = 0; store.gpuGapAt = 0
    }
    // Order 1: load -> gap -> live
    resetState()
    store.applyHistoryFile(JSON.stringify({ v: 2, saved: base + 5, tags: { gpu: tag }, gpu: [{ t: base - 10, n: 5, b: 10 }] }))
    store.markGpuGap(base + 1, mono - 5000)
    store.recordAmdHistory({ busy: 20, acquiredAt: base + 3, acquiredMs: mono - 4000 }, "o1:1", 0)
    check(store.gpuLong.length === 2 && store.gpuLong[1].bb === 1 && !store.gpuLong[1].gap, "Order 1 failed")

    // Order 2: gap -> load -> live
    resetState()
    store.markGpuGap(base + 1, mono - 5000)
    store.applyHistoryFile(JSON.stringify({ v: 2, saved: base + 5, tags: { gpu: tag }, gpu: [{ t: base - 10, n: 5, b: 10 }] }))
    store.recordAmdHistory({ busy: 20, acquiredAt: base + 3, acquiredMs: mono - 4000 }, "o2:1", 0)
    check(store.gpuLong.length === 2 && store.gpuLong[1].bb === 1 && !store.gpuLong[1].gap, "Order 2 failed")

    // Order 3a: gap -> live -> live -> delayed load (non-coincident saved {t: base - 10})
    resetState()
    store.markGpuGap(base + 1, mono - 5000)
    store.recordAmdHistory({ busy: 20, acquiredAt: base + 3, acquiredMs: mono - 4000 }, "o3a:1", 0)
    store.recordAmdHistory({ busy: 40, acquiredAt: base + 5, acquiredMs: mono - 3000 }, "o3a:2", 0)
    check(store.gpuLong.length === 1 && store.gpuLong[0].n === 2 && store.gpuLong[0].bb === 1 && !store.gpuLong[0].gap,
      "Order 3a second live sample poisoned opening bucket")
    store.applyHistoryFile(JSON.stringify({ v: 2, saved: base + 5, tags: { gpu: tag }, gpu: [{ t: base - 10, n: 5, b: 10 }] }))
    store.gpuLong = store.adoptLoaded("gpu", tag, card.card)
    check(store.gpuLong.length === 2 && store.gpuLong[0].t === base - 10 && store.gpuLong[1].bb === 1 && !store.gpuLong[1].gap,
      "Order 3a delayed load lost bb break")

    // Order 3b: gap -> live -> live -> delayed load (coincident saved {t: base, n: 4})
    resetState()
    store.markGpuGap(base + 1, mono - 5000)
    store.recordAmdHistory({ busy: 20, acquiredAt: base + 3, acquiredMs: mono - 4000 }, "o3b:1", 0)
    store.applyHistoryFile(JSON.stringify({ v: 2, saved: base + 5, tags: { gpu: tag }, gpu: [{ t: base, n: 4, b: 10 }] }))
    store.gpuLong = store.adoptLoaded("gpu", tag, card.card)
    check(store.gpuLong.length === 1 && store.gpuLong[0].gap === 1, "Order 3b coincident saved bucket did not omit split bucket")

    // Order 4: settled-no-gpu -> gap -> live -> live
    resetState()
    store.applyHistoryFile(JSON.stringify({ v: 2, saved: base + 5, tags: {}, cpu: [{ t: base - 10, n: 5, u: 10 }] }))
    check(store.gpuHistoryLoadSettled === true, "settled-no-gpu flag not set")
    store.markGpuGap(base + 1, mono - 5000)
    store.recordAmdHistory({ busy: 20, acquiredAt: base + 3, acquiredMs: mono - 4000 }, "o4:1", 0)
    store.recordAmdHistory({ busy: 40, acquiredAt: base + 5, acquiredMs: mono - 3000 }, "o4:2", 0)
    check(store.gpuLong.length === 1 && store.gpuLong[0].n === 2 && !store.gpuLong[0].gap, "Order 4 poisoned opening bucket")

    store.setGpu(savedGpu)
  }

  function checkGuardRecoveryAndFailedWriteLock() {
    // 1. amdBgGuardPending fails closed demand to 0.
    store.applySettings({ barIntervalMs: 250, panelIntervalMs: 500, integratedGpuDevice: "none", amdBackgroundHistory: true })
    store.setGpu(target("card0"))
    store.clearViewer("v")
    store.amdBgGuardPending = true
    store.writeGpuControl()
    controlSnap.reload(); controlSnap.waitForJob()
    check(controlSnap.text().split("\t")[3] === "0", "amdBgGuardPending did not fail-closed demand to 0")
    store.amdBgGuardPending = false
    store.writeGpuControl()
    check(store.gpuControlLastLeaseExpiryMs > 0, "valid lease expiry not tracked")
    // 1b. Unavailable clock must actively revoke control file on disk.
    var savedNow = store.gpuPolicyNowMs
    store.gpuPolicyNowMs = 0
    store.writeGpuControl()
    controlSnap.reload(); controlSnap.waitForJob()
    check(controlSnap.text() === "" && store.gpuControlLastLeaseExpiryMs === 0,
      "unavailable clock did not actively revoke control file")
    store.gpuPolicyNowMs = savedNow
    store.writeGpuControl()
    check(store.gpuControlLastLeaseExpiryMs > 0, "control file did not restore after clock return")
    // 2. Hidden -> visible PM-suppression notice persists across 2 -> 1 and clears on eligible PM.
    var now = Date.now() / 1000, mono = store.currentGpuTimeMs()
    store.acceptAmdStream({ kind: "amd", state: "held", pm: "unsupported", bgReason: "pm", bgEligible: false,
      generation: store.gpuControlGeneration, path: store.gpu.path }, now, mono)
    check(store.amdBgSuppressed === true, "PM suppression flag not set")
    store.setViewer("tab", { open: true, gpuTab: true })
    check(store.amdBgSuppressed === true, "opening GPU tab cleared PM suppression notice prematurely")
    store.acceptAmdStream({ kind: "amd", state: "fresh", pm: "unsupported", bgEligible: false, busy: 15,
      acquiredAt: now + 1, acquiredMs: mono + 1000, generation: store.gpuControlGeneration, path: store.gpu.path, sequence: "sup:1" }, now + 1, mono + 1000)
    check(store.amdBgSuppressed === true, "ineligible fresh reading cleared PM suppression notice")
    store.acceptAmdStream({ kind: "amd", state: "fresh", pm: "active", bgEligible: true, busy: 15,
      acquiredAt: now + 2, acquiredMs: mono + 2000, generation: store.gpuControlGeneration, path: store.gpu.path, sequence: "sup:2" }, now + 2, mono + 2000)
    check(store.amdBgSuppressed === false, "eligible PM reading did not clear PM suppression notice")
    store.clearViewer("tab")
  }

  function check(value, message) {
    if (value) return
    console.error("QGPUPOWER fail phase=" + phase + " " + message)
    Qt.quit()
    throw new Error(message)
  }
  function target(card) {
    return { card: card, vendor: "amd", deviceId: card === "card0" ? "0000:03:00.0" : "0000:04:00.0",
      slot: card === "card0" ? "0000:03:00.0" : "0000:04:00.0", path: root + "/class/drm/" + card + "/device" }
  }
  function later(next) { waitUntil = ticks + 8; phase = next }
  function powerRow() {
    return Model.powerOverview(null, {}, {}, store).rows[0]
  }
  function measuredCount() {
    return store.gpuHistory.filter(function(p) { return p.gap !== 1 }).length
  }

  Timer {
    interval: 100
    running: true
    repeat: true
    onTriggered: {
      harness.ticks++
      harness.check(harness.ticks < 550, "deadline exceeded")
      if (harness.phase === 0) {
        if (!store.gpuTopologyReady || !store.streamLive || !store.gpuControlPath) return
        store.setGpu(harness.target("card0"))
        store.setViewer("first", { gpuSegment: true })
        harness.later(1)
      } else if (harness.phase === 1 && harness.ticks >= harness.waitUntil) {
        harness.check(store.gpuDisplay && store.gpuDisplay.pct === 37, "visible stream did not collect")
        harness.check(store.gpuLive.acquiredMs > 0 && store.gpuCollectionText.indexOf("Live") === 0, "fresh reading metadata missing")
        harness.streamPid = store.streamProcessId
        store.setViewer("second", { gpuSegment: true })
        store.clearViewer("first")
        harness.later(2)
      } else if (harness.phase === 2 && harness.ticks >= harness.waitUntil) {
        harness.check(store.gpuSegmentViewers === 1 && store.amdCollectionState === "fresh", "closing one viewer stopped another")
        harness.heldAt = store.gpuLive.acquiredMs
        store.clearViewer("second")
        harness.later(3)
      } else if (harness.phase === 3 && harness.ticks >= harness.waitUntil) {
        harness.check(store.amdCollectionState === "held", "last close did not suppress collection")
        harness.check(store.gpuLive.acquiredMs === harness.heldAt, "held value acquired a new timestamp")
        harness.check(store.gpuHistory[store.gpuHistory.length - 1].gap === 1, "suppression did not create a gap")
        harness.historyCount = harness.measuredCount()
        status.setText("suspended\n")
        store.setViewer("second", { gpuSegment: true, gpuTab: true, open: true })
        harness.later(4)
      } else if (harness.phase === 4 && harness.ticks >= harness.waitUntil) {
        harness.check(store.amdCollectionState === "sleeping", "opening detail queried a sleeping card")
        harness.check(harness.measuredCount() === harness.historyCount, "sleep added cached measurements")
        harness.check(store.gpuLive.acquiredMs === harness.heldAt, "sleep refreshed age")
        harness.check(store.gpuCollectionText.indexOf("Sleeping") === 0, "sleep is not described")
        store.pollDiscreteGpu() // the explicit tab/refresh path must also stay gated
        harness.generation = store.gpuControlGeneration
        store.setViewer("second", { gpuSegment: true, gpuTab: true, open: true, settings: true })
        harness.check(store.gpuControlGeneration === harness.generation, "settings created independent demand")
        harness.later(5)
      } else if (harness.phase === 5 && harness.ticks >= harness.waitUntil) {
        harness.check(harness.measuredCount() === harness.historyCount, "explicit refresh bypassed sleep")
        busy.setText("0\n")
        status.setText("active\n")
        harness.later(6)
      } else if (harness.phase === 6 && harness.ticks >= harness.waitUntil) {
        harness.check(store.gpuDisplay && store.gpuDisplay.pct === 0, "resume lost measured zero")
        harness.check(store.gpuLive.acquiredMs > harness.heldAt, "resume kept old acquisition")
        store.setGpu(harness.target("card1"))
        harness.later(7)
      } else if (harness.phase === 7 && harness.ticks >= harness.waitUntil) {
        harness.check(store.gpuDisplay && store.gpuDisplay.pct === 65, "selection accepted another device's reading")
        harness.check(store.streamProcessId === harness.streamPid, "visibility/device selection restarted the stream")
        harness.check(store.cpuHistory.length > 10 && store.streamLive, "unrelated sampling was interrupted")
        store.setIntegratedGpu(harness.target("card1"))
        store.setViewer("cpu", { open: true, cpuTab: true })
        store.clearViewer("second")
        harness.later(8)
      } else if (harness.phase === 8 && harness.ticks >= harness.waitUntil) {
        harness.check(store.sameAmdDevice && store.integratedGpuLive && store.integratedGpuLive.busy === 65, "same-device CPU demand was not combined")
        harness.check(harness.powerRow().label === "APU package" && harness.powerRow().watts === 4.8, "missing APU fallback")
        store.clearViewer("cpu")
        harness.check(!harness.powerRow(), "APU reading outlived CPU demand")
        harness.later(9)
      } else if (harness.phase === 9 && harness.ticks >= harness.waitUntil) {
        harness.check(store.amdCollectionState === "held" && store.streamProcessId === harness.streamPid, "last CPU close did not suppress shared device")
        // Run synchronous contract checks before enabling Hardware/background helper monitoring.
        harness.checkServiceStartupOptOut()
        harness.checkAtomicViewerAndHelperIsolation()
        harness.checkAllHistoryLoadOrders()
        harness.checkGuardRecoveryAndFailedWriteLock()
        store.applySettings({ barIntervalMs: 250, panelIntervalMs: 500, integratedGpuDevice: "none", amdBackgroundHistory: false })
        store.setGpu(harness.target("card1"))
        monitoring.setText("overview")
        store.setIntegratedGpu(null)
        store.setViewer("overview", { open: true, hardwareTab: true })
        harness.later(10)
      } else if (harness.phase === 10 && harness.ticks >= harness.waitUntil) {
        harness.check(!store.amdDemand && !store.discretePollWanted && harness.powerRow().watts === null, "automatic overview demand")
        status.path = harness.root + "/class/drm/card1/device/power/runtime_status"
        store.setViewer("overview", { open: true, hardwareTab: true, gpuPower: true })
        store.setViewer("another", { open: true, hardwareTab: true, gpuPower: true })
        harness.later(11)
      } else if (harness.phase === 11 && harness.ticks >= harness.waitUntil) {
        harness.check(store.gpuPowerViewers === 2 && !store.discretePollWanted, "watts requested DRM rows")
        harness.check(harness.powerRow().watts === 4.8, "fractional AMD watts lost")
        store.clearViewer("another")
        status.setText("suspended\n")
        harness.later(12)
      } else if (harness.phase === 12 && harness.ticks >= harness.waitUntil) {
        harness.check(store.gpuPowerViewers === 1 && harness.powerRow().watts === null && store.amdCollectionState === "sleeping", "sleep retained watts")
        status.setText("active\n")
        harness.later(13)
      } else if (harness.phase === 13 && harness.ticks >= harness.waitUntil) {
        harness.check(harness.powerRow().watts === 4.8, "wake did not restore watts")
        store.setViewer("overview", { open: true, hardwareTab: true })
        harness.check(!store.amdDemand && harness.powerRow().watts === null, "power demand outlived opt-in")
        store.clearViewer("overview")
        // Phase 14: verify real background acquisition (Show-in-bar OFF, panel closed) + Hardware isolation + cooldown sync.
        // Note: run BEFORE helper-cancellation checks so no cancelled card0 helper settles into card0's cooldown.
        busy.setText("44\n")
        store.applySettings({ barIntervalMs: 250, panelIntervalMs: 500, integratedGpuDevice: "none", amdBackgroundHistory: true })
        store.setGpu(harness.target("card0"))
        store.gpuHistory = []
        store.gpuLong = []
        store.setViewer("bg", { idle: false, locked: false }) // hidden GPU segment, panel closed -> demand=2
        harness.later(14)
      } else if (harness.phase === 14 && harness.ticks >= harness.waitUntil) {
        harness.check(store.amdControlDemand === 2 && !store.amdDemand, "hidden GPU did not enter demand=2")
        harness.check(harness.measuredCount() >= 1 && store.gpuHistory[store.gpuHistory.length - 1].b === 44,
          "background AMD history did not collect: " + JSON.stringify({
            demand: store.amdControlDemand, state: store.amdCollectionState, pm: store.amdPowerState,
            hist: store.gpuHistory, longHist: store.gpuLong, sampleGpu: store.sample ? store.sample.gpu : null,
            bgNotBefore: store.amdBgNotBeforeMs, now: store.currentGpuTimeMs(), gapMs: store.gpuGapMs,
            lastHistMs: store.lastGpuHistoryMs, gen: store.gpuControlGeneration,
            ctrl: (controlSnap.reload(), controlSnap.waitForJob(), controlSnap.text())
          }))
        harness.check(store.amdCollectionState === "held" && !store.discretePollWanted && !store.amdStreamReading,
          "background mode leaked into live state or helper polling")
        harness.check(harness.powerRow().watts === null, "background mode leaked GPU watts into Hardware overview")
        // Switch to auto-hide (idle: true, locked: false): stays demand=2, synchronously persists
        // cooldown across stream restart, and replacement stream must NOT prematurely acquire 88%.
        busy.setText("88\n")
        harness.streamPid = store.streamProcessId
        store.setViewer("bg", { idle: true, locked: false })
        harness.check(store.amdControlDemand === 2 && !store.sessionLocked, "unlocked auto-hide did not stay in demand=2")
        controlSnap.reload(); controlSnap.waitForJob()
        var cols = controlSnap.text().trim().split("\t")
        harness.check(cols.length === 11 && Number(cols[9]) > 0 && Number(cols[10]) > 0,
          "control file did not synchronously publish cooldown columns: " + controlSnap.text())
        harness.waitUntil = harness.ticks + 10
        harness.phase = 15
      } else if (harness.phase === 15 && harness.ticks >= harness.waitUntil && store.streamLive && store.streamProcessId !== harness.streamPid) {
        harness.check(store.gpuHistory[store.gpuHistory.length - 1].b === 44,
          "replacement stream bypassed cooldown and acquired 88% prematurely")
        harness.inspectStreamCmdline()
        harness.waitUntil = harness.ticks + 3
        harness.phase = 16
      } else if (harness.phase === 16 && harness.ticks >= harness.waitUntil && !cmdlineProc.running) {
        harness.check(harness.lastStreamCmdline.indexOf("--control") >= 0,
          "replacement stream missing --control during healthy restart: " + harness.lastStreamCmdline)
        // Phase 17: test amdBgGuardPending real recovery on next 1s policyUptime tick without changing devices.
        store.amdBgGuardPending = true
        store.writeGpuControl()
        harness.waitUntil = harness.ticks + 15
        harness.phase = 17
      } else if (harness.phase === 17 && harness.ticks >= harness.waitUntil) {
        harness.check(store.amdBgGuardPending === false && store.amdControlDemand === 2,
          "amdBgGuardPending did not recover on next valid clock observation")
        controlSnap.reload(); controlSnap.waitForJob()
        harness.check(controlSnap.text().trim().split("\t")[3] === "2", "recovered control did not republish demand=2")
        // Phase 18: real 6-second helper watchdog timeout on a sleeping helper.
        // Mark monitoring done so vendor-requests strictly covers Hardware/background phases.
        monitoring.setText("done")
        busy.setText("37\n")
        store.applySettings({ barIntervalMs: 250, panelIntervalMs: 10000, integratedGpuDevice: "none", amdBackgroundHistory: true })
        store.setGpu(harness.target("card0"))
        store.setViewer("bg", { open: true, gpuTab: true })
        harness.waitUntil = harness.ticks + 8
        harness.phase = 18
      } else if (harness.phase === 18 && harness.ticks >= harness.waitUntil && store.amdCollectionState === "fresh") {
        // Wait for the first 5s of a 10s bucket AND a reading already landed in
        // that current bucket so trap-ready + held tick + 1s SIGKILL + reopen
        // deterministically complete inside the SAME 10-second bucket!
        var curBucket = Math.floor(Date.now() / 10000) * 10
        var lastBeforeHold = store.gpuLong.length ? store.gpuLong[store.gpuLong.length - 1] : null
        if ((Date.now() / 1000) % 10 >= 5 || !lastBeforeHold || lastBeforeHold.t !== curBucket) return
        // First verify an in-flight helper (ignoring SIGTERM until SIGKILL) blocks demand=2
        // without marking a false gap or poisoning the open histogram bucket when held ticks arrive.
        harness.check(!lastBeforeHold.gap && !lastBeforeHold.ba,
          "expected clean open measured bucket before helper hold")
        harness.beforeHoldBucketT = lastBeforeHold.t
        harness.beforeWatchdogNotBefore = store.amdBgNotBeforeMs
        sleepHelperReady.setText("")
        sleepHelper.setText("ignore-term\n")
        store.pollDiscreteGpu()
        harness.waitUntil = harness.ticks + 15
        harness.phase = 179
      } else if (harness.phase === 179 && ((sleepHelperReady.reload(), sleepHelperReady.waitForJob(), sleepHelperReady.text().trim() === "ready") || harness.ticks >= harness.waitUntil)) {
        sleepHelperReady.reload(); sleepHelperReady.waitForJob()
        harness.check(sleepHelperReady.text().trim() === "ready",
          "SIGTERM-ignoring helper never reached ready marker before cancel")
        harness.sawHeldTickDuringHold = false
        store.setViewer("bg", { idle: false, locked: false }) // 1 -> 2 while helper has trap installed
        controlSnap.reload(); controlSnap.waitForJob()
        harness.check(store.amdControlDemand === 2 && controlSnap.text().trim().split("\t")[3] === "0",
          "background demand=2 published while helper was still in flight: " + controlSnap.text())
        harness.waitUntil = harness.ticks + 12
        harness.phase = 180
      } else if (harness.phase === 180 && (harness.sawHeldTickDuringHold || harness.ticks >= harness.waitUntil)) {
        harness.check(harness.sawHeldTickDuringHold, "no matching-generation held tick arrived during helper-settlement hold")
        var duringHold = store.gpuLong.length ? store.gpuLong[store.gpuLong.length - 1] : null
        harness.check(duringHold && duringHold.t === harness.beforeHoldBucketT && !duringHold.gap && !duringHold.ba,
          "helper-settlement hold marked a false gap on measured bucket: " + JSON.stringify(duringHold))
        harness.waitUntil = harness.ticks + 15
        harness.phase = 181
      } else if (harness.phase === 181 && ((controlSnap.reload(), controlSnap.waitForJob(), controlSnap.text().trim().split("\t")[3] === "2") || harness.ticks >= harness.waitUntil)) {
        controlSnap.reload(); controlSnap.waitForJob()
        var settledCols = controlSnap.text().trim().split("\t")
        harness.check(settledCols[3] === "2" && Number(settledCols[9]) > harness.beforeWatchdogNotBefore,
          "settled cancelled helper did not commit cooldown before restoring demand=2: " + controlSnap.text())
        var afterHold = store.gpuLong.length ? store.gpuLong[store.gpuLong.length - 1] : null
        harness.check(afterHold && afterHold.t === harness.beforeHoldBucketT && !afterHold.gap && !afterHold.ba,
          "settled helper hold poisoned measured bucket: " + JSON.stringify(afterHold))
        // Reopen GPU tab within the SAME 10s bucket and verify it does NOT turn into gap:1.
        sleepHelper.setText("1\n")
        store.setViewer("bg", { open: true, gpuTab: true })
        harness.waitUntil = harness.ticks + 4
        harness.phase = 182
      } else if (harness.phase === 182 && harness.ticks >= harness.waitUntil && store.amdCollectionState === "fresh") {
        var reopenedBucket = store.gpuLong.length ? store.gpuLong[store.gpuLong.length - 1] : null
        harness.check(reopenedBucket && reopenedBucket.t === harness.beforeHoldBucketT && !reopenedBucket.gap && !reopenedBucket.ba,
          "reopening in same bucket after helper-settlement hold poisoned bucket: " + JSON.stringify(reopenedBucket))
        store.gpuProcessRows = [{ pid: 99, comm: "stale-timeout", busy: 12, dedicated: 100, shared: 0 }]
        store.discreteDrmPrev = { sentinel: 99 }
        harness.beforeWatchdogNotBefore = store.amdBgNotBeforeMs
        store.pollDiscreteGpu()
        harness.waitUntil = harness.ticks + 75
        harness.phase = 19
      } else if (harness.phase === 19 && (store.amdHelperError.indexOf("timed out") >= 0 || harness.ticks >= harness.waitUntil)) {
        sleepHelper.setText("")
        harness.check(store.amdHelperError.indexOf("timed out") >= 0,
          "real helper watchdog timeout was lost or treated as intentional cancellation: " + store.amdHelperError)
        harness.check(store.gpuProcessRows.length === 0 && store.discreteDrmPrev === null,
          "helper watchdog timeout retained stale DRM rows or baseline")
        harness.check(store.amdCollectionState === "fresh", "helper watchdog timeout clobbered fresh native stream")
        harness.check(store.amdBgNotBeforeMs > harness.beforeWatchdogNotBefore,
          "helper watchdog timeout did not conservatively extend cooldown")
        // Phase 20: real screen lock with UNCHANGED streamIntervalMs (5000ms) and unwritable control dir
        // WITHOUT manually calling restartStream()!
        store.applySettings({ barIntervalMs: 5000, panelIntervalMs: 5000, integratedGpuDevice: "none", amdBackgroundHistory: true })
        store.setGpu(harness.target("card0"))
        store.setViewer("bg", { gpuSegment: true, idle: false, locked: false })
        harness.waitUntil = harness.ticks + 12
        harness.phase = 20
      } else if (harness.phase === 20 && harness.ticks >= harness.waitUntil && store.streamLive && store.amdCollectionState === "fresh") {
        harness.streamPid = store.streamProcessId
        busy.setText("91\n")
        chmodProc.command = ["chmod", "500", "--", store.gpuControlDirectory]
        chmodProc.running = true
        harness.waitUntil = harness.ticks + 3
        harness.phase = 21
      } else if (harness.phase === 21 && harness.ticks >= harness.waitUntil && !chmodProc.running) {
        harness.cpuCountBeforeLock = store.cpuHistory.length
        harness.historyCount = harness.measuredCount()
        // Lock with unchanged 5000ms streamIntervalMs (idle=true -> max(5000,5000)=5000): NO manual restartStream()!
        store.setViewer("bg", { idle: true, locked: true })
        harness.check(store.amdControlDemand === 0 && store.gpuControlWriteFailed === true && store.streamGpuDisabled === true,
          "screen lock with unchanged interval failed to disable GPU fail-closed")
        harness.waitUntil = harness.ticks + 12
        harness.phase = 22
      } else if (harness.phase === 22 && harness.ticks >= harness.waitUntil && store.streamLive && store.streamProcessId !== harness.streamPid) {
        harness.check(store.sample && store.sample.gpu === null, "locked fail-closed replacement emitted GPU data")
        harness.check(harness.measuredCount() === harness.historyCount, "locked fail-closed replacement added GPU history")
        harness.check(store.cpuHistory.length > harness.cpuCountBeforeLock, "locked fail-closed replacement stopped CPU metrics")
        harness.inspectStreamCmdline()
        harness.waitUntil = harness.ticks + 3
        harness.phase = 23
      } else if (harness.phase === 23 && harness.ticks >= harness.waitUntil && !cmdlineProc.running) {
        harness.check(harness.lastStreamCmdline.indexOf("--control") < 0,
          "locked fail-closed replacement kept --control: " + harness.lastStreamCmdline)
        // Phase 24: keep control dir unwritable until the 6s lease expires; verify lease-expiry recovery clears streamGpuDisabled.
        harness.waitUntil = harness.ticks + 75
        harness.phase = 24
      } else if (harness.phase === 24 && (!store.streamGpuDisabled || harness.ticks >= harness.waitUntil)) {
        harness.check(store.streamGpuDisabled === false && store.gpuControlWriteFailed === true,
          "confirmed lease expiry did not clear streamGpuDisabled while directory stayed unwritable")
        chmodProc.command = ["chmod", "700", "--", store.gpuControlDirectory]
        chmodProc.running = true
        harness.waitUntil = harness.ticks + 15
        harness.phase = 25
      } else if (harness.phase === 25 && harness.ticks >= harness.waitUntil && !chmodProc.running) {
        harness.check(store.gpuControlWriteFailed === false && store.streamGpuDisabled === false,
          "control write recovery did not restore healthy control")
        // Phase 26: also test explicit failed-write locked 2 -> 0 transition without manual restartStream().
        store.applySettings({ barIntervalMs: 250, panelIntervalMs: 500, integratedGpuDevice: "none", amdBackgroundHistory: true })
        store.setGpu(harness.target("card0"))
        store.setViewer("bg", { idle: false, locked: false }) // demand = 2
        harness.waitUntil = harness.ticks + 8
        harness.phase = 26
      } else if (harness.phase === 26 && harness.ticks >= harness.waitUntil && store.streamLive && store.amdControlDemand === 2) {
        harness.streamPid = store.streamProcessId
        chmodProc.command = ["chmod", "500", "--", store.gpuControlDirectory]
        chmodProc.running = true
        harness.waitUntil = harness.ticks + 3
        harness.phase = 27
      } else if (harness.phase === 27 && harness.ticks >= harness.waitUntil && !chmodProc.running) {
        store.setViewer("bg", { idle: true, locked: true }) // 2 -> 0 with failed write
        harness.check(store.amdControlDemand === 0 && store.gpuControlWriteFailed === true && store.streamGpuDisabled === true,
          "locked 2->0 failed write did not disable GPU fail-closed")
        harness.waitUntil = harness.ticks + 12
        harness.phase = 28
      } else if (harness.phase === 28 && harness.ticks >= harness.waitUntil && store.streamLive && store.streamProcessId !== harness.streamPid) {
        harness.check(store.sample && store.sample.gpu === null, "locked 2->0 replacement emitted GPU data")
        harness.inspectStreamCmdline()
        harness.waitUntil = harness.ticks + 3
        harness.phase = 29
      } else if (harness.phase === 29 && harness.ticks >= harness.waitUntil && !cmdlineProc.running) {
        harness.check(harness.lastStreamCmdline.indexOf("--control") < 0,
          "locked 2->0 replacement kept --control: " + harness.lastStreamCmdline)
        chmodProc.command = ["chmod", "700", "--", store.gpuControlDirectory]
        chmodProc.running = true
        harness.waitUntil = harness.ticks + 3
        harness.phase = 30
      } else if (harness.phase === 30 && harness.ticks >= harness.waitUntil && !chmodProc.running) {
        store.clearViewer("bg")
        console.log("QGPUPOWER ok (strict hidden, background AMD history, atomic viewers, helper isolation, in-flight helper guard, watchdog timeout, restart cooldown, 1->0 & 2->0 lock safeguards, lease-expiry recovery, guard recovery, all history load orders)")
        Qt.quit()
      }
    }
  }
}
