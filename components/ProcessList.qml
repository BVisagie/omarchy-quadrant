import QtQuick
import QtQuick.Controls as Controls
import Quickshell
import qs.Commons as Commons
import qs.Ui as Ui
import "../lib/index.mjs" as Model

// Complete groups are searched before the 256-row presentation cap. ListView
// creates only visible delegates; compact lists keep the store's sticky order.
// Desktop identities are indexed once per inventory change. The search field
// exists only while the expanded list shows on the open panel's current tab:
// Qt text inputs may query the clipboard whenever it changes, so none is kept
// hidden. The field also accepts no paste.
Column {
  id: root
  // Keep the tab details scan independent of live process delegates.
  readonly property bool detailsLeaf: true

  property var panel: null
  property var apps: null
  readonly property var appResolver: apps || localApps.item
  property bool active: true
  property var rows: []
  property var expandedRows: []
  property string memberMetric: ""
  property var memberIndex: null
  property var memberView: null
  property var groupViewport: null
  readonly property bool inspecting: memberView !== null
  readonly property bool canInspect: expanded && expandedReady && memberIndex !== null && errorText === "" && !inspecting
  property bool expandable: false
  property bool expandedReady: false
  property bool expanded: false
  property string query: ""
  property string scopeText: ""
  property string title: "Top processes"
  property string valueHeader: ""
  property string emptyText: "No activity"
  property string errorText: ""
  property color foreground: Commons.Color.foreground
  property string fontFamily: Commons.Style.font.family
  property bool showSparkline: true
  property real sparklineMax: 0
  property string sortMode: "sticky"
  property int cursorIndex: -1
  property bool cursorActive: false
  property bool pointerCursor: false
  property var selectedRow: null
  property bool pointerPrimed: false
  property point lastPointer: Qt.point(0, 0)
  property var presentedRows: []
  property var pendingViewport: null
  property string presentedQuery: ""
  property string presentedSort: "sticky"
  property bool presentedExpanded: false
  readonly property bool searchFocused: searchLoader.item !== null && searchLoader.item.activeFocus
  readonly property int rowHeight: Commons.Style.space(42)
  readonly property int displayLimit: 256
  readonly property int visibleRowCount: displayRows.length
  readonly property color dim: Model.dimColor(String(foreground), String(Commons.Color.background))
  readonly property var sourceRows: expanded ? (expandedReady ? expandedRows : []) : rows
  readonly property string effectiveSort: expanded && sortMode === "sticky" ? "value" : sortMode
  readonly property var results: Model.filterProcessGroups(sourceRows, expanded ? query : "", nameForRow, displayLimit, effectiveSort)
  readonly property var displayRows: memberView ? memberView.rows : results.rows

  spacing: Commons.Style.spacing.xxs

  // The list and cursor are shared. Save the group viewport separately so
  // a pending layout or member anchor cannot overwrite it during navigation.
  function openMembers(index) {
    if (!active || !canInspect) return
    var group = results.rows[index]
    var members = Model.processMembers(group, memberIndex, memberMetric)
    if (!members.length) return
    leaveSearch()
    groupViewport = pendingViewport || captureViewport()
    pendingViewport = { y: 0, anchor: null, filterChanged: false, revealCursor: false }
    clearCursor()
    memberView = { group: group, rows: members }
    selectRow(Math.max(0, members.findIndex(function (r) { return r.matched })))
  }
  function leaveMembers() {
    if (!memberView) return
    var group = memberView.group
    clearCursor()
    pendingViewport = groupViewport
    groupViewport = null
    memberView = null
    if (!active || !expanded || errorText !== "") return
    var index = results.rows.findIndex(function (r) { return Model.sameProcessSelection(group, r) })
    if (index >= 0) selectRow(index, false)
  }
  function refreshMembers() {
    if (!memberView) return
    var previous = memberView.group
    var group = results.rows.find(function (r) { return r.groupKey === previous.groupKey })
    // A rank change can push a live group below the presentation cap.
    if (!group && results.limited) {
      var candidate = sourceRows.find(function (r) { return r.groupKey === previous.groupKey })
      if (candidate) group = Model.filterProcessGroups([candidate], query, nameForRow, 1).rows[0]
    }
    if (!Model.sameProcessSelection(previous, group) || (previous.known > 0 && group.known === 0)) {
      leaveMembers()
      return
    }
    var members = Model.processMembers(group, memberIndex, memberMetric)
    if (!members.length) { leaveMembers(); return }
    memberView = { group: group, rows: members }
  }
  onResultsChanged: refreshMembers()
  onMemberIndexChanged: if (!memberIndex) leaveMembers()
  function cycleSort() {
    if (inspecting) return
    sortMode = expanded ? (effectiveSort === "value" ? "name" : "value")
                       : sortMode === "sticky" ? "value" : sortMode === "value" ? "name" : "sticky"
  }
  function focusSearch() {
    if (!expandable) return
    leaveMembers()
    expanded = true
    Qt.callLater(function () { if (searchLoader.item) searchLoader.item.forceActiveFocus(); ensureCursorVisible() })
  }
  function leaveSearch() {
    suspendSearch()
    if (panel && panel.focusProcessKeys) panel.focusProcessKeys()
  }
  function enterResults() {
    if (displayRows.length === 0 || errorText !== "") return
    leaveSearch()
    selectRow(0)
  }
  function suspendSearch() { if (searchLoader.item) searchLoader.item.focus = false }
  function reset() { expanded = false; query = ""; suspendSearch(); clearCursor() }
  function clearCursor() { cursorActive = false; pointerCursor = false; cursorIndex = -1; selectedRow = null }
  function leavePointer() { pointerPrimed = false; if (pointerCursor) clearCursor() }
  function pointerInRows() {
    if (!rootHover.hovered || !list || list.height <= 0 || list.rowWidth <= 0) return false
    var p = rootHover.point.position
    return p.x >= list.x && p.x < list.x + list.rowWidth && p.y >= list.y && p.y < list.y + list.height
  }
  function syncPointerBounds() {
    if (rootHover.hovered && !pointerInRows()) leavePointer()
  }
  function selectRow(index, reveal, fromPointer) {
    if (index < 0 || index >= displayRows.length || errorText !== "") { clearCursor(); return }
    if (panel && panel.currentActions && panel.currentActions.keyboardActive) panel.currentActions.leaveFocus()
    selectedRow = displayRows[index]
    cursorIndex = index
    cursorActive = true
    pointerCursor = fromPointer === true
    if (reveal !== false) ensureCursorVisible()
  }
  function moveCursor(delta) {
    pointerPrimed = false
    if (!displayRows.length || errorText !== "") { clearCursor(); return }
    selectRow(cursorIndex < 0 ? (delta > 0 ? 0 : displayRows.length - 1)
                            : Math.max(0, Math.min(displayRows.length - 1, cursorIndex + delta)))
  }
  function reconcileCursor() {
    if (!cursorActive || !selectedRow) return
    for (var i = 0; i < displayRows.length; i++) {
      if (Model.sameProcessSelection(selectedRow, displayRows[i])) { selectRow(i, false, pointerCursor); return }
    }
    clearCursor()
  }
  function cursorY() { return list.y + (cursorIndex < 0 ? 0 : cursorIndex * rowHeight - list.contentY) }
  function ensureCursorVisible() {
    if (pendingViewport) { pendingViewport.revealCursor = true; return }
    if (cursorIndex >= 0) list.positionViewAtIndex(cursorIndex, ListView.Contain)
    if (panel && panel.scrollProcessCursor) panel.scrollProcessCursor(root)
  }
  function captureViewport() {
    var y = list ? Math.max(0, list.contentY - list.originY) : 0
    var index = Math.floor(y / rowHeight)
    return { anchor: presentedRows[index] || null, offset: y - index * rowHeight,
             y: y, filterChanged: false, revealCursor: false }
  }
  function updatePresentedRows() {
    pointerPrimed = false
    // Keep the old model until its visible anchor has been captured. Multiple
    // updates before layout share that snapshot rather than capturing a reset.
    if (!pendingViewport) pendingViewport = captureViewport()
    var changed = presentedQuery !== query || presentedSort !== effectiveSort || presentedExpanded !== expanded
    pendingViewport.filterChanged = pendingViewport.filterChanged || changed
    presentedQuery = query
    presentedSort = effectiveSort
    presentedExpanded = expanded
    reconcileCursor()
    presentedRows = displayRows
    Qt.callLater(restoreViewport)
  }
  function restoreViewport() {
    var viewport = pendingViewport
    if (!viewport || !list) return
    list.forceLayout()
    var y = viewport.y
    if (viewport.filterChanged && !cursorActive) y = 0
    else if (viewport.anchor) {
      for (var i = 0; i < presentedRows.length; i++) {
        if (Model.sameProcessRow(viewport.anchor, presentedRows[i])) {
          var anchorY = i * rowHeight + viewport.offset
          // Follow nearby changes without chasing volatile ranks across screens.
          if (Math.abs(anchorY - viewport.y) < list.height) y = anchorY
          break
        }
      }
    }
    list.contentY = list.originY + Math.max(0, Math.min(y, list.contentHeight - list.height))
    pendingViewport = null
    // A sample reconciles identity without moving the cursor or the viewport
    // to it. Only an explicit navigation/filter action requests a reveal.
    if (viewport.revealCursor || viewport.filterChanged) ensureCursorVisible()
  }
  onDisplayRowsChanged: updatePresentedRows()
  function pointerMoved(item, mouse) {
    var point = item.mapToItem(root, mouse.x, mouse.y)
    var moved = pointerPrimed && (Math.abs(point.x - lastPointer.x) > 1 || Math.abs(point.y - lastPointer.y) > 1)
    if (!pointerPrimed || moved) lastPointer = point
    pointerPrimed = true
    return moved
  }
  onErrorTextChanged: if (errorText !== "") { leaveMembers(); clearCursor() }
  onActiveChanged: if (!active) { pointerPrimed = false; leaveMembers(); suspendSearch(); clearCursor() }
  onVisibleChanged: if (!visible) leavePointer()
  onExpandedChanged: if (!expanded) { leaveMembers(); query = ""; leaveSearch() }

  // Track hover on the Column rather than ListView (Flickable reparents child
  // handlers onto contentItem, where coordinates scroll with contentY). Row
  // transitions stay steady, reordered/pooled delegates cannot strand a
  // tooltip, and keyboard-owned cursors stay intact.
  HoverHandler {
    id: rootHover
    onHoveredChanged: if (!hovered) root.leavePointer()
    onPointChanged: root.syncPointerBounds()
  }

  // The real Store shares its resolver across tabs and monitors. Standalone
  // views retain a lazy local fallback without a shell capability.
  Loader {
    id: localApps
    active: !root.apps && root.active
    sourceComponent: ProcessApps { active: root.active }
  }
  function entryForRow(row) { return appResolver ? appResolver.entryForRow(row) : null }
  function nameForRow(row) { return appResolver ? appResolver.nameForRow(row) : "" }
  function iconForRow(row) { return appResolver ? appResolver.iconForRow(row) : "" }

  Item {
    width: root.width
    implicitHeight: Math.max(headerLabel.implicitHeight, expandButton.implicitHeight)
    Text {
      id: headerLabel
      textFormat: Text.PlainText
      text: root.inspecting ? "Process members" : root.expanded ? "Processes" : root.title
      width: Math.max(0, parent.width - (expandButton.visible ? expandButton.width : 0))
      elide: Text.ElideRight
      color: root.foreground
      font.family: root.fontFamily
      font.pixelSize: Commons.Style.font.body
      font.bold: true
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
    }
    Ui.Button {
      id: expandButton
      objectName: "processExpand"
      visible: root.expandable
      text: root.expanded ? "Show less" : "Show all"
      anchors.right: parent.right
      onClicked: {
        if (root.expanded) root.expanded = false
        else root.focusSearch()
      }
    }
  }

  Row {
    visible: root.inspecting
    width: root.width
    spacing: Commons.Style.space(6)
    Ui.Button {
      id: backButton
      objectName: "processBack"
      text: "‹ Back"
      Accessible.role: Accessible.Button
      Accessible.name: "Back to process groups"
      Accessible.onPressAction: clicked()
      onClicked: root.leaveMembers()
    }
    Column {
      width: Math.max(0, parent.width - backButton.width - parent.spacing)
      Text {
        textFormat: Text.PlainText
        width: parent.width
        text: root.memberView ? root.nameForRow(root.memberView.group) || root.memberView.group.comm : ""
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Commons.Style.font.bodySmall
        font.bold: true
        elide: Text.ElideRight
      }
      Text {
        objectName: "processSubtotal"
        textFormat: Text.PlainText
        width: parent.width
        text: {
          if (!root.memberView) return ""
          var group = root.memberView.group
          var secondary = root.memberMetric === "mem" ? " RSS" : group.secondaryValueText ? " · " + group.secondaryValueText : ""
          return group.valueText + secondary + " · " + group.known + "/" + group.n + " measured"
        }
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Commons.Style.font.caption
        wrapMode: Text.WordWrap
      }
    }
  }

  Row {
    visible: root.expanded && !root.inspecting
    width: root.width
    spacing: Commons.Style.space(6)
    Loader {
      id: searchLoader
      width: parent.width - clearButton.width - parent.spacing
      active: root.active && root.expanded && root.visible && !root.inspecting
      sourceComponent: searchComponent
    }
    Ui.Button {
      id: clearButton
      objectName: "processClear"
      text: "Clear"
      enabled: root.query !== ""
      onClicked: { root.query = ""; if (searchLoader.item) searchLoader.item.forceActiveFocus() }
    }
  }

  Component {
    id: searchComponent
    Ui.TextField {
      objectName: "processSearch"
      text: root.query
      placeholderText: "Name or PID  ·  / to search"
      maximumLength: 128
      foreground: root.foreground
      onTextEdited: root.query = text
      // Qt reads the whole clipboard before maximumLength trims it, so this
      // field takes no paste. Recheck these paths after a Qt upgrade.
      Controls.ContextMenu.menu: null
      Keys.onPressed: function (event) { if (event.matches(StandardKey.Paste)) event.accepted = true }
      // The text input pastes the primary selection on any middle release it
      // holds the grab for. This area takes every press and double-click, so
      // the input never holds a grab; it places the cursor and selects here.
      MouseArea {
        objectName: "processPasteGuard"
        anchors.fill: parent
        acceptedButtons: Qt.AllButtons
        preventStealing: true
        // A MouseArea sets an arrow cursor of its own; keep the field's I-beam.
        cursorShape: Qt.IBeamCursor
        function place(mouse) {
          Qt.inputMethod.commit()
          var at = parent.positionAt(mouse.x, mouse.y)
          if (mouse.modifiers & Qt.ShiftModifier) parent.moveCursorSelection(at)
          else parent.cursorPosition = at
        }
        onPressed: function (mouse) {
          if (mouse.button !== Qt.LeftButton) return
          parent.forceActiveFocus(Qt.MouseFocusReason)
          place(mouse)
        }
        onPositionChanged: function (mouse) {
          if (pressedButtons & Qt.LeftButton)
            parent.moveCursorSelection(parent.positionAt(mouse.x, mouse.y))
        }
        onDoubleClicked: function (mouse) {
          if (mouse.button !== Qt.LeftButton) return
          Qt.inputMethod.commit()
          parent.selectWord()
        }
      }
      Keys.onEscapePressed: function (event) {
        if (root.query !== "") root.query = ""
        else root.leaveSearch()
        event.accepted = true
      }
      // Switching panels resets the list and destroys this field, so it is
      // the last statement.
      Keys.onTabPressed: function (event) {
        event.accepted = true
        root.leaveSearch()
        if (root.panel && root.panel.switchPanel) root.panel.switchPanel(1)
      }
      Keys.onBacktabPressed: function (event) {
        event.accepted = true
        root.leaveSearch()
        if (root.panel && root.panel.switchPanel) root.panel.switchPanel(-1)
      }
      Keys.onDownPressed: function (event) { root.enterResults(); event.accepted = true }
      Keys.onReturnPressed: function (event) { root.enterResults(); event.accepted = true }
      Keys.onEnterPressed: function (event) { root.enterResults(); event.accepted = true }
    }
  }

  Text {
    textFormat: Text.PlainText
    visible: root.scopeText !== ""
    text: root.scopeText
    color: root.dim
    font.family: root.fontFamily
    font.pixelSize: Commons.Style.font.caption
    width: root.width
    wrapMode: Text.WordWrap
  }

  Item {
    visible: root.errorText === "" && root.sourceRows.length > 0
    width: root.width
    implicitHeight: sortLabel.implicitHeight
    Text {
      id: sortLabel
      textFormat: Text.PlainText
      text: root.inspecting ? "Process · PID"
            : root.expanded ? root.results.matches + " matching groups · " + root.displayRows.length + " shown"
            : root.displayRows.length + " groups"
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Commons.Style.font.caption
      anchors.left: parent.left
      width: Math.max(0, parent.width - valueHeaderText.width - Commons.Style.space(8))
      elide: Text.ElideRight
    }
    Text {
      id: valueHeaderText
      textFormat: Text.PlainText
      text: root.inspecting ? (root.memberMetric === "mem" ? "RSS" : root.valueHeader) + " ↓"
            : root.valueHeader + (root.effectiveSort === "sticky" ? " ↕" : root.effectiveSort === "value" ? " ↓" : " A–Z")
      color: headerMouse.containsMouse ? root.foreground : root.dim
      font.family: root.fontFamily
      font.pixelSize: Commons.Style.font.caption
      font.bold: true
      anchors.right: parent.right
    }
    MouseArea {
      id: headerMouse
      enabled: !root.inspecting
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: root.cycleSort()
    }
  }

  Text {
    textFormat: Text.PlainText
    visible: root.errorText !== "" || root.displayRows.length === 0
    text: root.errorText !== "" ? root.errorText : root.expanded && !root.expandedReady ? "Collecting full process roster…"
          : root.expanded && root.query !== "" ? "No matching processes in the eligible roster" : root.emptyText
    color: root.errorText !== "" ? Commons.Color.urgent : root.dim
    font.family: root.fontFamily
    font.pixelSize: Commons.Style.font.bodySmall
    width: root.width
    wrapMode: Text.WordWrap
  }

  ListView {
    id: list
    objectName: "processRows"
    readonly property real rowWidth: Math.max(0, width - Commons.Style.space(8))
    width: root.width
    height: root.errorText !== "" ? 0 : Math.min(contentHeight, root.expanded ? Commons.Style.space(336) : root.displayRows.length * root.rowHeight)
    onXChanged: root.syncPointerBounds()
    onYChanged: root.syncPointerBounds()
    onRowWidthChanged: root.syncPointerBounds()
    onHeightChanged: root.syncPointerBounds()
    model: root.presentedRows
    clip: true
    reuseItems: true
    cacheBuffer: 0
    interactive: root.expanded && contentHeight > height
    boundsBehavior: Flickable.StopAtBounds
    Controls.ScrollBar.vertical: Controls.ScrollBar {
      id: scrollBar
      onHoveredChanged: if (visible && hovered && size < 1) root.leavePointer()
    }

    delegate: Ui.CursorSurface {
      id: delegateRoot
      required property var modelData
      required property int index
      readonly property bool isOther: modelData && modelData.pid === 0
      readonly property bool isMember: modelData && modelData.matched !== undefined
      readonly property bool disclosure: root.canInspect && !!modelData.members
      readonly property var entry: isOther || isMember ? null : root.entryForRow(modelData)
      readonly property string displayName: isOther ? "Other traffic" : entry && entry.name ? String(entry.name) : String(modelData.comm || "")
      readonly property string memberText: {
        var r = modelData
        if (isMember) return "PID " + r.pid + (r.matched ? " · matched" : "")
        if (r.matchedPids && r.matchedPids.length) return "PID " + r.matchedPids.slice(0, 3).join(", ") + (r.matchedPids.length > 3 ? "…" : "") + " matched"
        if (r.n > 1) return r.n + " processes · name group"
        return r.pid > 0 ? "PID " + r.pid : "Unattributed traffic"
      }
      readonly property string coverageText: modelData.known !== undefined && modelData.known < modelData.n
                                             ? " · " + modelData.known + "/" + modelData.n + " measured" : ""
      width: list.rowWidth
      height: root.rowHeight
      hasCursor: root.cursorActive && root.cursorIndex === index
      foreground: root.foreground
      color: hasCursor ? fill : "transparent"
      Accessible.role: disclosure ? Accessible.Button : Accessible.ListItem
      Accessible.name: (disclosure ? "Show members of " : "") + displayName + " · " + memberText + coverageText
                       + " · " + valueText.text + " " + secondary.text
      Accessible.onPressAction: if (disclosure) root.openMembers(index)

      Text {
        id: chevron
        textFormat: Text.PlainText
        text: "›"
        visible: delegateRoot.disclosure
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Commons.Style.font.bodySmall
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
      }

      Image {
        id: appIcon
        objectName: "processIcon_" + delegateRoot.index
        readonly property string primarySource: delegateRoot.isMember ? "" : delegateRoot.isOther ? Quickshell.iconPath("network-transmit-receive", true) : root.iconForRow(delegateRoot.modelData)
        readonly property int iconRevision: root.appResolver ? (root.appResolver.iconRevision || 0) : 0
        property bool loadFailed: false
        property bool retryUncached: false
        onPrimarySourceChanged: { loadFailed = false; retryUncached = false }
        onIconRevisionChanged: if (loadFailed) { retryUncached = true; loadFailed = false }
        cache: !retryUncached
        source: loadFailed ? Quickshell.iconPath("application-x-executable", true) : primarySource
        function showFallback() { if (status === Image.Error) loadFailed = true }
        onStatusChanged: if (status === Image.Error) Qt.callLater(showFallback)
        width: delegateRoot.isMember ? 0 : Commons.Style.space(16)
        height: width
        sourceSize.width: width
        sourceSize.height: height
        anchors.left: parent.left
        anchors.leftMargin: Commons.Style.space(4) + (chevron.visible ? chevron.width : 0)
        anchors.top: parent.top
        anchors.topMargin: Commons.Style.space(5)
        smooth: true
      }
      Text {
        id: nameText
        textFormat: Text.PlainText
        text: delegateRoot.displayName
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Commons.Style.font.bodySmall
        elide: Text.ElideRight
        anchors.left: appIcon.right
        anchors.leftMargin: Commons.Style.space(6)
        anchors.top: appIcon.top
        width: Math.max(0, valueText.x - x - (countBadge.visible ? countBadge.implicitWidth + Commons.Style.space(6) : 0) - Commons.Style.space(6))
      }
      Text {
        id: countBadge
        textFormat: Text.PlainText
        visible: delegateRoot.modelData.n > 1
        text: "×" + (delegateRoot.modelData.n || 1)
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Commons.Style.font.caption
        anchors.left: nameText.right
        anchors.leftMargin: Commons.Style.space(4)
        anchors.baseline: nameText.baseline
      }
      Text {
        id: valueText
        textFormat: Text.PlainText
        text: delegateRoot.modelData.valueText || ""
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Commons.Style.font.bodySmall
        font.features: ({ "tnum": 1 })
        horizontalAlignment: Text.AlignRight
        width: Math.min(implicitWidth, parent.width * 0.48)
        elide: Text.ElideLeft
        anchors.right: parent.right
        anchors.rightMargin: Commons.Style.space(4)
        anchors.top: appIcon.top
      }
      Text {
        id: memberLabel
        textFormat: Text.PlainText
        text: delegateRoot.memberText + delegateRoot.coverageText
        color: delegateRoot.modelData.matched ? Commons.Color.accent : root.dim
        font.bold: !!delegateRoot.modelData.matched
        font.family: root.fontFamily
        font.pixelSize: Commons.Style.font.caption
        elide: Text.ElideRight
        anchors.left: nameText.left
        anchors.top: nameText.bottom
        width: Math.max(0, parent.width - x - secondary.width - (spark.visible ? spark.width + Commons.Style.space(6) : 0) - Commons.Style.space(8))
      }
      Sparkline {
        id: spark
        visible: root.showSparkline && !delegateRoot.isOther && !delegateRoot.isMember
        values: delegateRoot.modelData.history || []
        maxValue: root.sparklineMax
        color: Commons.Color.accent
        width: Commons.Style.space(36)
        height: Commons.Style.space(12)
        anchors.right: secondary.left
        anchors.rightMargin: Commons.Style.space(6)
        anchors.verticalCenter: memberLabel.verticalCenter
      }
      Text {
        id: secondary
        textFormat: Text.PlainText
        text: delegateRoot.modelData.secondaryValueText || ""
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Commons.Style.font.caption
        font.features: ({ "tnum": 1 })
        horizontalAlignment: Text.AlignRight
        width: Math.min(implicitWidth, parent.width * 0.4)
        elide: Text.ElideLeft
        anchors.right: valueText.right
        anchors.top: memberLabel.top
      }
      MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        acceptedButtons: delegateRoot.disclosure ? Qt.LeftButton : Qt.NoButton
        cursorShape: delegateRoot.disclosure ? Qt.PointingHandCursor : Qt.ArrowCursor
        onClicked: root.openMembers(delegateRoot.index)
        // Scrolling/reordering under a stationary pointer must not steal
        // the keyboard's logical target. Select on deliberate movement.
        onPositionChanged: function (mouse) {
          if (!(scrollBar.visible && scrollBar.hovered && scrollBar.size < 1) && root.pointerMoved(delegateRoot, mouse))
            root.selectRow(delegateRoot.index, undefined, true)
        }
      }
      Ui.PanelToolTip {
        objectName: "processToolTip"
        visible: delegateRoot.hasCursor && (!delegateRoot.isMember || nameText.truncated || memberLabel.truncated)
        text: delegateRoot.displayName + " · " + delegateRoot.memberText + delegateRoot.coverageText
              + (delegateRoot.modelData.hint ? " · " + delegateRoot.modelData.hint : "")
        fontFamily: root.fontFamily
      }
    }
  }

  Text {
    textFormat: Text.PlainText
    visible: root.expanded && !root.inspecting && root.results.limited
    text: "Showing the first " + root.displayLimit + " matching groups. Refine the search to see others."
    color: root.dim
    font.family: root.fontFamily
    font.pixelSize: Commons.Style.font.caption
    width: root.width
    wrapMode: Text.WordWrap
  }
}
