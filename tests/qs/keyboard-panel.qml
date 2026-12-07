import QtQuick

// Keep the panel's content and bindings in offscreen tests without a layer-shell window.
Item {
  property Item anchorItem: null
  property Item owner: null
  property QtObject bar: null
  property bool open: false
  property Item focusTarget: null
  property real contentWidth: 0
  property real contentHeight: 0
  width: contentWidth
  height: contentHeight
  visible: open
  function fittedContentWidth(natural) { return natural }
  function fittedContentHeight(natural) { return natural }
}
