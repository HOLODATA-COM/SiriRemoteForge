import CoreGraphics

/// Quartz's default suppression window restarts on every posted event. A stream
/// of pointer moves, wheel events or repeated keys can outlast a physical click.
/// Configure our own sources only, including the separate synthetic drag state.
enum RemoteEventSource {
    static func make(_ state: CGEventSourceStateID = .combinedSessionState) -> CGEventSource? {
        guard let source = CGEventSource(stateID: state) else { return nil }
        source.localEventsSuppressionInterval = 0
        let local: CGEventFilterMask = [
            .permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents
        ]
        source.setLocalEventsFilterDuringSuppressionState(
            local, state: .eventSuppressionStateSuppressionInterval
        )
        source.setLocalEventsFilterDuringSuppressionState(
            local, state: .eventSuppressionStateRemoteMouseDrag
        )
        return source
    }

    private static let pointer = make()

    static func mouse(_ type: CGEventType, at point: CGPoint,
                      button: CGMouseButton = .left) -> CGEvent? {
        guard let pointer else { return nil }
        return CGEvent(mouseEventSource: pointer, mouseType: type,
                       mouseCursorPosition: point, mouseButton: button)
    }

    static func scroll(x: Int32, y: Int32) -> CGEvent? {
        guard let pointer else { return nil }
        return CGEvent(scrollWheelEvent2Source: pointer, units: .pixel, wheelCount: 2,
                       wheel1: y, wheel2: x, wheel3: 0)
    }

    static func auxiliary(_ event: CGEvent?) -> CGEvent? {
        guard let event, let pointer else { return nil }
        event.setSource(pointer)
        return event
    }
}
