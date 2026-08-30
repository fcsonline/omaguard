import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui
import "Model.js" as Model

// Bar widget + panel for USBGuard. The bar button is a shield that turns
// urgent and grows a count while devices are sitting blocked; the panel lists
// every device the daemon knows about, blocked ones first, with allow / block
// / reject on each row.
//
// Left click on an action applies it to this session only. Right click writes
// a permanent rule, so a device you trust survives a reboot and one you don't
// stays out for good.
Panel {
  id: root
  moduleName: "io.github.fcsonline.omaguard"
  ipcTarget: "io.github.fcsonline.omaguard"
  manageIpc: false

  property int deviceIndex: 0
  property bool cursorActive: false

  readonly property color foreground: bar ? bar.foreground : Color.foreground
  readonly property color urgent: bar ? bar.urgent : Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  readonly property var devices: guard.devices
  readonly property int pendingCount: guard.pendingCount
  readonly property bool attention: pendingCount > 0

  readonly property string statusLine: guard.healthy
    ? Model.statusSummary(devices)
    : Model.failureHeadline(guard.failureKind)

  readonly property string barTooltip: {
    if (!guard.probed) return "OmaGuard"
    if (!guard.healthy) return "OmaGuard — " + Model.failureHeadline(guard.failureKind)
    if (pendingCount === 1) return "OmaGuard — 1 device blocked"
    if (pendingCount > 1) return "OmaGuard — " + pendingCount + " devices blocked"
    return "OmaGuard — " + Model.statusSummary(devices)
  }

  function selectedDevice() {
    if (devices.length === 0) return null
    return devices[Math.max(0, Math.min(deviceIndex, devices.length - 1))]
  }

  function ensureCursor() {
    if (devices.length === 0) {
      deviceIndex = 0
      return
    }
    if (deviceIndex < 0) deviceIndex = 0
    if (deviceIndex >= devices.length) deviceIndex = devices.length - 1
  }

  function moveCursor(dx, dy) {
    cursorActive = true
    ensureCursor()
    if (dy === 0 || devices.length === 0) return

    deviceIndex = Math.max(0, Math.min(devices.length - 1, deviceIndex + dy))
    scrollCursorIntoView()
  }

  function setDeviceCursor(index) {
    cursorActive = true
    deviceIndex = index
  }

  function applyAction(device, verb, permanent) {
    if (!device) return
    if (verb === "allow") guard.allow(device, permanent)
    else if (verb === "block") guard.block(device, permanent)
    else if (verb === "reject") guard.reject(device, permanent)
  }

  function activateCursor() {
    ensureCursor()
    guard.toggle(selectedDevice(), false)
  }

  function scrollItemIntoView(item) {
    if (!panelFlick || !item) return
    Qt.callLater(function() {
      if (!item) return
      var margin = Style.space(6)
      var point = item.mapToItem(panelFlick.contentItem, 0, 0)
      var top = point.y
      var bottom = top + item.height
      var viewTop = panelFlick.contentY
      var viewBottom = viewTop + panelFlick.height
      var maxY = Math.max(0, panelFlick.contentHeight - panelFlick.height)
      if (top < viewTop + margin) panelFlick.contentY = Math.max(0, top - margin)
      else if (bottom > viewBottom - margin) panelFlick.contentY = Math.min(maxY, bottom + margin - panelFlick.height)
    })
  }

  function scrollCursorIntoView() {
    if (deviceColumn && deviceIndex >= 0 && deviceIndex < deviceColumn.children.length)
      scrollItemIntoView(deviceColumn.children[deviceIndex])
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onOpenedChanged: if (opened) {
    cursorActive = false
    deviceIndex = 0
    if (panelFlick) panelFlick.contentY = 0
    guard.refresh()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  onDevicesChanged: ensureCursor()

  Service {
    id: guard
    settings: root.settings

    // A device that arrives blocked while the panel is already open should
    // land under the cursor, not somewhere down the list.
    onDeviceBlocked: if (root.opened) Qt.callLater(function() {
      root.cursorActive = true
      root.deviceIndex = 0
      if (panelFlick) panelFlick.contentY = 0
    })
  }

  IpcHandler {
    target: root.ipcTarget

    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { guard.refresh(); return "ok" }
    function status(): string { return guard.statusJson() }
    function allow(id: string): string { guard.allowById(id, false); return "ok" }
    function block(id: string): string { guard.blockById(id, false); return "ok" }
    function reject(id: string): string { guard.rejectById(id, false); return "ok" }
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    // The count only rides along on a horizontal bar; a vertical bar gets the
    // shield alone and says the rest in the tooltip.
    text: root.attention && !(root.bar && root.bar.vertical)
      ? "󰒃 " + root.pendingCount
      : "󰒃"
    active: root.attention
    tooltipText: root.barTooltip
    dimmed: guard.probed && !guard.healthy
    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) guard.refresh()
      else root.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(440))
    contentHeight: panel.fittedContentHeight(column.implicitHeight, Style.space(560))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent

      onMoveRequested: function(dx, dy) {
        if (!root.cursorActive) { root.cursorActive = true; return }
        root.moveCursor(dx, dy)
      }
      onActivateRequested: if (root.cursorActive) root.activateCursor()
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      // `x` is the panel kit's delete key everywhere else, and rejecting a
      // device is this panel's destructive action.
      onDeleteRequested: if (root.cursorActive) root.applyAction(root.selectedDevice(), "reject", false)
      onTextKey: function(t) {
        if (t === "r" || t === "R") guard.refresh()
        else if (t === "e" || t === "E") guard.editRules()
        else if (!root.cursorActive) return
        else if (t === "a") root.applyAction(root.selectedDevice(), "allow", false)
        else if (t === "A") root.applyAction(root.selectedDevice(), "allow", true)
        else if (t === "b") root.applyAction(root.selectedDevice(), "block", false)
        else if (t === "B") root.applyAction(root.selectedDevice(), "block", true)
      }

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: column
          width: panelFlick.width
          spacing: Style.space(12)

          PanelHero {
            width: parent.width
            title: "OmaGuard"
            meta: root.statusLine
            detail: root.attention ? String(root.pendingCount) : ""
            foreground: root.foreground
            fontFamily: root.fontFamily
            iconComponent: Component {
              Text {
                textFormat: Text.PlainText
                text: "󰒃"
                color: root.attention ? root.urgent : root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.display
              }
            }
          }

          Text {
            textFormat: Text.PlainText
            visible: guard.actionStatus !== ""
            width: parent.width
            text: guard.actionStatus
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          // Everything below here needs a reachable daemon; when there isn't
          // one, the panel becomes the fix-it screen instead.
          Column {
            visible: guard.probed && !guard.healthy
            width: parent.width
            spacing: Style.spacing.rowGap

            Text {
              textFormat: Text.PlainText
              width: parent.width
              text: Model.failureHint(guard.failureKind, guard.user)
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              wrapMode: Text.WordWrap
            }

            Text {
              textFormat: Text.PlainText
              visible: guard.failureDetail !== ""
              width: parent.width
              text: guard.failureDetail
              color: root.urgent
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }

            Row {
              spacing: Style.spacing.controlGap

              Button {
                text: "Run setup"
                iconText: "󰏖"
                bordered: true
                foreground: root.foreground
                fontFamily: root.fontFamily
                fontSize: Style.font.bodySmall
                tooltipText: "Open a terminal and run this plugin's setup.sh"
                onClicked: guard.runSetup()
              }

              Button {
                text: "Retry"
                iconText: "󰑓"
                bordered: true
                foreground: root.foreground
                fontFamily: root.fontFamily
                fontSize: Style.font.bodySmall
                onClicked: guard.refresh()
              }
            }
          }

          PanelSeparator {
            visible: guard.healthy
            foreground: root.foreground
          }

          Column {
            visible: guard.healthy
            width: parent.width
            spacing: Style.space(10)

            PanelSectionHeader {
              text: "DEVICES"
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Text {
              textFormat: Text.PlainText
              visible: root.devices.length === 0
              width: parent.width
              text: "No USB devices reported."
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              horizontalAlignment: Text.AlignHCenter
            }

            Column {
              id: deviceColumn
              visible: root.devices.length > 0
              width: parent.width
              spacing: Style.space(6)

              Repeater {
                model: root.devices
                DeviceRow {
                  required property var modelData
                  required property int index
                  width: deviceColumn.width
                  device: modelData
                  rowIndex: index
                }
              }
            }
          }

          PanelSeparator {
            visible: guard.healthy
            foreground: root.foreground
          }

          Row {
            visible: guard.healthy
            spacing: Style.spacing.controlGap

            Button {
              text: "Refresh"
              iconText: "󰑓"
              foreground: root.foreground
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              iconSpinning: guard.refreshing
              tooltipText: "Re-read the device list (r)"
              onClicked: guard.refresh()
            }

            Button {
              text: "Rules"
              iconText: "󰈙"
              foreground: root.foreground
              fontFamily: root.fontFamily
              fontSize: Style.font.bodySmall
              tooltipText: "Edit " + guard.rulesPath + " with sudoedit (e)"
              onClicked: guard.editRules()
            }
          }

          Text {
            textFormat: Text.PlainText
            visible: guard.healthy && root.devices.length > 0
            width: parent.width
            text: "Left click acts for this session · right click writes a permanent rule"
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }
        }
      }
    }
  }

  // ------------------------------------------------------------- row parts

  component DeviceRow: CursorSurface {
    id: deviceRow

    property var device: null
    property int rowIndex: 0

    readonly property string target: device ? String(device.target) : ""
    readonly property color stateColor: target === "allow"
      ? Color.accent
      : (target === "block" ? root.urgent : root.dim)

    hasCursor: root.cursorActive && root.deviceIndex === rowIndex
    foreground: root.foreground
    implicitHeight: rowContent.implicitHeight + Style.spacing.rowPaddingX

    // Hover moves the panel cursor but never acts: on this panel every change
    // of policy is an explicit click on one of the three chips.
    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.ArrowCursor
      acceptedButtons: Qt.NoButton
      onEntered: root.setDeviceCursor(deviceRow.rowIndex)
    }

    RowLayout {
      id: rowContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(8)

      Rectangle {
        implicitWidth: Style.space(8)
        implicitHeight: Style.space(8)
        radius: width / 2
        color: deviceRow.stateColor
        opacity: deviceRow.target === "allow" ? 0.85 : 1.0
        Layout.alignment: Qt.AlignVCenter

        PanelToolTip {
          visible: dotHover.hovered
          text: Model.targetLabel(deviceRow.target)
          fontFamily: root.fontFamily
        }

        HoverHandler { id: dotHover }
      }

      ColumnLayout {
        Layout.fillWidth: true
        spacing: Style.space(1)

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: Model.displayName(deviceRow.device)
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          font.bold: deviceRow.target !== "allow"
          elide: Text.ElideRight
        }

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: Model.deviceMeta(deviceRow.device)
          color: Model.looksLikeCombo(deviceRow.device) ? root.urgent : root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }

      Row {
        spacing: Style.spacing.xs
        Layout.alignment: Qt.AlignVCenter

        ActionChip {
          device: deviceRow.device
          rowIndex: deviceRow.rowIndex
          verb: "allow"
          iconText: "󰄬"
        }

        ActionChip {
          device: deviceRow.device
          rowIndex: deviceRow.rowIndex
          verb: "block"
          iconText: "󰌾"
        }

        ActionChip {
          device: deviceRow.device
          rowIndex: deviceRow.rowIndex
          verb: "reject"
          iconText: "󰅙"
        }
      }
    }
  }

  component ActionChip: Button {
    id: chip

    property var device: null
    property int rowIndex: 0
    property string verb: "allow"

    readonly property bool destructive: verb === "reject"
    readonly property string verbLabel: verb.charAt(0).toUpperCase() + verb.substring(1)

    selected: chip.device !== null && String(chip.device.target) === chip.verb
    foreground: chip.destructive && chip.hot ? root.urgent : root.foreground
    accent: root.foreground
    fontFamily: root.fontFamily
    iconSize: Style.font.body
    horizontalPadding: Style.spacing.md
    verticalPadding: Style.spacing.xs
    tooltipText: chip.verbLabel + " · right click for a permanent rule"

    onClicked: root.applyAction(chip.device, chip.verb, false)
    onRightClicked: root.applyAction(chip.device, chip.verb, true)
    onHovered: function(on) { if (on) root.setDeviceCursor(chip.rowIndex) }
  }
}
