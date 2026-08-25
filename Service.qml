import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import "Model.js" as Model

// Talks to usbguard-daemon through the `usbguard` CLI, which speaks the
// daemon's IPC socket as a plain user -- no polkit prompt, no sudo, provided
// the user is listed in IPCAllowedUsers (setup.sh does that). Nothing here
// ever elevates: the one privileged action the plugin offers, editing the rule
// file, is handed to sudoedit in a terminal by the panel.
//
// State comes from two sources that back each other up:
//   - `usbguard watch`, a long-lived stream of device events (instant reaction,
//     restarted with backoff whenever the daemon goes away)
//   - `usbguard list-devices`, polled on an interval and after every event
//     (the authority for what the list shows)
Item {
  id: root

  property var settings: ({})

  readonly property string user: Quickshell.env("USER")
  // Resolved against this file, so a cloned or hand-installed copy still finds
  // its own setup.sh rather than a hardcoded plugin path.
  readonly property string pluginDir: String(Qt.resolvedUrl("."))
    .replace(/^file:\/\//, "")
    .replace(/\/+$/, "")

  property bool installed: true
  property bool probed: false
  property bool reachable: false
  property var devices: []
  property string failureKind: ""
  property string failureDetail: ""
  property string actionStatus: ""
  property bool refreshing: false

  readonly property var deviceCounts: Model.counts(devices)
  readonly property int pendingCount: deviceCounts.blocked + deviceCounts.rejected
  readonly property bool healthy: installed && reachable

  readonly property int refreshIntervalSec: intSetting("refreshIntervalSec", 30, 5, 3600)
  readonly property bool notifyOnBlocked: boolSetting("notifyOnBlocked", true)
  readonly property bool notifyOnDisconnected: boolSetting("notifyOnDisconnected", true)
  readonly property string rulesPath: stringSetting("rulesPath", "/etc/usbguard/rules.conf")

  signal deviceBlocked(var device)

  // Pending `usbguard <verb>-device` invocations. One process runs at a time so
  // a burst of clicks (or a hub's worth of interfaces) applies in order.
  property var _queue: []
  property var _notified: ({})
  property double _watchStartedAt: 0
  property int _watchBackoffMs: 1000

  function setting(name, fallback) {
    var value = settings ? settings[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  function intSetting(name, fallback, min, max) {
    var n = parseInt(String(setting(name, fallback)), 10)
    if (!isFinite(n)) n = fallback
    return Math.max(min, Math.min(max, n))
  }

  function boolSetting(name, fallback) {
    var value = setting(name, fallback)
    if (typeof value === "boolean") return value
    var text = String(value).toLowerCase()
    if (text === "true" || text === "1" || text === "yes" || text === "on") return true
    if (text === "false" || text === "0" || text === "no" || text === "off") return false
    return fallback
  }

  function stringSetting(name, fallback) {
    var value = String(setting(name, fallback) || "").trim()
    return value === "" ? fallback : value
  }

  // ------------------------------------------------------------- reading

  function refresh() {
    if (!probed) {
      if (!probeProcess.running) probeProcess.running = true
      return
    }
    if (!installed || listProcess.running) return

    refreshing = true
    listProcess.running = true
  }

  function applyDevices(raw) {
    devices = Model.parseDevices(raw)
    reachable = true
    failureKind = ""
    failureDetail = ""
  }

  function applyFailure(kind, detail) {
    reachable = false
    failureKind = kind
    failureDetail = Model.sanitize(detail, 160)
    devices = []
  }

  // ------------------------------------------------------------- writing

  function allow(device, permanent) { runAction(device, "allow-device", permanent) }
  function block(device, permanent) { runAction(device, "block-device", permanent) }
  function reject(device, permanent) { runAction(device, "reject-device", permanent) }

  function toggle(device, permanent) {
    if (!device) return
    if (device.target === "allow") block(device, permanent)
    else allow(device, permanent)
  }

  function allowById(id, permanent) { runActionById(id, "allow-device", permanent, "") }
  function blockById(id, permanent) { runActionById(id, "block-device", permanent, "") }
  function rejectById(id, permanent) { runActionById(id, "reject-device", permanent, "") }

  function runAction(device, verb, permanent) {
    if (!device) return
    runActionById(device.id, verb, permanent, Model.displayName(device))
  }

  function runActionById(id, verb, permanent, label) {
    if (!Model.isDeviceId(id)) {
      actionStatus = "Ignored an invalid device id"
      statusTimer.restart()
      return
    }

    var argv = ["usbguard", verb]
    if (permanent) argv.push("-p")
    argv.push(String(id))

    var queue = _queue.slice()
    queue.push({ argv: argv, verb: verb, permanent: permanent === true, label: String(label || "") })
    _queue = queue
    drainQueue()
  }

  function drainQueue() {
    if (actionProcess.running || _queue.length === 0) return

    var next = _queue[0]
    _queue = _queue.slice(1)
    actionProcess.pending = next
    actionProcess.command = next.argv
    actionProcess.running = true
  }

  function describeAction(job, ok, detail) {
    var verbs = { "allow-device": "Allowed", "block-device": "Blocked", "reject-device": "Rejected" }
    var what = job.label !== "" ? job.label : "device " + job.argv[job.argv.length - 1]

    if (!ok) return "Could not " + job.verb.replace("-device", "") + " " + what
      + (detail !== "" ? ": " + detail : "")

    return (verbs[job.verb] || "Updated") + " " + what + (job.permanent ? " permanently" : "")
  }

  // ------------------------------------------------------------- events

  function handleWatchLine(line) {
    var event = Model.parseEvent(line)
    if (!event) return

    if (Model.isBlockedInsert(event)) announceBlocked(event.device)
    else if (Model.isDeviceRemove(event)) announceDisconnected(event.device)
    eventRefresh.restart()
  }

  function announceDisconnected(device) {
    if (!notifyOnDisconnected) return

    var name = device ? Model.safeArg(Model.displayName(device), 64) : "USB device"
    var meta = device ? Model.safeArg(Model.deviceMeta(device), 96) : ""

    Util.execArgv([
      "omarchy-notification-send",
      "-u", "low",
      "-t", "3000",
      "-g", "󰚥",
      "--app-name", "usbguard",
      "USB device disconnected",
      name + (meta !== "-" && meta !== "" ? " — " + meta : "")
    ])
  }

  function announceBlocked(device) {
    if (!device) return

    deviceBlocked(device)
    if (!notifyOnBlocked) return

    // A single insert can produce repeat events (presence plus policy) for the
    // same physical device; one toast per device per minute is plenty.
    var key = String(device.hash || "") + "/" + String(device.id || "")
    var now = Date.now()
    if (_notified[key] && now - _notified[key] < 60000) return

    var seen = {}
    for (var existing in _notified) if (now - _notified[existing] < 300000) seen[existing] = _notified[existing]
    seen[key] = now
    _notified = seen

    var name = Model.safeArg(Model.displayName(device), 64)
    var meta = Model.safeArg(Model.deviceMeta(device), 96)

    // omarchy-notification-send talks to the notification daemon over busctl
    // with typed parameters, so a device that names itself "--hint=..." stays
    // text. That matters here more than anywhere: the string comes from the
    // very device we are refusing to trust.
    Util.execArgv([
      "omarchy-notification-send",
      "-u", "critical",
      "-g", "󰒃",
      "--app-name", "usbguard",
      "USB device blocked",
      name + (meta !== "-" ? " — " + meta : ""),
      "--exec", "omarchy-shell", "fcsonline.usbguard", "open"
    ])
  }

  function startWatch() {
    if (!installed || watchProcess.running) return
    _watchStartedAt = Date.now()
    watchProcess.running = true
  }

  function scheduleWatchRestart() {
    // A watch that survived a while was healthy: reset the backoff so a daemon
    // restart is picked up immediately. One that died on connect climbs to a
    // 30s retry instead of spinning against a stopped daemon.
    var lived = Date.now() - _watchStartedAt
    _watchBackoffMs = lived > 15000 ? 1000 : Math.min(30000, _watchBackoffMs * 2)
    watchRestart.interval = _watchBackoffMs
    watchRestart.restart()
  }

  // ------------------------------------------------------------- helpers

  function editRules() {
    Util.execArgv(["omarchy-launch-floating-terminal-with-presentation", "sudoedit", rulesPath])
  }

  function runSetup() {
    Util.execArgv(["omarchy-launch-floating-terminal-with-presentation", pluginDir + "/setup.sh"])
  }

  function statusJson() {
    return JSON.stringify({
      installed: installed,
      reachable: reachable,
      failure: failureKind,
      allowed: deviceCounts.allowed,
      blocked: deviceCounts.blocked,
      rejected: deviceCounts.rejected,
      devices: devices.length
    })
  }

  Component.onCompleted: probeProcess.running = true

  // `usbguard` missing is a different story from `usbguard` failing, and the
  // panel says something different for each, so establish it once up front.
  Process {
    id: probeProcess
    running: false
    command: ["bash", "-lc", "command -v usbguard >/dev/null 2>&1"]
    onExited: function(exitCode) {
      root.probed = true
      root.installed = exitCode === 0
      if (!root.installed) {
        root.applyFailure("missing", "")
        return
      }
      root.refresh()
      root.startWatch()
    }
  }

  Process {
    id: listProcess
    running: false
    command: ["usbguard", "list-devices"]
    stdout: StdioCollector { id: listOut; waitForEnd: true }
    stderr: StdioCollector { id: listErr; waitForEnd: true }
    onExited: function(exitCode) {
      root.refreshing = false
      var out = String(listOut.text || "")
      var err = String(listErr.text || "")
      if (exitCode === 0) root.applyDevices(out)
      else root.applyFailure(Model.classifyFailure(err, out), err || out)
    }
  }

  Process {
    id: actionProcess
    property var pending: null
    running: false
    command: []
    stdout: StdioCollector { id: actionOut; waitForEnd: true }
    stderr: StdioCollector { id: actionErr; waitForEnd: true }
    onExited: function(exitCode) {
      var job = actionProcess.pending
      actionProcess.pending = null

      if (job) {
        var detail = Model.sanitize(String(actionErr.text || actionOut.text || ""), 120)
        root.actionStatus = root.describeAction(job, exitCode === 0, detail)
        statusTimer.restart()
      }

      root.refresh()
      root.drainQueue()
    }
  }

  // The live feed. usbguard prints one line per device event; every line
  // triggers a (debounced) re-list, and an insert that landed on block also
  // raises a notification.
  Process {
    id: watchProcess
    running: false
    command: ["usbguard", "watch"]
    stdout: SplitParser { onRead: function(data) { root.handleWatchLine(data) } }
    stderr: SplitParser { onRead: function(data) { root.handleWatchLine(data) } }
    onExited: root.scheduleWatchRestart()
  }

  Timer {
    id: watchRestart
    interval: 1000
    repeat: false
    onTriggered: root.startWatch()
  }

  // Events arrive in bursts (one per interface on a composite device); collapse
  // them into a single list-devices call.
  Timer {
    id: eventRefresh
    interval: 300
    repeat: false
    onTriggered: root.refresh()
  }

  Timer {
    id: pollTimer
    interval: root.refreshIntervalSec * 1000
    repeat: true
    running: true
    onTriggered: root.refresh()
  }

  Timer {
    id: statusTimer
    interval: 3200
    repeat: false
    onTriggered: root.actionStatus = ""
  }
}
