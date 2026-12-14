import Cocoa
import CoreGraphics
import IOKit.hidsystem

/// The HID handler resolves bindings on main. The event tap only reads the resulting
/// snapshot. No mapping, permission checks, logging or synchronous UI work on the tap.
final class MediaKeyFilter {
    private let lock = NSLock()
    private var recent: (button: String, time: UInt64)?

    func record(_ button: String, at now: UInt64 = DispatchTime.now().uptimeNanoseconds,
                hasBinding: (String) -> Bool) {
        let isMedia = ["playPause", "nextTrack", "prevTrack", "volumeUp", "volumeDown", "mute"]
            .contains(button)
        let mapped = isMedia && ["", ".double", ".triple", ".hold", ".hold2", ".hold3"]
            .contains { hasBinding("button." + button + $0) }
        lock.lock()
        recent = mapped ? (button, now) : nil
        lock.unlock()
    }

    func shouldConsume(_ event: CGEvent, at now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        lock.lock()
        let match = recent
        lock.unlock()
        // NX_SYSDEFINED also carries mouse button changes. With no recent bound
        // remote press, pass every event through without converting it to NSEvent.
        guard let match, now >= match.time, now - match.time < 300_000_000,
              event.getIntegerValueField(.eventSourceUserData) != Brightness.syntheticEventMarker,
              let ns = NSEvent(cgEvent: event), ns.type == .systemDefined,
              ns.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS,
              (ns.data1 >> 8) & 0xff == 0x0a else { return false }
        switch Int32((ns.data1 >> 16) & 0xffff) {
        case NX_KEYTYPE_PLAY: return match.button == "playPause"
        case NX_KEYTYPE_NEXT, NX_KEYTYPE_FAST: return match.button == "nextTrack"
        case NX_KEYTYPE_PREVIOUS, NX_KEYTYPE_REWIND: return match.button == "prevTrack"
        case NX_KEYTYPE_SOUND_UP: return match.button == "volumeUp"
        case NX_KEYTYPE_SOUND_DOWN: return match.button == "volumeDown"
        case NX_KEYTYPE_MUTE: return match.button == "mute"
        default: return false
        }
    }
}

final class MediaKeyInterceptor {
    enum MediaKeyType {
        case playPause, next, previous, volumeUp, volumeDown, mute
    }

    private var eventTap: CFMachPort?
    private var wakeObserver: NSObjectProtocol?
    private var healthTimer: Timer?
    private(set) var filter = MediaKeyFilter()

    func start() {
        guard eventTap == nil else { return }
        let snapshot = filter
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(NX_SYSDEFINEDMASK),
            callback: { _, type, event, refcon in
                guard type.rawValue == NX_SYSDEFINED, let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                let filter = Unmanaged<MediaKeyFilter>.fromOpaque(refcon).takeUnretainedValue()
                return filter.shouldConsume(event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(snapshot).toOpaque()
        ) else {
            rmDebug("❌ MediaKeyInterceptor: CGEvent.tapCreate FAILED — check Accessibility permission")
            return
        }
        eventTap = tap
        // The WindowServer waits for a filtering tap. Never service this one on
        // the same run loop as permission dialogs, device discovery or rendering.
        let thread = Thread {
            withExtendedLifetime(snapshot) {
                guard CFMachPortIsValid(tap),
                      let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
                else { return }
                let loop = CFRunLoopGetCurrent()
                CFRunLoopAddSource(loop, source, .defaultMode)
                while CFMachPortIsValid(tap) {
                    autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 1, true) }
                }
                CFRunLoopRemoveSource(loop, source, .defaultMode)
            }
        }
        thread.name = "com.hypervibe.media-event-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        CGEvent.tapEnable(tap: tap, enable: true)
        rmDebug("✅ MediaKeyInterceptor: event tap installed and enabled")

        // A timed-out tap must fail open. Limit retries to one per health check.
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.ensureEnabled() }
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.ensureEnabled() }
    }

    private func ensureEnabled() {
        guard let tap = eventTap else { return }
        if !CFMachPortIsValid(tap) {
            stop()
            if AXIsProcessTrusted() { start() }
        } else if !CGEvent.tapIsEnabled(tap: tap), AXIsProcessTrusted() {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    func stop() {
        healthTimer?.invalidate()
        healthTimer = nil
        if let obs = wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        wakeObserver = nil
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        eventTap = nil
        filter = MediaKeyFilter()
    }

    deinit { stop() }
}
