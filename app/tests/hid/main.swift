import Foundation

// The detector, button and touch handlers, and mapping engine are production code. Keep desktop side
// effects out of the replay, including logging synthetic button presses to the user's log.
var messages = [String]()
func rmDebug(_ message: String) { messages.append(message) }
func L(_ key: String) -> String { key }
final class MenuBarManager {}
enum Brightness {
    static let syntheticEventMarker: Int64 = 0x53524D42
    static func restoreIfDimmed() {}
}
enum Keys {
    static func synthesize(_ combo: String) { preconditionFailure("unexpected desktop input") }
    static func holdBegin(_ combo: String) -> KeyMap.Combo? { preconditionFailure("unexpected held key") }
    static func holdRepeat(_ combo: KeyMap.Combo) { preconditionFailure("unexpected key repeat") }
    static func holdEnd(_ combo: KeyMap.Combo) { preconditionFailure("unexpected key release") }
}
enum Spaces { static func switchSpace(_ delta: Int) {} }
enum VoiceDictationAdmission { case accepted, busy, misconfigured, unavailable }
final class Recorder: ActionExecutor {
    var actions = [Action]()
    func execute(_ action: Action, payload: EventPayload?) { actions.append(action) }
}

// Inventory runs after a delay and enqueues a separate main-queue job per interface.
// A single CLI run-loop turn can finish between those two steps.
func waitForInventory(_ ready: () -> Bool) {
    let deadline = Date(timeIntervalSinceNow: 2)
    while !ready() && Date() < deadline { drain(0.01) }
}

checkPointerCoexistence()

let menu = MenuBarManager()
let cursor = CursorController()
let handler = RemoteInputHandler(cursorController: cursor, menuBarManager: menu)
let touchHandler = TouchHandler(cursorController: cursor)
handler.touchHandler = touchHandler
handler.onButtonActivity = { touchHandler.tryReconnectTrackpad() }
let recorder = Recorder()
let config = try ConfigLoader.load("""
{ "settings": { "defaultMode": "global" }, "appProfiles": { "default": "global" },
  "modes": { "global": { "button.playPause": { "action": "media", "key": "playPause" } } } }
""")
handler.controller = Controller(engine: MappingEngine(config: config), executor: recorder)
var physical = [Bool]()
handler.onPhysicalButtonStateChanged = { button, pressed in
    precondition(button == "playPause")
    physical.append(pressed)
}
var connections = [Bool]()
let detector = RemoteDetector(openInterface: handler.openRemoteInterface) { event in
    switch event {
    case .added: break
    case let .removed(device, _): handler.removeRemoteDevice(device)
    case .reset: handler.removeAllRemoteDevices()
    }
    connections.append(event.isConnected)
}

setRemoteSurfacesAvailable(false)
touchHandler.tryReconnectTrackpad()
check(touchHandler.surfaceDimensions == nil, "the Mac's built-in and Magic Trackpads are left alone")
detector.startDetection()
check(discoveryCount() == 0 && connections.isEmpty, "denied Input Monitoring blocks discovery")
grantAccess()
detector.stopDetection()
detector.startDetection()
check(discoveryCount() == 1 && usesIndependentDevices(), "granted access starts independent discovery")
reportMatch(unsupported)
drain()
check(connections == [false] && openAttempts(unsupported) == 1 &&
      messages.contains { $0.contains("IOReturn=0xE00002C7") && $0.contains("product=0x315") },
      "an unsupported sibling is logged and does not announce a connection")
waitForInventory { openAttempts(buttons) > 0 }
check(connections == [false, true] && openAttempts(buttons) == 2 && openAttempts(keyboard) == 0,
      "startup finds the usable remote, retries it shared and leaves the other Apple device alone")
reportMatch(buttons)
drain()
check(openAttempts(buttons) == 2 && connections.count == 2, "duplicate matches keep the original registration")
drain(0.8)  // Allow the real wake-handshake suppression window to expire.
setRemoteSurfacesAvailable(true)
pressPlayPause()
drain()
check(physical == [true, false] && recorder.actions == [.media(key: "playPause")], "physical button edges reach the configured mapping")
check(startCount(0) == 1, "button activity finds a late clickpad without restarting")
setInterfacePresent(buttons, false)
drain()
check(connections.last == false, "removing the usable interface disconnects even with the unsupported sibling present")
setInterfacePresent(buttons, true)
drain(0.85)
pressPlayPause()
drain()
check(connections == [false, true, false, true] && physical == [true, false, true, false] &&
      recorder.actions.count == 2, "a hot-plugged remote resumes button input without relaunch")
setInterfacePresent(buttons, false)
setInterfacePresent(buttons, true)
detector.stopDetection()
drain()
check(connections == [false, true, false, true, false] && openAttempts(buttons) == 4,
      "queued callbacks cannot reopen a stopped detector")

// Cold start with the customer's 0x0315 consumer control and digitizer, plus a
// failing sensor. Check the actual open options even if the OS accepts a seize.
allowExclusiveButtons()
setInterfacePresent(digitizer, true)
let priorButtonSeizes = exclusiveAttempts(buttons)
detector.startDetection()
waitForInventory { openAttempts(digitizer) > 0 && exclusiveAttempts(buttons) > priorButtonSeizes }
check(openAttempts(digitizer) == 1 && exclusiveAttempts(digitizer) == 0,
      "the clickpad digitizer stays shared with MultitouchSupport")
check(exclusiveAttempts(buttons) == priorButtonSeizes + 1 && exclusiveAttempts(unsupported) == 0,
      "the button interface retains exclusive access and the sensor stays shared")
drain(0.8)

var contacts = [Int]()
touchHandler.onRawTouch = { contacts.append($0.count) }
send([touch(1, MTTouchStateMakeTouch, 0.5, 0.5)])
pressPlayPause()
send([touch(1, MTTouchStateTouching, 0.7, 0.5)])
send([])
drain()
check(contacts == [1, 1, 0] && cursor.moves > 0 && cursor.clicks == 0 &&
      recorder.actions.count == 3 && physical.suffix(2) == [true, false],
      "a mapped button during a centre stroke preserves pointer motion and demo contacts")

setInterfacePresent(digitizer, false)
setRemoteSurfacesAvailable(false)
touchHandler.tryReconnectTrackpad()
drain()
check(connections.last == true && touchHandler.surfaceDimensions == nil,
      "retiring the touch surface leaves the button interface connected")
replaceFirstService()
setRemoteSurfacesAvailable(true)
setInterfacePresent(digitizer, true)
drain()
pressPlayPause()
drain()
check(startCount(2) == 1 && openAttempts(digitizer) == 2 && exclusiveAttempts(digitizer) == 0,
      "the replacement clickpad is rediscovered without ever seizing it")
ring(2, from: 2)
send([], from: 2)
drain()
check(cursor.wheels > 0 && cursor.clicks == 0 && recorder.actions.count == 4,
      "ring scrolling and mapped buttons both work after clickpad reconnection")

var selectEdges = [Bool]()
handler.onPhysicalButtonStateChanged = { button, pressed in
    precondition(button == "select")
    selectEdges.append(pressed)
}
let movesBeforeClick = cursor.moves
setSelectPressed(buttons, true)
send([touch(3, MTTouchStateMakeTouch, 0.5, 0.5)], from: 2)
send([touch(3, MTTouchStateTouching, 0.7, 0.5)], from: 2)
send([], from: 2)
setSelectPressed(buttons, false)
drain(0.3)
check(cursor.moves == movesBeforeClick && cursor.clicks == 1 && !cursor.isClickActive,
      "a physical centre click suppresses incidental motion and produces one click")
send([touch(4, MTTouchStateMakeTouch, 0.5, 0.5)], from: 2)
send([touch(4, MTTouchStateTouching, 0.7, 0.5)], from: 2)
send([], from: 2)
check(cursor.moves > movesBeforeClick, "the next centre stroke moves the pointer again")

setSelectPressed(buttons, true)
setInterfacePresent(buttons, false)
drain(0.6)
check(connections.last == true && selectEdges == [true, false, true, false] &&
      !cursor.isClickActive && !cursor.isDragging && cursor.clicks == 1,
      "losing the button interface mid-click cannot freeze or drag a still-connected clickpad")
let movesAfterRemoval = cursor.moves
send([touch(5, MTTouchStateMakeTouch, 0.5, 0.5)], from: 2)
send([touch(5, MTTouchStateTouching, 0.7, 0.5)], from: 2)
send([], from: 2)
check(cursor.moves > movesAfterRemoval, "the surviving clickpad still moves after an interrupted click")

setInterfacePresent(buttons, true)
setInterfacePresent(peerButtons, true)
drain(0.85)
selectEdges.removeAll()
setSelectPressed(buttons, true)
setSelectPressed(peerButtons, true)
setInterfacePresent(buttons, false)
drain()
check(cursor.isClickActive && selectEdges == [true],
      "a peer holding Select keeps its press when the first remote loses its buttons")
setSelectPressed(peerButtons, false)
drain(0.3)
check(!cursor.isClickActive && selectEdges == [true, false] && cursor.clicks == 2,
      "the peer releases Select once, without a duplicate click or stuck drag")
// A normal Select release intentionally leaves a drag active. Its owner can then
// disappear without another Select edge, while a sibling digitizer stays connected.
setInterfacePresent(buttons, true)
drain(0.85)
setSelectPressed(buttons, true)
drain(0.6)
setSelectPressed(buttons, false)
drain(0.15)
check(cursor.isDragging && cursor.downs == 1 && cursor.ups == 0,
      "sticky drag survives a normal Select release")
setInterfacePresent(peerButtons, false)
drain()
check(cursor.isDragging && cursor.ups == 0, "disconnecting an unrelated peer keeps the drag")
setInterfacePresent(buttons, false)
drain()
check(!cursor.isDragging && cursor.ups == 1 && connections.last == true,
      "losing the drag owner after Select-up releases the mouse with the digitizer still connected")
setInterfacePresent(buttons, true)
drain(0.85)
setSelectPressed(buttons, true)
handler.setPointerEnabled(false)
handler.setPointerEnabled(true)
drain(0.6)
setSelectPressed(buttons, false)
check(!cursor.isClickActive && !cursor.isDragging && cursor.clicks == 2 && cursor.downs == 1,
      "a permission change disarms the pending hold without replaying a click")
handler.setPointerEnabled(false)
setSelectPressed(buttons, true)
drain(0.6)
handler.setPointerEnabled(true)
setSelectPressed(buttons, false)
check(cursor.clicks == 2 && cursor.downs == 1,
      "a press begun without access cannot click or drag on regrant")
setSelectPressed(buttons, true)
drain(0.6)
setSelectPressed(buttons, false)
handler.setPointerEnabled(false)
handler.setPointerEnabled(true)
check(!cursor.isDragging && cursor.downs == 2 && cursor.ups == 2,
      "losing access clears a carried drag exactly once")
setSelectPressed(buttons, true)
setSelectPressed(buttons, false)
drain(0.15)
check(cursor.clicks == 3 && !cursor.isClickActive, "fresh clicks resume after regrant")
// A peer can join within the handshake suppression window. Its release is
// still responsible for ending a press that was already active on the first device.
setSelectPressed(buttons, true)
setInterfacePresent(peerButtons, true)
drain()
setSelectPressed(peerButtons, true)
setSelectPressed(buttons, false)
setSelectPressed(peerButtons, false)
drain(0.6)
check(!cursor.isClickActive && !cursor.isDragging && cursor.clicks == 4 && cursor.downs == 2,
      "a newly connected peer can finish an existing press during its handshake window")
setSelectPressed(buttons, true)
drain(0.6)
setSelectPressed(buttons, false)
setSelectPressed(buttons, true)
setSelectPressed(buttons, false)
drain(0.15)
check(cursor.downs == 3 && cursor.ups == 3 && !cursor.isDragging && cursor.clicks == 4,
      "a deliberate drop produces one mouse-up without another click")
detector.stopDetection()
check(cursor.ups == 3, "reset cannot double-release the mouse")
touchHandler.stop()
