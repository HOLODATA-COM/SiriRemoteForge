import Foundation

// The detector, button handler and mapping engine are production code. Keep desktop side
// effects out of the replay, including logging synthetic button presses to the user's log.
var messages = [String]()
func rmDebug(_ message: String) { messages.append(message) }
func L(_ key: String) -> String { key }
final class MenuBarManager {}
final class TouchHandler { var circularMotionRevision: UInt64 = 0 }
final class CursorController {
    var isClickActive = false, isDragging = false
    func mouseUp() {}
    func mouseDown() {}
    func performClick() {}
}
enum Brightness { static func restoreIfDimmed() {} }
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
func drain(_ seconds: TimeInterval = 0.02) {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
}
func check(_ ok: Bool, _ description: String) {
    precondition(ok, description)
    print("PASS \(description)")
}
let menu = MenuBarManager()
let handler = RemoteInputHandler(cursorController: CursorController(), menuBarManager: menu)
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
drain(0.65)  // Cold-start inventory must also find a device paired before launch.
check(connections == [false, true] && openAttempts(buttons) == 2 && openAttempts(keyboard) == 0,
      "startup finds the usable remote, retries it shared and leaves the other Apple device alone")
reportMatch(buttons)
drain()
check(openAttempts(buttons) == 2 && connections.count == 2, "duplicate matches keep the original registration")
drain(0.8)  // Allow the real wake-handshake suppression window to expire.
pressPlayPause()
drain()
check(physical == [true, false] && recorder.actions == [.media(key: "playPause")], "physical button edges reach the configured mapping")
unplugButtons()
drain()
check(connections.last == false, "removing the usable interface disconnects even with the unsupported sibling present")
plugButtons()
drain(0.85)
pressPlayPause()
drain()
check(connections == [false, true, false, true] && physical == [true, false, true, false] &&
      recorder.actions.count == 2, "a hot-plugged remote resumes button input without relaunch")
unplugButtons()
plugButtons()
detector.stopDetection()
drain()
check(connections == [false, true, false, true, false] && openAttempts(buttons) == 4,
      "queued callbacks cannot reopen a stopped detector")
