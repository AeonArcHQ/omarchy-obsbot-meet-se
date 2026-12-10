import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.Pipewire
import "Model.js" as Model

// Camera state for one bar entry. The vendor protocol goes through obsbot-xu
// (60-byte packets built by Model.js), image controls through v4l2-ctl, and
// the microphone through PipeWire, the same way omarchy.microphone does it.
Item {
  id: root

  // The panel is open: refresh image controls too, and poll faster.
  property bool active: false

  property string connection: "starting"
  property var status: null
  property string device: ""
  property var controls: ({})
  property string lastError: ""

  // A stalled control read is shown like a failed helper answer, with the same
  // notice, rather than as a panel that keeps loading.
  readonly property var view: Model.availability(
    root._controlsFailed && connection === "ready" ? "error" : connection, status)
  readonly property string helperPath: String(Qt.resolvedUrl("obsbot-xu")).replace(/^file:\/\//, "")

  readonly property var micNode: {
    var nodes = Pipewire.nodes ? Pipewire.nodes.values : []
    for (var i = 0; i < nodes.length; i++) {
      if (nodes[i] && Model.isCameraMic(nodes[i].name)) return nodes[i]
    }
    return null
  }
  // No capture node while the camera answers means its microphone is off in
  // hardware (the camera drops its USB audio interface).
  readonly property bool micPresent: micNode !== null
  readonly property bool micMuted: micNode && micNode.audio ? micNode.audio.muted : false

  property var _queue: []
  property var _pendingControl: null
  // Zoom the panel just asked for; status polls inside zoomHold keep it, since
  // the camera takes about a second to report a new level.
  property int _zoomHold: -1
  property bool _resetPending: false
  property int _reconnectTicks: 0
  // Set once the camera has dropped off the bus during a reconnect; only an
  // answer after that means it came back.
  property bool _sawDisconnect: false
  // A --list-ctrls run succeeded. `controls` can stay empty when the camera
  // reports none, so it cannot stand in for this flag.
  property bool _controlsKnown: false
  // A read is in flight from the start until its onExited, even after the
  // watchdog asked the process to die. `_controlsStopped` belongs to that read
  // and is cleared only there, like the rest of the read fields.
  property bool _readingControls: false
  property bool _controlsReadPending: false
  property int _controlsReadId: 0
  property int _controlsExitId: 0
  property double _controlsStartedAt: 0
  property bool _controlsStopped: false
  property bool _controlsFailed: false

  // A write is queued or running; reading now would replace the optimistic
  // value the panel already shows with the stale one from the camera.
  function _writing() {
    return root._pendingControl !== null || setControlProcess.running || resetControlsProcess.running
  }

  function refresh() {
    if (!statusProcess.running) {
      statusProcess.command = [root.helperPath, "get"]
      statusProcess.running = true
      pollWatchdog.restart()
    }
    // The rule reads once before the panel opens so the first open has the
    // controls, and skips while a write would be undone by the read-back.
    // A pending reset or a stopped read keeps reading until one succeeds.
    if (Model.startsControlRead(root._readingControls, root._writing(), root.active,
        root._controlsKnown, root._resetPending)) root.readControls()
  }

  function readControls() {
    if (root.device === "") return
    // A process stuck in an ioctl can outlive the watchdog; never start another
    // over it. onExited starts the read requested meanwhile.
    if (root._readingControls || controlsProcess.running) {
      root._controlsReadPending = true
      return
    }
    root._controlsReadPending = false
    root._readingControls = true
    root._controlsReadId += 1
    root._controlsExitId = root._controlsReadId
    root._controlsStartedAt = Date.now()
    // `timeout` stops v4l2-ctl inside the child too; the QML watchdog below is
    // the deadline that also tells the panel.
    controlsProcess.command = ["timeout", "--signal=TERM", "--kill-after=1",
      String(Model.CONTROL_READ_DEADLINE / 1000), "v4l2-ctl", "-d", root.device, "--list-ctrls"]
    controlsProcess.running = true
    controlsWatchdog.restart()
  }

  // A read that never returned is stopped so the next poll and the
  // factory-reset preparation can start again after its onExited.
  function stopControlsRead() {
    if (!root._readingControls || !Model.controlReadIsCurrent(root._controlsExitId, root._controlsReadId)) return
    // Recorded in this read's fields and cleared by its onExited. Failing now
    // shows the error even if the process never dies.
    root._controlsStopped = true
    root._controlsFailed = true
    controlsWatchdog.stop()
    if (controlsProcess.running) controlsProcess.running = false
  }

  function apply(feature, value) {
    if (!root.view.controls) return
    root._queue = root._queue.concat(Model.packets(feature, value))
    root.sendNext()
  }

  function sendNext() {
    if (sendProcess.running || root._queue.length === 0) return
    sendProcess.command = [root.helperPath, "set", root._queue[0]]
    root._queue = root._queue.slice(1)
    sendProcess.running = true
  }

  // The camera re-enumerates on USB after this, so the panel shows a
  // reconnecting notice until the helper finds it again.
  function setMicHardware(enabled) {
    if (!root.view.controls) return
    root.apply("micHardware", enabled)
    root.connection = "reconnecting"
    root._reconnectTicks = 0
    root._sawDisconnect = false
    reconnectTimer.restart()
  }

  // Vendor settings go through the packet queue; V4L2 controls one by one, so
  // a control the camera rejects does not stop the rest. Returns the IPC
  // answer: "ok", "pending" for a reset queued behind a read, or the connection
  // when there is nothing to reset.
  function resetDefaults() {
    if (root.device === "") return Model.resetAnswer(false, root._resetPending, root.connection)
    if (!root.view.controls) {
      // A reset asked while the last read failed or is being stopped still runs
      // after the next successful read.
      if (root._controlsFailed || root._controlsStopped) {
        root._resetPending = true
        root.readControls()
        return Model.resetAnswer(false, true, root.connection)
      }
      return Model.resetAnswer(false, root._resetPending, root.connection)
    }
    // Image controls are only polled while the panel is open; read them first
    // when a reset comes from IPC with the panel closed.
    if (Object.keys(root.controls).length === 0) {
      root._resetPending = true
      root.readControls()
      return Model.resetAnswer(false, true, root.connection)
    }
    root._resetPending = false
    var plan = Model.factoryReset(root.controls)
    root._queue = root._queue.concat(plan.packets)
    root.sendNext()
    if (plan.controls.length === 0 || resetControlsProcess.running) return Model.resetAnswer(true, false, root.connection)
    var steps = plan.controls.map(function(pair) {
      return "v4l2-ctl -d \"$0\" " + Model.setCtrlArg(pair[0], pair[1])
    })
    resetControlsProcess.command = ["sh", "-c", steps.join("; "), root.device]
    resetControlsProcess.running = true
    return Model.resetAnswer(true, false, root.connection)
  }

  function toggleMute() {
    if (root.micNode && root.micNode.audio) root.micNode.audio.muted = !root.micNode.audio.muted
  }

  // Sliders fire on every step; only the latest value reaches v4l2-ctl.
  function setControl(name, value) {
    if (!root.view.controls || root.device === "" || !root.controls[name]) return
    var snapped = Model.snapControl(root.controls[name], value)
    // Show the new value at once; the read-back after the write confirms it.
    var next = Object.assign({}, root.controls)
    next[name] = Object.assign({}, next[name], { value: snapped })
    root.controls = next
    if (name === "zoom_absolute") {
      root._zoomHold = snapped
      root.status = Model.withZoom(root.status, snapped)
      zoomHold.restart()
    }
    root._pendingControl = { name: name, value: snapped }
    controlDebounce.restart()
  }

  function applyHelperResult(text) {
    var result = null
    try { result = JSON.parse(String(text || "")) } catch (error) { result = null }
    if (!result || typeof result !== "object") {
      root.connection = "error"
      return
    }
    var reconnecting = root.connection === "reconnecting" && reconnectTimer.running
    if (result.ok !== true) {
      // While re-enumerating, the camera vanishes for ~15 seconds.
      if (reconnecting) {
        root._sawDisconnect = true
        return
      }
      root.connection = String(result.error || "error")
      root.status = null
      return
    }
    if (reconnecting && !root._sawDisconnect) return
    root.device = String(result.device || "")
    // This answer is the first place the device is known, so read the controls
    // here instead of waiting up to 6 s for the next closed-panel refresh.
    // Passing `false` for active keeps it to that first read: with the panel
    // open, refresh() already reads on every tick.
    if (Model.startsControlRead(root._readingControls, root._writing(), false,
        root._controlsKnown, root._resetPending)) root.readControls()
    if (result.status !== undefined) {
      var decoded = Model.decodeStatus(result.status)
      if (decoded === null) {
        root.connection = "error"
        return
      }
      root.status = zoomHold.running ? Model.withZoom(decoded, root._zoomHold) : decoded
    }
    root.connection = "ready"
    reconnectTimer.stop()
  }

  PwObjectTracker { objects: root.micNode ? [root.micNode] : [] }

  onActiveChanged: if (active) refresh()

  Timer {
    id: refreshTimer
    interval: root.active ? 2000 : 6000
    repeat: true
    running: true
    triggeredOnStart: true
    onTriggered: root.refresh()
  }

  Timer {
    id: reconnectTimer
    interval: 1500
    repeat: true
    onTriggered: {
      root._reconnectTicks += 1
      if (root._reconnectTicks > 20) {
        reconnectTimer.stop()
        root.connection = "disconnected"
        return
      }
      root.refresh()
    }
  }

  Timer {
    id: controlDebounce
    interval: 120
    repeat: false
    onTriggered: {
      if (root._pendingControl === null) return
      if (setControlProcess.running) {
        controlDebounce.restart()
        return
      }
      var control = root._pendingControl
      root._pendingControl = null
      setControlProcess.command = ["v4l2-ctl", "-d", root.device, Model.setCtrlArg(control.name, control.value)]
      setControlProcess.running = true
    }
  }

  Timer {
    id: zoomHold
    interval: 2000
    repeat: false
  }

  Timer {
    // An ioctl on a camera that is dropping off the bus can hang; reap it so
    // the next poll starts clean.
    id: pollWatchdog
    interval: 5000
    repeat: false
    onTriggered: if (statusProcess.running) statusProcess.running = false
  }

  Timer {
    // No control read may run past its deadline. Checking on a tick instead of
    // one long timer keeps the deadline in Model.js, where it is tested.
    id: controlsWatchdog
    interval: 250
    repeat: true
    running: false
    onTriggered: {
      if (Model.controlReadTimedOut(root._controlsStartedAt, Date.now())) root.stopControlsRead()
    }
  }

  Process {
    id: statusProcess
    running: false
    command: []
    stdout: StdioCollector { id: statusStdout; waitForEnd: true }
    onExited: {
      pollWatchdog.stop()
      root.applyHelperResult(statusStdout.text)
    }
  }

  Process {
    id: sendProcess
    running: false
    command: []
    stdout: StdioCollector { id: sendStdout; waitForEnd: true }
    onExited: {
      root.applyHelperResult(sendStdout.text)
      root.sendNext()
    }
  }

  Process {
    id: controlsProcess
    running: false
    command: []
    stdout: StdioCollector { id: controlsStdout; waitForEnd: true }
    onExited: function(exitCode) {
      // A late exit of a killed read must not clear a newer read's fields.
      if (!Model.controlReadIsCurrent(root._controlsExitId, root._controlsReadId)) return
      var stopped = Model.controlReadStopped(root._controlsStopped, exitCode)
      // Clear this read's fields here, and only here; a new read gets new ids.
      root._controlsExitId = 0
      root._readingControls = false
      root._controlsStartedAt = 0
      root._controlsStopped = false
      controlsWatchdog.stop()
      if (exitCode === 0) {
        root.controls = Model.parseControls(controlsStdout.text)
        root._controlsKnown = true
        root._controlsFailed = false
        // resetDefaults clears the pending flag itself when it applies, and
        // keeps it while it still needs a read.
        if (root._resetPending) root.resetDefaults()
      } else {
        // Only a deadline stop marks the controls failed; other exits keep the
        // last controls usable, as before the deadline existed. Only a stop
        // leaves the controls unknown, so a closed panel reads again.
        root._controlsFailed = Model.controlReadFailed(stopped, exitCode)
        if (stopped) root._controlsKnown = false
        // A reset waiting on this read stays pending; the next 2/6 s poll
        // retries it. Starting another read here would spin when v4l2-ctl
        // fails at once (for example, a disconnected camera).
      }
      // The read requested while this one was running starts now, after the
      // process is really gone.
      if (root._controlsReadPending && !root._writing() && !root._readingControls) {
        root._controlsReadPending = false
        root.readControls()
      }
    }
  }

  Process {
    id: resetControlsProcess
    running: false
    command: []
    onExited: root.readControls()
  }

  Process {
    id: setControlProcess
    running: false
    command: []
    stderr: StdioCollector { id: setControlStderr; waitForEnd: true }
    onExited: function(exitCode) {
      root.lastError = exitCode === 0 ? "" : String(setControlStderr.text || "").trim()
      // Auto modes flip other controls' inactive flags; read them back.
      root.readControls()
    }
  }
}
