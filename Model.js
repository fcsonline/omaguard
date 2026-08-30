// Parsing and presentation helpers for usbguard's CLI output.
//
// Two shapes come out of usbguard and both are the same grammar:
//
//   list-devices:  "8: block id 046d:c52b serial \"\" name \"USB Receiver\" ..."
//   watch:         "[IPC] DevicePresenceChanged: id=8 event=Insert target=block
//                   device_rule=block id 046d:c52b name \"USB Receiver\" ..."
//
// A rule is a target followed by attribute/value pairs where a value is a bare
// word, a quoted string, or a brace-delimited set (`with-interface { 03:01:01
// 03:00:00 }`). Everything below is written to survive fields being absent,
// reordered, or added by a newer usbguard -- an unknown attribute is skipped
// rather than throwing the whole line away.

var INTERFACE_CLASSES = {
  "00": "Per-interface",
  "01": "Audio",
  "02": "Communications",
  "03": "HID",
  "05": "Physical",
  "06": "Image",
  "07": "Printer",
  "08": "Mass storage",
  "09": "Hub",
  "0a": "CDC data",
  "0b": "Smart card",
  "0d": "Content security",
  "0e": "Video",
  "0f": "Healthcare",
  "10": "Audio/video",
  "11": "Billboard",
  "12": "USB-C bridge",
  "3c": "I3C",
  "dc": "Diagnostic",
  "e0": "Wireless",
  "ef": "Miscellaneous",
  "fe": "Application specific",
  "ff": "Vendor specific"
}

var STRING_ATTRIBUTES = {
  "serial": "serial",
  "name": "name",
  "hash": "hash",
  "parent-hash": "parentHash",
  "via-port": "viaPort",
  "with-connect-type": "connectType"
}

var TARGET_RANK = { "block": 0, "reject": 1, "allow": 2 }

// The keys below are read out of usbguard's output, so a lookup has to be a
// lookup: `INTERFACE_CLASSES["constructor"]` otherwise answers with a function
// off Object.prototype, and that ends up spliced into a device's detail line.
function lookup(table, key) {
  return Object.prototype.hasOwnProperty.call(table, key) ? table[key] : undefined
}

// ---------------------------------------------------------------- tokenizer

// Returns [{ kind: "word"|"string"|"set", value|values }]. Unterminated quotes
// and braces are tolerated: whatever is left becomes the final token.
function tokenize(rule) {
  var text = String(rule || "")
  var tokens = []
  var i = 0

  while (i < text.length) {
    var ch = text.charAt(i)

    if (/\s/.test(ch)) {
      i++
      continue
    }

    if (ch === '"') {
      // usbguard quotes string values and escapes `"` and `\` inside them with
      // a backslash, so the closing quote is the first one NOT preceded by a
      // backslash. Stopping at the first bare quote instead would end the value
      // early and hand the rest of a device-chosen name back to this loop as
      // attribute/value pairs -- which is how a stick called `Ultra Fit"` used
      // to drop its own with-interface list out of the panel.
      var value = ""
      var j = i + 1
      while (j < text.length) {
        var c = text.charAt(j)
        if (c === "\\" && j + 1 < text.length) {
          value += text.charAt(j + 1)
          j += 2
          continue
        }
        if (c === '"') {
          j++
          break
        }
        value += c
        j++
      }
      // An unterminated quote takes the rest of the line, as before.
      tokens.push({ kind: "string", value: value })
      i = j
      continue
    }

    if (ch === "{") {
      var close = text.indexOf("}", i + 1)
      var body = close === -1 ? text.substring(i + 1) : text.substring(i + 1, close)
      tokens.push({ kind: "set", values: splitWords(body) })
      i = close === -1 ? text.length : close + 1
      continue
    }

    var next = i
    while (next < text.length && !/[\s"{}]/.test(text.charAt(next))) next++
    tokens.push({ kind: "word", value: text.substring(i, next) })
    i = next
  }

  return tokens
}

function splitWords(text) {
  var parts = String(text || "").split(/\s+/)
  var words = []
  for (var i = 0; i < parts.length; i++) if (parts[i] !== "") words.push(parts[i])
  return words
}

// ---------------------------------------------------------------- rule model

function emptyDevice() {
  return {
    id: "",
    target: "",
    vendorId: "",
    productId: "",
    serial: "",
    name: "",
    hash: "",
    parentHash: "",
    viaPort: "",
    connectType: "",
    interfaces: [],
    rule: ""
  }
}

// Parse a bare rule ("block id 046d:c52b name \"...\" ..."), without the
// leading "<id>: " that list-devices prefixes.
function parseRule(rule) {
  var text = String(rule || "").trim()
  if (text === "") return null

  var tokens = tokenize(text)
  if (tokens.length === 0 || tokens[0].kind !== "word") return null

  var device = emptyDevice()
  device.rule = text
  device.target = tokens[0].value.toLowerCase()

  for (var i = 1; i < tokens.length; i++) {
    var token = tokens[i]
    if (token.kind !== "word") continue

    var key = token.value.toLowerCase()
    var next = tokens[i + 1]

    if (key === "id" && next) {
      var raw = (next.kind === "word" || next.kind === "string") ? String(next.value) : ""
      var pair = raw.split(":")
      device.vendorId = (pair[0] || "").toLowerCase()
      device.productId = (pair[1] || "").toLowerCase()
      i++
      continue
    }

    if (key === "with-interface" && next) {
      if (next.kind === "set") device.interfaces = next.values.slice()
      else if (next.value !== undefined) device.interfaces = [String(next.value)]
      i++
      continue
    }

    var field = lookup(STRING_ATTRIBUTES, key)
    if (field && next && next.value !== undefined) {
      device[field] = String(next.value)
      i++
    }
  }

  return device
}

// Parse one "<id>: <rule>" line from list-devices.
function parseDeviceLine(line) {
  var match = String(line || "").match(/^\s*(\d+)\s*:\s*(.+)$/)
  if (!match) return null

  var device = parseRule(match[2])
  if (!device) return null

  device.id = match[1]
  return device
}

function parseDevices(raw) {
  var lines = String(raw || "").split("\n")
  var devices = []

  for (var i = 0; i < lines.length; i++) {
    var device = parseDeviceLine(lines[i])
    if (device && lookup(TARGET_RANK, device.target) !== undefined) devices.push(device)
  }

  return sortDevices(devices)
}

// Blocked first, then rejected, then allowed, and newest first inside each
// group: usbguard hands out device ids in insertion order, so the thing that
// was just plugged in sits at the top of the list where the panel puts the
// cursor, and the root hubs settle at the bottom.
function sortDevices(devices) {
  var list = (devices || []).slice()

  list.sort(function(a, b) {
    var rankA = lookup(TARGET_RANK, a.target)
    var rankB = lookup(TARGET_RANK, b.target)
    if (rankA === undefined) rankA = 9
    if (rankB === undefined) rankB = 9
    if (rankA !== rankB) return rankA - rankB
    return (parseInt(b.id, 10) || 0) - (parseInt(a.id, 10) || 0)
  })

  return list
}

function counts(devices) {
  var result = { total: 0, allowed: 0, blocked: 0, rejected: 0 }
  var list = devices || []

  for (var i = 0; i < list.length; i++) {
    result.total++
    if (list[i].target === "allow") result.allowed++
    else if (list[i].target === "block") result.blocked++
    else if (list[i].target === "reject") result.rejected++
  }

  return result
}

// ---------------------------------------------------------------- watch feed

function matchValue(text, pattern) {
  var match = String(text || "").match(pattern)
  return match ? String(match[1]) : ""
}

// Turn one line of `usbguard watch` into { kind, id, event, target, device }.
// Returns null for the connection chatter usbguard prints around events.
function parseEvent(line) {
  var text = String(line || "")
  var kind = ""

  if (text.indexOf("DevicePresenceChanged") !== -1) kind = "presence"
  else if (text.indexOf("DevicePolicyChanged") !== -1) kind = "policy"
  else return null

  var event = {
    kind: kind,
    id: matchValue(text, /\bid=(\d+)/),
    event: matchValue(text, /\bevent=([A-Za-z]+)/),
    target: matchValue(text, /\btarget=([A-Za-z-]+)/).toLowerCase(),
    device: null
  }

  var marker = text.indexOf("device_rule=")
  if (marker !== -1) {
    var rule = text.substring(marker + "device_rule=".length).trim()
    // Some builds quote the rule, and policy events append rule_id= after it.
    rule = rule.replace(/\s+rule_id=-?\d+\s*$/, "").trim()
    if (rule.length >= 2 && rule.charAt(0) === "'" && rule.charAt(rule.length - 1) === "'")
      rule = rule.substring(1, rule.length - 1)
    event.device = parseRule(rule)
    if (event.device) event.device.id = event.id
  }

  if (event.target === "" && event.device) event.target = event.device.target
  return event
}

// A device that just showed up and was not allowed is the one thing worth
// interrupting the user for.
function isBlockedInsert(event) {
  if (!event || event.kind !== "presence") return false
  if (String(event.event || "").toLowerCase() !== "insert") return false
  return event.target === "block" || event.target === "reject"
}

// ---------------------------------------------------------------- presenting

// Device-supplied strings (name, serial) are attacker-controlled: a USB device
// reports whatever iProduct string its firmware likes, control characters
// included, and that string would otherwise land straight in a panel row.
// Everything that reaches a label goes through here first.
function sanitize(text, limit) {
  var clean = String(text === undefined || text === null ? "" : text)
    .replace(/[\x00-\x1f\x7f]/g, " ")
    .replace(/\s+/g, " ")
    .trim()

  var max = limit || 96
  return clean.length > max ? clean.substring(0, max - 1) + "…" : clean
}

// Same sanitizing, plus: never hand a string that could read as an option flag
// to a command line, however carefully that command parses its arguments.
function safeArg(text, limit) {
  var clean = sanitize(text, limit).replace(/^-+/, "").trim()
  return clean === "" ? "-" : clean
}

// omarchy-launch-floating-terminal-with-presentation takes a command LINE, not
// an argv: it joins what it is handed with "$*" and runs the result through
// `bash -c`. Anything variable crossing that boundary has to arrive quoted --
// otherwise a rule file called `my rules.conf` opens two files, and one called
// `rules.conf; id` runs a second command in the terminal where the user is
// about to type their sudo password.
function shellQuote(text) {
  var value = String(text === undefined || text === null ? "" : text)
  return "'" + value.replace(/'/g, "'\\''") + "'"
}

// For the one place a device string lands somewhere that parses markup: the
// body of a desktop notification, which the freedesktop spec says may carry a
// small HTML subset -- <b>, <i>, <a href>, <img src>. The panel avoids this by
// pinning every Text to Text.PlainText; the notification daemon is not ours to
// configure, so the markup is escaped on the way out instead.
function escapeMarkup(text) {
  return String(text === undefined || text === null ? "" : text)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
}

function displayName(device) {
  if (!device) return "Unknown device"
  var name = sanitize(device.name, 64)
  if (name !== "") return name
  var ids = vendorProduct(device)
  return ids !== "" ? ids : "Unknown device"
}

function vendorProduct(device) {
  if (!device || !device.vendorId) return ""
  return device.vendorId + ":" + (device.productId || "????")
}

function interfaceClass(code) {
  var head = String(code || "").split(":")[0].toLowerCase()
  return lookup(INTERFACE_CLASSES, head) || ("Class " + (head || "??"))
}

// "HID · Mass storage" -- the interface classes are what actually decide
// whether a device is a keyboard, a disk, or both, and both at once is the
// interesting case: a stick that also claims HID is the classic BadUSB shape.
function classSummary(device) {
  if (!device || !device.interfaces || device.interfaces.length === 0) return ""

  var names = []
  for (var i = 0; i < device.interfaces.length; i++) {
    var name = interfaceClass(device.interfaces[i])
    if (names.indexOf(name) === -1) names.push(name)
  }

  if (names.length > 3) return names.slice(0, 3).join(" · ") + " +" + (names.length - 3)
  return names.join(" · ")
}

// True when a device claims both human-input and storage interfaces.
function looksLikeCombo(device) {
  if (!device || !device.interfaces) return false
  var hid = false
  var storage = false

  for (var i = 0; i < device.interfaces.length; i++) {
    var head = String(device.interfaces[i]).split(":")[0].toLowerCase()
    if (head === "03") hid = true
    if (head === "08") storage = true
  }

  return hid && storage
}

function deviceMeta(device) {
  var parts = []
  var ids = vendorProduct(device)
  if (ids !== "") parts.push(ids)

  var classes = classSummary(device)
  if (classes !== "") parts.push(classes)

  var port = sanitize(device ? device.viaPort : "", 24)
  if (port !== "") parts.push("port " + port)

  var serial = sanitize(device ? device.serial : "", 24)
  if (serial !== "") parts.push("#" + serial)

  return parts.join("  ·  ")
}

function targetLabel(target) {
  if (target === "allow") return "Allowed"
  if (target === "block") return "Blocked"
  if (target === "reject") return "Rejected"
  return "Unknown"
}

function statusSummary(devices) {
  var c = counts(devices)
  if (c.total === 0) return "No devices reported"

  var parts = [c.allowed + " allowed"]
  if (c.blocked > 0) parts.push(c.blocked + " blocked")
  if (c.rejected > 0) parts.push(c.rejected + " rejected")
  return parts.join(" · ")
}

// Map a failed `usbguard` invocation to something the panel can act on.
function classifyFailure(stderr, stdout) {
  var text = (String(stderr || "") + " " + String(stdout || "")).toLowerCase()

  if (text.indexOf("not permitted") !== -1
    || text.indexOf("permission denied") !== -1
    || text.indexOf("access control") !== -1
    || text.indexOf("not authorized") !== -1
    || text.indexOf("privileges") !== -1) return "denied"

  if (text.indexOf("connect") !== -1
    || text.indexOf("refused") !== -1
    || text.indexOf("no such file") !== -1
    || text.indexOf("not running") !== -1
    || text.indexOf("ipc") !== -1) return "daemon"

  return "error"
}

function failureHeadline(kind) {
  if (kind === "missing") return "USBGuard is not installed"
  if (kind === "daemon") return "usbguard-daemon is not running"
  if (kind === "denied") return "No permission to talk to usbguard-daemon"
  return "usbguard reported an error"
}

function failureHint(kind, user) {
  if (kind === "missing") return "Run setup.sh from this plugin's directory to install and configure USBGuard."
  if (kind === "daemon") return "Start it with: sudo systemctl enable --now usbguard.service"
  if (kind === "denied") return "Add " + (user || "your user") + " to IPCAllowedUsers in /etc/usbguard/usbguard-daemon.conf, then restart the daemon."
  return "Check the daemon with: systemctl status usbguard.service"
}

// Only ever hand digits to `usbguard <verb>-device`: the CLI also accepts a
// whole rule there, so an id arriving over IPC gets validated before use.
function isDeviceId(value) {
  return /^\d+$/.test(String(value || ""))
}
