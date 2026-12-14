//
//  ThinkingOrbCanvasView.swift
//  HyperVibe
//
//  Thin AppKit renderer around ThinkingOrbEngine. The geometry, depth shading and painter order
//  remain upstream-compatible; HyperVibe adds interruptible per-dot motion and a live acoustic
//  envelope for the listening wave.
//

import AppKit
import QuartzCore

enum ThinkingOrbSymbolGeometry {
    /// Turns the configured SF Symbol into a dotted target pose. The image is only a mask: the
    /// renderer still draws the same independent particles used by the listening sphere, and the
    /// normal interruptible transition engine moves those particles into this silhouette.
    static func systemSymbolFrame(_ symbolName: String,
                                  time: Double,
                                  center: Double = 37,
                                  extent: Double = 60) -> ThinkingOrbFrame {
        let pixelSize = 96
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return ThinkingOrbFrame(dots: [], lines: []) }

        let configuration = NSImage.SymbolConfiguration(pointSize: 64, weight: .medium)
        guard let image = NSImage(systemSymbolName: symbolName,
                                  accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            return ThinkingOrbFrame(dots: [], lines: [])
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.clear(CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
        let available = 84.0
        let sourceSize = image.size
        let scale = min(available / max(1, sourceSize.width),
                        available / max(1, sourceSize.height))
        let drawSize = NSSize(width: sourceSize.width * scale,
                              height: sourceSize.height * scale)
        let drawRect = NSRect(x: (Double(pixelSize) - drawSize.width) / 2,
                              y: (Double(pixelSize) - drawSize.height) / 2,
                              width: drawSize.width, height: drawSize.height)
        image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        var dots: [ThinkingOrbDot] = []
        var ordinal = 0
        // A four-pixel lattice produces roughly the listening sphere's 134 particles for the
        // default symbols. A tiny deterministic offset prevents the result looking like pixels.
        for pixelY in stride(from: 6, to: pixelSize - 5, by: 4) {
            for pixelX in stride(from: 6, to: pixelSize - 5, by: 4) {
                guard let color = bitmap.colorAt(x: pixelX, y: pixelY),
                      color.alphaComponent >= 0.14 else { continue }
                let individuality = sin(Double(ordinal) * 2.399)
                let jitterX = 0.28 * sin(Double(ordinal) * 1.731)
                let jitterY = 0.28 * cos(Double(ordinal) * 2.117)
                let x = center + (Double(pixelX) - Double(pixelSize) / 2)
                    / available * extent + jitterX
                let y = center + (Double(pixelY) - Double(pixelSize) / 2)
                    / available * extent + jitterY
                dots.append(ThinkingOrbDot(
                    x: x, y: y, z: individuality * 0.04,
                    r: 0.91 + 0.09 * sin(time * 1.2 + Double(ordinal) * 0.43),
                    white: 0.12 + 0.10 * (individuality + 1) / 2,
                    alpha: min(1, 0.72 + Double(color.alphaComponent) * 0.28)
                ))
                ordinal += 1
            }
        }
        dots.sort { $0.z < $1.z }
        return ThinkingOrbFrame(dots: dots, lines: [])
    }

    static func frame(success: Bool, time: Double,
                      center: Double = 32) -> ThinkingOrbFrame {
        let offset = center - 32
        let paths: [(CGPoint, CGPoint, Int)] = success
            ? [(CGPoint(x: 14 + offset, y: 34 + offset),
                CGPoint(x: 27 + offset, y: 46 + offset), 18),
               (CGPoint(x: 27 + offset, y: 46 + offset),
                CGPoint(x: 51 + offset, y: 18 + offset), 34)]
            : [(CGPoint(x: 18 + offset, y: 18 + offset),
                CGPoint(x: 46 + offset, y: 46 + offset), 28),
               (CGPoint(x: 46 + offset, y: 18 + offset),
                CGPoint(x: 18 + offset, y: 46 + offset), 28)]
        var dots: [ThinkingOrbDot] = []
        var ordinal = 0
        for (pathIndex, path) in paths.enumerated() {
            for index in 0..<path.2 where pathIndex == 0 || index > 0 {
                let fraction = Double(index) / Double(max(1, path.2 - 1))
                let x = Double(path.0.x) + (Double(path.1.x) - Double(path.0.x)) * fraction
                let y = Double(path.0.y) + (Double(path.1.y) - Double(path.0.y)) * fraction
                let individuality = sin(Double(ordinal) * 2.399)
                dots.append(ThinkingOrbDot(
                    x: x, y: y, z: individuality * 0.025,
                    r: 1.02 + 0.10 * sin(time * 0.9 + Double(ordinal) * 0.47),
                    white: 0.12 + 0.10 * (individuality + 1) / 2
                ))
                ordinal += 1
            }
        }
        dots.sort { $0.z < $1.z }
        return ThinkingOrbFrame(dots: dots, lines: [])
    }

    static func copyFrame(time: Double, center: Double = 32) -> ThinkingOrbFrame {
        let offset = center - 32
        var dots: [ThinkingOrbDot] = []
        var ordinal = 0
        appendRoundedSquare(center: CGPoint(x: 27.5 + offset, y: 27.5 + offset), halfSize: 12.5,
                            count: 38, alpha: 0.56, white: 0.30,
                            time: time, ordinal: &ordinal, dots: &dots)
        appendRoundedSquare(center: CGPoint(x: 37.5 + offset, y: 37.5 + offset), halfSize: 12.5,
                            count: 42, alpha: 1, white: 0.12,
                            time: time, ordinal: &ordinal, dots: &dots)
        dots.sort { $0.z < $1.z }
        return ThinkingOrbFrame(dots: dots, lines: [])
    }

    private static func appendRoundedSquare(center: CGPoint,
                                            halfSize: Double,
                                            count: Int,
                                            alpha: Double,
                                            white: Double,
                                            time: Double,
                                            ordinal: inout Int,
                                            dots: inout [ThinkingOrbDot]) {
        for index in 0..<count {
            let angle = -.pi / 2 + Double(index) / Double(count) * 2 * .pi
            let cosine = cos(angle)
            let sine = sin(angle)
            let x = Double(center.x)
                + halfSize * copysign(pow(abs(cosine), 0.28), cosine)
            let y = Double(center.y)
                + halfSize * copysign(pow(abs(sine), 0.28), sine)
            let individuality = sin(Double(ordinal) * 2.399)
            dots.append(ThinkingOrbDot(
                x: x, y: y, z: individuality * 0.025,
                r: 0.92 + 0.08 * sin(time * 0.9 + Double(ordinal) * 0.41),
                white: white + 0.06 * (individuality + 1) / 2,
                alpha: alpha
            ))
            ordinal += 1
        }
    }
}

enum ThinkingOrbEntranceMath {
    static let duration = 0.22
    static let initialRadius = 0.58

    static func dot(_ target: ThinkingOrbDot, index: Int,
                    elapsed: CFTimeInterval,
                    entranceSeed: Double,
                    center: Double = 32) -> ThinkingOrbDot {
        let directionSeed = hashUnit(index, salt: entranceSeed + 0.137)
        let distanceSeed = hashUnit(index, salt: entranceSeed + 4.731)
        let curveSeed = hashUnit(index, salt: entranceSeed + 14.913)
        // No stagger: every particle leaves its random start as soon as the first frame advances.
        let local = min(1, max(0, elapsed / duration))
        let settled = ThinkingOrbTransitionMath.smoothstep(local)
        // Opacity establishes in the opening quarter while particles are still near the window
        // edges. The travel therefore reads first; fading only softens the initial appearance.
        let fade = ThinkingOrbTransitionMath.smoothstep(min(1, local / 0.28))
        let remaining = local - 1
        // A restrained ease-out-back: fast, fully legible travel with one small overshoot.
        let spring = local >= 1 ? 1
            : 1 + 1.7 * remaining * remaining * remaining
                + 0.7 * remaining * remaining

        // Each presentation receives a new seed. Independent polar starts beyond the finished
        // sphere make particles arrive from every side of the window rather than expanding from
        // a shared centre or replaying the same arrangement on every hold.
        let startAngle = directionSeed * 2 * .pi
        let startDistance = 60 + distanceSeed * 24
        let startX = center + cos(startAngle) * startDistance
        let startY = center + sin(startAngle) * startDistance
        let travelX = target.x - startX
        let travelY = target.y - startY
        let travelLength = max(0.001, hypot(travelX, travelY))
        let tangentX = -travelY / travelLength
        let tangentY = travelX / travelLength
        let arc = sin(.pi * settled) * (curveSeed - 0.5) * 7.5
        let radiusBounce = sin(.pi * settled) * target.r * (0.06 + 0.08 * curveSeed)

        return ThinkingOrbDot(
            x: startX + (target.x - startX) * spring + tangentX * arc,
            y: startY + (target.y - startY) * spring + tangentY * arc,
            z: target.z,
            r: max(0.18,
                   initialRadius + (target.r - initialRadius) * settled + radiusBounce),
            white: target.white,
            alpha: target.alpha * fade
        )
    }

    /// Replays the same seeded particle route backwards. `source` is deliberately a snapshot of
    /// the actually rendered dot, so releasing while the entrance is still in flight cannot snap
    /// the particle to its authored listening position before it leaves.
    static func departureDot(_ source: ThinkingOrbDot, index: Int,
                             elapsed: CFTimeInterval,
                             entranceSeed: Double,
                             center: Double = 32) -> ThinkingOrbDot {
        dot(source, index: index,
            elapsed: max(0, duration - min(duration, elapsed)),
            entranceSeed: entranceSeed, center: center)
    }

    private static func hashUnit(_ index: Int, salt: Double) -> Double {
        let value = sin(Double(index) * 12.9898 + salt * 78.233) * 43_758.5453
        return value - floor(value)
    }
}

/// Resolve the same calibrated RGB blend used by NSColor once per frame, rather than converting
/// two NSColors for every particle. The bitmap uses this profile too, avoiding per-path ColorSync.
struct ThinkingOrbInk {
    static let colorSpace = NSColorSpace.genericRGB.cgColorSpace!
    private let red: CGFloat
    private let green: CGFloat
    private let blue: CGFloat

    init(tint: NSColor) {
        let device = tint.usingColorSpace(.deviceRGB) ?? tint
        let rgb = device.usingColorSpace(.genericRGB) ?? .white
        red = rgb.redComponent
        green = rgb.greenComponent
        blue = rgb.blueComponent
    }

    func color(white: Double, alpha: Double) -> CGColor {
        let fraction = CGFloat(0.38 + (1 - min(1, max(0, white))) * 0.45)
        return CGColor(colorSpace: Self.colorSpace, components: [
            red + (1 - red) * fraction,
            green + (1 - green) * fraction,
            blue + (1 - blue) * fraction,
            CGFloat(min(1, max(0, alpha))),
        ])!
    }
}

final class ThinkingOrbCanvasView: NSView {
    private static let orbSize = 84.0
    private static let particleRadiusScale = 1.14
    // Leave a stable gap above the status word while giving a voiced outer-ring hit enough room
    // to travel beyond the authored sphere without clipping against the expanded window.
    private static let orbOriginY = 30.0
    private static let orbCenter = orbSize / 2
    private static let transitionDuration = 0.54
    private static let transitionStagger = 0.10
    private static let entranceDuration = ThinkingOrbEntranceMath.duration

    private struct DotPair {
        var source: ThinkingOrbDot
        var target: ThinkingOrbDot
        var seed: Double
        var delay: Double
    }

    private var state: VoiceOrbSemanticState = .listening
    private var modeSymbolName: String?
    private var modeSymbolFrames: [String: ThinkingOrbFrame] = [:]
    private var transitionPairs: [DotPair] = []
    private var transitionSourceLines: [ThinkingOrbLine] = []
    private var transitionTargetLines: [ThinkingOrbLine] = []
    private var transitionStartedAt: CFTimeInterval = 0
    private var motionStartsAt: CFTimeInterval = 0
    private var entranceStartedAt: CFTimeInterval = 0
    private var entranceSeed = 0.0
    private var departureSourceFrame: ThinkingOrbFrame?
    private var departureStartedAt: CFTimeInterval = 0
    private var particlesHidden = false
    private var tint = NSColor.systemGreen
    private var previousTint = NSColor.systemGreen
    private var tintStartedAt: CFTimeInterval = 0
    private var previousLabel = ""
    private var labelStartedAt: CFTimeInterval = 0
    private var displayedVisualRadius = 42.0
    private var visualRadiusUpdatedAt: CFTimeInterval = 0

    var onVisualRadiusChange: ((CGFloat) -> Void)?

    private var frameClock: OrbDisplayLink?
    private var renderContext: CGContext?
    private var lastFrameAt: CFTimeInterval = 0
    private var lastMeterAt: CFTimeInterval = 0
    private var targetHistory = [Double](repeating: 0, count: 10)
    private var displayedHistory = [Double](repeating: 0, count: 10)
    private var targetLevel = 0.0
    private var displayedLevel = 0.0
    private var levelVelocity = 0.0
    private var targetPitch = 0.0
    private var displayedPitch = 0.0
    private var targetPitchConfidence = 0.0
    private var displayedPitchConfidence = 0.0
    private var targetBrightness = 0.0
    private var displayedBrightness = 0.0
    private var pitchBaselineLog2: Double?
    // BuiltinMicFeeder has already applied its -52 dBFS floor and perceptual curve. The generic
    // waveform normalizer's 5.5% second gate and 0.22 minimum peak made quieter real microphones
    // barely move this compact sphere, even though deterministic previews remained expressive.
    private var levelNormalizer = VoiceWaveformLevelNormalizer(
        minimumPeak: 0.12, gate: 0.025
    )
    private var rawAudioPeak = 0.0
    private var normalizedAudioPeak = 0.0
    private var audioSampleCount = 0

    override var isOpaque: Bool { false }
    override var allowsVibrancy: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        let clock = OrbDisplayLink(view: self)
        clock.onFrame = { [weak self] in self?.advanceFrame() }
        frameClock = clock
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(state.label)
    }

    required init?(coder: NSCoder) { nil }

    deinit { stopAnimating() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        frameClock?.viewMovedToWindow()
    }

    func startAnimating() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            frameClock?.stop()
            needsDisplay = true
            return
        }
        guard frameClock?.isRunning != true else { return }
        lastFrameAt = CACurrentMediaTime()
        frameClock?.start()
    }

    func stopAnimating() {
        frameClock?.stop()
        lastFrameAt = 0
    }

    func setState(_ newState: VoiceOrbSemanticState, animated: Bool = true) {
        let now = CACurrentMediaTime()
        let oldLabel = visibleLabel(at: now)
        let source = presentationFrame(at: now)
        let oldState = state
        state = newState
        previousLabel = oldLabel
        labelStartedAt = now
        setAccessibilityLabel(newState.label)
        let shouldMorph = animated
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && oldState.renderFamily != newState.renderFamily
        if shouldMorph {
            motionStartsAt = now + Self.transitionDuration
            let target = authoredFrame(at: now)
            beginTransition(from: source, to: target, at: now)
        } else if animated, oldState.renderFamily == newState.renderFamily {
            // Selection-listening and ordinary listening share one physical orb. Only their word
            // changes; keep every ring and any in-flight entrance exactly where it is.
        } else {
            transitionPairs = []
            transitionSourceLines = []
            transitionTargetLines = []
            transitionStartedAt = 0
            motionStartsAt = now
        }
        needsDisplay = true
    }

    /// Morphs the currently rendered particles into a configured mode symbol. Capturing the
    /// source before replacing `modeSymbolName` is important when a rapid hardware chord changes
    /// one icon into the next while the previous transition is still in flight.
    func setModeSymbol(_ symbolName: String,
                       state newState: VoiceOrbSemanticState,
                       animated: Bool = true,
                       beginWithListeningOrb: Bool = false) {
        let now = CACurrentMediaTime()
        if beginWithListeningOrb {
            state = .listening
            modeSymbolName = nil
            transitionPairs = []
            transitionSourceLines = []
            transitionTargetLines = []
            transitionStartedAt = 0
        }
        let source = presentationFrame(at: now)
        let oldLabel = visibleLabel(at: now)
        modeSymbolName = symbolName
        state = newState
        // When the panel itself is appearing, there is no visible outgoing word to crossfade.
        // Keeping "Listening" here produced a muddy one-frame overlap with the selected mode.
        previousLabel = beginWithListeningOrb ? "" : oldLabel
        labelStartedAt = now
        setAccessibilityLabel(newState.label)
        motionStartsAt = now + Self.transitionDuration
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            beginTransition(from: source, to: authoredFrame(at: now), at: now)
        } else {
            transitionPairs = []
            transitionSourceLines = []
            transitionTargetLines = []
            transitionStartedAt = 0
            motionStartsAt = now
        }
        needsDisplay = true
    }

    func isRenderingModeSymbolForTesting() -> Bool {
        state.isModePreview && modeSymbolName != nil && !particlesHidden
    }

    func prepareEntrance() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let now = CACurrentMediaTime()
        departureSourceFrame = nil
        departureStartedAt = 0
        entranceStartedAt = now
        entranceSeed = Double.random(in: 0..<1)
        motionStartsAt = max(motionStartsAt, now + Self.entranceDuration * 0.70)
        needsDisplay = true
    }

    /// Sends every currently visible particle back toward the far-away point assigned to it for
    /// this appearance. Returning the duration lets the owning panel remain fully opaque until the
    /// last particle has arrived and faded, instead of hiding the effect with a window-level fade.
    @discardableResult
    func prepareReverseEntranceExit() -> CFTimeInterval {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return 0 }
        let now = CACurrentMediaTime()
        departureSourceFrame = presentationFrame(at: now)
        departureStartedAt = now
        entranceStartedAt = 0
        transitionPairs = []
        transitionSourceLines = []
        transitionTargetLines = []
        transitionStartedAt = 0
        needsDisplay = true
        return Self.entranceDuration
    }

    func cancelReverseEntranceExit() {
        departureSourceFrame = nil
        departureStartedAt = 0
        needsDisplay = true
    }

    func setParticlesHidden(_ hidden: Bool) {
        particlesHidden = hidden
        needsDisplay = true
    }

    func particlesAreHiddenForTesting() -> Bool { particlesHidden }

    func setTint(_ color: NSColor, animated: Bool = true) {
        guard color != tint || (!animated && tintStartedAt > 0) else { return }
        let now = CACurrentMediaTime()
        previousTint = renderedTint(at: now)
        tint = color
        tintStartedAt = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? now : 0
        needsDisplay = true
    }

    func relocalize() {
        previousLabel = state.label
        labelStartedAt = 0
        setAccessibilityLabel(state.label)
        needsDisplay = true
    }

    func resetAudio() {
        lastMeterAt = 0
        targetHistory = [Double](repeating: 0, count: 10)
        displayedHistory = [Double](repeating: 0, count: 10)
        targetLevel = 0
        displayedLevel = 0
        levelVelocity = 0
        targetPitch = 0
        displayedPitch = 0
        targetPitchConfidence = 0
        displayedPitchConfidence = 0
        targetBrightness = 0
        displayedBrightness = 0
        pitchBaselineLog2 = nil
        levelNormalizer.reset()
        rawAudioPeak = 0
        normalizedAudioPeak = 0
        audioSampleCount = 0
        needsDisplay = true
    }

    func finishAudio() {
        if audioSampleCount > 0 {
            rmDebug(String(
                format: "🎛 orb meter hold samples=%d rawPeak=%.3f normalizedPeak=%.3f",
                audioSampleCount, rawAudioPeak, normalizedAudioPeak
            ))
        }
        targetHistory = [Double](repeating: 0, count: 10)
        targetLevel = 0
        targetPitchConfidence = 0
        targetBrightness = 0
    }

    func ingest(_ sample: VoiceMeterSample) {
        // Keep the tested adaptive per-hold peak and 0.76 ceiling, using the orb's lighter
        // post-feeder gate so soft speech retains motion without turning a normal level into a
        // permanently saturated sphere.
        let perceptual = Double(levelNormalizer.normalize(sample.level))
        let raw = sample.level.isFinite ? min(1, max(0, Double(sample.level))) : 0
        rawAudioPeak = max(rawAudioPeak, raw)
        normalizedAudioPeak = max(normalizedAudioPeak, perceptual)
        audioSampleCount += 1
        targetLevel = perceptual
        targetHistory.removeFirst()
        targetHistory.append(perceptual)
        let confidence = sample.pitchConfidence.isFinite
            ? min(1, max(0, Double(sample.pitchConfidence))) : 0
        targetPitchConfidence = confidence
        if confidence > 0.32, sample.pitchHz.isFinite,
           sample.pitchHz > 55, sample.pitchHz < 1_200 {
            let pitchLog2 = log2(Double(sample.pitchHz))
            if pitchBaselineLog2 == nil { pitchBaselineLog2 = pitchLog2 }
            let baseline = pitchBaselineLog2 ?? pitchLog2
            targetPitch = min(1, max(-1, (pitchLog2 - baseline) / (4.5 / 12.0)))
            pitchBaselineLog2 = baseline + (pitchLog2 - baseline) * 0.004
        }
        let rawBrightness = sample.brightness.isFinite
            ? min(1, max(0, Double(sample.brightness))) : 0
        targetBrightness = pow(rawBrightness, 0.85) * min(1, perceptual * 1.6)
        lastMeterAt = CACurrentMediaTime()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { needsDisplay = true }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        renderContext = nil
        needsDisplay = true
    }

    override func updateLayer() {
        let drawStarted = CACurrentMediaTime()
        defer { frameClock?.recordDraw(duration: CACurrentMediaTime() - drawStarted) }
        let scale = window?.backingScaleFactor ?? 2
        let width = Int(ceil(bounds.width * scale))
        let height = Int(ceil(bounds.height * scale))
        guard width > 0, height > 0 else { layer?.contents = nil; return }
        if renderContext?.width != width || renderContext?.height != height {
            renderContext = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: ThinkingOrbInk.colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
            )
        }
        guard let context = renderContext else { return }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.saveGState()
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            drawContents(at: CACurrentMediaTime())
            NSGraphicsContext.restoreGraphicsState()
        }
        context.restoreGState()
        // An immutable image avoids AppKit's synchronous backing-store recycling and repeated
        // display-list rasterization for this continuously changing vibrant view. The geometry,
        // colors, painter order and visual-effect parent remain shared with the snapshot path.
        guard let image = context.makeImage() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = scale
        layer?.contents = image
        CATransaction.commit()
    }

    // Keep direct drawing available for AppKit bitmap snapshots and visual comparison.
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawContents(at: CACurrentMediaTime())
    }

    private func drawContents(at now: CFTimeInterval) {
        if !particlesHidden {
            let authored = authoredFrame(at: now)
            reportVisualRadius(of: authored, at: now)
            draw(presentationFrame(at: now, authoredTarget: authored),
                 tint: renderedTint(at: now))
        }
        drawLabel(at: now)
    }

    private func renderedTint(at time: CFTimeInterval) -> NSColor {
        guard tintStartedAt > 0 else { return tint }
        let progress = ThinkingOrbTransitionMath.smoothstep((time - tintStartedAt) / 0.28)
        if progress >= 1 {
            tintStartedAt = 0
            previousTint = tint
            return tint
        }
        return previousTint.blended(withFraction: CGFloat(progress), of: tint) ?? tint
    }

    private func advanceFrame() {
        let now = CACurrentMediaTime()
        let delta = lastFrameAt > 0 ? min(0.05, max(0, now - lastFrameAt))
            : 1 / Double(frameClock?.requestedRate ?? 60)
        lastFrameAt = now
        if lastMeterAt > 0, now - lastMeterAt > 0.12 {
            let decay = pow(0.055, delta)
            for index in targetHistory.indices { targetHistory[index] *= decay }
            targetLevel *= decay
            targetPitchConfidence *= decay
            targetBrightness *= decay
        }
        for index in displayedHistory.indices {
            let target = targetHistory[index]
            // Preserve the syllable attack but let each layer carry its displacement into the
            // next beat. The former 25/180 ms envelope looked like stationary vibration because
            // a layer snapped out before the eye could follow its travel.
            let constant = target > displayedHistory[index] ? 0.040 : 0.24
            let fraction = 1 - exp(-delta / constant)
            displayedHistory[index] += (target - displayedHistory[index]) * fraction
        }
        // A lightly under-damped response gives loud syllables a soft overshoot and recoil like a
        // suspended object, rather than the mechanical exponential zoom used by the first pass.
        levelVelocity += (targetLevel - displayedLevel) * 116 * delta
        levelVelocity *= exp(-10.5 * delta)
        displayedLevel += levelVelocity * delta
        if displayedLevel < 0 {
            displayedLevel = 0
            levelVelocity = max(0, levelVelocity) * 0.2
        } else if displayedLevel > 0.95 {
            displayedLevel = 0.95
            levelVelocity = min(0, levelVelocity) * 0.2
        }
        displayedPitch = approach(displayedPitch, targetPitch, delta: delta,
                                  rise: 0.045, fall: 0.065)
        displayedPitchConfidence = approach(displayedPitchConfidence, targetPitchConfidence,
                                            delta: delta, rise: 0.06, fall: 0.16)
        displayedBrightness = approach(displayedBrightness, targetBrightness,
                                       delta: delta, rise: 0.045, fall: 0.19)
        needsDisplay = true
    }

    private func approach(_ current: Double, _ target: Double, delta: Double,
                          rise: Double, fall: Double) -> Double {
        let constant = target > current ? rise : fall
        let fraction = 1 - exp(-delta / max(0.001, constant))
        return current + (target - current) * fraction
    }

    private func authoredFrame(at time: CFTimeInterval) -> ThinkingOrbFrame {
        let reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let age = max(0, time - motionStartsAt)
        let rawTime = reducedMotion ? 0.6 : Double(age) * state.orbState.speed
        if state.isModePreview, let modeSymbolName {
            return modeSymbolFrame(named: modeSymbolName, time: Double(age))
        }
        if state == .copied {
            return ThinkingOrbSymbolGeometry.copyFrame(time: Double(age),
                                                        center: Self.orbCenter)
        }
        if let success = state.completionSymbol {
            return ThinkingOrbSymbolGeometry.frame(success: success, time: Double(age),
                                                    center: Self.orbCenter)
        }
        let acoustics = !reducedMotion && state.orbState == .listening
            ? ThinkingOrbAcoustics(ringLevels: displayedHistory,
                                   overallLevel: displayedLevel,
                                   pitch: displayedPitch,
                                   pitchConfidence: displayedPitchConfidence,
                                   brightness: displayedBrightness) : nil
        return ThinkingOrbEngine.frame(state: state.orbState, size: Self.orbSize,
                                       time: rawTime, acoustics: acoustics)
    }

    private func modeSymbolFrame(named symbolName: String,
                                 time: Double) -> ThinkingOrbFrame {
        let base: ThinkingOrbFrame
        if let cached = modeSymbolFrames[symbolName] {
            base = cached
        } else {
            let sampled = ThinkingOrbSymbolGeometry.systemSymbolFrame(
                symbolName, time: 0, center: Self.orbCenter
            )
            modeSymbolFrames[symbolName] = sampled
            base = sampled
        }
        let dots = base.dots.enumerated().map { index, dot -> ThinkingOrbDot in
            var animated = dot
            animated.r = 0.91 + 0.09 * sin(time * 1.2 + Double(index) * 0.43)
            return animated
        }
        return ThinkingOrbFrame(dots: dots, lines: [])
    }

    /// Every visible dot receives its own destination, delay and under-damped trajectory. A new
    /// state captures these current in-flight positions and immediately remaps from there.
    private func presentationFrame(
        at time: CFTimeInterval,
        authoredTarget: ThinkingOrbFrame? = nil
    ) -> ThinkingOrbFrame {
        if let departureSourceFrame {
            return departureFrame(departureSourceFrame, at: time)
        }
        let target = authoredTarget ?? authoredFrame(at: time)
        let base: ThinkingOrbFrame
        if transitionPairs.isEmpty {
            base = target
        } else {
            let elapsed = time - transitionStartedAt
            if elapsed >= Self.transitionDuration {
                transitionPairs = []
                transitionSourceLines = []
                transitionTargetLines = []
                base = target
            } else {
                base = interpolatedTransition(elapsed: elapsed)
            }
        }
        return entranceFrame(base, at: time)
    }

    /// Follow the actual authored particle envelope rather than audio level alone: pitch can pull
    /// one ring farther than volume does. Entrance particles are deliberately excluded so their
    /// off-screen assembly routes do not inflate the central material before the sphere exists.
    private func reportVisualRadius(of frame: ThinkingOrbFrame, at time: CFTimeInterval) {
        let rawRadius = frame.dots.reduce(0.0) { radius, dot in
            guard dot.alpha > 0.04 else { return radius }
            let particleRadius = dot.r * Self.particleRadiusScale
            return max(radius, hypot(dot.x - Self.orbCenter, dot.y - Self.orbCenter)
                + particleRadius)
        }
        let target = min(62.0, max(28.0, rawRadius))
        let delta = visualRadiusUpdatedAt > 0
            ? min(0.05, max(0, time - visualRadiusUpdatedAt)) : 1 / 60
        visualRadiusUpdatedAt = time
        let constant = target > displayedVisualRadius ? 0.045 : 0.13
        let fraction = 1 - exp(-delta / constant)
        displayedVisualRadius += (target - displayedVisualRadius) * fraction
        onVisualRadiusChange?(CGFloat(displayedVisualRadius))
    }

    private func departureFrame(_ source: ThinkingOrbFrame,
                                at time: CFTimeInterval) -> ThinkingOrbFrame {
        let elapsed = min(Self.entranceDuration, max(0, time - departureStartedAt))
        let dots = source.dots.enumerated().map { index, dot in
            ThinkingOrbEntranceMath.departureDot(
                dot, index: index, elapsed: elapsed, entranceSeed: entranceSeed,
                center: Self.orbCenter
            )
        }.sorted { $0.z < $1.z }
        let lineOpacity = 1 - ThinkingOrbTransitionMath.smoothstep(
            elapsed / Self.entranceDuration
        )
        let lines = source.lines.map { line -> ThinkingOrbLine in
            var copy = line
            copy.alpha *= lineOpacity
            return copy
        }
        return ThinkingOrbFrame(dots: dots, lines: lines)
    }

    private func beginTransition(from source: ThinkingOrbFrame,
                                 to target: ThinkingOrbFrame,
                                 at time: CFTimeInterval) {
        let sourceOrder = polarOrder(source.dots)
        let targetOrder = polarOrder(target.dots)
        let pairCount = max(sourceOrder.count, targetOrder.count)
        guard pairCount > 0 else {
            transitionPairs = []
            return
        }
        var sourceSlots: [Int] = []
        var targetSlots: [Int] = []
        sourceSlots.reserveCapacity(pairCount)
        targetSlots.reserveCapacity(pairCount)
        for index in 0..<pairCount {
            sourceSlots.append(min(sourceOrder.count - 1,
                Int(Double(index) / Double(pairCount) * Double(sourceOrder.count))))
            targetSlots.append(min(targetOrder.count - 1,
                Int(Double(index) / Double(pairCount) * Double(targetOrder.count))))
        }
        let sourceMultiplicity = Dictionary(grouping: sourceSlots, by: { $0 })
            .mapValues(\.count)
        let targetMultiplicity = Dictionary(grouping: targetSlots, by: { $0 })
            .mapValues(\.count)
        transitionPairs = (0..<pairCount).map { index in
            var sourceDot = source.dots[sourceOrder[sourceSlots[index]]]
            var targetDot = target.dots[targetOrder[targetSlots[index]]]
            sourceDot.alpha /= Double(sourceMultiplicity[sourceSlots[index]] ?? 1)
            targetDot.alpha /= Double(targetMultiplicity[targetSlots[index]] ?? 1)
            let seed = hashUnit(index)
            return DotPair(source: sourceDot, target: targetDot, seed: seed,
                           delay: seed * Self.transitionStagger)
        }
        transitionSourceLines = source.lines
        transitionTargetLines = target.lines
        transitionStartedAt = time
    }

    private func interpolatedTransition(elapsed: CFTimeInterval) -> ThinkingOrbFrame {
        var dots: [ThinkingOrbDot] = []
        dots.reserveCapacity(transitionPairs.count)
        for pair in transitionPairs {
            let available = Self.transitionDuration - Self.transitionStagger
            let local = min(1, max(0, (elapsed - pair.delay) / available))
            let opacityProgress = ThinkingOrbTransitionMath.smoothstep(local)
            let springProgress = local >= 1 ? 1
                : 1 - exp(-7.2 * local) * (cos(10.4 * local) + 0.10 * sin(10.4 * local))
            let arc = sin(.pi * opacityProgress) * (pair.seed - 0.5) * 4.2
            var dot = ThinkingOrbDot(
                x: pair.source.x + (pair.target.x - pair.source.x) * springProgress + arc,
                y: pair.source.y + (pair.target.y - pair.source.y) * springProgress,
                z: pair.source.z + (pair.target.z - pair.source.z) * opacityProgress,
                r: max(0.18, pair.source.r + (pair.target.r - pair.source.r) * opacityProgress),
                white: pair.source.white
                    + (pair.target.white - pair.source.white) * opacityProgress,
                alpha: pair.source.alpha
                    + (pair.target.alpha - pair.source.alpha) * opacityProgress
            )
            if dot.alpha < 0.02 { dot.alpha = 0 }
            dots.append(dot)
        }
        dots.sort { $0.z < $1.z }
        let lineProgress = ThinkingOrbTransitionMath.smoothstep(
            elapsed / Self.transitionDuration
        )
        let sourceLines = transitionSourceLines.map { line -> ThinkingOrbLine in
            var copy = line
            copy.alpha *= 1 - lineProgress
            return copy
        }
        let targetLines = transitionTargetLines.map { line -> ThinkingOrbLine in
            var copy = line
            copy.alpha *= lineProgress
            return copy
        }
        return ThinkingOrbFrame(dots: dots,
                                lines: (sourceLines + targetLines).filter { $0.alpha >= 0.02 })
    }

    private func entranceFrame(_ frame: ThinkingOrbFrame,
                               at time: CFTimeInterval) -> ThinkingOrbFrame {
        guard entranceStartedAt > 0 else { return frame }
        let elapsed = time - entranceStartedAt
        guard elapsed < Self.entranceDuration else {
            entranceStartedAt = 0
            return frame
        }
        var dots: [ThinkingOrbDot] = []
        dots.reserveCapacity(frame.dots.count)
        for (index, target) in frame.dots.enumerated() {
            dots.append(ThinkingOrbEntranceMath.dot(
                target, index: index, elapsed: elapsed, entranceSeed: entranceSeed,
                center: Self.orbCenter
            ))
        }
        dots.sort { $0.z < $1.z }
        return ThinkingOrbFrame(dots: dots, lines: frame.lines)
    }

    private func polarOrder(_ dots: [ThinkingOrbDot]) -> [Int] {
        dots.indices.sorted { lhs, rhs in
            let left = atan2(dots[lhs].y - Self.orbCenter,
                             dots[lhs].x - Self.orbCenter)
            let right = atan2(dots[rhs].y - Self.orbCenter,
                              dots[rhs].x - Self.orbCenter)
            if abs(left - right) > 0.000_001 { return left < right }
            let leftRadius = hypot(dots[lhs].x - Self.orbCenter,
                                   dots[lhs].y - Self.orbCenter)
            let rightRadius = hypot(dots[rhs].x - Self.orbCenter,
                                    dots[rhs].y - Self.orbCenter)
            return leftRadius < rightRadius
        }
    }

    private func hashUnit(_ index: Int) -> Double {
        let value = sin(Double(index) * 12.9898 + 78.233) * 43_758.5453
        return value - floor(value)
    }

    private func draw(_ frame: ThinkingOrbFrame, tint: NSColor) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let originX = (Double(bounds.width) - Self.orbSize) / 2
        let ink = ThinkingOrbInk(tint: tint)
        context.saveGState()
        context.translateBy(x: originX, y: Self.orbOriginY + Self.orbSize)
        context.scaleBy(x: 1, y: -1)

        for line in frame.lines {
            let white = min(1, max(0, line.white))
            context.setStrokeColor(ink.color(white: white, alpha: line.alpha))
            context.setLineWidth(line.width * 1.08)
            context.beginPath()
            context.move(to: CGPoint(x: line.x1, y: line.y1))
            context.addLine(to: CGPoint(x: line.x2, y: line.y2))
            context.strokePath()
        }
        for dot in frame.dots {
            let white = min(1, max(0, dot.white))
            context.setFillColor(ink.color(white: white, alpha: dot.alpha))
            let radius = dot.r * Self.particleRadiusScale
            context.fillEllipse(in: CGRect(x: dot.x - radius, y: dot.y - radius,
                                           width: radius * 2, height: radius * 2))
        }
        context.restoreGState()
    }

    private func drawLabel(at time: CFTimeInterval) {
        let progress = labelStartedAt > 0
            ? ThinkingOrbTransitionMath.smoothstep((time - labelStartedAt) / 0.22) : 1
        let departureOpacity = departureStartedAt > 0
            ? 1 - ThinkingOrbTransitionMath.smoothstep(
                (time - departureStartedAt) / Self.entranceDuration
            ) : 1
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let rect = NSRect(x: 0, y: 3, width: bounds.width, height: 17)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .paragraphStyle: paragraph,
            .kern: 0.12,
        ]
        if !previousLabel.isEmpty, previousLabel != state.label, progress < 1 {
            var outgoing = attributes
            outgoing[.foregroundColor] = NSColor.secondaryLabelColor
                .withAlphaComponent(CGFloat(max(0, 1 - progress * 1.3) * departureOpacity))
            (previousLabel as NSString).draw(in: rect.offsetBy(dx: 0, dy: CGFloat(progress)),
                                             withAttributes: outgoing)
        }
        var incoming = attributes
        incoming[.foregroundColor] = NSColor.secondaryLabelColor
            .withAlphaComponent(CGFloat(min(1, progress * 1.3) * departureOpacity))
        (state.label as NSString).draw(in: rect.offsetBy(dx: 0, dy: CGFloat(progress - 1)),
                                       withAttributes: incoming)
    }

    private func visibleLabel(at time: CFTimeInterval) -> String {
        guard !previousLabel.isEmpty, labelStartedAt > 0 else { return state.label }
        let progress = ThinkingOrbTransitionMath.smoothstep((time - labelStartedAt) / 0.22)
        return progress < 0.5 ? previousLabel : state.label
    }
}

private extension VoiceOrbSemanticState {
    var isModePreview: Bool {
        switch self {
        case .modeExternal, .modeFinal, .modeLive: return true
        default: return false
        }
    }

    var completionSymbol: Bool? {
        switch self {
        case .inserted, .replaced: return true
        case .error: return false
        default: return nil
        }
    }

    var renderFamily: String {
        if isModePreview { return "mode-symbol" }
        if self == .copied { return "copy" }
        if let completionSymbol { return completionSymbol ? "success" : "failure" }
        return orbState.rawValue
    }

    var orbState: ThinkingOrbState {
        switch self {
        case .listening, .selectionListening, .modeLive: return .listening
        case .transcribing: return .working
        case .polishing: return .solving
        case .rewriting: return .weaving
        case .inserting: return .shaping
        case .inserted, .replaced: return .breathing
        case .copied: return .breathing
        case .modeExternal: return .searching
        case .modeFinal: return .composing
        case .error: return .working
        }
    }
}
