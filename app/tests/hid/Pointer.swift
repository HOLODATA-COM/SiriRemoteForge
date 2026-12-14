import AppKit
import IOKit.hidsystem

// Exercise Quartz event construction without posting any input or installing a tap.
func checkPointerCoexistence() {
    func permitsMouse(_ event: CGEvent?) -> Bool {
        guard let event, let source = CGEventSource(event: event) else { return false }
        return source.localEventsSuppressionInterval == 0 &&
            source.getLocalEventsFilterDuringSuppressionState(
                .eventSuppressionStateSuppressionInterval
            ).contains(.permitLocalMouseEvents) &&
            source.getLocalEventsFilterDuringSuppressionState(
                .eventSuppressionStateRemoteMouseDrag
            ).contains(.permitLocalMouseEvents)
    }
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp,
                 .rightMouseDown, .rightMouseUp] {
        let button: CGMouseButton = type == .rightMouseDown || type == .rightMouseUp ? .right : .left
        let event = RemoteEventSource.mouse(type, at: CGPoint(x: 50, y: 100), button: button)
        check(event?.type == type && permitsMouse(event), "pointer event \(type.rawValue) allows local clicks")
    }
    let wheel = RemoteEventSource.scroll(x: 6, y: -8)
    check(permitsMouse(wheel) && wheel?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -8
          && wheel?.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 6,
          "scrolling retains both axes and allows physical clicks")
    for state in [CGEventSourceStateID.hidSystemState, .combinedSessionState] {
        let key = CGEvent(keyboardEventSource: RemoteEventSource.make(state), virtualKey: 123, keyDown: true)
        check(permitsMouse(key), "repeated keys allow the local mouse (source \(state.rawValue))")
    }

    func systemEvent(_ subtype: Int16, _ code: Int32, down: Bool = true) -> CGEvent {
        let data = Int(code) << 16 | (down ? 0xa00 : 0xb00)
        return NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [],
                                  timestamp: 1, windowNumber: 0, context: nil,
                                  subtype: subtype, data1: data, data2: -1)!.cgEvent!
    }
    let play = systemEvent(8, NX_KEYTYPE_PLAY)
    let auxiliary = RemoteEventSource.auxiliary(systemEvent(8, NX_KEYTYPE_SOUND_UP))
    let expected = (Int(NX_KEYTYPE_SOUND_UP) << 16) | 0xa00
    check(permitsMouse(auxiliary) && auxiliary.flatMap { NSEvent(cgEvent: $0) }?.data1 == expected,
          "media events preserve the key and allow local input")
    let filter = MediaKeyFilter()
    let start: UInt64 = 1_000_000_000
    filter.record("playPause", at: start) { $0 == "button.playPause.hold2" }
    let mouse = systemEvent(7, NX_KEYTYPE_PLAY)
    let release = systemEvent(8, NX_KEYTYPE_PLAY, down: false)
    check(!filter.shouldConsume(mouse, at: start) && !filter.shouldConsume(release, at: start),
          "mouse system events and key releases always pass through")
    check(filter.shouldConsume(play, at: start) && !filter.shouldConsume(play, at: start + 300_000_000)
          && !filter.shouldConsume(systemEvent(8, NX_KEYTYPE_NEXT), at: start),
          "only the matching bound media press is consumed for 300 ms")
    // A busy main run loop must not block an unrelated mouse event.
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInteractive).async {
        for _ in 0..<1000 {
            if filter.shouldConsume(mouse, at: start) { return }
        }
        done.signal()
    }
    check(done.wait(timeout: .now() + 2) == .success,
          "a burst of mouse events passes while the main thread is blocked")
    filter.record("playPause", at: start) { _ in false }
    check(!filter.shouldConsume(play, at: start), "unbound keys pass through")
}
