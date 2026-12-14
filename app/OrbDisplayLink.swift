// Screen-synchronized clock for the active particle orb. No timers, no fixed 120 Hz ceiling.
import AppKit
import CoreVideo
import QuartzCore

enum OrbRefreshPolicy {
    static func maximumRate(_ reported: Int) -> Int { reported > 0 ? reported : 60 }
}

/// Main-thread statistics measure callbacks and drawing elapsed time, not physical presentation.
struct OrbFrameStatistics {
    var startedAt: CFTimeInterval
    private(set) var ticks = 0
    private(set) var draws = 0
    private(set) var delayedIntervals = 0
    private(set) var longestInterval: Double = 0
    private(set) var longestDraw: Double = 0
    private var lastTick: CFTimeInterval?

    init(startedAt: CFTimeInterval) { self.startedAt = startedAt }

    mutating func tick(at time: CFTimeInterval, rate: Int) {
        if let lastTick {
            let gap = max(0, time - lastTick)
            longestInterval = max(longestInterval, gap)
            if gap > 1.5 / Double(rate) { delayedIntervals += 1 }
        }
        lastTick = time
        ticks += 1
    }

    mutating func draw(duration: Double) {
        draws += 1
        longestDraw = max(longestDraw, duration)
    }

    func summary(at time: CFTimeInterval, rate: Int) -> String {
        let elapsed = max(0.001, time - startedAt)
        return String(format: "orb-frames target=%d callbacks=%.1fHz draws=%.1fHz late=%d maxGap=%.2fms maxDrawWall=%.2fms",
                      rate, Double(ticks) / elapsed, Double(draws) / elapsed,
                      delayedIntervals, longestInterval * 1_000, longestDraw * 1_000)
    }
}

/// A CV callback must never queue an unbounded pile of frames behind a busy main thread.
private final class OrbPendingFrame: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !pending else { return false }
        pending = true
        return true
    }
    func release() { lock.lock(); pending = false; lock.unlock() }
}

final class OrbDisplayLink: NSObject {
    private weak var view: NSView?
    var onFrame: (() -> Void)?
    private var wanted = false
    private var caLink: AnyObject?
    private var cvLink: CVDisplayLink?
    private var generation = UUID()
    private var observers: [NSObjectProtocol] = []
    private var displayID: CGDirectDisplayID?
    private(set) var requestedRate = 60
    var isRunning: Bool { wanted && (caLink != nil || cvLink != nil) }
    private var statistics = OrbFrameStatistics(startedAt: 0)

    init(view: NSView) {
        self.view = view
        super.init()
        for name in [NSWindow.didChangeScreenNotification,
                     NSApplication.didChangeScreenParametersNotification] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] notification in
                guard let self else { return }
                if let window = notification.object as? NSWindow,
                   window !== self.view?.window { return }
                self.reconcile()
            })
        }
    }

    deinit {
        stop()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func start() { wanted = true; reconcile() }
    func stop() { wanted = false; invalidate() }
    func viewMovedToWindow() { reconcile(force: true) }

    func recordDraw(duration: Double) {
        if caLink != nil || cvLink != nil { statistics.draw(duration: duration) }
    }

    private func reconcile(force: Bool = false) {
        guard wanted, let view, let screen = view.window?.screen else {
            invalidate()
            return
        }
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let rate = OrbRefreshPolicy.maximumRate(screen.maximumFramesPerSecond)
        guard force || (caLink == nil && cvLink == nil) || id != displayID
                || rate != requestedRate else { return }
        invalidate()
        displayID = id
        requestedRate = rate
        statistics = OrbFrameStatistics(startedAt: CACurrentMediaTime())
        if #available(macOS 14.0, *) {
            // NSView's link follows its display and suspends callbacks while off-display/hidden.
            // Equal endpoints request maximum cadence rather than ProMotion's default lower rate.
            let link = view.displayLink(target: self, selector: #selector(step(_:)))
            let hz = Float(rate)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
            caLink = link
            link.add(to: .main, forMode: .common)
        } else {
            startLegacyLink(displayID: id)
        }
        rmDebug("orb-clock display=\(id.map(String.init) ?? "unknown") maximum=\(rate)Hz backend=\(caLink != nil ? "AppKit" : "CoreVideo")")
    }

    // The deprecated CoreVideo API is confined to macOS 13; modern systems use AppKit above.
    @available(macOS, introduced: 13.0, obsoleted: 14.0)
    private func startLegacyLink(displayID: CGDirectDisplayID?) {
        guard let displayID else { return }
        var reference: CVDisplayLink?
        guard CVDisplayLinkCreateWithCGDisplay(displayID, &reference) == kCVReturnSuccess,
              let link = reference else {
            rmDebug("orb-clock failed to create screen display link")
            return
        }
        let token = generation
        let pending = OrbPendingFrame()
        CVDisplayLinkSetOutputHandler(link) { [weak self] _, _, _, _, _ in
            guard pending.claim() else { return kCVReturnSuccess }
            DispatchQueue.main.async { [weak self] in
                defer { pending.release() }
                guard let self, self.generation == token else { return }
                self.tick()
            }
            return kCVReturnSuccess
        }
        cvLink = link
        if CVDisplayLinkStart(link) != kCVReturnSuccess {
            cvLink = nil
            rmDebug("orb-clock failed to start screen display link")
        }
    }

    private func invalidate() {
        generation = UUID() // Invalidate already-queued macOS 13 main-thread hops.
        if caLink != nil || cvLink != nil {
            let now = CACurrentMediaTime()
            if now - statistics.startedAt >= 0.5 {
                rmDebug(statistics.summary(at: now, rate: requestedRate))
            }
        }
        if #available(macOS 14.0, *), let link = caLink as? CADisplayLink { link.invalidate() }
        caLink = nil
        if let link = cvLink { CVDisplayLinkStop(link) }
        cvLink = nil
        displayID = nil
    }

    @objc private func step(_ sender: Any) { tick() }

    private func tick() {
        guard wanted, caLink != nil || cvLink != nil else { return }
        let now = CACurrentMediaTime()
        statistics.tick(at: now, rate: requestedRate)
        onFrame?()
        if now - statistics.startedAt >= 2 {
            rmDebug(statistics.summary(at: now, rate: requestedRate))
            statistics = OrbFrameStatistics(startedAt: now)
        }
    }
}
