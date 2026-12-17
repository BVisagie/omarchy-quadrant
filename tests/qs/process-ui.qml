//@ pragma OmarchyLoadPatch
import QtQuick
import QtQuick.Window
import QtQuick.Controls as Controls
import Quickshell
import QtTest
import qs.Ui as Ui
import "components" as Components
import "lib/index.mjs" as Model

ShellRoot {
 Window {
  id: testWindow
  visible: true
  width: 440
  height: 800
  QtObject {
    id: fakePanel
    property int switches: 0
    property bool resetOnSwitch: false
    function focusProcessKeys() { catcher.forceActiveFocus() }
    // The real panel closes on a switch, which resets every process list.
    function switchPanel(direction) { switches += direction; if (resetOnSwitch) roster.reset() }
    function scrollProcessCursor(item) { }
  }
  Ui.PanelKeyCatcher {
    id: catcher
    anchors.fill: parent
    blocked: roster.searchFocused
    property int moves: 0
    property int activations: 0
    property int deletions: 0
    property int closes: 0
    onMoveRequested: function (dx, dy) { moves++; if (dy) roster.moveCursor(dy) }
    onActivateRequested: activations++
    onDeleteRequested: deletions++
    onCloseRequested: closes++
    onTabRequested: function (direction) { fakePanel.switchPanel(direction) }
    onTextKey: function (text) { if (text === "/") roster.focusSearch() }
    Components.ProcessList {
      id: roster
      width: parent.width - 20
      x: 10
      panel: fakePanel
      expandable: true
      expandedReady: true
      valueHeader: "CPU"
    }
  }
  SignalSpy { id: doubleSpy; signalName: "doubleClicked" }
  TestCase {
    name: "ProcessExploration"
    when: testWindow.visible
    windowShown: true
    function cleanupTestCase() {
      console.log("QPROCESSUI " + JSON.stringify({ passed: qtest_results.passCount, failed: qtest_results.failCount }))
    }
    function cleanup() {
      if (qtest_results.failed) console.error("QPROCESSUI failure: " + qtest_results.functionName + " " + qtest_results.dataTag)
    }
    function group(pid, start, name, value) {
      var r = Model.nameAndCollapse([{ pid: pid, start: start, comm: name, value: value }], 1)[0]
      r.sortKey = value
      r.valueText = String(value)
      return r
    }
    function searchField() { return findChild(roster, "processSearch") }
    function init() {
      roster.active = true
      roster.visible = true
      roster.reset()
      roster.errorText = ""
      roster.memberMetric = "cpu"
      roster.memberIndex = null
      roster.rows = [group(1, 1, "first", 1), group(2, 2, "second", 2)]
      roster.expandedRows = Array.from({ length: 400 }, function (_, i) { return group(1000 + i, i, "worker-" + i, i) })
      roster.sortMode = "sticky"
      roster.width = 420
      fakePanel.switches = 0
      fakePanel.resetOnSwitch = false
      catcher.moves = 0; catcher.activations = 0; catcher.deletions = 0; catcher.closes = 0
      catcher.forceActiveFocus()
      wait(20)
    }
    function test_editor_receives_navigation_letters_and_printable_keys() {
      keyClick(Qt.Key_Slash)
      tryCompare(roster, "searchFocused", true)
      verify(catcher.blocked)
      keyClick(Qt.Key_H); keyClick(Qt.Key_J); keyClick(Qt.Key_K); keyClick(Qt.Key_L); keyClick(Qt.Key_X)
      keyClick(Qt.Key_Space); keyClick(Qt.Key_A)
      keyClick(Qt.Key_Return); keyClick(Qt.Key_Enter)
      compare(roster.query, "hjklx a")
      compare(catcher.moves, 0)
      compare(catcher.activations, 0)
      compare(catcher.deletions, 0)
      keyClick(Qt.Key_Escape)
      compare(roster.query, "")
      verify(roster.searchFocused)
      compare(catcher.closes, 0)
      keyClick(Qt.Key_Escape)
      tryCompare(roster, "searchFocused", false)
      keyClick(Qt.Key_J)
      compare(catcher.moves, 1)
      compare(roster.cursorIndex, 0)
      keyClick(Qt.Key_Escape)
      compare(catcher.closes, 1)
    }
    function test_tab_keeps_shell_panel_navigation() {
      roster.focusSearch()
      tryCompare(roster, "searchFocused", true)
      keyClick(Qt.Key_Tab)
      compare(fakePanel.switches, 1)
      verify(!roster.searchFocused)
      roster.focusSearch()
      tryCompare(roster, "searchFocused", true)
      keyClick(Qt.Key_Backtab, Qt.ShiftModifier)
      compare(fakePanel.switches, 0)
      verify(!roster.searchFocused)
    }
    function test_search_finds_hidden_rows_and_cap_is_explicit() {
      roster.expanded = true
      compare(roster.displayRows.length, 256)
      compare(roster.results.matches, 400)
      verify(roster.results.limited)
      roster.query = "worker-0"
      compare(roster.displayRows.length, 1)
      compare(roster.displayRows[0].pid, 1000)
      roster.query = "1399"
      compare(roster.displayRows.length, 1)
      compare(roster.displayRows[0].matchedPids[0], 1399)
      roster.query = "not present"
      compare(roster.displayRows.length, 0)
    }
    function test_cursor_retains_member_identity_and_drops_reused_pid() {
      roster.rows = [group(1, 1, "first", 5), group(2, 2, "second", 4)]
      roster.selectRow(0)
      roster.sortMode = "value"
      roster.rows = [group(2, 2, "second", 8), group(1, 1, "first", 1)]
      tryCompare(roster, "cursorIndex", 1)
      compare(roster.selectedRow.pid, 1)
      roster.rows = [group(1, 99, "first", 10), group(2, 2, "second", 8)]
      verify(!roster.cursorActive)
      compare(roster.cursorIndex, -1)
    }
    function test_pid_selection_does_not_follow_replacement_with_other_survivors() {
      function workers(start) {
        return Model.nameAndCollapse([{ pid: 7, start: start, comm: "workers", value: 1 },
                                      { pid: 8, start: 1, comm: "workers", value: 1 }], 1)
      }
      roster.expanded = true
      roster.expandedRows = workers(1)
      roster.query = "7"
      roster.selectRow(0)
      roster.expandedRows = workers(99)
      verify(!roster.cursorActive)
    }
    function publish(rows) {
      var sample = Model.parseProcessSample({ mode: "expanded", rows: rows })
      roster.memberIndex = Model.processMemberIndex(sample)
      roster.expandedRows = Model.formatProcessGroups(Model.processGroups(sample, roster.memberMetric), roster.memberMetric)
    }
    function workers() {
      return [{ pid: 7, start: 5, comm: "worker", cpu: 1, ioVisible: true, read: 10, write: 0 },
              { pid: 8, start: 6, comm: "worker", cpu: 2, ioVisible: true, read: 0, write: 20 }]
    }
    function test_member_cursor_survives_reorder_but_not_pid_reuse() {
      var rows = workers()
      publish(rows)
      roster.expanded = true
      roster.openMembers(0)
      verify(roster.inspecting)
      compare(roster.selectedRow.pid, 8)
      for (var i = 0; i < 10; i++) {
        rows[0].cpu = i % 2 ? 3 : 1
        publish(rows)
        compare(roster.cursorIndex, i % 2)
        compare(roster.selectedRow.pid, 8)
      }
      rows[1].start++
      publish(rows)
      verify(roster.inspecting && !roster.cursorActive)
      roster.moveCursor(1)
      compare(roster.selectedRow.pid, 7)
      rows.shift()
      publish(rows)
      verify(roster.inspecting && !roster.cursorActive)
      rows[0].start++
      publish(rows)
      verify(!roster.inspecting && !roster.cursorActive)
    }
    function test_member_pid_match_lost_data() {
      return [{ tag: "reuse", reuse: true }, { tag: "exit", reuse: false }]
    }
    function test_member_pid_match_lost(data) {
      var rows = workers()
      publish(rows)
      roster.expanded = true
      roster.query = "7"
      roster.openMembers(0)
      compare(roster.cursorIndex, 1)
      compare(roster.displayRows.length, 2)
      verify(roster.selectedRow.matched)
      compare(findChild(roster, "processSubtotal").text, "3.0% · 2/2 measured")
      if (data.reuse) rows[0].start++
      else rows.shift()
      publish(rows)
      verify(!roster.inspecting && !roster.cursorActive)
      compare(roster.query, "7")
      compare(roster.displayRows.length, data.reuse ? 1 : 0)
    }
    function test_member_coverage_and_errors() {
      roster.memberMetric = "io"
      var rows = workers()
      publish(rows)
      roster.expanded = true
      roster.openMembers(0)
      rows[1].ioVisible = false
      rows[1].read = rows[1].write = null
      publish(rows)
      verify(roster.inspecting)
      compare(roster.displayRows[1].valueText, "Restricted")
      compare(findChild(roster, "processSubtotal").text, "≥ R 10 B/s · ≥ W 0 B/s · 1/2 measured")
      rows[0].ioVisible = false
      rows[0].read = rows[0].write = null
      publish(rows)
      verify(!roster.inspecting, "complete permission loss returns to results")
      compare(roster.displayRows[0].valueText, "Restricted")
      publish(workers())
      roster.openMembers(0)
      roster.errorText = "Process sample exceeds the 1 MiB limit"
      verify(!roster.inspecting && !roster.cursorActive)
      roster.errorText = ""
      roster.openMembers(0)
      verify(roster.inspecting)
      roster.memberIndex = null
      verify(!roster.inspecting)
      publish(rows)
      roster.openMembers(0)
      publish([])
      verify(!roster.inspecting && !roster.cursorActive)
    }
    function test_member_group_moves_beyond_cap_and_back() {
      var rows = Array.from({ length: 400 }, function (_, i) {
        return { pid: 1000 + i, start: i, comm: "job-" + i, cpu: 1 }
      })
      rows[399].cpu = 2
      publish(rows)
      roster.expanded = true
      roster.openMembers(0)
      rows[399].cpu = 0
      publish(rows)
      verify(roster.inspecting)
      compare(roster.selectedRow.pid, 1399)
      compare(roster.selectedRow.value, 0)
      rows[399].cpu = 3
      publish(rows)
      roster.leaveMembers()
      compare(roster.selectedRow.pid, 1399)
      compare(roster.selectedRow.value, 3)
      rows[399].cpu = 0
      publish(rows)
      roster.query = "1399"
      roster.openMembers(0)
      verify(roster.inspecting && roster.selectedRow.matched)
    }
    function test_member_pointer_scroll_back_and_narrow_virtualization() {
      roster.width = 300
      roster.sortMode = "name"
      var rows = Array.from({ length: 400 }, function (_, i) {
        return { pid: 1000 + i, start: i, comm: "job-" + (1000 + i), cpu: 1 }
      })
      for (var i = 0; i < 600; i++) rows.push({ pid: 2000 + i, start: i, comm: "job-1102", cpu: 0 })
      publish(rows)
      roster.expanded = true
      roster.query = "job"
      wait(30)
      var list = findChild(roster, "processRows")
      list.positionViewAtIndex(100, ListView.Beginning)
      list.contentY += 13
      var y = list.contentY
      wait(30)
      var row = list.itemAtIndex(102)
      verify(row.disclosure)
      mouseClick(row)
      tryCompare(roster, "inspecting", true)
      tryCompare(list, "count", 601)
      wait(30)
      compare(list.contentY, list.originY)
      verify(searchField() === null)
      verify(list.contentItem.children.length < 25)
      mouseWheel(list, 90, 90, 0, -120)
      tryVerify(function () { return list.contentY > list.originY })
      tryCompare(list, "moving", false)
      var memberY = list.contentY
      publish(rows)
      publish(rows)
      wait(30)
      fuzzyCompare(list.contentY, memberY, 0.5)
      verify(list.contentItem.children.length < 25)
      mouseClick(findChild(roster, "processBack"))
      tryCompare(roster, "inspecting", false)
      wait(30)
      compare(roster.selectedRow.comm, "job-1102")
      compare(roster.query, "job")
      compare(roster.sortMode, "name")
      fuzzyCompare(list.contentY, y, 0.5)
      roster.openMembers(102)
      mouseClick(findChild(roster, "processExpand"))
      verify(!roster.expanded && !roster.inspecting)
    }
    function test_sorting_in_both_modes() {
      roster.cycleSort()
      compare(roster.displayRows[0].pid, 2)
      roster.cycleSort()
      compare(roster.displayRows[0].pid, 1)
      roster.cycleSort()
      compare(roster.sortMode, "sticky")
      roster.expanded = true
      compare(roster.effectiveSort, "value")
      roster.cycleSort()
      compare(roster.effectiveSort, "name")
      roster.cycleSort()
      compare(roster.effectiveSort, "value")
    }
    function test_virtualized_rows_and_cursor_scroll_narrow() {
      roster.width = 300
      roster.expanded = true
      wait(30)
      var list = findChild(roster, "processRows")
      compare(list.count, 256)
      verify(list.contentItem.children.length < 25, "only visible delegates should be created")
      for (var i = 0; i < 80; i++) roster.moveCursor(1)
      wait(30)
      verify(list.contentY > 0)
      var y = roster.cursorY() - list.y
      verify(y >= 0 && y + roster.rowHeight <= list.height + 1, "cursor stays in the viewport")
      verify(list.contentItem.children.length < 25)
      roster.query = "worker-399"
      verify(!roster.cursorActive, "filtering out the target clears selection")
    }
    function test_retained_target_scrolls_after_clearing_filter() {
      roster.expanded = true
      roster.query = "worker-300"
      wait(20)
      roster.selectRow(0)
      compare(roster.selectedRow.pid, 1300)
      roster.query = ""
      wait(30)
      compare(roster.cursorIndex, 99)
      var list = findChild(roster, "processRows")
      verify(list.contentY > 0)
      var y = roster.cursorY() - list.y
      verify(y >= 0 && y + roster.rowHeight <= list.height + 1)
    }
    function test_scroll_survives_samples_data() {
      return [{ tag: "no cursor", cursor: -1 }, { tag: "visible cursor", cursor: 103 },
              { tag: "offscreen cursor", cursor: 20 }]
    }
    function test_scroll_survives_samples(data) {
      roster.expanded = true
      wait(20)
      var list = findChild(roster, "processRows")
      if (data.cursor >= 0) roster.selectRow(data.cursor)
      list.positionViewAtIndex(100, ListView.Beginning)
      list.contentY += 17
      var y = list.contentY
      for (var sample = 0; sample < 3; sample++) {
        for (var update = 0; update < 2; update++)
          roster.expandedRows = roster.expandedRows.map(function (r) { return Object.assign({}, r) })
        wait(20)
        fuzzyCompare(list.contentY, y, 0.5, "a sample must preserve the wheel/scrollbar position")
        compare(roster.cursorIndex, data.cursor)
      }
    }
    function test_scroll_anchor_survives_value_reordering() {
      roster.expanded = true
      wait(20)
      var list = findChild(roster, "processRows")
      list.positionViewAtIndex(100, ListView.Beginning)
      list.contentY += 9
      var anchor = roster.displayRows[100]
      var oldY = list.contentY
      roster.expandedRows = roster.expandedRows.map(function (r) {
        var copy = Object.assign({}, r)
        if (r.pid === 1399) copy.sortKey = -1 // move an earlier group below the viewport
        return copy
      })
      wait(20)
      compare(roster.displayRows[99].pid, anchor.pid)
      fuzzyCompare(list.contentY, oldY - roster.rowHeight, 0.5, "retain the first visible group and pixel offset")
    }
    function test_scroll_bounds_sample_rank_changes_data() {
      return [{ tag: "nearby rise", viewports: -0.5, follow: true, cursor: -1 },
              { tag: "nearby fall", viewports: 0.5, follow: true, cursor: -1 },
              { tag: "one viewport rise", viewports: -1, follow: false, cursor: -1 },
              { tag: "one viewport fall", viewports: 1, follow: false, cursor: -1 },
              { tag: "distant rise", viewports: -10, follow: false, cursor: -1 },
              { tag: "distant fall", viewports: 10, follow: false, cursor: -1 },
              { tag: "distant selected anchor", viewports: -10, follow: false, cursor: 100 },
              { tag: "distant with offscreen cursor", viewports: 10, follow: false, cursor: 20 }]
    }
    function test_scroll_bounds_sample_rank_changes(data) {
      roster.expanded = true
      wait(20)
      var list = findChild(roster, "processRows")
      if (data.cursor >= 0) roster.selectRow(data.cursor)
      var selectedPid = roster.selectedRow ? roster.selectedRow.pid : -1
      list.positionViewAtIndex(100, ListView.Beginning)
      list.contentY += 9
      var oldY = list.contentY
      var anchor = roster.displayRows[100]
      var shift = Math.round(data.viewports * list.height / roster.rowHeight)
      var rank = 100 + shift
      var value = roster.displayRows[rank].sortKey + (shift < 0 ? 0.5 : -0.5)
      roster.expandedRows = roster.expandedRows.map(function (r) {
        var copy = Object.assign({}, r)
        if (r.pid === anchor.pid) copy.sortKey = value
        return copy
      })
      wait(20)
      compare(roster.displayRows[rank].pid, anchor.pid)
      fuzzyCompare(list.contentY, oldY + (data.follow ? shift * roster.rowHeight : 0), 0.5,
                   "follow nearby rank changes but hold position for jumps of a viewport or more")
      if (data.cursor >= 0) {
        compare(roster.selectedRow.pid, selectedPid, "sampling retains the selected identity")
        compare(roster.displayRows[roster.cursorIndex].pid, selectedPid)
        roster.moveCursor(1)
        wait(20)
        var y = roster.cursorY() - list.y
        verify(y >= 0 && y + roster.rowHeight <= list.height + 1, "explicit navigation still reveals the cursor")
      } else verify(!roster.cursorActive)
    }
    function test_keyboard_enters_filtered_results_data() {
      return [{ tag: "Down", key: Qt.Key_Down }, { tag: "Return", key: Qt.Key_Return },
              { tag: "Enter", key: Qt.Key_Enter }]
    }
    function test_keyboard_enters_filtered_results(data) {
      keyClick(Qt.Key_Slash)
      tryCompare(roster, "searchFocused", true)
      keyClick(Qt.Key_3); keyClick(Qt.Key_9); keyClick(Qt.Key_9)
      compare(roster.displayRows.length, 1)
      keyClick(data.key)
      verify(!roster.searchFocused, "handoff leaves the editor")
      compare(roster.query, "399")
      compare(roster.cursorIndex, 0)
      compare(roster.selectedRow.pid, 1399)
      compare(catcher.activations, 0)
      keyClick(Qt.Key_J)
      compare(roster.cursorIndex, 0) // navigate only the filtered result
      keyClick(Qt.Key_Slash)
      tryCompare(roster, "searchFocused", true)
      compare(roster.query, "399")
      keyClick(Qt.Key_Escape)
      compare(roster.query, "")
      verify(roster.searchFocused)
    }
    function test_pointer_controls_clear_and_show_less() {
      // Activate Show all with the pointer, type, then use its Clear control.
      var button = findChild(roster, "processExpand")
      mouseClick(button)
      tryCompare(roster, "searchFocused", true)
      keyClick(Qt.Key_J)
      compare(roster.query, "j")
      mouseClick(findChild(roster, "processClear"))
      compare(roster.query, "")
      verify(roster.searchFocused)
      mouseClick(button)
      verify(!roster.expanded)
      verify(!roster.searchFocused)
    }
    function test_search_field_exists_only_while_shown() {
      // A text input subscribes to clipboard changes, so none may live hidden.
      tryVerify(function () { return searchField() === null }, 1000, "collapsed list has no field")
      roster.focusSearch()
      tryCompare(roster, "searchFocused", true)
      verify(searchField() !== null)
      keyClick(Qt.Key_Q)
      roster.active = false
      tryVerify(function () { return searchField() === null }, 1000, "inactive tab has no field")
      verify(!roster.searchFocused)
      roster.active = true
      tryVerify(function () { return searchField() !== null })
      compare(searchField().text, "q")
      roster.visible = false
      tryVerify(function () { return searchField() === null }, 1000, "hidden list has no field")
      roster.visible = true
      tryVerify(function () { return searchField() !== null })
      compare(searchField().text, "q")
      roster.expanded = false
      tryVerify(function () { return searchField() === null }, 1000, "Show less removes the field")
    }
    // Qt reads the whole clipboard before maximumLength trims it, so the
    // field accepts no paste: shortcuts, middle-click and the context menu.
    function test_search_field_rejects_paste_data() {
      return [{ tag: "Ctrl+V", key: Qt.Key_V, mods: Qt.ControlModifier },
              { tag: "Shift+Insert", key: Qt.Key_Insert, mods: Qt.ShiftModifier },
              { tag: "Paste key", key: Qt.Key_Paste, mods: Qt.NoModifier }]
    }
    function test_search_field_rejects_paste(data) {
      Quickshell.clipboardText = "pasted-" + "x".repeat(100000)
      roster.focusSearch()
      tryCompare(roster, "searchFocused", true)
      keyClick(Qt.Key_Q)
      keyClick(data.key, data.mods)
      compare(searchField().text, "q")
      compare(roster.query, "q")
      verify(roster.searchFocused)
    }
    // The text input pastes on any middle release it holds the grab for, so
    // the guard takes every press and does the field's pointer editing.
    function test_guard_takes_every_press_data() {
      return [{ tag: "left", button: Qt.LeftButton }, { tag: "middle", button: Qt.MiddleButton },
              { tag: "right", button: Qt.RightButton }]
    }
    function test_guard_takes_every_press(data) {
      roster.focusSearch()
      tryCompare(roster, "searchFocused", true)
      var field = searchField()
      var guard = findChild(field, "processPasteGuard")
      verify(guard !== null, "middle-click guard exists")
      compare(guard.cursorShape, Qt.IBeamCursor, "the guard keeps the text cursor")
      mousePress(field, field.width / 2, field.height / 2, data.button)
      verify(guard.pressed, "the guard, not the text input, holds the grab")
      mouseRelease(field, field.width / 2, field.height / 2, data.button)
      compare(field.text, "")
      verify(field.activeFocus)
    }
    function test_guard_places_cursor_and_selects() {
      roster.focusSearch()
      tryCompare(roster, "searchFocused", true)
      var field = searchField()
      var guard = findChild(field, "processPasteGuard")
      var y = field.height / 2
      function xAt(n) { for (var x = 0; x < field.width; x++) if (field.positionAt(x, y) === n) return x + 1; return -1 }
      keyClick(Qt.Key_A); keyClick(Qt.Key_B); keyClick(Qt.Key_Space); keyClick(Qt.Key_C)
      field.focus = false
      mouseClick(field, 2, y, Qt.LeftButton)
      verify(field.activeFocus, "a click focuses the field")
      compare(field.cursorPosition, 0, "a click places the cursor")
      mouseClick(field, field.width - 4, y, Qt.LeftButton, Qt.ShiftModifier)
      compare(field.selectedText, "ab c", "shift-click extends the selection")
      mousePress(field, 2, y, Qt.LeftButton)
      mouseMove(field, xAt(2), y, -1, Qt.LeftButton)
      mouseRelease(field, xAt(2), y, Qt.LeftButton)
      compare(field.selectedText, "ab", "dragging selects")
      doubleSpy.target = guard
      doubleSpy.clear()
      wait(500)
      mouseDoubleClickSequence(field, xAt(3), y, Qt.LeftButton)
      compare(doubleSpy.count, 1, "the guard keeps the double-click")
      compare(field.selectedText, "c", "double-click selects a word")
      compare(roster.query, "ab c")
    }
    function test_middle_button_stays_with_guard_data() {
      return [{ tag: "middle first", first: Qt.MiddleButton, second: Qt.LeftButton },
              { tag: "left first", first: Qt.LeftButton, second: Qt.MiddleButton }]
    }
    // A second press must not hand the middle release to the text input,
    // which pastes the primary selection on it.
    function test_middle_button_stays_with_guard(data) {
      roster.focusSearch()
      tryCompare(roster, "searchFocused", true)
      var field = searchField()
      var guard = findChild(field, "processPasteGuard")
      var x = field.width / 2, y = field.height / 2
      mousePress(field, x, y, data.first)
      mousePress(field, x, y, data.second)
      // Releasing any button ends the grab, so check the grabber first.
      verify(guard.pressed, "the guard, not the text input, gets the middle release")
      mouseRelease(field, x, y, Qt.MiddleButton)
      mouseRelease(field, x, y, data.first === Qt.MiddleButton ? data.second : data.first)
      verify(!guard.pressed)
      keyClick(Qt.Key_Q)
      compare(field.text, "q", "the field still takes typing afterwards")
    }
    function test_search_field_has_no_context_menu() {
      // Offscreen never opens the menu, so check that the field has none.
      roster.focusSearch()
      tryCompare(roster, "searchFocused", true)
      compare(searchField().Controls.ContextMenu.menu, null, "no menu offers Paste")
    }
    function test_tab_out_of_search_survives_panel_reset() {
      fakePanel.resetOnSwitch = true
      roster.focusSearch()
      tryCompare(roster, "searchFocused", true)
      keyClick(Qt.Key_Tab)
      compare(fakePanel.switches, 1)
      verify(!roster.expanded)
      verify(!roster.searchFocused)
      tryVerify(function () { return searchField() === null })
      roster.focusSearch()
      tryCompare(roster, "searchFocused", true)
      keyClick(Qt.Key_Backtab, Qt.ShiftModifier)
      compare(fakePanel.switches, 0)
      tryVerify(function () { return searchField() === null })
    }
    function hoverRow(row, x) {
      var px = x === undefined ? 40 : x
      mouseMove(row, px, row.height / 2)
      mouseMove(row, px + 6, row.height / 2)
    }
    function test_pointer_hover_clears_on_exit_and_reorder() {
      var list = findChild(roster, "processRows")
      roster.sortMode = "value"
      roster.rows = [group(1, 1, "first", 5), group(2, 2, "second", 4), group(3, 3, "third", 3)]
      wait(30)
      mouseMove(catcher, 1, 1)
      var row0 = list.itemAtIndex(0), row1 = list.itemAtIndex(1)
      var tip0 = findChild(row0, "processToolTip"), tip1 = findChild(row1, "processToolTip")
      verify(tip0 !== null && tip1 !== null)
      // First entry only primes the pointer; deliberate movement selects the row.
      mouseMove(row0, 40, row0.height / 2)
      verify(!roster.cursorActive)
      mouseMove(row0, 46, row0.height / 2)
      tryCompare(roster, "cursorIndex", 0)
      verify(roster.cursorActive && roster.pointerCursor && row0.hasCursor)
      tryCompare(tip0, "visible", true, 1500)
      // Moving between rows transfers hover without clearing to -1.
      var cleared = false
      var conn = function () { if (!roster.cursorActive) cleared = true }
      roster.cursorActiveChanged.connect(conn)
      hoverRow(row1)
      roster.cursorActiveChanged.disconnect(conn)
      compare(roster.cursorIndex, 1)
      verify(!cleared && roster.pointerCursor)
      tryCompare(tip0, "visible", false)
      tryCompare(tip1, "visible", true, 1500)
      // Moving into the right scrollbar gutter clears pointer hover.
      mouseMove(list, list.rowWidth + 2, row1.y + row1.height / 2)
      tryCompare(roster, "cursorActive", false)
      compare(roster.cursorIndex, -1)
      verify(!roster.pointerCursor)
      tryCompare(tip1, "visible", false)
      // Moving upward onto the list header (still inside the roster) clears pointer hover.
      hoverRow(row0)
      verify(roster.cursorActive && roster.pointerCursor)
      mouseMove(roster, 40, list.y - 4)
      tryCompare(roster, "cursorActive", false)
      // Reordering while hovered keeps pointer ownership so leaving clears the moved row.
      hoverRow(list.itemAtIndex(0))
      compare(roster.selectedRow.pid, 1)
      roster.rows = [group(3, 3, "third", 9), group(2, 2, "second", 6), group(1, 1, "first", 1)]
      tryCompare(roster, "cursorIndex", 2)
      verify(roster.pointerCursor && roster.selectedRow.pid === 1)
      mouseMove(catcher, 1, list.y + list.height + 20)
      tryCompare(roster, "cursorActive", false)
      compare(roster.cursorIndex, -1)
      verify(!roster.pointerCursor)
      // Shrinking the list beneath a stationary pointer clears a surviving hovered row.
      hoverRow(list.itemAtIndex(2))
      compare(roster.selectedRow.pid, 1)
      roster.rows = [group(3, 3, "third", 9), group(1, 1, "first", 1)]
      tryCompare(list, "count", 2)
      tryCompare(roster, "cursorActive", false)
      // Hiding the list (e.g. opening settings) drops pointer hover too.
      hoverRow(list.itemAtIndex(0))
      verify(roster.cursorActive && roster.pointerCursor)
      roster.visible = false
      verify(!roster.cursorActive && !roster.pointerCursor)
      roster.visible = true
      mouseMove(catcher, 1, 1)
    }
    function test_pointer_hover_clears_after_scroll_and_preserves_keyboard() {
      var list = findChild(roster, "processRows")
      roster.expanded = true
      wait(30)
      list.positionViewAtIndex(80, ListView.Beginning)
      wait(30)
      var row = list.itemAtIndex(82)
      hoverRow(row)
      compare(roster.cursorIndex, 82)
      verify(roster.pointerCursor)
      mouseMove(catcher, 1, 1)
      tryCompare(roster, "cursorActive", false)
      // Handing off from hover to keyboard keeps selection when the pointer leaves.
      hoverRow(row)
      compare(roster.cursorIndex, 82)
      roster.moveCursor(1)
      compare(roster.cursorIndex, 83)
      verify(!roster.pointerCursor)
      mouseMove(catcher, 1, 1)
      wait(20)
      verify(roster.cursorActive && roster.cursorIndex === 83 && !roster.pointerCursor)
      // Entering once (stationary) and leaving or hiding does not drop keyboard selection.
      mouseMove(row, 40, row.height / 2)
      mouseMove(list, list.rowWidth + 2, 10)
      mouseMove(catcher, 1, 1)
      roster.visible = false
      wait(10)
      verify(roster.cursorActive && roster.cursorIndex === 83)
      roster.visible = true
    }
  }
}
}
