import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui

Panel {
  id: root
  moduleName: "com.github.tug-benson.omadroid"
  manageIpc: false

  property var anchorItem: null
  property var hostWidget: null
  property bool vertical: false
  property string fixedEdge: "center"
  property int barSize: Style.bar.sizeHorizontal
  property bool underFullscreen: false

  // ── state ────────────────────────────────────────────────────────────────
  property string mode: "usb"            // "usb" | "wifi"
  property string wifiIp: ""
  property int maxSize: 1080
  property string connected: "none"      // "none" | "usb" | "wifi"
  property string statusText: "Not connected"
  property string battery: ""
  property bool busyConnect: false
  readonly property bool canInteract: root.connected !== "none" || root.selectedSerial !== ""
  property string deviceModel: ""
  readonly property real battFrac: Math.max(0, Math.min(1, (parseInt(root.battery) || 0) / 100))
  property string previewSource: ""
  property int previewToken: 0
  readonly property string previewPath: runtimeDir + "/omadroid-preview.png"
  property string selectedSerial: ""     // empty = auto (first device)
  property ListModel devices: ListModel {}
  // Network devices: connected ones plus everything advertised over mDNS.
  property var netDevices: []            // [{serial, endpoint, host, name, connected, secure}]
  property string netJson: ""
  property string netError: ""
  property bool netOpen: false           // device list expanded
  property string busyEndpoint: ""       // endpoint being connected to from the list
  property string freshSerial: ""        // just connected; may not be in the device list yet
  property bool restorePending: false    // re-select the remembered WiFi device once after opening
  property bool configLoaded: false
  property int previewRotation: 0
  property bool previewExpanded: false
  property int deviceW: 1080
  property int deviceH: 2340
  property string sysRam: ""
  property real sysRamU: 0
  property real sysRamT: 0
  property real sysCpuL: 0
  property real sysDiskF: 0
  property real sysDiskT: 0
  property string sysCpu: ""
  property string sysStorage: ""
  property string wifiSsid: ""
  property string wifiRssi: ""
  property bool toggleWifi: false
  property bool toggleBt: false
  property bool toggleData: false
  property bool toggleAirplane: false
  // Wireless debugging pairing guide
  property bool needsPairing: false      // phone answered but rejected our key
  property bool pairOpen: false
  property string pairMethod: ""         // "" | "qr" | "code"
  property string pairState: ""          // "" | "waiting" | "found" | "pairing" | "done" | "timeout"
  property string pairError: ""
  property var pairQrRows: []
  readonly property int pairQrSize: pairQrRows.length
  property var foundConnect: []          // phones with Wireless debugging on: [{name, endpoint}]
  property var foundPairing: []          // phones with a pairing screen open
  property bool hasQrencode: true
  property string mdnsKind: "adb"        // "adb" | "avahi" | "none"
  property int discoverMisses: 0
  property string pairManualEndpoint: ""
  readonly property string pairEndpoint: root.foundPairing.length > 0 ? root.foundPairing[0].endpoint : root.pairManualEndpoint.trim()
  readonly property string iconFont: (root.bar && root.bar.fontFamily) ? root.bar.fontFamily : "CaskaydiaMono Nerd Font"

  function localPath(url) {
    var s = String(url)
    if (s.indexOf("file://") === 0) s = s.substring(7)
    return s
  }
  property string scriptPath: localPath(Qt.resolvedUrl("scripts/omadroid.sh"))
  readonly property string configPath: (Quickshell.env("XDG_CONFIG_HOME") || (Quickshell.env("HOME") + "/.config")) + "/omarchy/omadroid.conf"
  readonly property string runtimeDir: (Quickshell.env("XDG_RUNTIME_DIR") || ((Quickshell.env("HOME") || "/tmp") + "/.cache")) + "/omadroid"

  function open() {
    root.controller.show()
    root.netError = ""
    root.netOpen = false
    root.configLoaded = false
    root.restorePending = true
    root.loadConfig()
    root.refreshDevices()
    root.refreshNet()
    if (root.mode === "wifi" && root.wifiIp && root.connected === "none") root.doConnect()
    root.refreshStatus()
    root.refreshSysinfo()
    root.refreshToggles()
  }

  function close() {
    root.closePair()
    root.controller.hide()
  }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.hostWidget || root, direction)
    return false
  }

  function fg() { return root.barForeground ? root.barForeground : "#ffffff" }
  function glowColor() {
    if (root.connected === "usb") return "#30a46c"
    if (root.connected === "wifi") return "#f5a623"
    return "#e5484d"
  }
  function barColor(frac, lowBad) {
    if (lowBad ? (frac < 0.2) : (frac > 0.9)) return "#e5484d"
    return root.glowColor()
  }

  // Network devices are listed as ip:port, or under their mDNS service name
  // when adb connected to a paired phone on its own.
  function isNetSerial(serial) {
    var s = String(serial || "")
    return s.indexOf(":") >= 0 || /\._tcp$/.test(s)
  }

  function selectedDeviceLabel() {
    if (root.selectedSerial) {
      for (var i = 0; i < root.devices.count; i++) {
        var d = root.devices.get(i)
        if (d.serial === root.selectedSerial)
          return (d.transport === "wifi" ? "WiFi · " : "USB · ") + (d.name || d.serial)
      }
      return root.selectedSerial
    }
    return ""
  }

  function toggleState(k) {
    if (k === "wifi") return root.toggleWifi
    if (k === "bt") return root.toggleBt
    if (k === "data") return root.toggleData
    return root.toggleAirplane
  }

  // ── actions ────────────────────────────────────────────────────────────────
  // Nothing selected for this transport: say so instead of letting the helper
  // fall back to whichever device it finds on the other one.
  function showNoDevice() {
    root.connected = "none"
    root.statusText = root.mode === "usb" ? "No USB device connected" : "No WiFi device connected"
    root.battery = ""
    root.deviceModel = ""
    root.previewSource = ""
  }

  function refreshStatus() {
    if (!root.selectedSerial) { if (!root.busyConnect) root.showNoDevice(); return }
    if (statusProc.running) return
    var args = [root.scriptPath, "status"]
    if (root.selectedSerial) args.push("--serial", root.selectedSerial)
    statusProc.command = args
    statusProc.running = true
  }

  function applyStatus(text, fromConnect) {
    if (!text) return
    root.busyConnect = false
    try {
      var s = JSON.parse(text.trim())
      if (fromConnect !== true && !root.selectedSerial) { root.showNoDevice(); return }
      root.connected = s.connected || "none"
      if (root.connected !== "none") root.needsPairing = false
      else if (fromConnect === true) root.needsPairing = s.needs_pairing === true
      if (fromConnect === true && root.mode === "wifi" && root.connected === "wifi" && s.serial) {
        root.restorePending = false
        root.selectedSerial = s.serial
        root.freshSerial = s.serial
        root.refreshDevices()
        root.refreshNet()
      }
      root.battery = s.battery || ""
      root.deviceW = parseInt(s.w) || 1080
      root.deviceModel = s.model || ""
      root.deviceH = parseInt(s.h) || 2340
      if (root.connected === "usb")
        root.statusText = "Connected (USB)" + (s.model ? " — " + s.model : "")
      else if (root.connected === "wifi")
        root.statusText = "Connected (WiFi" + (s.ip ? " " + s.ip : "") + ")" + (s.model ? " — " + s.model : "")
      else
        root.statusText = s.error ? "Not connected — " + s.error
          : (root.needsPairing ? "Not connected — Phone found but not paired" : "Not connected")
      root.refreshPreview()
    } catch (e) {
      root.statusText = "Status error"
    }
  }

  function doConnect() {
    root.saveConfig()
    // USB needs no connecting: the device is there or it is not.
    if (root.mode === "usb") { root.refreshDevices(); root.refreshStatus(); return }
    if (connectProc.running) return
    root.busyConnect = true
    root.statusText = "Connecting…"
    var args = [root.scriptPath, "connect"]
    if (root.mode === "wifi") {
      args.push("--wifi")
      if (root.wifiIp) args.push("--ip", root.wifiIp)
    }
    connectProc.command = args
    connectProc.running = true
  }

  function doOpen() {
    if (root.connected === "none" && !root.selectedSerial) { root.statusText = "Connect the phone first"; return }
    var args = [root.scriptPath, "open", "--max-size", String(root.maxSize)]
    if (root.selectedSerial) {
      args.push("--serial", root.selectedSerial)
    } else if (root.mode === "wifi") {
      if (!root.wifiIp) { root.statusText = "WiFi IP required"; return }
      args.push("--wifi", "--ip", root.wifiIp)
    }
    Quickshell.execDetached(args)
  }

  function doWake() {
    if (root.connected === "none" && !root.selectedSerial) return
    var args = [root.scriptPath, "wake"]
    if (root.selectedSerial) args.push("--serial", root.selectedSerial)
    Quickshell.execDetached(args)
    wakeTimer.restart()
  }

  function doDisconnect() {
    var args = [root.scriptPath, "disconnect"]
    if (root.selectedSerial) args.push("--serial", root.selectedSerial)
    Quickshell.execDetached(args)
    root.restorePending = false
    root.connected = "none"
    root.statusText = "Not connected"
    root.battery = ""
    root.deviceModel = ""
    root.previewSource = ""
    root.refreshStatus()
  }

  function refreshPreview() {
    if (root.connected === "none" && !root.selectedSerial) { root.previewSource = ""; return }
    if (previewProc.running) return
    var args = [root.scriptPath, "preview", root.previewPath]
    if (root.selectedSerial) args.push("--serial", root.selectedSerial)
    previewProc.command = args
    previewProc.running = true
  }

  function refreshSysinfo() {
    if (root.connected === "none" && !root.selectedSerial) return
    if (sysinfoProc.running) return
    var args = [root.scriptPath, "sysinfo"]
    if (root.selectedSerial) args.push("--serial", root.selectedSerial)
    sysinfoProc.command = args
    sysinfoProc.running = true
  }

  function applySysinfo(text) {
    if (!text) return
    try {
      var s = JSON.parse(text.trim())
      root.sysRamU = parseFloat(s.ram_used) || 0
      root.sysRamT = parseFloat(s.ram_total) || 0
      root.sysCpuL = parseFloat(s.cpu_load) || 0
      root.sysDiskF = parseFloat(s.storage_free) || 0
      root.sysDiskT = parseFloat(s.storage_total) || 0
      root.sysRam = root.sysRamU.toFixed(1) + "/" + root.sysRamT.toFixed(1) + " GB"
      root.sysCpu = Math.round(root.sysCpuL) + "%"
      root.sysStorage = Math.round(root.sysDiskF) + "/" + Math.round(root.sysDiskT) + " GB"
      root.wifiSsid = s.ssid || ""
      root.wifiRssi = s.rssi || ""
    } catch (e) {}
  }

  function refreshToggles() {
    if (root.connected === "none" && !root.selectedSerial) return
    if (togglesProc.running) return
    var args = [root.scriptPath, "toggles"]
    if (root.selectedSerial) args.push("--serial", root.selectedSerial)
    togglesProc.command = args
    togglesProc.running = true
  }

  function applyToggles(text) {
    if (!text) return
    try {
      var s = JSON.parse(text.trim())
      root.toggleWifi = !!s.wifi
      root.toggleBt = !!s.bt
      root.toggleData = !!s.data
      root.toggleAirplane = !!s.airplane
    } catch (e) {}
  }

  function doToggle(name) {
    if (root.connected === "none" && !root.selectedSerial) return
    var args = [root.scriptPath, "toggle", name]
    if (root.selectedSerial) args.push("--serial", root.selectedSerial)
    togglesProc.command = args
    togglesProc.running = true
  }

  function brightness(dir) {
    if (root.connected === "none" && !root.selectedSerial) return
    var args = [root.scriptPath, "brightness", dir]
    if (root.selectedSerial) args.push("--serial", root.selectedSerial)
    Quickshell.execDetached(args)
  }

  function refreshDevices() {
    if (devicesProc.running) return
    devicesProc.running = true
  }

  function parseDevices(text) {
    if (!text) { root.devices.clear(); return }
    try {
      var arr = JSON.parse(text)
      root.devices.clear()
      for (var i = 0; i < arr.length; i++)
        root.devices.append({ serial: arr[i].serial, transport: arr[i].transport, name: arr[i].name || "" })
      var wantWifi = root.mode === "wifi"
      var found = false, first = ""
      for (var j = 0; j < root.devices.count; j++) {
        var d = root.devices.get(j)
        if ((d.transport === "wifi") !== wantWifi) continue
        if (first === "") first = d.serial
        if (d.serial === root.selectedSerial) { found = true; break }
      }
      if (found) {
        if (root.selectedSerial === root.freshSerial) root.freshSerial = ""
      } else if (root.selectedSerial !== "" && root.selectedSerial === root.freshSerial) {
        // Connected a moment ago; this list was read before that. Keep it one round.
        root.freshSerial = ""
      } else if (first !== root.selectedSerial) {
        root.selectDevice(first, false)
      }
    } catch (e) {
      root.devices.clear()
    }
  }

  // fromUser=true (explicit tap on a device chip) also aligns the
  // transport mode with the device, so the two selectors never disagree.
  function selectDevice(serial, fromUser) {
    root.selectedSerial = serial
    if (fromUser === true && serial) {
      var want = root.isNetSerial(serial) ? "wifi" : "usb"
      if (root.mode !== want) {
        root.mode = want
        root.saveConfig()
      }
    }
    root.refreshStatus()
    root.refreshPreview()
    root.refreshToggles()
  }

  function cycleDevice() {
    var list = [], idx = -1
    for (var i = 0; i < root.devices.count; i++) {
      var d = root.devices.get(i)
      if ((d.transport === "wifi") !== (root.mode === "wifi")) continue
      if (d.serial === root.selectedSerial) idx = list.length
      list.push(d.serial)
    }
    if (list.length < 2) return
    root.selectDevice(list[(idx + 1) % list.length], true)
  }

  // ── network device list ─────────────────────────────────────────────────────
  function refreshNet() {
    if (netProc.running) return
    netProc.running = true
  }

  function applyNet(text) {
    if (!text) return
    text = text.trim()
    // Only swap the model when something changed, so rows are not rebuilt
    // under the pointer every few seconds.
    if (text !== root.netJson) {
      try { root.netDevices = JSON.parse(text) } catch (e) { return }
      root.netJson = text
    }
    root.restoreSelection()
  }

  // Once per opening: go back to the WiFi device used last, if it is connected.
  function restoreSelection() {
    if (!root.restorePending || !root.configLoaded || root.netJson === "") return
    root.restorePending = false
    if (root.mode !== "wifi" || !root.wifiIp) return
    var host = root.endpointHost(root.wifiIp)
    for (var i = 0; i < root.netDevices.length; i++) {
      var d = root.netDevices[i]
      if (d.connected && d.serial && d.host === host) {
        if (d.serial !== root.selectedSerial) root.selectDevice(d.serial, false)
        return
      }
    }
  }

  // Tap on a row: a connected device becomes the active one, any other is
  // connected to first.
  function pickNet(d) {
    root.restorePending = false
    root.netError = ""
    if (d.connected && d.serial) {
      root.mode = "wifi"
      root.wifiIp = d.secure ? (d.host || d.endpoint) : d.endpoint
      root.selectDevice(d.serial, false)
      root.saveConfig()
      root.netOpen = false
      return
    }
    root.connectEndpoint(d.endpoint)
  }

  function connectEndpoint(ep) {
    if (netConnectProc.running) return
    root.busyEndpoint = ep
    netConnectProc.command = [root.scriptPath, "connect-net", ep]
    netConnectProc.running = true
  }

  function applyNetConnect(text) {
    root.busyEndpoint = ""
    try {
      var s = JSON.parse(String(text || "").trim())
      if (s.connected === "wifi" && s.serial) {
        root.mode = "wifi"
        if (s.saved_ip) root.wifiIp = s.saved_ip
        root.selectedSerial = s.serial
        root.freshSerial = s.serial
        root.applyStatus(text)
        root.refreshDevices()
        root.refreshNet()
        root.refreshToggles()
        root.refreshSysinfo()
        root.netOpen = false
        return
      }
      root.netError = s.error || "Could not connect"
      if (s.needs_pairing === true) {
        root.needsPairing = true
        if (!root.pairOpen) root.openPair()
      }
    } catch (e) {
      root.netError = "Could not connect"
    }
  }

  // Typed address: with a port it is dialled as given; a bare IP goes through
  // the usual lookup (Wireless debugging port over mDNS, else the classic port).
  function connectAddress(text) {
    var a = String(text || "").trim()
    if (!a) return
    root.restorePending = false
    root.netError = ""
    if (a.indexOf(":") >= 0) { root.connectEndpoint(a); return }
    root.wifiIp = a
    root.doConnect()
  }

  // Text of the button that opens the list: the active device and how many
  // devices are on the network.
  function netButtonText() {
    var n = root.netDevices.length, name = ""
    for (var i = 0; i < n; i++) {
      var d = root.netDevices[i]
      if (d.connected && d.serial !== "" && d.serial === root.selectedSerial) { name = root.netLabel(d); break }
    }
    // Each monitor's panel keeps its own list; until its first answer is in,
    // do not claim there is nothing.
    if (root.netJson === "") return "Looking for devices…"
    return name !== "" ? name : (n === 0 ? "No devices found" : "Choose device")
  }

  function netLabel(d) {
    return String(d.name || d.endpoint).replace(/_/g, " ")
  }

  function netStateText(d) {
    var t = (root.busyEndpoint !== "" && root.busyEndpoint === d.endpoint) ? "connecting…"
      : (d.connected ? "connected" : "tap to connect")
    return d.secure ? t : t + " · unencrypted"
  }

  function loadConfig() {
    if (cfgProc.running) return
    cfgProc.running = true
  }

  function parseConfig(text) {
    if (!text) return
    var lines = text.split("\n")
    for (var i = 0; i < lines.length; i++) {
      var kv = lines[i].split("=")
      if (kv.length < 2) continue
      var k = kv[0].trim(), v = kv[1].trim()
      if (k === "wifi_ip") { root.wifiIp = v }
      else if (k === "max_size") { root.maxSize = parseInt(v) || 1080 }
      else if (k === "mode") { root.mode = (v === "wifi") ? "wifi" : "usb" }
    }
    root.configLoaded = true
    root.restoreSelection()
  }

  function saveConfig() {
    Quickshell.execDetached([root.scriptPath, "config", "set", "wifi_ip", root.wifiIp])
    Quickshell.execDetached([root.scriptPath, "config", "set", "max_size", String(root.maxSize)])
    Quickshell.execDetached([root.scriptPath, "config", "set", "mode", root.mode])
  }

  function setMode(m) {
    root.mode = m
    root.restorePending = false
    root.netOpen = false
    root.netError = ""
    if (m === "wifi") root.refreshNet()
    var wantWifi = (m === "wifi")
    // keep the current selection only if its transport matches the new mode
    var keep = root.selectedSerial && (root.isNetSerial(root.selectedSerial) === wantWifi)
    if (!keep) {
      var chosen = ""
      for (var i = 0; i < root.devices.count; i++) {
        var d = root.devices.get(i)
        if (root.isNetSerial(d.serial) === wantWifi) { chosen = d.serial; break }
      }
      root.selectedSerial = chosen
    }
    root.saveConfig()
    root.refreshStatus()
    root.refreshPreview()
    root.refreshToggles()
  }

  function rotatePreview() {
    root.previewRotation = (root.previewRotation + 90) % 360
  }

  function sendKey(key) {
    if (root.connected === "none" && !root.selectedSerial) return
    var args = [root.scriptPath, "input", key]
    if (root.selectedSerial) args.push("--serial", root.selectedSerial)
    Quickshell.execDetached(args)
  }

  function savePreview() {
    if (root.connected === "none" && !root.selectedSerial) return
    Quickshell.execDetached([root.scriptPath, "save"])
  }

  // ── pairing guide (Android 11+ Wireless debugging) ─────────────────────────
  function openPair() {
    root.pairOpen = true
    root.resetPairAttempt()
    root.discoverMisses = 0
    root.refreshDiscover()
  }

  function closePair() {
    root.pairOpen = false
    root.resetPairAttempt()
  }

  // Drop any attempt in flight. Stopping pair-qr also discards its one-off
  // QR password, so a QR left on screen can never pair later.
  function resetPairAttempt() {
    if (pairQrProc.running) pairQrProc.running = false
    if (pairCodeProc.running) pairCodeProc.running = false
    root.pairMethod = ""
    root.pairState = ""
    root.pairError = ""
    root.pairQrRows = []
  }

  function refreshDiscover() {
    if (discoverProc.running) return
    discoverProc.running = true
  }

  function applyDiscover(text) {
    if (!text) return
    try {
      var s = JSON.parse(text.trim())
      root.mdnsKind = s.mdns || "none"
      root.hasQrencode = s.qrencode === true
      root.foundConnect = s.connect || []
      root.foundPairing = s.pairing || []
      root.discoverMisses = (root.foundConnect.length + root.foundPairing.length) > 0 ? 0 : root.discoverMisses + 1
    } catch (e) {}
  }

  function endpointHost(ep) {
    var i = String(ep || "").lastIndexOf(":")
    return i > 0 ? ep.substring(0, i) : String(ep || "")
  }

  function startPairQr() {
    // A helper still exiting cannot be restarted yet; onExited starts the new one.
    var wasRunning = pairQrProc.running
    root.resetPairAttempt()
    root.pairMethod = "qr"
    root.pairState = "waiting"
    if (wasRunning) pairQrProc.restart = true
    else pairQrProc.running = true
  }

  function startPairCode() {
    root.resetPairAttempt()
    root.pairMethod = "code"
  }

  function submitPairCode(code) {
    code = String(code || "").replace(/\s/g, "")
    if (!/^[0-9]{6}$/.test(code)) { root.pairError = "The pairing code is six digits"; return }
    if (!root.pairEndpoint) { root.pairError = "Open the pairing screen on the phone first"; return }
    if (pairCodeProc.running) return
    root.pairError = ""
    root.pairState = "pairing"
    pairCodeProc.secret = code
    pairCodeProc.command = [root.scriptPath, "pair-code", root.pairEndpoint]
    pairCodeProc.running = true
  }

  function onPairQrLine(line) {
    if (root.pairMethod !== "qr" || !line) return
    try {
      var s = JSON.parse(line)
      if (s.state === "qr") root.pairQrRows = s.rows || []
      else if (s.state === "found") root.pairState = "pairing"
      else if (s.state === "timeout") { root.pairState = "timeout"; root.pairQrRows = [] }
      else if (s.state === "done") root.applyPairResult(s)
    } catch (e) {}
  }

  function applyPairResult(s) {
    if (s.paired === true) {
      root.pairState = "done"
      root.pairError = s.connected === "wifi" ? "" : (s.error || "")
      root.pairQrRows = []
      root.needsPairing = false
      root.mode = "wifi"
      if (s.ip) root.wifiIp = s.ip
      root.selectedSerial = s.serial || ""
      root.freshSerial = root.selectedSerial
      root.refreshDevices()
      root.refreshNet()
      root.refreshStatus()
    } else {
      root.pairState = ""
      root.pairError = s.error || "Pairing failed"
      root.pairQrRows = []
      if (root.pairMethod === "qr") root.pairMethod = ""
    }
  }

  // ── processes (output is read from each process' stdout via StdioCollector) ──
  Process {
    id: discoverProc
    command: [root.scriptPath, "discover"]
    stdout: StdioCollector { onStreamFinished: root.applyDiscover(this.text) }
  }

  // One long-lived helper per QR: it prints the QR, waits for the phone to
  // scan it, pairs, and reports each step as a JSON line.
  Process {
    id: pairQrProc
    property bool restart: false
    command: [root.scriptPath, "pair-qr"]
    stdout: SplitParser { onRead: function(line) { root.onPairQrLine(line) } }
    onExited: {
      if (restart) {
        restart = false
        if (root.pairOpen && root.pairMethod === "qr" && root.pairState === "waiting") running = true
        return
      }
      // Safety net: the helper died without reporting a result. Deferred so
      // a last line still in the pipe is handled first.
      Qt.callLater(function() {
        if (pairQrProc.running || root.pairMethod !== "qr") return
        if (root.pairState === "waiting" || root.pairState === "pairing")
          root.applyPairResult({ paired: false, error: "Pairing stopped unexpectedly" })
      })
    }
  }

  // The six-digit code goes over stdin, never argv.
  Process {
    id: pairCodeProc
    property string secret: ""
    stdinEnabled: true
    onStarted: {
      write(secret + "\n")
      secret = ""
    }
    stdout: StdioCollector {
      onStreamFinished: {
        if (root.pairMethod !== "code") return
        if (!this.text) {
          // The helper exited without a result; do not stay on "Pairing…".
          if (root.pairState === "pairing") { root.pairState = ""; root.pairError = "Pairing failed" }
          return
        }
        try { root.applyPairResult(JSON.parse(this.text.trim())) }
        catch (e) { root.pairState = ""; root.pairError = "Pairing failed" }
      }
    }
  }

  Timer {
    id: discoverTimer
    interval: 2000
    repeat: true
    running: root.opened && root.pairOpen && root.pairState !== "done"
    onTriggered: root.refreshDiscover()
  }

  Process {
    id: statusProc
    stdout: StdioCollector { onStreamFinished: root.applyStatus(this.text) }
  }

  Process {
    id: connectProc
    stdout: StdioCollector { onStreamFinished: root.applyStatus(this.text, true) }
    // Safety net: a failing helper may exit without usable stdout.
    onExited: root.busyConnect = false
  }

  Process {
    id: netProc
    command: [root.scriptPath, "netlist"]
    stdout: StdioCollector { onStreamFinished: root.applyNet(this.text) }
  }

  Process {
    id: netConnectProc
    stdout: StdioCollector { onStreamFinished: root.applyNetConnect(this.text) }
    // Safety net: a failing helper may exit without usable stdout.
    onExited: Qt.callLater(function() {
      if (!netConnectProc.running && root.busyEndpoint !== "") { root.busyEndpoint = ""; root.netError = "Could not connect" }
    })
  }

  Process {
    id: cfgProc
    command: [root.scriptPath, "config", "dump"]
    stdout: StdioCollector { onStreamFinished: root.parseConfig(this.text) }
  }

  Process {
    id: previewProc
    onExited: function(exitCode) {
      if (exitCode === 0) {
        root.previewToken += 1
        root.previewSource = Util.fileUrl(root.previewPath) + "?" + root.previewToken
      } else if (exitCode === 3) {
        // unchanged -> keep the current image (no flicker)
      } else {
        // transient capture failure -> keep the previous frame instead of
        // blanking (a momentary adb hiccup shouldn't clear the preview)
      }
    }
  }

  Process {
    id: devicesProc
    command: [root.scriptPath, "devices"]
    stdout: StdioCollector { onStreamFinished: root.parseDevices(this.text) }
  }

  Process {
    id: sysinfoProc
    stdout: StdioCollector { onStreamFinished: root.applySysinfo(this.text) }
  }

  Process {
    id: togglesProc
    stdout: StdioCollector { onStreamFinished: root.applyToggles(this.text) }
  }

  // ── timers ──────────────────────────────────────────────────────────────────
  Timer {
    id: previewTimer
    interval: 1000
    repeat: true
    running: root.opened && previewHead.open
    triggeredOnStart: true
    onTriggered: root.refreshPreview()
  }

  Timer {
    id: statusTimer
    interval: 3000
    repeat: true
    running: root.opened
    onTriggered: {
      root.refreshStatus(); root.refreshDevices(); root.refreshToggles()
      if (root.mode === "wifi") root.refreshNet()
    }
  }

  Timer {
    id: wakeTimer
    interval: 600
    repeat: false
    onTriggered: root.refreshPreview()
  }

  Timer {
    id: sysinfoTimer
    interval: 5000
    repeat: true
    running: root.opened
    triggeredOnStart: true
    onTriggered: root.refreshSysinfo()
  }

  // ── pairing guide text styles ───────────────────────────────────────────────
  component GuideStep: Row {
    property string number: ""
    property alias text: stepLabel.text
    width: parent ? parent.width : 0
    spacing: Style.space(8)
    Text {
      id: stepNumber
      text: parent.number
      color: root.fg()
      font.family: Style.font.family
      font.pixelSize: Style.font.body
      font.bold: true
      textFormat: Text.PlainText
    }
    Text {
      id: stepLabel
      width: parent.width - stepNumber.width - parent.spacing
      color: root.fg()
      font.family: Style.font.family
      font.pixelSize: Style.font.body
      textFormat: Text.PlainText
      wrapMode: Text.WordWrap
    }
  }

  component GuideNote: Text {
    width: parent ? parent.width : 0
    color: Util.alpha(root.fg(), 0.65)
    font.family: Style.font.family
    font.pixelSize: Style.font.caption
    textFormat: Text.PlainText
    wrapMode: Text.WordWrap
  }

  // One status line: green tick when ok, red when warn, dim otherwise.
  component GuideStatus: Row {
    property bool ok: false
    property bool warn: false
    property alias text: statusLabel.text
    readonly property color tint: ok ? "#30a46c" : (warn ? "#e5484d" : Util.alpha(root.fg(), 0.75))
    width: parent ? parent.width : 0
    spacing: Style.space(6)
    Text {
      id: statusGlyph
      text: parent.ok ? "" : (parent.warn ? "" : "")
      color: parent.tint
      font.family: root.iconFont
      font.pixelSize: Style.font.caption
      textFormat: Text.PlainText
    }
    Text {
      id: statusLabel
      width: parent.width - statusGlyph.width - parent.spacing
      color: parent.tint
      font.family: Style.font.family
      font.pixelSize: Style.font.caption
      textFormat: Text.PlainText
      wrapMode: Text.WordWrap
    }
  }

  // ── UI ───────────────────────────────────────────────────────────────────────
  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.hostWidget || root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(440))
    contentHeight: panel.fittedContentHeight(content.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Column {
        id: content
        width: parent.width
        spacing: Style.space(8)

        Row {
          spacing: Style.space(8)
          width: parent.width
          Text {
            id: titleGlyph
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            text: "\uDB80\uDD1C"
            color: root.fg()
            font.family: root.iconFont
            font.pixelSize: Style.space(26)
            transform: Rotation {
              id: flipRot
              origin.x: titleGlyph.width / 2
              origin.y: titleGlyph.height / 2
              axis.x: 0
              axis.y: 1
              axis.z: 0
              angle: 0
            }
            SequentialAnimation {
              loops: Animation.Infinite
              running: true
              NumberAnimation { target: flipRot; property: "angle"; from: 0; to: 360; duration: 4500 }
            }
          }
          Column {
            id: titleCol
            spacing: Style.space(2)
            anchors.verticalCenter: parent.verticalCenter
            Text {
              id: titleText
              textFormat: Text.PlainText
              text: "Omadroid"
              color: root.fg()
              font.family: Style.font.family
              font.pixelSize: Style.font.heading
              font.bold: true
              font.letterSpacing: 1
            }
            Rectangle {
              width: titleText.implicitWidth
              height: Style.space(3)
              radius: height / 2
              color: root.glowColor()
            }
          }
          Item {
            width: parent.width - titleGlyph.width - titleCol.width - parent.spacing * 2
            height: titleGlyph.height
            PanelActionButton {
              id: githubBtn
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              iconText: "\uF09B"
              tooltipText: "Open repository on GitHub"
              fontFamily: root.iconFont
              foreground: Util.alpha(root.fg(), 0.7)
              onClicked: Qt.openUrlExternally("https://github.com/tug-benson/omadroid")
            }
            Column {
              id: wifiInfo
              anchors.right: githubBtn.left
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)
              visible: root.wifiSsid !== ""
              Text {
                text: "\uDB81\uDDA9 " + (root.wifiSsid || "—")
                color: root.fg()
                font.family: root.iconFont
                font.pixelSize: Style.font.caption
                textFormat: Text.PlainText
                horizontalAlignment: Text.AlignRight
              }
              Text {
                visible: root.wifiRssi !== ""
                text: root.wifiRssi + " dBm"
                color: Util.alpha(root.fg(), 0.7)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                textFormat: Text.PlainText
                horizontalAlignment: Text.AlignRight
              }
            }
          }
        }

        // ── CONNECTION ──────────────────────────────────────────────
        PanelSectionHeader {
          text: "CONNECTION"
          foreground: root.fg()
          fontFamily: Style.font.family
        }

        // Transport segmented pill with sliding cursor
        Row {
          width: parent.width
          spacing: Style.space(8)
          Item {
            id: modePill
            width: Style.space(150)
            height: usbPillText.implicitHeight + Style.space(14)

            Rectangle {
              anchors.fill: parent
              radius: height / 2
              color: Util.alpha(root.fg(), 0.08)
              border.color: Util.alpha(root.fg(), 0.16)
              border.width: 1
            }
            Rectangle {
              width: parent.width / 2 - Style.space(8)
              height: parent.height - Style.space(8)
              x: root.mode === "wifi" ? parent.width / 2 + Style.space(4) : Style.space(4)
              y: Style.space(4)
              radius: height / 2
              color: Util.alpha(root.fg(), 0.22)
              Behavior on x { NumberAnimation { duration: 200; easing.type: Easing.OutCubic } }
            }
            Row {
              anchors.fill: parent
              Text {
                id: usbPillText
                width: parent.width / 2
                height: parent.height
                text: "USB"
                color: root.fg()
                font.family: Style.font.family
                font.pixelSize: Style.font.body
                font.bold: root.mode === "usb"
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignVCenter
                textFormat: Text.PlainText
              }
              Text {
                width: parent.width / 2
                height: parent.height
                text: "WiFi"
                color: root.fg()
                font.family: Style.font.family
                font.pixelSize: Style.font.body
                font.bold: root.mode === "wifi"
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignVCenter
                textFormat: Text.PlainText
              }
            }
            Row {
              anchors.fill: parent
              Item {
                width: parent.width / 2
                height: parent.height
                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.setMode("usb")
                }
              }
              Item {
                width: parent.width / 2
                height: parent.height
                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.setMode("wifi")
                }
              }
            }
          }
            Item {
              width: parent.width - modePill.width - parent.spacing
              height: modePill.height
              anchors.verticalCenter: parent.verticalCenter
              Button {
                id: netBtn
                anchors.fill: parent
                visible: root.mode === "wifi"
                leftAlign: true
                rightPadding: horizontalPadding + netCount.width + Style.space(8)
                text: root.netButtonText()
                tooltipText: "Devices on the network — click to choose"
                bordered: true
                selected: root.netOpen
                foreground: root.fg()
                background: "transparent"
                fontSize: Style.font.bodySmall
                verticalPadding: Style.spacing.xs
                onClicked: { root.netOpen = !root.netOpen; if (root.netOpen) root.refreshNet() }
              }
              // Number of devices on the network, at the right edge of the button.
              Text {
                id: netCount
                visible: netBtn.visible && root.netJson !== ""
                anchors.right: parent.right
                anchors.rightMargin: Style.space(12)
                anchors.verticalCenter: parent.verticalCenter
                text: "(" + root.netDevices.length + ")"
                color: root.fg()
                font.family: Style.font.family
                font.pixelSize: Style.font.bodySmall
                font.bold: true
                textFormat: Text.PlainText
              }
              Button {
                anchors.fill: parent
                visible: root.mode === "usb"
                text: root.selectedSerial !== "" ? root.selectedDeviceLabel() : "No USB device"
                tooltipText: "Active USB device — click to switch"
                bordered: true
                foreground: root.fg()
                background: "transparent"
                fontSize: Style.font.bodySmall
                verticalPadding: Style.spacing.xs
                opacity: root.selectedSerial !== "" ? 1.0 : 0.55
                onClicked: root.cycleDevice()
              }
            }
        }


        // Network devices: connected ones and everything advertised. Tap to
        // make one active, connecting to it first when needed.
        Column {
          visible: root.mode === "wifi" && root.netOpen
          width: parent.width
          spacing: Style.space(4)

          Repeater {
            model: root.netDevices
            Rectangle {
              id: netRow
              required property var modelData
              readonly property bool active: modelData.connected && modelData.serial !== "" && modelData.serial === root.selectedSerial
              width: parent ? parent.width : 0
              height: netName.implicitHeight + Style.space(14)
              radius: Style.cornerRadius
              color: active ? Util.alpha(root.fg(), 0.14)
                : (netHover.containsMouse ? Util.alpha(root.fg(), 0.09) : Util.alpha(root.fg(), 0.04))
              border.color: Util.alpha(root.fg(), active ? 0.4 : 0.14)
              border.width: 1

              Rectangle {
                id: netDot
                x: Style.space(10)
                width: Style.space(10)
                height: width
                radius: width / 2
                anchors.verticalCenter: parent.verticalCenter
                color: netRow.active ? "#30a46c" : "transparent"
                border.color: netRow.modelData.connected ? "#30a46c" : Util.alpha(root.fg(), 0.5)
                border.width: 2
              }
              Text {
                id: netName
                anchors.left: netDot.right
                anchors.leftMargin: Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
                width: parent.width * 0.32
                text: root.netLabel(netRow.modelData)
                color: root.fg()
                font.family: Style.font.family
                font.pixelSize: Style.font.body
                font.bold: netRow.active
                textFormat: Text.PlainText
                elide: Text.ElideRight
              }
              Text {
                id: netState
                anchors.right: parent.right
                anchors.rightMargin: Style.space(10)
                anchors.verticalCenter: parent.verticalCenter
                text: root.netStateText(netRow.modelData)
                color: Util.alpha(root.fg(), netRow.modelData.connected ? 0.85 : 0.6)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                textFormat: Text.PlainText
              }
              Text {
                anchors.left: netName.right
                anchors.leftMargin: Style.space(8)
                anchors.right: netState.left
                anchors.rightMargin: Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
                text: netRow.modelData.endpoint
                color: Util.alpha(root.fg(), 0.7)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                textFormat: Text.PlainText
                elide: Text.ElideRight
              }
              MouseArea {
                id: netHover
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.pickNet(netRow.modelData)
              }
            }
          }

          Text {
            visible: root.netJson !== "" && root.netDevices.length === 0 && !root.needsPairing
            width: parent.width
            text: "No devices found on the network. Switch on Wireless debugging on the device, or enter its address below."
            color: Util.alpha(root.fg(), 0.6)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            textFormat: Text.PlainText
            wrapMode: Text.WordWrap
          }

          Text {
            visible: root.netError !== ""
            width: parent.width
            text: root.netError
            color: "#e5484d"
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            textFormat: Text.PlainText
            wrapMode: Text.WordWrap
          }

          Row {
            width: parent.width
            spacing: Style.space(8)
            TextField {
              id: addrField
              width: parent.width - addrGo.width - pairBtn.width - parent.spacing * 2
              foreground: root.fg()
              placeholderText: "Other address: IP or IP:port"
              onAccepted: root.connectAddress(text)
            }
            Button {
              id: addrGo
              text: "Connect"
              tooltipText: "Connect to this address"
              bordered: true
              foreground: root.fg()
              background: "transparent"
              fontSize: Style.font.bodySmall
              onClicked: root.connectAddress(addrField.text)
            }
            Button {
              id: pairBtn
              text: "Pair device…"
              tooltipText: "Pair over Wireless debugging (QR code or pairing code)"
              bordered: true
              selected: root.pairOpen || root.needsPairing
              foreground: root.fg()
              background: "transparent"
              fontSize: Style.font.bodySmall
              onClicked: root.pairOpen ? root.closePair() : root.openPair()
            }
          }
        }

        Text {
          visible: root.devices.count === 0 && root.connected === "none" && !root.pairOpen
            && (root.mode === "usb" || root.needsPairing)
          width: parent.width
          text: root.needsPairing
            ? "The device is on the network but does not trust this computer (any more). Open the device list and click Pair device… to set it up."
            : "No device detected — plug the phone in over USB, or switch to WiFi to see devices on the network."
          color: Util.alpha(root.fg(), 0.6)
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
          textFormat: Text.PlainText
          wrapMode: Text.WordWrap
        }

        // ── PAIR PHONE (guided Wireless debugging pairing) ─────────────
        Item {
          width: parent.width
          height: root.pairOpen ? pairCard.height : 0
          visible: height > 0
          clip: true
          Behavior on height { NumberAnimation { duration: 200; easing.type: Easing.OutCubic } }

          Rectangle {
            id: pairCard
            width: parent.width
            height: pairCol.implicitHeight + Style.space(24)
            color: Util.alpha(root.fg(), 0.06)
            radius: Style.cornerRadius
            border.color: Util.alpha(root.fg(), 0.18)
            border.width: 1

            Column {
              id: pairCol
              x: Style.space(12)
              y: Style.space(12)
              width: parent.width - Style.space(24)
              spacing: Style.space(8)

              Item {
                width: parent.width
                height: pairClose.height
                PanelSectionHeader {
                  text: "PAIR PHONE"
                  foreground: root.fg()
                  fontFamily: Style.font.family
                  anchors.verticalCenter: parent.verticalCenter
                }
                PanelActionButton {
                  id: pairClose
                  anchors.right: parent.right
                  iconText: ""
                  tooltipText: "Close"
                  fontFamily: root.iconFont
                  foreground: root.fg()
                  size: Style.space(24)
                  onClicked: root.closePair()
                }
              }

              // Step 1 — switch Wireless debugging on
              GuideStep {
                visible: root.pairState !== "done"
                number: "1"
                text: "On the phone open Settings → System → Developer options → Wireless debugging and switch it on."
              }
              GuideNote {
                visible: root.pairState !== "done"
                text: "No Developer options? Settings → About phone, then tap Build number seven times. The phone must be on the same Wi-Fi as this computer."
              }
              GuideStatus {
                visible: root.pairState !== "done"
                ok: root.foundConnect.length + root.foundPairing.length > 0
                warn: !ok && (root.mdnsKind === "none" || root.discoverMisses >= 5)
                text: ok
                  ? "Phone found on the network (" + root.endpointHost((root.foundConnect[0] || root.foundPairing[0]).endpoint) + ")"
                  : (root.mdnsKind === "none"
                    ? "This computer cannot look for phones (adb has no mDNS and avahi is missing). Use the pairing code and type the address shown on the phone."
                    : (root.discoverMisses >= 5
                      ? "No phone found yet. Check Wireless debugging is on and both devices share a Wi-Fi network; guest networks usually block discovery."
                      : "Looking for the phone…"))
              }

              // Step 2 — choose how to pair
              GuideStep {
                visible: root.pairState !== "done"
                number: "2"
                text: "Choose how to pair:"
              }
              Row {
                visible: root.pairState !== "done"
                width: parent.width
                spacing: Style.space(8)
                Button {
                  width: (parent.width - parent.spacing) / 2
                  text: "Scan QR code"
                  tooltipText: root.hasQrencode ? "Show a QR code for the phone to scan" : "Needs the qrencode package"
                  bordered: true
                  selected: root.pairMethod === "qr"
                  opacity: root.hasQrencode ? 1.0 : 0.45
                  foreground: root.fg()
                  background: "transparent"
                  fontSize: Style.font.bodySmall
                  onClicked: if (root.hasQrencode) root.startPairQr()
                }
                Button {
                  width: (parent.width - parent.spacing) / 2
                  text: "Enter pairing code"
                  tooltipText: "Type the six-digit code shown on the phone"
                  bordered: true
                  selected: root.pairMethod === "code"
                  foreground: root.fg()
                  background: "transparent"
                  fontSize: Style.font.bodySmall
                  onClicked: { root.startPairCode(); pairCodeField.text = ""; pairCodeField.forceActiveFocus() }
                }
              }

              // QR code
              GuideNote {
                visible: root.pairMethod === "qr" && root.pairState !== "done"
                text: "On the Wireless debugging screen tap “Pair device with QR code” and point the camera at this code."
              }
              // Every module is an integer-sized rectangle so the code stays
              // crisp; the quiet zone is part of the matrix.
              Rectangle {
                id: pairQrCanvas
                readonly property int moduleSize: root.pairQrSize > 0
                  ? Math.max(3, Math.floor(Style.space(220) / root.pairQrSize)) : 0
                visible: root.pairMethod === "qr" && root.pairQrSize > 0 && root.pairState !== "done"
                width: root.pairQrSize * moduleSize
                height: width
                color: "white"
                radius: Style.cornerRadius
                anchors.horizontalCenter: parent.horizontalCenter
                Grid {
                  anchors.fill: parent
                  columns: root.pairQrSize
                  LayoutMirroring.enabled: false
                  Repeater {
                    model: root.pairQrSize * root.pairQrSize
                    Rectangle {
                      required property int index
                      width: pairQrCanvas.moduleSize
                      height: pairQrCanvas.moduleSize
                      color: String(root.pairQrRows[Math.floor(index / root.pairQrSize)] || "").charAt(index % root.pairQrSize) === "1" ? "#111111" : "transparent"
                    }
                  }
                }
              }
              GuideStatus {
                visible: root.pairMethod === "qr" && root.pairState !== "done" && root.pairState !== ""
                warn: root.pairState === "timeout"
                text: root.pairState === "pairing" ? "The phone scanned it — pairing…"
                  : (root.pairState === "timeout" ? "Nobody scanned the code within two minutes."
                    : "Waiting for the phone to scan…")
              }
              Button {
                visible: root.pairMethod === "qr" && root.pairState === "timeout"
                text: "Show a new code"
                bordered: true
                foreground: root.fg()
                background: "transparent"
                fontSize: Style.font.bodySmall
                onClicked: root.startPairQr()
              }

              // Pairing code
              GuideNote {
                visible: root.pairMethod === "code" && root.pairState !== "done"
                text: "On the Wireless debugging screen tap “Pair device with pairing code” and keep that screen open."
              }
              GuideStatus {
                visible: root.pairMethod === "code" && root.pairState !== "done"
                ok: root.foundPairing.length > 0
                text: ok ? "Pairing screen found (" + root.foundPairing[0].endpoint + ")"
                  : "Waiting for the phone's pairing screen… or type its “IP address & Port” below."
              }
              TextField {
                visible: root.pairMethod === "code" && root.pairState !== "done" && root.foundPairing.length === 0
                width: parent.width
                foreground: root.fg()
                placeholderText: "IP address & Port from the phone, e.g. 192.168.1.20:37123"
                text: root.pairManualEndpoint
                onTextChanged: root.pairManualEndpoint = text
              }
              Row {
                visible: root.pairMethod === "code" && root.pairState !== "done"
                width: parent.width
                spacing: Style.space(8)
                TextField {
                  id: pairCodeField
                  width: parent.width - pairGo.width - parent.spacing
                  foreground: root.fg()
                  placeholderText: "Six-digit code"
                  maximumLength: 8
                  inputMethodHints: Qt.ImhDigitsOnly
                  onAccepted: root.submitPairCode(text)
                }
                Button {
                  id: pairGo
                  text: root.pairState === "pairing" ? "Pairing…" : "Pair"
                  bordered: true
                  opacity: root.pairState === "pairing" ? 0.55 : 1.0
                  foreground: root.fg()
                  background: "transparent"
                  fontSize: Style.font.bodySmall
                  onClicked: root.submitPairCode(pairCodeField.text)
                }
              }

              GuideStatus {
                visible: root.pairError !== "" && root.pairState !== "done"
                warn: true
                text: root.pairError
              }

              // Step 3 — done
              GuideStatus {
                visible: root.pairState === "done"
                ok: root.pairError === ""
                warn: root.pairError !== ""
                text: root.pairError === "" ? "Paired and connected." : root.pairError
              }
              GuideNote {
                visible: root.pairState === "done"
                text: "Tip: in Developer options switch on “Disable adb authorization timeout”. Otherwise the phone forgets this computer after a week without a connection. Android also turns Wireless debugging off after a reboot or when it leaves this Wi-Fi."
              }
              Button {
                visible: root.pairState === "done"
                text: "Done"
                bordered: true
                foreground: root.fg()
                background: "transparent"
                fontSize: Style.font.bodySmall
                onClicked: root.closePair()
              }
            }
          }
        }

        // -- Hero (device at a glance) --
        Rectangle {
          width: parent.width
          height: heroRow.implicitHeight + Style.space(24)
          radius: Style.cornerRadius * 1.5
          color: Util.alpha(root.fg(), 0.05)
          border.color: Util.alpha(root.fg(), 0.16)
          border.width: 1

          Rectangle {
            id: heroGlow
            anchors.fill: parent
            anchors.margins: -Style.space(4)
            radius: parent.radius + Style.space(4)
            color: "transparent"
            border.color: root.glowColor()
            border.width: 2
            opacity: 0.25
            z: -1
            SequentialAnimation on opacity {
              running: root.connected !== "none"
              loops: Animation.Infinite
              NumberAnimation { from: 0.3; to: 0.65; duration: 1600; easing.type: Easing.InOutSine }
              NumberAnimation { from: 0.65; to: 0.3; duration: 1600; easing.type: Easing.InOutSine }
              onRunningChanged: if (!running) heroGlow.opacity = 0.25
            }
          }

          Row {
            id: heroRow
            anchors.fill: parent
            anchors.margins: Style.space(10)
            spacing: Style.space(12)

            Rectangle {
              width: Style.space(44)
              height: Style.space(88)
              radius: Style.space(10)
              color: "#0d1117"
              border.color: Util.alpha(root.fg(), 0.35)
              border.width: 2
              anchors.verticalCenter: parent.verticalCenter

              Rectangle {
                anchors.fill: parent
                anchors.margins: Style.space(5)
                radius: Style.space(6)
                color: (root.connected === "none" && !mockHover.containsMouse) ? Util.alpha(root.fg(), 0.06) : Util.alpha(root.glowColor(), mockHover.containsMouse ? 0.6 : 0.4)
                Behavior on color { ColorAnimation { duration: 300 } }
              }
              Rectangle {
                width: Style.space(16)
                height: Style.space(4)
                radius: Style.space(2)
                anchors.top: parent.top
                anchors.topMargin: Style.space(8)
                anchors.horizontalCenter: parent.horizontalCenter
                color: Util.alpha(root.fg(), 0.35)
              }
              MouseArea {
                id: mockHover
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.doOpen()
              }
              PanelToolTip {
                visible: mockHover.containsMouse
                text: "Open screen"
              }
            }

            Column {
              width: parent.width - Style.space(44) - heroToggles.width - parent.spacing * 2
              spacing: Style.space(6)
              anchors.verticalCenter: parent.verticalCenter

              Text {
                width: parent.width
                text: root.deviceModel !== "" ? root.deviceModel : "No phone connected"
                color: root.fg()
                font.family: Style.font.family
                font.pixelSize: Style.font.subtitle
                font.bold: true
                textFormat: Text.PlainText
                elide: Text.ElideRight
              }

              Row {
                width: parent.width
                spacing: Style.space(8)
                Rectangle {
                  width: Style.space(10)
                  height: Style.space(10)
                  radius: width / 2
                  anchors.verticalCenter: parent.verticalCenter
                  color: root.glowColor()
                }
                Text {
                  width: parent.width - Style.space(18)
                  text: root.statusText
                  color: Util.alpha(root.fg(), 0.85)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.body
                  textFormat: Text.PlainText
                  wrapMode: Text.WordWrap
                  anchors.verticalCenter: parent.verticalCenter
                }
              }

               Row {
                visible: root.battery !== ""
                width: parent.width
                spacing: Style.space(6)
                Text {
                  width: Style.space(34)
                  text: "BAT"
                  color: Util.alpha(root.fg(), 0.6)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  textFormat: Text.PlainText
                  anchors.verticalCenter: parent.verticalCenter
                }
                Rectangle {
                  width: parent.width - Style.space(34) - Style.space(76) - parent.spacing * 2
                  height: Style.space(6)
                  radius: height / 2
                  anchors.verticalCenter: parent.verticalCenter
                  color: Util.alpha(root.fg(), 0.15)
                  Rectangle {
                    width: parent.width * (root.battFrac)
                    height: parent.height
                    radius: parent.radius
                    color: root.barColor(root.battFrac, true)
                  }
                }
                Text {
                  width: Style.space(76)
                  text: root.battery + "%"
                  color: Util.alpha(root.fg(), 0.85)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  textFormat: Text.PlainText
                  horizontalAlignment: Text.AlignRight
                  elide: Text.ElideRight
                  anchors.verticalCenter: parent.verticalCenter
                }
              }
              Row {
                visible: root.connected !== "none"
                width: parent.width
                spacing: Style.space(6)
                Text {
                  width: Style.space(34)
                  text: "RAM"
                  color: Util.alpha(root.fg(), 0.6)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  textFormat: Text.PlainText
                  anchors.verticalCenter: parent.verticalCenter
                }
                Rectangle {
                  width: parent.width - Style.space(34) - Style.space(76) - parent.spacing * 2
                  height: Style.space(6)
                  radius: height / 2
                  anchors.verticalCenter: parent.verticalCenter
                  color: Util.alpha(root.fg(), 0.15)
                  Rectangle {
                    width: parent.width * (root.sysRamT > 0 ? root.sysRamU / root.sysRamT : 0)
                    height: parent.height
                    radius: parent.radius
                    color: root.barColor(root.sysRamT > 0 ? root.sysRamU / root.sysRamT : 0, false)
                  }
                }
                Text {
                  width: Style.space(76)
                  text: root.sysRam
                  color: Util.alpha(root.fg(), 0.85)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  textFormat: Text.PlainText
                  horizontalAlignment: Text.AlignRight
                  elide: Text.ElideRight
                  anchors.verticalCenter: parent.verticalCenter
                }
              }
              Row {
                visible: root.connected !== "none"
                width: parent.width
                spacing: Style.space(6)
                Text {
                  width: Style.space(34)
                  text: "CPU"
                  color: Util.alpha(root.fg(), 0.6)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  textFormat: Text.PlainText
                  anchors.verticalCenter: parent.verticalCenter
                }
                Rectangle {
                  width: parent.width - Style.space(34) - Style.space(76) - parent.spacing * 2
                  height: Style.space(6)
                  radius: height / 2
                  anchors.verticalCenter: parent.verticalCenter
                  color: Util.alpha(root.fg(), 0.15)
                  Rectangle {
                    width: parent.width * (root.sysCpuL / 100)
                    height: parent.height
                    radius: parent.radius
                    color: root.barColor(root.sysCpuL / 100, false)
                  }
                }
                Text {
                  width: Style.space(76)
                  text: root.sysCpu
                  color: Util.alpha(root.fg(), 0.85)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  textFormat: Text.PlainText
                  horizontalAlignment: Text.AlignRight
                  elide: Text.ElideRight
                  anchors.verticalCenter: parent.verticalCenter
                }
              }
              Row {
                visible: root.connected !== "none"
                width: parent.width
                spacing: Style.space(6)
                Text {
                  width: Style.space(34)
                  text: "DISK"
                  color: Util.alpha(root.fg(), 0.6)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  textFormat: Text.PlainText
                  anchors.verticalCenter: parent.verticalCenter
                }
                Rectangle {
                  width: parent.width - Style.space(34) - Style.space(76) - parent.spacing * 2
                  height: Style.space(6)
                  radius: height / 2
                  anchors.verticalCenter: parent.verticalCenter
                  color: Util.alpha(root.fg(), 0.15)
                  Rectangle {
                    width: parent.width * (root.sysDiskT > 0 ? 1 - root.sysDiskF / root.sysDiskT : 0)
                    height: parent.height
                    radius: parent.radius
                    color: root.barColor(root.sysDiskT > 0 ? 1 - root.sysDiskF / root.sysDiskT : 0, false)
                  }
                }
                Text {
                  width: Style.space(76)
                  text: root.sysStorage
                  color: Util.alpha(root.fg(), 0.85)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  textFormat: Text.PlainText
                  horizontalAlignment: Text.AlignRight
                  elide: Text.ElideRight
                  anchors.verticalCenter: parent.verticalCenter
                }
              }
              Row {
                width: parent.width
                spacing: Style.space(4)
                Repeater {
                  model: [
                    { action: "connect", key: "", icon: root.connected !== "none" ? "\uDB81\uDEA6" : "\uDB81\uDEA5", tip: root.busyConnect ? "Connecting…" : (root.connected !== "none" ? "Disconnect" : "Connect") },
                    { action: "wake", key: "", icon: "\uDB85\uDC40", tip: "Wake" },
                    { action: "key", key: "KEYCODE_BACK", icon: "\uDB80\uDC4D", tip: "Back" },
                    { action: "key", key: "KEYCODE_HOME", icon: "\uDB80\uDEDC", tip: "Home" },
                    { action: "key", key: "KEYCODE_APP_SWITCH", icon: "\uDB80\uDC3B", tip: "Recents" },
                    { action: "key", key: "KEYCODE_POWER", icon: "\uDB81\uDC25", tip: "Power" },
                    { action: "key", key: "KEYCODE_VOLUME_DOWN", icon: "\uDB81\uDF5E", tip: "Volume down" },
                    { action: "key", key: "KEYCODE_VOLUME_UP", icon: "\uDB81\uDF5D", tip: "Volume up" }
                  ]
                  RoundButton {
                    size: Style.space(26)
                    iconSize: Style.space(15)
                    iconText: modelData.icon
                    tooltipText: modelData.tip
                    fontFamily: root.iconFont
                    foreground: root.fg()
                    opacity: (modelData.action === "connect" && root.busyConnect) ? 0.55 : 1.0
                    onClicked: {
                      if (modelData.action === "connect") {
                        if (root.connected !== "none") root.doDisconnect()
                        else root.doConnect()
                      } else if (modelData.action === "wake") root.doWake()
                      else root.sendKey(modelData.key)
                    }
                  }
                }
              }
            }
            Column {
              id: heroToggles
              width: Style.space(86)
              spacing: Style.space(4)
              anchors.verticalCenter: parent.verticalCenter
              Rectangle {
                width: heroToggles.width
                height: Style.space(30)
                radius: Style.cornerRadius
                color: root.toggleState("wifi") ? Util.alpha("#2f81f7", 0.14) : Util.alpha(root.fg(), 0.06)
                border.color: root.toggleState("wifi") ? Util.alpha("#2f81f7", 0.55) : Util.alpha(root.fg(), 0.18)
                border.width: 1
                opacity: root.canInteract ? 1.0 : 0.5
                Behavior on color { ColorAnimation { duration: 150 } }
                Row {
                  anchors.fill: parent
                  anchors.leftMargin: Style.space(6)
                  spacing: Style.space(4)
                    Text {
                      text: "\uDB81\uDDA9"
                      color: root.toggleState("wifi") ? "#2f81f7" : Util.alpha(root.fg(), 0.35)
                      font.family: root.iconFont
                      font.pixelSize: Style.space(16)
                      textFormat: Text.PlainText
                      anchors.verticalCenter: parent.verticalCenter
                    }
                  Text {
                    text: "WiFi"
                    color: root.fg()
                    font.family: Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                    textFormat: Text.PlainText
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }
                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.doToggle("wifi")
                }
              }
              Rectangle {
                width: heroToggles.width
                height: Style.space(30)
                radius: Style.cornerRadius
                color: root.toggleState("bt") ? Util.alpha("#39c5cf", 0.14) : Util.alpha(root.fg(), 0.06)
                border.color: root.toggleState("bt") ? Util.alpha("#39c5cf", 0.55) : Util.alpha(root.fg(), 0.18)
                border.width: 1
                opacity: root.canInteract ? 1.0 : 0.5
                Behavior on color { ColorAnimation { duration: 150 } }
                Row {
                  anchors.fill: parent
                  anchors.leftMargin: Style.space(6)
                  spacing: Style.space(4)
                    Text {
                      text: "\uDB80\uDCAF"
                      color: root.toggleState("bt") ? "#39c5cf" : Util.alpha(root.fg(), 0.35)
                      font.family: root.iconFont
                      font.pixelSize: Style.space(16)
                      textFormat: Text.PlainText
                      anchors.verticalCenter: parent.verticalCenter
                    }
                  Text {
                    text: "BT"
                    color: root.fg()
                    font.family: Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                    textFormat: Text.PlainText
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }
                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.doToggle("bt")
                }
              }
              Rectangle {
                width: heroToggles.width
                height: Style.space(30)
                radius: Style.cornerRadius
                color: root.toggleState("data") ? Util.alpha("#3fb950", 0.14) : Util.alpha(root.fg(), 0.06)
                border.color: root.toggleState("data") ? Util.alpha("#3fb950", 0.55) : Util.alpha(root.fg(), 0.18)
                border.width: 1
                opacity: root.canInteract ? 1.0 : 0.5
                Behavior on color { ColorAnimation { duration: 150 } }
                Row {
                  anchors.fill: parent
                  anchors.leftMargin: Style.space(6)
                  spacing: Style.space(4)
                    Text {
                      text: "\uF012"
                      color: root.toggleState("data") ? "#3fb950" : Util.alpha(root.fg(), 0.35)
                      font.family: root.iconFont
                      font.pixelSize: Style.space(16)
                      textFormat: Text.PlainText
                      anchors.verticalCenter: parent.verticalCenter
                    }
                  Text {
                    text: "Data"
                    color: root.fg()
                    font.family: Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                    textFormat: Text.PlainText
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }
                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.doToggle("data")
                }
              }
              Rectangle {
                width: heroToggles.width
                height: Style.space(30)
                radius: Style.cornerRadius
                color: root.toggleState("airplane") ? Util.alpha("#d29922", 0.14) : Util.alpha(root.fg(), 0.06)
                border.color: root.toggleState("airplane") ? Util.alpha("#d29922", 0.55) : Util.alpha(root.fg(), 0.18)
                border.width: 1
                opacity: root.canInteract ? 1.0 : 0.5
                Behavior on color { ColorAnimation { duration: 150 } }
                Row {
                  anchors.fill: parent
                  anchors.leftMargin: Style.space(6)
                  spacing: Style.space(4)
                    Text {
                      text: "\uDB80\uDC1D"
                      color: root.toggleState("airplane") ? "#d29922" : Util.alpha(root.fg(), 0.35)
                      font.family: root.iconFont
                      font.pixelSize: Style.space(16)
                      textFormat: Text.PlainText
                      anchors.verticalCenter: parent.verticalCenter
                    }
                  Text {
                    text: "Airplane"
                    color: root.fg()
                    font.family: Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                    textFormat: Text.PlainText
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }
                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.doToggle("airplane")
                }
              }
            }
          }
        }

        // ── SCREEN (primary action) ─────────────────────────────────





        // -- PREVIEW (read-only — use Open screen to interact) ────
        PanelSeparator { foreground: root.fg() }
        Item {
          id: previewHead
          width: parent.width
          height: previewTitle.implicitHeight
          property bool open: false
          Row {
            anchors.fill: parent
            spacing: Style.space(6)
            Text {
              text: previewHead.open ? "\uF078" : "\uF054"
              color: Util.alpha(root.fg(), 0.7)
              font.family: root.iconFont
              font.pixelSize: Style.font.caption
              anchors.verticalCenter: parent.verticalCenter
            }
            PanelSectionHeader {
              id: previewTitle
              text: "PREVIEW"
              foreground: root.fg()
              fontFamily: Style.font.family
              anchors.verticalCenter: parent.verticalCenter
            }
          }
          MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: previewHead.open = !previewHead.open
          }
        }

        // Preview
        Item {
          width: parent.width
          height: previewHead.open ? previewBody.height : 0
          clip: true
          Behavior on height { NumberAnimation { duration: 200; easing.type: Easing.OutCubic } }
          Column {
            id: previewBody
            width: parent.width
            spacing: Style.space(6)
        Rectangle {
          id: previewBox
          width: parent.width
          height: root.previewExpanded ? Style.space(680) : Style.space(360)
          color: Util.alpha(root.fg(), 0.06)
          radius: Style.cornerRadius
          border.color: Util.alpha(root.fg(), 0.18)
          border.width: 1
          clip: true

          Image {
            anchors.centerIn: parent
            rotation: root.previewRotation
            height: (root.previewRotation % 180 === 0) ? parent.height - Style.space(12) : parent.width - Style.space(12)
            width: (root.previewRotation % 180 === 0) ? parent.width - Style.space(12) : parent.height - Style.space(12)
            source: root.previewSource
            fillMode: Image.PreserveAspectFit
            asynchronous: true
            smooth: true
            visible: root.previewSource !== ""
          }

          Text {
            anchors.centerIn: parent
            visible: root.previewSource === ""
            text: "Preview unavailable\n(connect the phone)"
            color: Util.alpha(root.fg(), 0.55)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
          }


          MouseArea {
            id: previewHover
            anchors.fill: parent
            hoverEnabled: true
            acceptedButtons: Qt.NoButton
          }

          Column {
            visible: previewHover.containsMouse && root.previewSource !== ""
            anchors.top: parent.top
            anchors.right: parent.right
            anchors.margins: Style.space(8)
            spacing: Style.space(6)
            PanelActionButton { iconText: "\uDB81\uDC67"; tooltipText: "Rotate preview"; fontFamily: root.iconFont; foreground: root.fg(); size: Style.space(32); onClicked: root.rotatePreview() }
            PanelActionButton { iconText: root.previewExpanded ? "\uDB80\uDE94" : "\uDB80\uDE93"; tooltipText: "Expand preview"; fontFamily: root.iconFont; foreground: root.fg(); size: Style.space(32); onClicked: root.previewExpanded = !root.previewExpanded }
            PanelActionButton { iconText: "\uDB80\uDCDB"; tooltipText: "Brightness down"; fontFamily: root.iconFont; foreground: root.fg(); size: Style.space(32); onClicked: root.brightness("down") }
            PanelActionButton { iconText: "\uDB80\uDCE0"; tooltipText: "Brightness up"; fontFamily: root.iconFont; foreground: root.fg(); size: Style.space(32); onClicked: root.brightness("up") }
            PanelActionButton { iconText: "\uDB80\uDD93"; tooltipText: "Save snapshot"; fontFamily: root.iconFont; foreground: root.fg(); size: Style.space(32); onClicked: root.savePreview() }
          }
        }          }
        }
      }
    }
  }
}
