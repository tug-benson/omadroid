import QtQuick
import Quickshell
import qs.Commons
import qs.Commons as Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "com.github.tug-benson.omadroid"

  readonly property color barForeground: bar ? bar.barForeground : Commons.Color.foreground

  readonly property bool opened: panelLoader.item
    ? panelLoader.item.opened === true
    : false
  readonly property bool popoutSwitchClosing: panelLoader.item
    ? panelLoader.item.popoutSwitchClosing === true
    : false

  function open() {
    if (panelLoader.item) panelLoader.item.open()
  }

  function close() {
    if (panelLoader.item) panelLoader.item.close()
  }

  function toggle() {
    if (panelLoader.item) panelLoader.item.toggle()
  }

  function closeForPopoutSwitch() {
    if (panelLoader.item) panelLoader.item.closeForPopoutSwitch()
  }

  function injectPanel() {
    var t = panelLoader.item
    if (!t) return
    t.bar = root.bar
    t.anchorItem = button
    t.hostWidget = root
    if ("vertical" in t) t.vertical = root.vertical
    if ("fixedEdge" in t) t.fixedEdge = root.fixedEdge
    if ("barSize" in t) t.barSize = root.barSize
    if ("underFullscreen" in t) t.underFullscreen = root.underFullscreen
  }

  implicitWidth: root.vertical ? Math.max(1, root.barSize) : button.implicitWidth
  implicitHeight: root.vertical ? button.implicitHeight : Math.max(1, root.barSize)

  onBarChanged: Qt.callLater(root.injectPanel)
  onSettingsChanged: Qt.callLater(root.injectPanel)
  onVerticalChanged: Qt.callLater(root.injectPanel)
  onFixedEdgeChanged: Qt.callLater(root.injectPanel)
  onBarSizeChanged: Qt.callLater(root.injectPanel)
  onUnderFullscreenChanged: Qt.callLater(root.injectPanel)

  Loader {
    id: panelLoader
    active: true
    source: Qt.resolvedUrl("Panel.qml")
    visible: false
    onLoaded: {
      root.injectPanel()
      Qt.callLater(root.injectPanel)
    }
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    foreground: root.barForeground
    text: "\ue70e"
    tooltipText: "Omadroid — Android phone"
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.LeftButton) root.toggle()
    }
  }
}
