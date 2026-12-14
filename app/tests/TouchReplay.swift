import AppKit

// Record the effects of production touch callbacks without posting desktop input.
enum ContinuousScrollPhase { case began, changed, ended }
final class CursorController {
    var isClickActive = false, isDragging = false
    var wheels = 0, moves = 0, clicks = 0
    var phases: [ContinuousScrollPhase] = []
    var downs = 0, ups = 0
    func mouseDown() -> Bool { downs += 1; return true }
    func mouseUp() { ups += 1 }
    func resetMoveAccumulator() {}
    func performClick() { clicks += 1 }
    func moveCursor(deltaX: CGFloat, deltaY: CGFloat) { moves += 1 }
    func scroll(deltaX: Int32, deltaY: Int32) { wheels += 1 }
    func scrollContinuousHorizontal(deltaX: Int32, phase: ContinuousScrollPhase) { phases.append(phase) }
}

private var frameTime = 0.0
func send(_ contacts: [MTTouch], from handle: Int32 = 0) {
    frameTime += 0.016
    var contacts = contacts
    contacts.withUnsafeMutableBufferPointer { emitFrame(handle, $0.baseAddress, $0.count, frameTime) }
}
func touch(_ id: Int32, _ state: MTTouchState, _ x: Double, _ y: Double) -> MTTouch {
    var t = MTTouch()
    t.fingerID = id
    t.pathIndex = id
    t.state = state
    t.normalizedVector.position = MTPoint(x: Float(x), y: Float(y))
    return t
}
func ring(_ id: Int32, from handle: Int32 = 0, firstState: MTTouchState = MTTouchStateMakeTouch) {
    for frame in 0...48 {
        let angle = Double(frame) * .pi / 24
        send([touch(id, frame == 0 ? firstState : MTTouchStateTouching,
                    0.5 + 0.45 * cos(angle), 0.5 + 0.45 * sin(angle))], from: handle)
    }
}
func drain(_ seconds: TimeInterval = 0.02) {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
}
func check(_ passed: Bool, _ message: String) {
    guard passed else {
        FileHandle.standardError.write(Data("FAIL \(message)\n".utf8))
        exit(1)
    }
    print("PASS \(message)")
}
