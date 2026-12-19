import QtQuick
import Quickshell.Io

// One-shot helper runner: Process + StdioCollector + kill watchdog in one
// place. `result(text)` carries the helper's stdout once the stream closes;
// `failed(message)` fires on a non-zero exit (after the text, if any) or a
// timeout. The watchdog sends SIGTERM first so a helper can clean up, then
// SIGKILL one second later if it is wedged. Intentional cancellation emits
// neither a result nor a failure.
Item {
  id: root

  property var command: []
  property string context: ""
  property string activeContext: ""
  property var activeCommand: []
  property int timeoutMs: 6000
  property bool intentionalStop: false
  property bool timedOut: false
  property bool _exited: true
  property bool _streamDone: true
  readonly property bool running: proc.running
  readonly property bool collecting: proc.running || !_exited || !_streamDone

  signal result(string text)
  signal failed(string message)
  signal settled()

  function _maybeSettle() {
    if (_exited && _streamDone) {
      settleTimer.stop()
      settled()
    }
  }

  function run() {
    if (collecting) return false
    intentionalStop = false
    timedOut = false
    _exited = false
    _streamDone = false
    activeContext = context
    activeCommand = command.slice()
    settleTimer.stop()
    killTimer.stop()
    watchdog.restart()
    proc.running = true
    return true
  }

  function stop() {
    watchdog.stop()
    intentionalStop = true
    if (proc.running) { proc.signal(15); killTimer.restart() }
  }

  Process {
    id: proc
    command: root.activeCommand
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (!root.intentionalStop && !root.timedOut) root.result(text)
        root._streamDone = true
        root._maybeSettle()
      }
    }
    onExited: function (exitCode) {
      watchdog.stop()
      killTimer.stop()
      if (exitCode !== 0 && !root.intentionalStop && !root.timedOut) root.failed("exited with code " + exitCode)
      root._exited = true
      if (root._streamDone) root._maybeSettle()
      else settleTimer.restart()
    }
  }

  Timer {
    id: settleTimer
    interval: 200
    repeat: false
    onTriggered: {
      root._streamDone = true
      root._maybeSettle()
    }
  }

  Timer {
    id: watchdog
    interval: root.timeoutMs
    repeat: false
    onTriggered: {
      if (!proc.running) return
      root.timedOut = true
      proc.signal(15)
      killTimer.restart()
      root.failed("timed out")
    }
  }

  Timer {
    id: killTimer
    interval: 1000
    repeat: false
    onTriggered: if (proc.running) proc.signal(9)
  }
}
