import QtQuick
import qs.Commons as Commons
import "../lib/index.mjs" as Model

// One "label ........ value" line with an optional muted note beneath. Values
// use tabular numerals so a column stays aligned while digits change.
Item {
  id: root

  property string label: ""
  property string value: ""
  property string note: ""
  property color foreground: Commons.Color.foreground
  property string fontFamily: Commons.Style.font.family
  property color labelColor: Model.dimColor(String(foreground), String(Commons.Color.background))
  property color valueColor: foreground
  property color noteColor: labelColor
  property bool valueBold: false
  property bool wrapValue: false
  property real labelMaximumRatio: 0.55
  property real textSpacing: Commons.Style.space(8)

  implicitWidth: 200
  implicitHeight: row.height + (noteText.visible ? Commons.Style.space(2) + noteText.implicitHeight : 0)

  Item {
    id: row
    width: root.width
    height: Math.max(labelText.implicitHeight, valueText.implicitHeight)

    Text {
      id: labelText
      textFormat: Text.PlainText
      text: root.label
      color: root.labelColor
      font.family: root.fontFamily
      font.pixelSize: Commons.Style.font.bodySmall
      anchors.left: parent.left
      anchors.top: parent.top
      elide: Text.ElideRight
      width: Math.min(implicitWidth, parent.width * root.labelMaximumRatio)
    }

    Text {
      id: valueText
      textFormat: Text.PlainText
      text: root.value
      color: root.valueColor
      font.family: root.fontFamily
      font.pixelSize: Commons.Style.font.bodySmall
      font.bold: root.valueBold
      font.features: ({ "tnum": 1 })
      anchors.left: labelText.right
      anchors.leftMargin: root.textSpacing
      anchors.right: parent.right
      anchors.top: parent.top
      horizontalAlignment: Text.AlignRight
      wrapMode: root.wrapValue ? Text.Wrap : Text.NoWrap
      elide: root.wrapValue ? Text.ElideNone : Text.ElideLeft
    }
  }

  Text {
    id: noteText
    textFormat: Text.PlainText
    visible: root.note !== ""
    text: root.note
    color: root.noteColor
    font.family: root.fontFamily
    font.pixelSize: Commons.Style.font.caption
    y: row.height + Commons.Style.space(2)
    width: root.width
    wrapMode: Text.Wrap
  }
}
