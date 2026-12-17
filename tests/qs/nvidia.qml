import QtQuick
import Quickshell
import Quickshell.Io
import "components" as Components

ShellRoot {
  id: harness
  property string scenario: Quickshell.env("QUADRANT_NVIDIA_CASE")
  property double baseTs: Number(Quickshell.env("QUADRANT_NVIDIA_BASE_TS"))
  property int phase: -1
  property int ticks: 0
  Components.Store {
    id: store
    settingsRaw: ({ panelIntervalMs: 2000, integratedGpuDevice: "none" })
    saveIntervalMs: 60000
  }
  FileView { id: requests; path: Quickshell.env("QUADRANT_SYS_PATH") + "/requests"; printErrors: false }

  function check(value, message) {
    if (value) return
    console.error("QNVIDIA failed", scenario, phase, message, store.gpuCollectionText, store.nvidiaNextMs)
    Qt.quit()
    throw new Error(message)
  }
  function done() {
    check(!store.gpuControlReady && store.gpuPolicyNowMs === 0, "NVIDIA started a control heartbeat")
    console.log("QNVIDIA ok", scenario)
    Qt.quit()
  }
  function stepHistory() {
    if (store.nvidiaBusy || store.nvidiaPending) return
    if (phase <= 5) {
      check(store.nvidiaCollectionState === "fresh" && store.gpuDisplay.pct === 0 && store.gpuLive.powerW === 0, "lost zero")
      check(store.gpuIntervalMs === 13000 && store.nvidiaNextMs === 111000, "changed acquisition timing")
      check(store.gpuLive.acquiredMs === 100000 && store.nvidiaNowMs === 100000 + phase * 2000, "incorrect age")
      check(store.gpuCollectionText.indexOf("last read " + phase * 2 + "s ago") >= 0, "label did not age")
      store.recordGpuHistory(baseTs + phase * 2)
      check(store.gpuHistory.length === 1 && store.gpuLong[0].n === 1 && !store.gpuLong[0].gap, "cached sample replayed")
      if (phase === 1) {
        store.setViewer("detail", { open: true, gpuTab: true })
        store.setViewer("detail2", { open: true, gpuTab: true })
      }
      if (phase === 3) {
        check(!store.nvidiaDetailReady && store.gpuRows.length === 0, "summary replayed as detail")
        for (var i = 0; i < 10; i++) store.refreshGpuList()
      }
    } else if (phase === 6) {
      check(store.gpuHistory.length === 2 && store.gpuHistory[1].t - store.gpuHistory[0].t === 12, "wrong sample times")
      check(store.gpuLong.length === 2 && store.gpuLong.every(function (p) { return !p.gap && p.n === 1 }), "false bucket gaps")
      check(store.nvidiaDetailReady && store.gpuRows.length === 1, "detail missing")
      store.clearViewer("detail")
      check(store.gpuRows.length === 1, "other detail lost rows")
    } else if (phase === 7) {
      check(store.gpuRows.length === 1, "cooldown lost detail")
      store.clearViewer("detail2")
      check(!store.nvidiaDetailReady && store.gpuRows.length === 0 && store.gpuLive, "last detail close")
    } else if (phase === 8) {
      check(store.nvidiaCollectionState === "sleeping" && !store.gpuLive && !store.gpuDisplay, "sleep failed")
      check(store.gpuHistory.length >= 3 && store.gpuHistory[2].gap === 1 && store.gpuCollectionText.indexOf("last read 4s ago") >= 0, "sleep gap/age")
    } else if (phase === 9) {
      check(store.nvidiaCollectionState === "waiting" && !store.gpuLive, "metadata revived sleeping sample")
      store.setViewer("hw", { open: true, hardwareTab: true, gpuPower: true })
      store.clearViewer("bar")
      check(store.nvidiaMode === "summary", "power demand")
      store.clearViewer("hw")
      check(!store.nvidiaMode && store.nvidiaCollectionState === "held", "last viewer close")
      store.setViewer("bar", { gpuSegment: true })
      store.setGpu(Object.assign({}, store.gpu, { card: "card1" }))
      check(!store.nvidiaGpu && store.gpuCollectionText.indexOf("last read") < 0, "identity inherited reading")
    } else if (phase === 10) {
      check(!store.gpuLive && store.nvidiaNextMs === 123000, "deadline lost on selection")
      store.applyNvidia({ state: "fresh", ts: Date.now() / 1000, monoMs: 120000, acquiredMs: 120000,
        quietMs: 11000, payload: "0,Test,42,3,7,30,10,500" }, 2000)
      store.observeNvidiaTime(159000)
      check(!!store.gpuLive, "expired too early")
      store.observeNvidiaTime(159001)
      check(!store.gpuLive && store.nvidiaCollectionState === "stale", "missing reply did not expire")
      store.clearViewer("bar")
      done()
      return
    }
    phase++
    for (var count = 0; count < 10; count++) store.pollNvidia()
  }

  Timer {
    running: true
    repeat: true
    interval: 50
    onTriggered: {
      if (!store.gpuTopologyReady) return
      harness.ticks++
      harness.check(harness.ticks < 250, "deadline exceeded")
      if (harness.phase === -1) {
        store.pollNvidia()
        harness.check(!store.nvidiaPending && !store.nvidiaBusy, "hidden request launched")
        if (harness.scenario === "history") store.setViewer("bar", { gpuSegment: true })
        else store.setViewer("detail", { open: true, gpuTab: true })
        harness.phase = 0
      } else if (harness.scenario === "history") harness.stepHistory()
      else if (harness.phase === 0) {
        requests.reload()
        if (!requests.text().trim()) return
        if (harness.scenario === "cancel") {
          store.setViewer("detail", { idle: true })
          store.setViewer("second", { gpuSegment: true })
        } else {
          if (store.nvidiaBusy) return
          harness.check(store.nvidiaCollectionState === "failed", "watchdog did not fail")
          store.pollNvidia()
        }
        harness.phase = 1
      } else if (!store.nvidiaGuardPending && !store.nvidiaBusy && !store.nvidiaPending) {
        requests.reload()
        if (requests.text().trim().split("\n").length < 2) return
        harness.check(!store.nvidiaGpu && !store.gpuLive && store.gpuRows.length === 0, "stale pass published")
        harness.check(store.nvidiaNextMs - store.nvidiaNowMs > 55000, "short interruption guard")
        harness.done()
      }
    }
  }
}
