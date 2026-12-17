//
//  RemoteInputHandler.swift
//  HyperVibe
//
//  Processes HID input events from Siri Remote
//

import IOKit
import IOKit.hid
import Foundation
import Carbon.HIToolbox
import AppKit
import QuartzCore

enum NativeDictationPressRoute: Equatable {
    case native
    case busyConsumed
    case external
    case ordinary
}

enum VoiceModeChordRoute: Equatable {
    case passthrough
    case consume
    case cycle
}

enum SharedButtonTransition: Equatable {
    case duplicate
    case sourceOnly
    case globalDown
    case globalUp
}

/// Collapses mirrored HID interfaces within one physical remote while allowing several remotes to
/// contribute to the same logical button. If A hands a held button to B, A's later release is only
/// a source transition; the app-level button stays down until B releases it.
struct MultiRemoteButtonState<Source: Hashable, Button: Hashable> {
    private var heldBySource: [Source: Set<Button>] = [:]

    var heldButtons: Set<Button> {
        heldBySource.values.reduce(into: Set<Button>()) { $0.formUnion($1) }
    }

    func isPressed(_ button: Button) -> Bool {
        heldBySource.values.contains { $0.contains(button) }
    }

    mutating func update(source: Source, button: Button,
                         pressed: Bool) -> SharedButtonTransition {
        let sourceWasPressed = heldBySource[source]?.contains(button) == true
        guard sourceWasPressed != pressed else { return .duplicate }
        let wasGloballyPressed = isPressed(button)
        if pressed {
            heldBySource[source, default: []].insert(button)
        } else {
            heldBySource[source]?.remove(button)
            if heldBySource[source]?.isEmpty == true { heldBySource[source] = nil }
        }
        let isGloballyPressed = isPressed(button)
        guard wasGloballyPressed != isGloballyPressed else { return .sourceOnly }
        return isGloballyPressed ? .globalDown : .globalUp
    }

    /// Removes a physical remote and returns only buttons that no remaining remote still holds.
    mutating func removeSource(_ source: Source) -> Set<Button> {
        guard let removed = heldBySource.removeValue(forKey: source) else { return [] }
        return Set(removed.filter { !isPressed($0) })
    }

    mutating func removeAll() { heldBySource.removeAll() }
}

/// Pure two-button chord state. It owns both releases after Mute+Side is recognized, which is what
/// prevents either the configured Mute action or a Voice opener from leaking out of the gesture.
/// No timer is involved: ordinary side-button latency is completely unchanged.
struct VoiceModeChordState {
    private(set) var ownsMute = false
    private(set) var ownsSide = false

    mutating func route(buttonName: String, pressed: Bool,
                        muteIsDown: Bool, enabled: Bool) -> VoiceModeChordRoute {
        if buttonName == "siri" {
            if !pressed, ownsSide {
                ownsSide = false
                return .consume
            }
            if pressed, enabled, muteIsDown {
                ownsMute = true
                ownsSide = true
                return .cycle
            }
        }
        if buttonName == "mute", !pressed, ownsMute {
            ownsMute = false
            return .consume
        }
        return .passthrough
    }

    mutating func reset() {
        ownsMute = false
        ownsSide = false
    }
}

/// Per-interface metadata retained for the lifetime of an IOHID raw-report callback.
/// A distinct context is required because the callback's `sender` is an opaque pointer and macOS
/// rewrites several different Siri Remote GATT reports to the same HID report id (0xFF).
private final class MicReportCaptureContext {
    let label: String

    init(interfaceNumber: Int, locationID: Int, usagePage: Int, usage: Int) {
        label = String(format: "interface=%d location=0x%X usage=0x%X/0x%X",
                       interfaceNumber, locationID, usagePage, usage)
    }
}

class RemoteInputHandler {
    private let cursorController: CursorController
    private weak var menuBarManager: MenuBarManager?
    private var devices: [IOHIDDevice] = []
    private var deviceSources: [IOHIDDevice: String] = [:]

    // --- Mic/voice capture diagnostic (enabled with `--capture-mic`). The 3rd-gen remote streams
    //     its microphone as large HID input reports (the button interface is 3 bytes; there's a
    //     separate interface with a 209-byte input report). This logs raw reports so we can see the
    //     voice data when the Siri button is held. Buffers must outlive the callback registration.
    private let captureMic = CommandLine.arguments.contains("--capture-mic")
    private var reportBuffers: [UnsafeMutablePointer<UInt8>] = []
    private var reportCaptureContexts: [MicReportCaptureContext] = []

    // --- Mic reverse-engineering diagnostics (off by default) ---
    //  --dump-reports : enumerate every HID element (input/output/feature) with its report id, type,
    //                   size and usage — mapping the remote's whole control surface — and GetReport
    //                   each feature report. Read /tmp/hypervibe.log for `🔎` lines.
    //  --activate-mic : register the raw-report capture (like --capture-mic), then write the `0xAF`
    //                   "enable input" byte to report 0xFF on every virtual interface that exposes
    //                   that Feature report. Gen-3 firmware has Feature (not Output) enable reports.
    //                   The Linux implementation identifies wire report 0xFA as 99-byte Opus;
    //                   macOS splits the GATT reports into interfaces and rewrites them to id 0xFF.
    //  --direct-ptt   : re-arm those Feature reports, then send the Apple driver's hidden one-byte
    //                   report 0x99 for a bounded, automatically released PTT trial.
    private let dumpReports = CommandLine.arguments.contains("--dump-reports")
    private let activateMic = CommandLine.arguments.contains("--activate-mic")
    private let nativePushToTalk = CommandLine.arguments.contains("--native-ptt")
    private let directPushToTalk = CommandLine.arguments.contains("--direct-ptt")

    /// Config engine (SiriRemoteCore). Buttons are routed through it; unbound buttons do nothing.
    var controller: Controller?

    /// Multi-stage long-press — RELEASE-TO-SELECT. If any of `<key>.hold`/`.hold2`/`.hold3` is
    /// bound, a press captures one monotonic start time plus every BOUND stage threshold. On release,
    /// elapsed time selects the deepest crossed stage; releasing before stage 1 fires tap/double.
    /// The HUD receives that SAME start time and thresholds, so the icon on screen and the action
    /// selected on release cannot drift apart when a main-queue timer is delayed under load.
    /// (Consequence: a single `.hold` binding now fires on release-after-threshold, not at the
    /// threshold — an intentional trade of the multi-stage model.)
    var holdThreshold: TimeInterval = 0.5
    var holdThreshold2: TimeInterval = 1.0
    var holdThreshold3: TimeInterval = 1.6
    /// Seconds after the DEEPEST BOUND stage past which releasing fires nothing — the escape hatch
    /// for a hold started by mistake. 0 disables it.
    ///
    /// Only reaches keys that actually have hold bindings: it is captured inside the same branch as
    /// the stage thresholds, and `.repeatKey` keys return long before that. A key whose hold means
    /// "repeat" (Back in a terminal) therefore never cancels, which is right — there is nothing
    /// pending to take back, the repeats already happened.
    var holdCancelGrace: TimeInterval = 1.0
    /// One armed hold stage: which binding it fires and when. Ordered by `delay`, NOT by the `.hold`
    /// / `.hold2` / `.hold3` suffix — with per-binding `after` overrides a key may perfectly well
    /// give `.hold3` an earlier delay than `.hold`, and the suffix is then just a name.
    private struct ArmedStage {
        let key: String
        let delay: TimeInterval
        let ordinal: Int
    }
    /// One complete hold gesture. `cancelAt` is captured at press time so a config hot reload cannot
    /// move the escape hatch underneath a button that is already down.
    private struct ArmedHold {
        let startedAt: CFTimeInterval
        let stages: [ArmedStage]
        let cancelAt: TimeInterval?
    }
    private var armedHolds: [String: ArmedHold] = [:]

    /// ChatGPT's hotkey is stored once on the same button's tap binding. A special long-hold action
    /// captures that chord and sends it at the hold threshold and again at release. This keeps the
    /// ChatGPT toggle pair independent of HyperVibe's own microphone/PTT routes.
    private struct ChatGPTDictationHold {
        let keys: String
        let stageKey: String
        let startedAt: CFTimeInterval
        let threshold: TimeInterval
        var pending: DispatchWorkItem?
        var targetPID: pid_t?
        var opened = false
    }
    private var chatGPTDictationHolds: [String: ChatGPTDictationHold] = [:]

    /// Layer key (Feature: LAYER). A `.layer` binding gives its button BOTH activation styles:
    ///   • HOLD it and press other keys → momentary (the layer is active only while held).
    ///   • TAP it (press+release with no other key in between) → TOGGLE a *sticky* layer that
    ///     persists until you tap the key again.
    /// Permissive-hold: on press we engage the layer immediately (so momentary has ZERO latency),
    /// and on release we decide tap-vs-hold from `layerUsed` (whether another key was pressed during
    /// the hold). `stickyLayer` survives button releases; a momentary hold temporarily overrides it
    /// and reverts to it on release. A newer layer press overwrites the held-button tracking.
    private enum LayerGesture {
        case direct(String)
        /// nil is the BASE destination: cycling back to ordinary, unlayered bindings is still a
        /// real layer gesture even though Controller represents that destination with nil.
        case cycle(String?)

        var target: String? {
            switch self {
            case .direct(let name): return name
            case .cycle(let name): return name
            }
        }
        var displayID: String { target ?? "BASE" }
    }
    weak var touchHandler: TouchHandler?
    private var ringRevisionAtPress: UInt64?
    private var layerButton: String?     // HID button currently held as a layer key
    private var layerGesture: LayerGesture?
    private var layerUsed = false        // another key was pressed during this hold → momentary use
    private var stickyLayer: String?     // toggled-on layer that persists after release (nil = none)
    private var stickyButton: String?    // the button that toggled `stickyLayer` on — re-tapping it
                                         // toggles off even if the `.layer` binding isn't visible
                                         // from inside the layer's own inherits chain.
    /// Fired when a STICKY layer is toggled on (true) or off (false) — the app shows a HUD. Not
    /// fired for the transient momentary hold (which would flash on every press/release).
    var onLayerToggle: ((_ on: Bool, _ layer: String) -> Void)?

    /// While the radial launcher is up it is MODAL: every button belongs to it, Select launching
    /// what is highlighted and anything else cancelling. Summoning it is an ordinary `.appWheel`
    /// hold binding — it goes through the same stage machinery, and therefore the same progress
    /// card, as every other hold. `isAppWheelOpen` is set by the app, which owns the overlay.
    static var isAppWheelOpen = false
    var onAppWheelButton: ((_ button: String) -> Void)?

    /// Multi-stage hold progress, for the on-screen HUD. `onHoldBegan` carries every BOUND stage
    /// with its threshold and a short label for the action it would run; `onHoldEnded` reports which
    /// stage actually fired (0 = released before stage 1). Only emitted for buttons that have at
    /// least one hold binding — there is nothing to choose between otherwise.
    var onHoldBegan: ((_ startedAt: CFTimeInterval,
                       _ base: (key: String, action: Action,
                                presentation: Config.Presentation?)?,
                       _ stages: [(threshold: TimeInterval, key: String, action: Action,
                                   presentation: Config.Presentation?, isCancel: Bool)]) -> Void)?
    /// Which of the stages passed to `onHoldBegan` fired, as a 1-BASED POSITION in that list
    /// (0 = released before the first). Deliberately not the binding's stage number: the list holds
    /// only the BOUND stages, so for a key with just `.hold2`/`.hold3` those numbers are 2 and 3
    /// while the positions are 1 and 2.
    var onHoldEnded: ((_ firedIndex: Int) -> Void)?

    /// Edge-driven actions such as push-to-talk are already a physical hold; they deliberately
    /// bypass the `.hold*` release-to-select ladder. These callbacks let the compact status widget
    /// mirror that real press/release lifetime without pretending it is a timed hold stage.
    var onContinuousActionBegan: ((_ handled: Controller.HandledAction) -> Void)?
    var onContinuousActionEnded: ((_ key: String) -> Void)?
    /// App-native dictation hooks. Priming happens on the RAW press edge, while `Began` retains the
    /// exact 200 ms accidental-touch boundary used by external PTT. Returning false from
    /// `shouldUseNativeDictation` leaves the historic external hotkey path intact.
    var shouldUseNativeDictation: (() -> Bool)?
    /// A busy native pipeline consumes another long hold without falling into the external PTT
    /// mapping; unavailable deliberately leaves that historic fallback reachable.
    var onNativeDictationPrimed: ((_ handled: Controller.HandledAction) -> VoiceDictationAdmission)?
    var onNativeDictationBegan: (() -> Void)?
    var onNativeDictationCancelled: (() -> Void)?
    var onNativeDictationEnded: (() -> Void)?
    /// Fired only after a misconfigured native hold crosses the normal 200 ms promotion boundary.
    /// Quick Side taps remain ordinary taps and never flash an error surface.
    var onNativeDictationMisconfigured: (() -> Void)?
    /// Side-button double press re-delivers the previous dictation (paste, clipboard as fallback).
    var shouldPasteLastNativeDictationOnDouble: (() -> Bool)?
    var onPasteLastNativeDictation: (() -> Void)?
    /// Hold Mute and tap the side button to advance the global Voice mode. The App owns the actual
    /// mode value and presentation; this raw handler only guarantees a side-effect-free chord.
    var shouldUseVoiceModeCycleChord: (() -> Bool)?
    var onVoiceModeCycleRequested: (() -> Void)?
    private var voiceModeChord = VoiceModeChordState()

    /// Multi-tap: `<key>` / `<key>.double` / `<key>.triple`. Each tap is HELD for `doubleTapWindow`
    /// to see whether another arrives; the deepest count actually reached is what fires, and it
    /// fires ALONE — a triple never also emits a double or a single.
    ///
    /// Latency is charged only where it was asked for. A key resolves its DEEPEST BOUND count and
    /// stops waiting the moment it reaches it:
    ///   - nothing but `<key>` bound  → the single fires on press, no wait at all (as it always did);
    ///   - `.double` bound, no triple → the double fires on the 2nd press, immediately (as before);
    ///   - `.triple` bound            → the double must now wait one window to see if a 3rd tap
    ///                                  comes, and the triple fires on the 3rd press immediately.
    /// So binding a triple slows that key's double by one window, and nothing else — no key that
    /// does not use `.triple` pays anything, and the single is never delayed by either.
    var doubleTapWindow: TimeInterval = 0.3
    /// Consecutive taps seen inside the window, per button. Absent = no run in progress.
    private var tapRun: [String: Int] = [:]
    private var pendingTap: [String: DispatchWorkItem] = [:]
    /// Buttons whose CURRENT press already dispatched its deepest variant, so their release must not
    /// then open a fresh window and turn that tap into the first tap of a new run.
    private var tapFiredThisPress: Set<String> = []
    /// When each button's last tap ENDED. A press landing within `doubleTapWindow` of this, on a key
    /// with a `.taphold*` menu, is the hold half of tap-then-hold (see `isTapholdCandidate`).
    private var lastTapTime: [String: CFTimeInterval] = [:]

    /// Hold-to-repeat: a `.repeatKey` binding auto-repeats its keystroke while the button is held
    /// (HID sends a press then a release with NO auto-repeat, so the app generates the repeats).
    /// A press fires once + schedules a repeating timer (after `delay`, every `interval`); the
    /// matching release stops it. Keyed by HID button name. Bypasses `.hold`/`.double` entirely.
    private var repeatTimers: [String: DispatchSourceTimer] = [:]
    /// Repeat keys currently held DOWN (a true held key, not rapid re-tapping). buttonName → the
    /// parsed combo pressed by `Keys.holdBegin`. Released ONLY through `stopKeyRepeat`; every
    /// teardown path funnels there, so a held key can never survive its button and stick down.
    private var heldRepeatKeys: [String: KeyMap.Combo] = [:]
    /// Buttons whose current press actually ENGAGED a held-key repeat (held past the onset, not a quick
    /// tap). Outlives `stopKeyRepeat` (which runs before `handleTapRelease` and clears `heldRepeatKeys`),
    /// so release can tell a plain hold from a quick tap; cleared on the next press. Used to suppress a
    /// `.taphold*` key's DEFERRED tap when the press turned out to be a hold that already deleted.
    private var heldKeyEngaged: Set<String> = []

    /// Push-to-talk pairs currently OPEN: buttonName → the combo fired on the press edge, replayed
    /// verbatim on the release edge. Capturing at press time keeps the two edges firing the SAME
    /// combo even if the binding resolves differently mid-hold (a layer engaged by another button,
    /// an app switch, a config hot-reload) — the target hotkey is a toggle, and an unpaired edge
    /// would leave it latched on. Closed by the release edge or by `endPressScopedWork`.
    private var pushToTalkOpen: [String: String] = [:]
    /// Push-to-talk presses whose ACTIVATION delay has not yet elapsed: buttonName → the scheduled
    /// opener. A too-quick tap (released before `pushToTalkActivationDelay`) cancels this and fires
    /// nothing, so a brush of the button can't toggle dictation on; holding past the delay fires the
    /// opener and promotes the entry into `pushToTalkOpen`. Cleared on release, on fire, or teardown.
    private var pushToTalkPending: [String: DispatchWorkItem] = [:]
    /// Native sessions parallel the external pair bookkeeping, but never synthesize its toggle
    /// chord. Keeping the sets separate guarantees teardown cannot accidentally emit a hotkey.
    private var nativePushToTalkPending = Set<String>()
    private var nativePushToTalkOpen = Set<String>()
    /// A second long hold received while the previous native utterance is still finishing. It owns
    /// no microphone/session, but must consume its release so an external PTT pair cannot open.
    private var nativeBusyHoldPending = Set<String>()
    private var nativeBusyHoldOpen = Set<String>()
    /// Native dictation is a real Settings switch, not a hidden requirement to remap the side
    /// button to `pushToTalk`. If it temporarily takes over a normal base binding, a quick tap must
    /// still perform that binding; a promoted hold consumes it. Explicit `.tap` remains stronger.
    private var nativePushToTalkUsesBaseTap = Set<String>()
    /// How long a push-to-talk button must be held before its opening hotkey fires — gives the remote
    /// mic + capture pipeline a beat to spin up and rejects accidental brushes. (User-chosen 0.2 s.)
    private let pushToTalkActivationDelay: TimeInterval = 0.2
    /// Quick taps of a push-to-talk button (released before the activation delay, so they never open
    /// dictation) still drive DOUBLE-TAP: two within `doubleTapWindow` fire the button's `.double`
    /// binding (e.g. Enter). buttonName → when the last such quick tap ended. Hold and double-tap
    /// never collide — the 0.2 s delay cleanly separates "held" (push-to-talk) from "two quick taps".
    private var pushToTalkTapTime: [String: CFTimeInterval] = [:]
    private var pushToTalkSingleTapPending: [String: DispatchWorkItem] = [:]
    private var pushToTalkSecondTapCandidate = Set<String>()

    /// Spaces Mode: long-pressing ring.up opens Mission Control AND arms this mode. While armed,
    /// ring.left/right switch desktops (animated, via System Events) and each switch restarts a
    /// `spacesModeWindow` timer. It exits (disarms) on ring.down (also closes Mission Control), a
    /// second ring.up long-press (also closes Mission Control), or `spacesModeWindow` of inactivity.
    var spacesModeWindow: TimeInterval = 5.0
    private var spacesModeActive = false
    private var spacesModeTimer: DispatchWorkItem?

    // Space switching used to shell out to BetterTouchTool's predefined actions 113/114, because
    // the in-tree alternative (a private CGS call) moved the bookkeeping without moving the screen.
    // `Spaces.switchSpace` now goes through System Events, which does work — see Spaces.swift — so
    // no third-party tool is involved.

    /// Called on any button activity; use to trigger trackpad re-scan after remote wake.
    var onButtonActivity: (() -> Void)?
    /// Deduplicated physical HID edges, before action guards or mapping dispatch. Demo Mode observes
    /// this exact stream so its display cannot disagree with what the remote physically did.
    var onPhysicalButtonStateChanged: ((_ rawName: String, _ pressed: Bool) -> Void)?
    /// Device loss has no release edge. Observers use this to clear every visual down-state.
    var onPhysicalButtonStateReset: (() -> Void)?
    
    // A wake/connect handshake can replay the button that brought the remote online. Suppress that
    // pair only in a short, physical-remote-scoped window; a remote already present at App launch
    // must not lose the user's first real Siri press seconds later.
    private var initialPressSuppressionDeadline: [String: UInt64] = [:]
    private var suppressedInitialButtons: [String: Set<String>] = [:]
    private static let initialPressSuppressionWindowNanoseconds: UInt64 = 750_000_000
    
    // Click/drag state
    private var isSelectPressed = false
    private var selectPressTime: UInt64 = 0
    private var isDragging = false
    /// Deferred work owned by the CURRENT select press, so a stale closure from a previous press
    /// cannot act on this one. Both are cancelled the moment that press ends / a new one starts —
    /// the same pattern as `pendingTap`, and as `Brightness.rampGeneration`.
    private var dragStartWork: DispatchWorkItem?
    private var clickActiveClearWork: DispatchWorkItem?
    /// STICKY DRAG. Holding Select past this picks the item up and keeps the mouse button down
    /// after the remote button is released, so the finger can leave the pad and come back; the next
    /// Select press drops it.
    ///
    /// This REPLACES drag-while-held rather than layering on top of it. A tiered design (0.25s
    /// ordinary drag, 0.5s sticky) cannot work: dragging something involves moving, moving takes a
    /// second or two, so every ordinary drag would cross the deeper threshold anyway.
    private let stickyDragThreshold: Double = 0.5
    private var isStickyDragging = false
    /// The press currently down is the one that DROPPED a sticky drag. Its release must not also
    /// click: the drop already sent mouseUp, and an extra click would land wherever you dropped.
    private var isDropPress = false

    /// Select is hardcoded rather than config-driven, but its hold must still LOOK like every other
    /// hold — the same progress card, not a second style of its own. These are the two faces it
    /// shows: releasing now (a click) and holding on (pick the item up).
    private static let selectTapPresentation =
        Config.Presentation(label: "Click", icon: "cursorarrow.click")
    private static let selectDragPresentation =
        Config.Presentation(label: "Drag", icon: "hand.draw.fill")

    /// Sticky drag started (true) / dropped (false). The app pins a badge beside the pointer for
    /// the duration: the hold card is gone by then, so nothing else shows the mouse is still down.
    var onStickyDrag: ((Bool) -> Void)?
    
    /// Publish the binding decision on the HID thread before any slow work on this press.
    var onRemotePress: ((String) -> Void)?

    // MARK: - Input guard (power button)

    /// The Power button sits right next to the glass, so pressing it almost always brushes the
    /// trackpad — which instantly undid the dim it had just triggered (a touch restores brightness)
    /// and could nudge the cursor. While this deadline is in the future, incidental remote input is
    /// ignored for *actions*: touches don't move the cursor, click, or restore brightness, and other
    /// buttons don't dispatch their bindings. Events are still read and tracked, so state stays
    /// consistent — only the misfiring is suppressed.
    private static var inputGuardDeadlineNanos: UInt64 = 0

    /// Seconds of quiet after a Power press. Long enough to cover the release plus a clumsy grip.
    static let inputGuardDuration: Double = 1.0

    static var isInputGuarded: Bool {
        DispatchTime.now().uptimeNanoseconds < inputGuardDeadlineNanos
    }

    static func armInputGuard(_ seconds: Double = inputGuardDuration) {
        inputGuardDeadlineNanos =
            DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
    }

    // MARK: - Touch guard (click-ring / centre)

    /// The click-ring directions and the centre button are pressed THROUGH the glass, so every one
    /// of them also lands as a touch: the cursor jumps, or the press is read as a swipe, and the two
    /// interpretations fight. This suppresses only the trackpad for a moment — unlike
    /// `inputGuardDeadlineNanos`, other buttons keep working normally.
    ///
    /// Kept shorter than `stickyDragThreshold` (0.5s) on purpose: press-and-hold-to-drag has to still
    /// start on time, so the guard must have expired before the drag begins.
    private static var touchGuardDeadlineNanos: UInt64 = 0

    static var touchGuardDuration: Double = 0.2

    static var isTouchGuarded: Bool {
        DispatchTime.now().uptimeNanoseconds < touchGuardDeadlineNanos
    }

    static func armTouchGuard(_ seconds: Double = touchGuardDuration) {
        touchGuardDeadlineNanos =
            DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
    }

    /// Buttons that are physically part of the touch surface.
    private static let onGlassButtons: Set<String> =
        ["ringUp", "ringDown", "ringLeft", "ringRight", "select"]


    /// Last observed state grouped first by physical remote, then collapsed to the app-level edge.
    /// This deduplicates mirrored interfaces without treating two remotes as the same device.
    private var remoteButtonState = MultiRemoteButtonState<String, String>()
    // The clickpad can remain connected after the interface that sent Select-down disappears.
    // Track mirrored downs so the last such interface can cancel an interrupted click.
    private var selectReporters = Set<IOHIDDevice>()
    // After Select-up the sticky drag still holds a synthetic left button down. Remember
    // which physical interfaces can drop it even while another remote remains connected.
    private var dragReporters = Set<IOHIDDevice>()
    private var pointerEnabled = true
    
    init(cursorController: CursorController, menuBarManager: MenuBarManager) {
        self.cursorController = cursorController
        self.menuBarManager = menuBarManager
    }

    private func remoteSourceID(for device: IOHIDDevice) -> String {
        if let serial = IOHIDDeviceGetProperty(
            device, kIOHIDSerialNumberKey as CFString
        ) as? String, !serial.isEmpty {
            return serial
        }
        let product = IOHIDDeviceGetProperty(
            device, kIOHIDProductKey as CFString
        ) as? String ?? "Siri Remote"
        let location = IOHIDDeviceGetProperty(
            device, kIOHIDLocationIDKey as CFString
        ) as? Int ?? 0
        return "\(product)@\(location)"
    }

    private func recordOpenedInterface(_ device: IOHIDDevice) {
        let source = remoteSourceID(for: device)
        let isNewPhysicalRemote = !deviceSources.values.contains(source)
        deviceSources[device] = source
        devices.append(device)
        if isNewPhysicalRemote {
            initialPressSuppressionDeadline[source] = DispatchTime.now().uptimeNanoseconds
                &+ Self.initialPressSuppressionWindowNanoseconds
            rmDebug("🛰 physical remote input ready source=\(source)")
        }
    }
    
    func removeAllRemoteDevices() {
        releaseAllHeldKeys()
        for d in devices {
            IOHIDDeviceRegisterInputValueCallback(d, nil, nil)
            IOHIDDeviceUnscheduleFromRunLoop(d, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDDeviceClose(d, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        devices.removeAll()
        deviceSources.removeAll()
        initialPressSuppressionDeadline.removeAll()
        suppressedInitialButtons.removeAll()
    }

    func openRemoteInterface(_ device: IOHIDDevice) -> Bool {
        if devices.contains(device) { return true }

        let usagePage = IOHIDDeviceGetProperty(
            device, kIOHIDPrimaryUsagePageKey as CFString
        ) as? Int ?? -1
        let usage = IOHIDDeviceGetProperty(
            device, kIOHIDPrimaryUsageKey as CFString
        ) as? Int ?? -1

        // MultitouchSupport needs the digitizer while we handle buttons. Even a brief seize
        // can interrupt that stream. Keep it and the IR/radio interfaces shared from the start.
        // The direct-PTT diagnostic requests exclusive access only for audio.
        var exclusive = usagePage != kHIDPage_Digitizer && usagePage != 0x20
            && (!directPushToTalk || (usagePage == 0x0C && usage == 0x04))
        let options = IOOptionBits(exclusive ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone)
        var result = IOHIDDeviceOpen(device, options)
        if exclusive && result != kIOReturnSuccess {
            rmDebug(String(format: "⚠️ FAILED to seize HID device usage=0x%X/0x%X (IOReturn=0x%X) — retrying non-exclusive",
                           usagePage, usage, result))
            exclusive = false
            result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        let vendor = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int ?? 0
        let product = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0
        guard result == kIOReturnSuccess else {
            rmDebug(String(format: "⚠️ FAILED to open HID device usage=0x%X/0x%X (vendor=0x%X product=0x%X IOReturn=0x%X)",
                           usagePage, usage, vendor, product, result))
            return false
        }
        rmDebug(String(format: "%@ HID device usage=0x%X/0x%X (vendor=0x%X product=0x%X)",
                       exclusive ? "🔒 SEIZED" : "🔓 OPENED non-exclusive", usagePage, usage, vendor, product))
        IOHIDDeviceRegisterInputValueCallback(device, inputValueCallback, Unmanaged.passUnretained(self).toOpaque())
        if captureMic || activateMic || nativePushToTalk || directPushToTalk {
            registerReportCapture(device)
        }
        if dumpReports { dumpHIDReports(device) }
        if activateMic {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, self.devices.contains(device) else { return }
                self.sendMicActivation(device)
            }
        }
        recordOpenedInterface(device)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        return true
    }

    /// Remove only the interface reported by IOHIDManager. Another physical Siri Remote may still
    /// own same-model sibling interfaces, so a single removal must never close the entire set.
    func removeRemoteDevice(_ device: IOHIDDevice) {
        guard let index = devices.firstIndex(where: { $0 == device }) else { return }
        let source = deviceSources[device] ?? remoteSourceID(for: device)
        IOHIDDeviceRegisterInputValueCallback(device, nil, nil)
        IOHIDDeviceUnscheduleFromRunLoop(
            device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue
        )
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        devices.remove(at: index)
        deviceSources[device] = nil
        if dragReporters.remove(device) != nil, dragReporters.isEmpty {
            endStickyDrag()
        }
        if selectReporters.remove(device) != nil,
           !selectReporters.contains(where: { deviceSources[$0] == source }) {
            suppressedInitialButtons[source]?.remove("select")
            if remoteButtonState.update(source: source, button: "select", pressed: false) == .globalUp {
                endPressScopedWork("select")
                endStickyDrag()
                onPhysicalButtonStateChanged?("select", false)
            }
        }
        if !deviceSources.values.contains(source) {
            initialPressSuppressionDeadline[source] = nil
            suppressedInitialButtons[source] = nil
            let globallyReleased = remoteButtonState.removeSource(source)
            for buttonName in globallyReleased {
                endPressScopedWork(buttonName)
                onPhysicalButtonStateChanged?(buttonName, false)
            }
            if !globallyReleased.isEmpty { voiceModeChord.reset() }
            rmDebug("🛰 physical remote input removed source=\(source); "
                    + "released=\(globallyReleased.sorted())")
        }
        rmDebug("🛰 input interface removed; \(devices.count) opened interface(s) remain")
    }
    
    /// Register a raw input-report callback (voice-capture diagnostic). The buffer must outlive the
    /// registration, so it's retained in `reportBuffers`.
    private func registerReportCapture(_ device: IOHIDDevice) {
        let bufLen = 512
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufLen)
        buf.initialize(repeating: 0, count: bufLen)
        let captureContext = MicReportCaptureContext(
            interfaceNumber: IOHIDDeviceGetProperty(device, "bInterfaceNumber" as CFString) as? Int ?? -1,
            locationID: IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? Int ?? -1,
            usagePage: IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? -1,
            usage: IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int ?? -1
        )
        reportBuffers.append(buf)
        reportCaptureContexts.append(captureContext)
        IOHIDDeviceRegisterInputReportCallback(device, buf, bufLen, inputReportCallback,
                                               Unmanaged.passUnretained(captureContext).toOpaque())
        rmDebug("🎤 mic-capture: raw report callback registered \(captureContext.label)")
    }

    // MARK: - Mic reverse-engineering diagnostics

    private func hidElementTypeName(_ t: IOHIDElementType) -> String {
        if t == kIOHIDElementTypeOutput     { return "output" }
        if t == kIOHIDElementTypeFeature    { return "feature" }
        if t == kIOHIDElementTypeCollection { return "collection" }
        return "input"
    }

    /// Byte length of each report, keyed "type:reportID", summed from element bit sizes.
    private func reportByteLengths(_ device: IOHIDDevice) -> [String: Int] {
        var bits: [String: Int] = [:]
        if let els = IOHIDDeviceCopyMatchingElements(device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] {
            for el in els {
                let key = "\(hidElementTypeName(IOHIDElementGetType(el))):\(IOHIDElementGetReportID(el))"
                bits[key, default: 0] += Int(IOHIDElementGetReportSize(el)) * Int(IOHIDElementGetReportCount(el))
            }
        }
        return bits.mapValues { ($0 + 7) / 8 }
    }

    /// `--dump-reports`: enumerate every HID element on this interface and GetReport each feature
    /// report id, logging the full control surface to /tmp/hypervibe.log (`🔎` lines).
    private func dumpHIDReports(_ device: IOHIDDevice) {
        let pup = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? -1
        let pu  = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int ?? -1
        let interfaceNumber = IOHIDDeviceGetProperty(device, "bInterfaceNumber" as CFString) as? Int ?? -1
        let locationID = IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? Int ?? -1
        let maxIn  = IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? Int ?? -1
        let maxOut = IOHIDDeviceGetProperty(device, kIOHIDMaxOutputReportSizeKey as CFString) as? Int ?? -1
        let maxFeat = IOHIDDeviceGetProperty(device, kIOHIDMaxFeatureReportSizeKey as CFString) as? Int ?? -1
        rmDebug(String(format: "🔎 interface=%d location=0x%X primaryUsagePage=0x%X usage=0x%X maxIn=%d maxOut=%d maxFeat=%d",
                       interfaceNumber, locationID, pup, pu, maxIn, maxOut, maxFeat))

        var featureIDs = Set<Int>()
        var outputIDs  = Set<Int>()
        if let els = IOHIDDeviceCopyMatchingElements(device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] {
            for el in els {
                let t = IOHIDElementGetType(el)
                let rid = Int(IOHIDElementGetReportID(el))
                if t == kIOHIDElementTypeFeature { featureIDs.insert(rid) }
                if t == kIOHIDElementTypeOutput  { outputIDs.insert(rid) }
                rmDebug(String(format: "🔎 el %@ reportID=%d usagePage=0x%X usage=0x%X sizeBits=%d count=%d",
                               hidElementTypeName(t), rid,
                               IOHIDElementGetUsagePage(el), IOHIDElementGetUsage(el),
                               IOHIDElementGetReportSize(el), IOHIDElementGetReportCount(el)))
            }
        }
        let lens = reportByteLengths(device)
        rmDebug("🔎 report byte-lengths: \(lens.sorted{ $0.key < $1.key }.map{ "\($0.key)=\($0.value)" }.joined(separator: " "))")
        rmDebug("🔎 outputIDs=\(outputIDs.sorted()) featureIDs=\(featureIDs.sorted())")

        // GetReport every feature report id we saw (plus a few common ones) so we can see current state.
        let probeIDs = Set(featureIDs).union([0, 1, 2, 3, 4, 5, 0xAF]).sorted()
        for id in probeIDs {
            let cap = 256
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
            defer { buf.deallocate() }
            var len: CFIndex = cap
            let r = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, CFIndex(id), buf, &len)
            if r == kIOReturnSuccess {
                let hex = (0..<min(Int(len), 48)).map { String(format: "%02x", buf[$0]) }.joined(separator: " ")
                rmDebug(String(format: "🔎 GetReport FEATURE id=%d len=%ld: %@", id, len, hex))
            } else {
                rmDebug(String(format: "🔎 GetReport FEATURE id=%d → 0x%X", id, r))
            }
        }
    }

    private func ioReturnName(_ value: IOReturn) -> String {
        switch value {
        case kIOReturnSuccess:       return "success"
        case kIOReturnError:         return "general error"
        case kIOReturnNotFound:      return "not found"
        case kIOReturnUnsupported:   return "unsupported"
        case kIOReturnNotWritable:   return "not writable"
        case kIOReturnNotOpen:       return "not open"
        case kIOReturnNotPermitted:  return "not permitted"
        case kIOReturnBadArgument:   return "bad argument"
        default:                     return "unknown"
        }
    }

    /// `--activate-mic`: write the enable byte to Feature report 0xFF on every virtual interface that
    /// actually declares it. IORegistry confirms that macOS splits the remote's same-UUID GATT Report
    /// characteristics into numbered IOHID interfaces and rewrites the individual reports to 0xFF.
    ///
    /// The current Linux gen-3 implementation reads each Report Reference descriptor and establishes
    /// that this firmware exposes no Output reports: it writes 0xAF to every writable Feature report,
    /// then receives microphone input as wire report 0xFA with a 99-byte Opus payload. The earlier
    /// macOS probe covered only five of seven virtual interfaces; diagnostic matching now includes
    /// the two usage-page-0x20 interfaces so this pass covers the complete report surface.
    private func sendMicActivation(_ device: IOHIDDevice) {
        let pup = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString) as? Int ?? -1
        let pu = IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsageKey as CFString) as? Int ?? -1
        let interfaceNumber = IOHIDDeviceGetProperty(device, "bInterfaceNumber" as CFString) as? Int ?? -1
        let locationID = IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? Int ?? -1

        let elements = IOHIDDeviceCopyMatchingElements(device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] ?? []
        let hasFeatureFF = elements.contains {
            IOHIDElementGetType($0) == kIOHIDElementTypeFeature && IOHIDElementGetReportID($0) == 0xFF
        }
        guard hasFeatureFF else {
            rmDebug(String(format: "🎬 activate-mic: skip interface=%d location=0x%X usage=0x%X/0x%X (no Feature 0xFF)",
                           interfaceNumber, locationID, pup, pu))
            return
        }

        rmDebug(String(format: "🎬 activate-mic: FEATURE target interface=%d location=0x%X usage=0x%X/0x%X",
                       interfaceNumber, locationID, pup, pu))
        var enable: [UInt8] = [0xAF]
        let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0xFF, &enable, enable.count)
        rmDebug(String(format: "🎬 SetReport FEATURE id=0xFF bytes=[AF] → 0x%X (%@)%@",
                       result, ioReturnName(result), result == kIOReturnSuccess ? " ✅" : ""))
    }

    /// `--direct-ptt`: exercise the hidden one-byte Feature report used by
    /// AppleEmbeddedBluetoothDeviceManagement for product IDs 0x314/0x315. Unlike
    /// `NativePushToTalk`, this sends the report through the already-open IOHID device, which lets
    /// us distinguish a blocked registry-property path from a blocked HID report path. Restrict the
    /// write to the management interface (usage page 0xFF00, usage 0x0B); all other interfaces are
    /// capture-only. Calling this with `false` sends the matching release byte.
    func setDirectPushToTalk(_ enabled: Bool) {
        if enabled {
            rmDebug("🗣 direct-ptt: re-arming all \(devices.count) interfaces before PTT")
            for device in devices {
                sendMicActivation(device)
            }
        }

        let targets = devices.filter { device in
            let usagePage = IOHIDDeviceGetProperty(
                device, kIOHIDPrimaryUsagePageKey as CFString
            ) as? Int ?? -1
            let usage = IOHIDDeviceGetProperty(
                device, kIOHIDPrimaryUsageKey as CFString
            ) as? Int ?? -1
            return usagePage == 0xFF00 && usage == 0x0B
        }

        guard !targets.isEmpty else {
            rmDebug("🗣 direct-ptt: management interface 0xFF00/0x0B not found")
            return
        }

        for device in targets {
            let interfaceNumber = IOHIDDeviceGetProperty(
                device, "bInterfaceNumber" as CFString
            ) as? Int ?? -1
            let locationID = IOHIDDeviceGetProperty(
                device, kIOHIDLocationIDKey as CFString
            ) as? Int ?? -1
            var payload: [UInt8] = [enabled ? 1 : 0]
            let result = payload.withUnsafeMutableBufferPointer { buffer in
                IOHIDDeviceSetReport(
                    device,
                    kIOHIDReportTypeFeature,
                    0x99,
                    buffer.baseAddress!,
                    buffer.count
                )
            }
            rmDebug(String(
                format: "🗣 direct-ptt: FEATURE id=0x99 bytes=[%02X] interface=%d location=0x%X → 0x%X (%@)%@",
                enabled ? 1 : 0,
                interfaceNumber,
                locationID,
                result,
                ioReturnName(result),
                result == kIOReturnSuccess ? " ✅" : ""
            ))
        }
    }

    func handleInputValue(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let sourceDevice = IOHIDElementGetDevice(element)
        guard let source = deviceSources[sourceDevice] else { return }
        let usagePage = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        let intValue = IOHIDValueGetIntegerValue(value)

        let identified = identifyButton(page: usagePage, usage: usage)
        rmDebug(String(format: "🎮 HID event: source=%@ page=0x%X usage=0x%X value=%d → %@",
                       source, usagePage, usage, intValue, identified ?? "<unmapped>"))
        guard let buttonName = identified else { return }

        defer { onButtonActivity?() }
        let isPressed = (intValue == 1)
        let transition = remoteButtonState.update(
            source: source, button: buttonName, pressed: isPressed
        )
        if buttonName == "select" {
            if isPressed {
                selectReporters.insert(sourceDevice)
            } else {
                if transition == .globalUp && isStickyDragging {
                    dragReporters = selectReporters.filter { deviceSources[$0] == source }
                    if dragReporters.isEmpty { dragReporters.insert(sourceDevice) }
                }
                selectReporters = selectReporters.filter { deviceSources[$0] != source }
            }
        }
        guard transition != .duplicate else { return }

        // Consume the complete first down/up pair for this physical remote only. Sibling interface
        // registration never re-arms it, and connecting B cannot swallow A's next real Siri press.
        if isPressed, let deadline = initialPressSuppressionDeadline.removeValue(forKey: source) {
            // A peer taking over a held button must still be able to release it.
            if transition == .globalDown && DispatchTime.now().uptimeNanoseconds <= deadline {
                suppressedInitialButtons[source, default: []].insert(buttonName)
                rmDebug("🎮 initial handshake press suppressed source=\(source) "
                        + "button=\(buttonName)")
                return
            }
        }
        if !isPressed, suppressedInitialButtons[source]?.remove(buttonName) != nil {
            if suppressedInitialButtons[source]?.isEmpty == true {
                suppressedInitialButtons[source] = nil
            }
            return
        }

        // Re-arm only the physical remote that produced this Siri edge. A source-only edge still
        // runs this step: when A remains held while B is pressed, logical Voice stays open but B
        // must be allowed to wake its own microphone and take over the incoming stream. 0xAF is the
        // evidence-backed gen-3 input-enable byte; unrelated reports remain untouched.
        if buttonName == "siri", isPressed,
           activateMic || shouldUseNativeDictation?() == true {
            let sourceDevices = devices.filter { deviceSources[$0] == source }
            rmDebug("🎬 activate-mic: Siri down source=\(source) — re-arming "
                    + "\(sourceDevices.count) interface(s)")
            for device in sourceDevices {
                sendMicActivation(device)
            }
        }

        // A source-only transition is a seamless handoff: another remote is still holding the
        // same logical button, so neither Voice nor any other continuous action should close/open.
        guard transition != .sourceOnly else {
            rmDebug("🎮 shared button handoff source=\(source) button=\(buttonName) "
                    + "pressed=\(isPressed)")
            return
        }
        if isPressed { onRemotePress?(buttonName) }
        onPhysicalButtonStateChanged?(buttonName, isPressed)

        // Pressing Power opens the input guard FIRST, so the rest of this press — and anything the
        // hand brushes on the way — cannot undo the dim it is about to trigger.
        if isPressed && buttonName == "power" {
            RemoteInputHandler.armInputGuard()
        }

        // Ring/centre presses come through the glass, so each one also arrives as a touch. Mute the
        // trackpad briefly so the press is not simultaneously read as a cursor move or a swipe.
        if isPressed && RemoteInputHandler.onGlassButtons.contains(buttonName) {
            RemoteInputHandler.armTouchGuard()
        }

        // Any real button press restores brightness — so after button.power dims all displays to
        // minimum (brightness action), pressing anything brings the backlight back to max. The
        // guard only restores when currently at/near minimum, so normal-brightness presses are a
        // no-op here. Press only, never release. Skipped inside the input guard, which is the whole
        // point of it: Power itself must not restore, and neither may an accidental brush.
        if isPressed && !RemoteInputHandler.isInputGuarded { Brightness.restoreIfDimmed() }

        // Volume keys are left to the remote's native BT/AVRCP absolute-volume path so they
        // control system volume in every app (we no longer arm the revert guard to undo it).

        let pressed = (intValue == 1)

        // A RELEASE must always stop a running auto-repeat, before any of the guards below — every
        // one of them returns without distinguishing press from release, and a swallowed release
        // leaves the repeat timer firing forever with no way to stop it but disconnecting the
        // remote. Observed with the Power input guard: hold an arrow, brush Power, let go, and the
        // arrow repeated without end. Not a `return` — the normal path still runs when it can.
        if !pressed, repeatTimers[buttonName] != nil {
            stopKeyRepeat(buttonName)
        }

        // Inside the Power input guard, other buttons are read and tracked but must not fire their
        // bindings — a button clipped while reaching for Power should do nothing. Power itself is
        // exempt so its own press/release still work normally.
        if buttonName != "power" && RemoteInputHandler.isInputGuarded {
            // Suppress the ACTION, not the bookkeeping. A release swallowed here still ends the
            // press, so nothing it armed is left scheduled.
            if !pressed { endPressScopedWork(buttonName) }
            return
        }

        // The app wheel is modal: while it is up every button belongs to it, including the release
        // of the very press that summoned it (which must not then toggle the layer).
        if RemoteInputHandler.isAppWheelOpen {
            // Modal routing may appear after a press began. Its release still has to close native/
            // external PTT, repeats, hold timers and every other press-scoped resource.
            if !pressed { endPressScopedWork(buttonName) }
            if pressed { onAppWheelButton?(buttonName) }
            return
        }

        // Voice mode is orthogonal to Layers. Recognize its two-button chord before either key can
        // reach push-to-talk or the ordinary tap/double engine. Mute already waits for its bound
        // double-tap window in the shipped configuration, but the cleanup below is deliberately
        // complete so a user's custom Mute hold/tap mapping cannot leak through either.
        let voiceModeRoute = voiceModeChord.route(
            buttonName: buttonName,
            pressed: pressed,
            muteIsDown: remoteButtonState.isPressed("mute"),
            enabled: shouldUseVoiceModeCycleChord?() == true
        )
        switch voiceModeRoute {
        case .cycle:
            cancelGestureWithoutAction("mute")
            cancelGestureWithoutAction("siri")
            onVoiceModeCycleRequested?()
            return
        case .consume:
            cancelGestureWithoutAction(buttonName)
            return
        case .passthrough:
            break
        }

        // Select is the trackpad click — handled separately for click/drag semantics.
        if buttonName == "select" {
            if pointerEnabled { handleSelectButton(pressed: isPressed) }
            return
        }

        // Config-driven only, with long-press discrimination.
        routeButton(buttonName, pressed: pressed)
    }

    /// Route a button press/release through the config engine. Priority on press: Spaces Mode →
    /// `.pushToTalk` (both raw edges, no discrimination) → `.repeatKey` (auto-repeat) →
    /// `.layer` (momentary layer) → multi-stage long-press / tap.
    /// Long-press is RELEASE-TO-SELECT (see the `holdThreshold`/`armedHolds` docs): a press
    /// captures one clock anchor plus every bound `.hold*` threshold, and elapsed time selects the
    /// deepest stage on release; a release before stage 1 fires the tap/double.
    /// Unbound events do nothing.
    /// If a layer button is held momentarily and a DIFFERENT button is pressed, the layer is being
    /// "used" (as a shift), so its release should revert — not toggle it sticky.
    private func markLayerUsed(byButton buttonName: String, pressed: Bool) {
        if pressed, let lb = layerButton, buttonName != lb { layerUsed = true }
    }

    /// Same, for non-`routeButton` input (center click, swipe, two-finger tap): if a momentary layer
    /// is held while one of those fires, count it as a use so the layer release reverts, not toggles.
    func noteLayerUsedByOtherInput() {
        if layerButton != nil { layerUsed = true }
    }

    private func routeButton(_ buttonName: String, pressed: Bool) {
        guard let controller = controller else { return }
        let tapKey = RemoteInputHandler.configKey(for: buttonName)
        // Capture the intended target before the hold-progress HUD is presented. A floating
        // HyperVibe panel must not become the apparent target for a shortcut already aimed at ChatGPT.
        let frontmostAppAtPress = pressed ? NSWorkspace.shared.frontmostApplication : nil
        // Capture release selection once. The layer branch and the hold-dispatch branch must make
        // the same decision even if this release lands exactly on a stage boundary.
        let releaseHoldSelection = pressed ? nil : currentHoldSelection(for: buttonName)

        // If a layer button is being held momentarily, ANY other button press "uses" it (so its
        // release reverts the layer instead of toggling it sticky). Mark this FIRST — before the
        // Spaces / repeatKey early-returns — so a repeat-bound or Spaces key still counts as a use.
        markLayerUsed(byButton: buttonName, pressed: pressed)

        let hasChatGPTDictationHold = (1...3).contains { stage in
            if case .chatGPTDictation? = controller.resolvedAction(
                for: Self.holdStageKey(tapKey, stage, .hold)) { return true }
            return false
        }

        // 1) Spaces Mode: while armed, the ring becomes a desktop switcher. Intercept on press,
        //    BEFORE any config dispatch, and consume so the normal binding doesn't also fire.
        //    (ring.up long-press is handled in the hold path below so a hold can toggle it off.)
        if spacesModeActive && pressed {
            switch tapKey {
            case "ring.left":
                Spaces.switchSpace(-1)
                restartSpacesModeTimer()
                print("🖥 Spaces Mode: ← space")
                return
            case "ring.right":
                Spaces.switchSpace(1)
                restartSpacesModeTimer()
                print("🖥 Spaces Mode: → space")
                return
            case "ring.down":
                sendKey(kVK_Escape)          // close Mission Control
                disarmSpacesMode()
                print("🖥 Spaces Mode: exit (ring.down)")
                return
            default:
                break                        // other buttons pass through normally, no disarm
            }
        }

        // 2) Push-to-talk: fire the combo on BOTH raw edges — press AND release — immediately,
        //    bypassing tap/double/taphold/hold discrimination and auto-repeat entirely. Built for
        //    toggle hotkeys (press = dictation ON, release = OFF), so the two edges must always
        //    come in matched pairs:
        //      - the release replays the combo CAPTURED AT PRESS TIME, and closes the pair even if
        //        the key no longer resolves to `.pushToTalk` (layer/mode change mid-hold, config
        //        hot-reload) — same reasoning as the unconditional repeat-timer stop below;
        //      - a release with no open pair fires nothing: its press was swallowed upstream (the
        //        first-press-after-connection guard, a modal intercept), so firing here would
        //        toggle the hotkey with no matching edge.
        //    Bookkeeping stays consistent for free: the HID state and media attribution are
        //    stamped in `handleInputValue` before any dispatch (the same contract every other
        //    early-return here relies on), and a push-to-talk press arms nothing — no stage
        //    timers, no pending tap, no repeat — so its release has nothing else to unwind.
        // Release BEFORE the activation delay elapsed → cancel the pending opener. The Voice hold
        // stays closed; an explicit quick-tap binding (or the pre-existing base binding temporarily
        // claimed by native dictation) is then allowed through the tap/double disambiguator.
        if !pressed, let pending = pushToTalkPending.removeValue(forKey: buttonName) {
            pending.cancel()   // released before activation → a quick tap, dictation not opened
            let nativeUsesBaseTap = nativePushToTalkUsesBaseTap.remove(buttonName) != nil
            if nativePushToTalkPending.remove(buttonName) != nil {
                onNativeDictationCancelled?()
            }
            nativeBusyHoldPending.remove(buttonName)
            // A configured push-to-talk button's BASE key IS the hold, so its quick actions live on
            // `.tap` / `.double`. When the native Settings switch claimed an ordinary base binding,
            // that base remains the single-tap fallback so enabling Voice does not erase an action.
            let now = CACurrentMediaTime()
            let configuredDouble = controller.hasBinding(for: tapVariant(tapKey, 2))
            let nativePasteDouble = shouldPasteLastNativeDictationOnDouble?() == true
            let singleTapKey: String? = {
                let explicit = tapKey + ".tap"
                if controller.hasBinding(for: explicit) { return explicit }
                if nativeUsesBaseTap, controller.hasBinding(for: tapKey) { return tapKey }
                return nil
            }()
            if configuredDouble || nativePasteDouble {
                // Reserving a double necessarily delays this ONE key's single by one tap window.
                // Unlike the old mutually-exclusive path, a lone explicit `.tap` is preserved.
                if let last = pushToTalkTapTime[buttonName], now - last < doubleTapWindow {
                    pushToTalkTapTime[buttonName] = nil
                    pushToTalkSecondTapCandidate.remove(buttonName)
                    pushToTalkSingleTapPending.removeValue(forKey: buttonName)?.cancel()
                    if nativePasteDouble {
                        rmDebug("🔘 \(tapKey).double → paste previous dictation")
                        onPasteLastNativeDictation?()
                    } else if configuredDouble {
                        let dbl = tapVariant(tapKey, 2)
                        if controller.handle(InputEvent(key: dbl)) {
                            print("🔘 \(dbl) (pushToTalk double)")
                        }
                    }
                } else {
                    pushToTalkTapTime[buttonName] = now
                    if let singleTapKey {
                        let work = DispatchWorkItem { [weak self] in
                            guard let self else { return }
                            self.pushToTalkSingleTapPending.removeValue(forKey: buttonName)
                            self.pushToTalkTapTime[buttonName] = nil
                            if self.controller?.handle(InputEvent(key: singleTapKey)) == true {
                                print("🔘 \(singleTapKey) (pushToTalk delayed single)")
                            }
                        }
                        pushToTalkSingleTapPending.removeValue(forKey: buttonName)?.cancel()
                        pushToTalkSingleTapPending[buttonName] = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapWindow,
                                                      execute: work)
                    }
                }
            } else {
                // No `.double` to disambiguate from → a lone quick tap fires `<key>.tap` immediately,
                // with zero window latency (e.g. Enter). The 0.2 s activation delay already separates
                // this quick tap from a hold (which opens dictation), so short- and long-press never
                // collide.
                pushToTalkTapTime[buttonName] = nil
                if let singleTapKey, controller.handle(InputEvent(key: singleTapKey)) {
                    print("🔘 \(singleTapKey) (pushToTalk tap)")
                }
            }
            return
        }
        // Release AFTER a native opener fired. No external key combo was ever sent.
        if !pressed, nativePushToTalkOpen.remove(buttonName) != nil {
            nativePushToTalkUsesBaseTap.remove(buttonName)
            onNativeDictationEnded?()
            return
        }
        // Release after a busy native hold crossed 0.2 s. It intentionally fires nothing: the
        // earlier utterance keeps owning Voice, and no external hotkey was opened.
        if !pressed, nativeBusyHoldOpen.remove(buttonName) != nil {
            nativePushToTalkUsesBaseTap.remove(buttonName)
            return
        }
        // Release AFTER the opener fired → fire the closing hotkey (dictation off).
        if !pressed, let keys = pushToTalkOpen.removeValue(forKey: buttonName) {
            Keys.synthesize(keys)
            onContinuousActionEnded?(tapKey)
            print("🔘 \(tapKey) → pushToTalk '\(keys)' (release edge)")
            return
        }
        // Press → SCHEDULE the opener for `pushToTalkActivationDelay` later. Only if the button is
        // still held then does it fire and "open" the pair (so the release fires the matching close).
        // `keys` is captured at press time so both edges use the SAME combo even if the binding
        // resolves differently mid-hold (a layer/mode change, a config hot-reload).
        let resolvedBase = pressed ? controller.resolvedAction(for: tapKey) : nil
        let configuredPushToTalkKeys: String? = {
            guard !hasChatGPTDictationHold else { return nil }
            if case let .pushToTalk(keys)? = resolvedBase { return keys }
            return nil
        }()
        let nativeRequested = pressed && !hasChatGPTDictationHold && Self.nativeDictationClaims(
            tapKey, enabled: shouldUseNativeDictation?() == true
        )
        let configuredPushToTalk = configuredPushToTalkKeys != nil
        let nativeHandled = Controller.HandledAction(
            key: tapKey,
            action: .pushToTalk(keys: configuredPushToTalkKeys ?? ""),
            presentation: configuredPushToTalk
                ? controller.resolvedPresentation(for: tapKey)
                : .init(label: L("Voice Input"), icon: "waveform")
        )
        // Capture this before calling out. Even if future target preparation regresses into a slow
        // callback, promotion remains anchored to the physical press rather than callback return.
        let activationDeadline = DispatchTime.now() + pushToTalkActivationDelay
        let admission = nativeRequested
            ? (onNativeDictationPrimed?(nativeHandled) ?? .unavailable) : .unavailable
        let nativeRoute = Self.nativeDictationPressRoute(
            admission: admission, configuredPushToTalk: configuredPushToTalk
        )
        let useNative = nativeRoute == .native
        let suppressExternalForBusyNative = nativeRoute == .busyConsumed
        let showNativeConfigurationError = admission == .misconfigured
        let usesNativeRoute = useNative || suppressExternalForBusyNative
        if pressed, nativeRoute != .ordinary {
            let keys = configuredPushToTalkKeys ?? ""
            let handled = usesNativeRoute ? nativeHandled : Controller.HandledAction(
                key: tapKey, action: .pushToTalk(keys: keys),
                presentation: controller.resolvedPresentation(for: tapKey)
            )
            if usesNativeRoute && !configuredPushToTalk {
                nativePushToTalkUsesBaseTap.insert(buttonName)
            } else {
                nativePushToTalkUsesBaseTap.remove(buttonName)
            }
            if let last = pushToTalkTapTime[buttonName],
               CACurrentMediaTime() - last < doubleTapWindow {
                // Prevent the first single from firing underneath a possible second press. A quick
                // release becomes the double; promotion to a hold deliberately consumes the run.
                pushToTalkSingleTapPending.removeValue(forKey: buttonName)?.cancel()
                pushToTalkSecondTapCandidate.insert(buttonName)
            }
            pushToTalkPending.removeValue(forKey: buttonName)?.cancel()   // supersede any stale pending
            if useNative {
                nativePushToTalkPending.insert(buttonName)
            } else if suppressExternalForBusyNative {
                nativeBusyHoldPending.insert(buttonName)
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.pushToTalkPending.removeValue(forKey: buttonName)
                self.pushToTalkTapTime[buttonName] = nil
                self.pushToTalkSecondTapCandidate.remove(buttonName)
                self.pushToTalkSingleTapPending.removeValue(forKey: buttonName)?.cancel()
                self.nativePushToTalkUsesBaseTap.remove(buttonName)
                if useNative {
                    self.nativePushToTalkPending.remove(buttonName)
                    self.nativePushToTalkOpen.insert(buttonName)
                    self.onNativeDictationBegan?()
                } else if suppressExternalForBusyNative {
                    self.nativeBusyHoldPending.remove(buttonName)
                    self.nativeBusyHoldOpen.insert(buttonName)
                    if showNativeConfigurationError {
                        self.onNativeDictationMisconfigured?()
                    }
                } else {
                    self.pushToTalkOpen[buttonName] = keys
                    Keys.synthesize(keys)
                }
                // This raw-edge fast path deliberately bypasses Controller.handle. It is not a
                // short notification: announce a continuous action only once the delayed opener
                // genuinely fires, then keep it alive until the matching release callback above.
                // A quick tap therefore shows only its `.tap`/`.double` action, never voice input.
                if !usesNativeRoute { self.onContinuousActionBegan?(handled) }
                let route = useNative ? "native dictation"
                    : (suppressExternalForBusyNative ? "native dictation busy (consumed)"
                       : "pushToTalk '\(keys)'")
                print("🔘 \(tapKey) → \(route) (press edge, +\(self.pushToTalkActivationDelay)s)")
            }
            pushToTalkPending[buttonName] = work
            DispatchQueue.main.asyncAfter(deadline: activationDeadline, execute: work)
            return
        }

        // 3) Hold-to-repeat: if this key resolves to a `.repeatKey` action, bypass the normal
        //    hold/double discrimination — a press fires once and starts an auto-repeat, and the
        //    release stops it. (Because this bypasses the `.hold` path, an inherited `<key>.hold`
        //    binding is intentionally NOT reachable for a `.repeatKey` key.)
        // Any release of a button that has a live repeat timer MUST stop it — even if the key no
        // longer resolves to `.repeatKey` (config hot-reload or an app/mode switch mid-hold, e.g. the
        // repeating Delete closed the window and focus moved). Otherwise the timer runs forever.
        if !pressed, repeatTimers[buttonName] != nil {
            stopKeyRepeat(buttonName)
            return
        }
        if case let .repeatKey(keys, delay, interval)? = controller.resolvedAction(for: tapKey) {
            if pressed {
                // `.repeatKey` also bypasses handle so it can hold a genuine key down. Announce the
                // binding once on press; timer ticks are implementation detail, not new UI events.
                controller.reportResolvedAction(for: tapKey)
                startKeyRepeat(buttonName, tapKey: tapKey, keys: keys, delay: delay, interval: interval)
            } else {
                stopKeyRepeat(buttonName)
            }
            return
        }

        // 4) Layer key: `.layer` and `.layerCycle` act like a shift/layer key with BOTH activation styles
        //    (see the `layerButton`/`stickyLayer` docs above). The layer key CONSUMES its own press —
        //    it fires nothing itself; keys pressed while a layer is active resolve in that layer
        //    (Controller.handle/hasBinding/resolvedAction all consult the active layer).
        if pressed {
            // Engage a layer if this key is a `.layer` binding — OR if it's the button that toggled
            // the current sticky layer on (so a re-tap can toggle OFF even when the `.layer` binding
            // isn't visible from inside the layer's own inherits chain).
            let resolved = controller.resolvedAction(for: tapKey)
            var gesture: LayerGesture?
            if case let .layer(name)? = resolved {
                gesture = .direct(name)
            } else if case .layerCycle? = resolved {
                switch controller.nextLayerInCycle(after: stickyLayer) {
                case .unavailable: break
                case .base: gesture = .cycle(nil)
                case .layer(let name): gesture = .cycle(name)
                }
            } else if buttonName == stickyButton, let s = stickyLayer {
                gesture = .direct(s)
            }
            if let gesture = gesture {
                ringRevisionAtPress = touchHandler?.circularMotionRevision
                if let name = gesture.target { controller.pushLayer(name) }
                else { controller.popLayer() }
                layerButton = buttonName
                layerGesture = gesture
                layerUsed = false
                print("🔘 \(tapKey) → layer '\(gesture.displayID)' (engage)")

                // A layer key may ALSO carry hold bindings. Fall through so its stages are armed by
                // the normal machinery — which is what gives it the progress card for free, rather
                // than the bespoke timer this used to have. With no hold bindings it consumes its
                // own press exactly as before.
                if !hasAnyHoldStage(tapKey) { return }
            }
        } else if layerButton == buttonName {
            // Reaching a hold stage means this press was never a layer gesture. Unwind the layer
            // engaged optimistically on press and DO NOT return — the hold path below still has to
            // dispatch the action, cancel the stage timers and dismiss the progress card. Returning
            // here left all three undone, so the card hung on screen looking like a stuck hold.
            if let selection = releaseHoldSelection, selection != .tap {
                unwindMomentaryLayer()
            } else {
                guard let gesture = layerGesture else {
                    endPressScopedWork(buttonName)
                    return
                }
                let name = gesture.displayID
                // Read synchronously: the HID release may precede the queued scroll output.
                if layerUsed || touchHandler?.circularMotionRevision != ringRevisionAtPress {
                    if let s = stickyLayer { controller.pushLayer(s) } else { controller.popLayer() }
                    print("🔘 \(tapKey) → layer '\(name)' (momentary release)")
                } else {
                    switch gesture {
                    case .direct(let target) where stickyLayer == target:
                        stickyLayer = nil; stickyButton = nil   // re-tap direct layer → toggle OFF
                        controller.popLayer()
                        onLayerToggle?(false, target)           // HUD: back to the base layer
                        print("🔘 \(tapKey) → layer '\(target)' (toggle off)")
                    case .direct(let target):
                        stickyLayer = target; stickyButton = buttonName
                        controller.pushLayer(target)
                        onLayerToggle?(true, target)
                        print("🔘 \(tapKey) → layer '\(target)' (toggle on)")
                    case .cycle(let target):
                        // A cycle has no per-layer toggle-off button to remember. Its next tap is
                        // resolved from the shared base action and advances again, including BASE.
                        stickyLayer = target
                        stickyButton = nil
                        if let target = target {
                            controller.pushLayer(target)
                            onLayerToggle?(true, target)
                        } else {
                            controller.popLayer()
                            onLayerToggle?(false, name)
                        }
                        print("🔘 \(tapKey) → layer '\(name)' (cycle)")
                    }
                }
                layerButton = nil
                layerGesture = nil
                layerUsed = false
                // This release was a layer gesture, so the hold path below must not dispatch — but
                // it still armed stage timers on the way in, and they have to be called off here.
                // Without this a short press left them scheduled and never told the card the hold
                // had ended, so the progress card appeared on an ordinary tap and stayed up.
                endPressScopedWork(buttonName)
                return
            }
        }

        // 5) Multi-stage long-press (RELEASE-TO-SELECT) + tap/double.
        if pressed {
            // Tap-then-hold: a press that lands within the double-tap window of a recent tap, on a
            // key that has a `.taphold*` menu, is the "hold" half of tap-then-hold — arm THAT second
            // menu (identical machinery, `.taphold*` bindings) instead of counting another tap.
            if isTapholdCandidate(buttonName, tapKey: tapKey),
               armHoldStages(buttonName: buttonName, tapKey: tapKey, family: .taphold,
                             frontmostAppAtPress: frontmostAppAtPress) {
                // This second press IS the hold half of tap-then-hold, so cancel the first tap's
                // DEFERRED delete (armed in handleTapPress) — otherwise it lands right before the menu.
                pendingTap.removeValue(forKey: buttonName)?.cancel()
                tapRun.removeValue(forKey: buttonName)
                lastTapTime[buttonName] = nil       // a taphold doesn't chain into another taphold
                return
            }
            // Plain long-press menu.
            if armHoldStages(buttonName: buttonName, tapKey: tapKey, family: .hold,
                             frontmostAppAtPress: frontmostAppAtPress) {
                return
            }
            // No hold menu bound: this is the ordinary tap, and holding it now auto-repeats since
            // nothing else claims the hold.
            handleTapPress(buttonName, tapKey: tapKey)
            startAutoRepeatIfEligible(buttonName, tapKey: tapKey)
        } else {
            // Release-to-select from elapsed monotonic time — never from delayed timer callbacks.
            guard let hold = armedHolds.removeValue(forKey: buttonName) else {
                // No hold stages: this is where the double-tap window OPENS. Measuring it from the
                // release rather than from the press is the point — a first tap held a little
                // longer would otherwise eat into the window, so how fast you must tap the second
                // time depended on how long you held the first.
                handleTapRelease(buttonName, tapKey: tapKey)
                return
            }
            let selection = releaseHoldSelection ?? HoldTiming.selection(
                elapsed: CACurrentMediaTime() - hold.startedAt,
                stageDelays: hold.stages.map(\.delay),
                cancelAt: hold.cancelAt)

            switch selection {
            case .cancel:
                cancelChatGPTDictationHold(buttonName, closeIfOpen: true)
                onHoldEnded?(hold.stages.count + 1)
                print("🔘 \(tapKey) hold cancelled")
            case .stage(let index):
                onHoldEnded?(index + 1)
                if index < hold.stages.count {
                    fireHold(controller: controller, buttonName: buttonName,
                             holdKey: hold.stages[index].key)
                } else {
                    cancelChatGPTDictationHold(buttonName, closeIfOpen: true)
                }
            case .tap:
                cancelChatGPTDictationHold(buttonName, closeIfOpen: false)
                onHoldEnded?(0)
                // Released before the first stage → it was a tap: fire the single (or a `.double`).
                fireTapOrDouble(buttonName, tapKey: tapKey)
            }
        }
    }

    /// Arm the release-to-select stages of a hold family (`.hold*` OR `.taphold*`) and raise the
    /// progress HUD. Returns false — arming nothing — if the button binds no stage in that family,
    /// so the caller can fall through to the next family or to the plain tap. This is the shared
    /// machinery behind both the plain long-press and the tap-then-hold menu; only the binding
    /// suffix differs. The release branch above is family-agnostic: it reads whichever `ArmedHold`
    /// the press populated.
    private func armHoldStages(buttonName: String, tapKey: String, family: HoldFamily,
                               frontmostAppAtPress: NSRunningApplication?) -> Bool {
        guard let controller = controller else { return false }

        // Resolve every bound stage with its EFFECTIVE delay first (the binding's own `after` wins;
        // the global threshold for that stage is the fallback), then order by time.
        var armed: [ArmedStage] = []
        for stage in 1...3 {
            let stageKey = RemoteInputHandler.holdStageKey(tapKey, stage, family)
            guard controller.hasBinding(for: stageKey) else { continue }
            let delay = controller.resolvedHoldDelay(for: stageKey) ?? holdStageThreshold(stage)
            armed.append(ArmedStage(key: stageKey, delay: delay, ordinal: stage))
        }
        guard !armed.isEmpty else { return false }
        // Equal effective delays keep their declared `.hold`/`.hold2`/`.hold3` order so the input
        // selection and HUD use one deterministic stage position.
        armed.sort {
            $0.delay == $1.delay ? $0.ordinal < $1.ordinal : $0.delay < $1.delay
        }

        let chatGPTTargetPID = frontmostAppAtPress.flatMap {
            Self.isChatGPT(bundleID: $0.bundleIdentifier, name: $0.localizedName)
                ? $0.processIdentifier : nil
        }
        var hudStages: [(threshold: TimeInterval, key: String, action: Action,
                         presentation: Config.Presentation?, isCancel: Bool)] = []
        for stage in armed {
            if let stageAction = controller.resolvedAction(for: stage.key) {
                var presentation = controller.resolvedPresentation(for: stage.key)
                if case .chatGPTDictation = stageAction, chatGPTTargetPID == nil {
                    presentation = Config.Presentation(label: "ChatGPT not frontmost", icon: "mic.fill")
                }
                hudStages.append((stage.delay, stage.key, stageAction,
                                  presentation, false))
            }
        }
        // Escape hatch: keep holding past the deepest stage and releasing does nothing at all.
        // ChatGPT dictation is an edge-paired hold: its matching release is the stop signal, so a
        // timeout cancel would make ordinary speaking-length holds stop early and show a false
        // Cancel card. Let this action remain armed until the physical release instead.
        var cancelAt: TimeInterval?
        let containsChatGPTDictation = armed.contains {
            if case .chatGPTDictation? = controller.resolvedAction(for: $0.key) { return true }
            return false
        }
        if !containsChatGPTDictation, holdCancelGrace > 0, let deepest = armed.last {
            let threshold = deepest.delay + holdCancelGrace
            cancelAt = threshold
            hudStages.append((threshold, "\(tapKey).cancel", Action.mouse(op: "click"),
                              Config.Presentation(label: "Cancel", icon: "arrow.uturn.backward"), true))
        }
        let startedAt = CACurrentMediaTime()
        armedHolds[buttonName] = ArmedHold(startedAt: startedAt, stages: armed, cancelAt: cancelAt)
        // Stage 0 is the ordinary tap — releasing early fires it (see the release branch).
        let base = controller.resolvedAction(for: tapKey).map {
            (key: tapKey, action: $0, presentation: controller.resolvedPresentation(for: tapKey))
        }
        onHoldBegan?(startedAt, base, hudStages)
        if let shortcut = base.flatMap({ item -> String? in
            guard case let .keystroke(keys) = item.action else { return nil }
            return keys
        }), let dictationStage = armed.first(where: {
            if case .chatGPTDictation? = controller.resolvedAction(for: $0.key) { return true }
            return false
        }) {
            armChatGPTDictationHold(buttonName: buttonName, keys: shortcut,
                                    stageKey: dictationStage.key,
                                    threshold: dictationStage.delay,
                                    startedAt: startedAt,
                                    targetPID: chatGPTTargetPID)
        }
        return true
    }

    /// Select the action that the HUD represents at this instant. Both sides use the exact same
    /// monotonic anchor and threshold comparison (`>=`), removing the timer-callback race where the
    /// Cancel arrow was already visible but release still dispatched Quit App.
    private func currentHoldSelection(
        for buttonName: String,
        at now: CFTimeInterval = CACurrentMediaTime()
    ) -> HoldSelection? {
        guard let hold = armedHolds[buttonName] else { return nil }
        return HoldTiming.selection(
            elapsed: now - hold.startedAt,
            stageDelays: hold.stages.map(\.delay),
            cancelAt: hold.cancelAt)
    }

    /// A press qualifies as the "hold" half of tap-then-hold when the key carries a `.taphold*` menu
    /// AND a tap ended within `doubleTapWindow`. Recorded on tap release, so a first tap held past
    /// the window (which auto-repeats) has already let the window lapse and won't trip this.
    private func isTapholdCandidate(_ buttonName: String, tapKey: String) -> Bool {
        guard hasAnyHoldStage(tapKey, family: .taphold), let t = lastTapTime[buttonName] else {
            return false
        }
        return CACurrentMediaTime() - t < doubleTapWindow
    }

    /// The two hold-menu families a button can carry. `.hold*` is the plain long-press; `.taphold*`
    /// is the second menu reached by tap-then-hold. Both use the identical release-to-select
    /// machinery below — only the binding suffix differs.
    enum HoldFamily: String { case hold, taphold }

    /// The binding key for a hold stage in a family: (hold, 1) → `<key>.hold`, (taphold, 2) →
    /// `<key>.taphold2`, etc. Stage 1 has no numeric suffix.
    static func holdStageKey(_ tapKey: String, _ stage: Int, _ family: HoldFamily = .hold) -> String {
        let n = stage >= 2 ? "\(stage)" : ""
        return tapKey + "." + family.rawValue + n
    }

    /// The configured threshold (seconds) at which a hold stage is reached.
    private func holdStageThreshold(_ stage: Int) -> TimeInterval {
        switch stage {
        case 2:  return holdThreshold2
        case 3:  return holdThreshold3
        default: return holdThreshold
        }
    }

    private func armChatGPTDictationHold(buttonName: String, keys: String,
                                         stageKey: String, threshold: TimeInterval,
                                         startedAt: CFTimeInterval, targetPID: pid_t?) {
        chatGPTDictationHolds[buttonName]?.pending?.cancel()
        var hold = ChatGPTDictationHold(keys: keys, stageKey: stageKey,
                                        startedAt: startedAt, threshold: threshold,
                                        pending: nil, targetPID: targetPID, opened: false)
        let work = DispatchWorkItem { [weak self] in
            self?.beginChatGPTDictationHold(buttonName)
        }
        hold.pending = work
        chatGPTDictationHolds[buttonName] = hold
        DispatchQueue.main.asyncAfter(deadline: .now() + threshold, execute: work)
    }

    private func beginChatGPTDictationHold(_ buttonName: String) {
        guard var hold = chatGPTDictationHolds[buttonName], !hold.opened else { return }
        guard let controller,
              case .chatGPTDictation? = controller.resolvedAction(for: hold.stageKey) else {
            cancelChatGPTDictationHold(buttonName, closeIfOpen: false)
            return
        }
        guard let processID = hold.targetPID,
              let app = NSRunningApplication(processIdentifier: processID),
              !app.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == processID,
              Self.isChatGPT(bundleID: app.bundleIdentifier, name: app.localizedName) else {
            rmDebug("🎙 ChatGPT dictation hold ignored: ChatGPT is not frontmost")
            return
        }
        // The shortcut is sent through the normal session event tap while ChatGPT is active.
        // Posting directly to a background PID can bypass the app's keyboard shortcut handling.
        Keys.synthesize(hold.keys)
        hold.opened = true
        hold.pending = nil
        chatGPTDictationHolds[buttonName] = hold
        controller.reportResolvedAction(for: hold.stageKey)
        rmDebug("🎙 ChatGPT dictation shortcut sent to foreground ChatGPT")
    }

    private func finishChatGPTDictationHold(_ buttonName: String, holdKey: String) {
        guard var hold = chatGPTDictationHolds[buttonName], hold.stageKey == holdKey else {
            return
        }
        hold.pending?.cancel()
        hold.pending = nil
        chatGPTDictationHolds[buttonName] = hold
        // A busy main queue can delay the threshold callback until after the physical release.
        // Preserve the edge pair by opening first, then closing, only when the gesture qualified.
        if !hold.opened,
           CACurrentMediaTime() - hold.startedAt >= hold.threshold {
            beginChatGPTDictationHold(buttonName)
            hold = chatGPTDictationHolds[buttonName] ?? hold
        }
        chatGPTDictationHolds.removeValue(forKey: buttonName)
        guard hold.opened else { return }
        guard let processID = hold.targetPID,
              let app = NSRunningApplication(processIdentifier: processID),
              !app.isTerminated,
              Self.isChatGPT(bundleID: app.bundleIdentifier, name: app.localizedName) else {
            NSLog("[siriRemote] ChatGPT dictation release skipped because its process exited")
            return
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == processID {
            Keys.synthesize(hold.keys)
            rmDebug("🎙 ChatGPT dictation release shortcut sent to foreground ChatGPT")
        } else {
            Keys.synthesize(hold.keys, to: processID)
            rmDebug("🎙 ChatGPT dictation release shortcut sent to captured ChatGPT process")
        }
    }

    private func cancelChatGPTDictationHold(_ buttonName: String, closeIfOpen: Bool) {
        guard let hold = chatGPTDictationHolds.removeValue(forKey: buttonName) else { return }
        hold.pending?.cancel()
        guard closeIfOpen, hold.opened,
              let processID = hold.targetPID,
              let app = NSRunningApplication(processIdentifier: processID),
              !app.isTerminated,
              Self.isChatGPT(bundleID: app.bundleIdentifier, name: app.localizedName) else {
            return
        }
        Keys.synthesize(hold.keys, to: processID)
    }

    private static func isChatGPT(bundleID: String?, name: String?) -> Bool {
        let knownBundleIDs: Set<String> = ["com.openai.chatgpt", "com.openai.chat", "com.openai.codex"]
        if let bundleID, knownBundleIDs.contains(bundleID.lowercased()) { return true }
        return name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "chatgpt"
    }

    /// Run a long-press (`<key>.hold*`) action, fired on release by the hold path. `ring.up.hold`
    /// additionally toggles Spaces Mode: the first long-press runs its config action (open Mission
    /// Control) and arms; a second long-press while armed closes Mission Control (Escape) and
    /// disarms instead of re-opening. (Arming now happens on release — see the release-to-select model.)
    private func fireHold(controller: Controller, buttonName: String, holdKey: String) {
        if case .chatGPTDictation? = controller.resolvedAction(for: holdKey) {
            finishChatGPTDictationHold(buttonName, holdKey: holdKey)
            return
        }
        cancelChatGPTDictationHold(buttonName, closeIfOpen: true)
        if holdKey == "ring.up.hold" {
            if spacesModeActive {
                sendKey(kVK_Escape)              // close Mission Control
                disarmSpacesMode()
                print("🖥 Spaces Mode: exit (ring.up long-press)")
                return
            }
            if controller.handle(InputEvent(key: holdKey)) { print("🔘 \(holdKey) (config)") }
            armSpacesMode()                      // Mission Control now open → arm desktop switching
            return
        }
        if controller.handle(InputEvent(key: holdKey)) { print("🔘 \(holdKey) (config)") }
    }

    // MARK: - Hold-to-repeat (Feature 1)

    /// Start auto-repeating `keys` for `buttonName`. Fires once immediately (through the config
    /// path so it's logged like any dispatch), then after `delay` repeats every `interval` on the
    /// main queue until `stopKeyRepeat`. Repeats call `Keys.synthesize` directly to avoid
    /// re-resolving the binding every tick.
    /// How long a button must be held before it starts auto-repeating. Decoupled from `holdThreshold`
    /// (~a keyboard's "delay until repeat"): auto-repeat only happens on keys with NO `.hold*` menu,
    /// so there is no hold stage for it to race — it can start sooner than the hold threshold without
    /// any conflict, which keeps a held Delete feeling as snappy as a real keyboard. Was tied to
    /// `holdThreshold` (0.5s); that made a held key feel sluggish to start for no benefit here.
    private let autoRepeatDelay: TimeInterval = RemoteInputHandler.systemInitialKeyRepeat()

    /// Held-key repeat timing read from the USER'S OWN keyboard settings, so a held remote key repeats at
    /// EXACTLY their keyboard's rate. macOS stores these in NSGlobalDomain as integer 15 ms "ticks":
    /// `InitialKeyRepeat` = delay before the first repeat, `KeyRepeat` = interval between repeats. This
    /// user runs 15 / 1 → 225 ms / 15 ms (the fastest). Our old hard-coded 60 ms interval was 4× too slow,
    /// which read as a sluggish, choppy "re-send" rather than a smooth hold. Floored so a pathological
    /// value can't spin the CPU. (Read once at init; a mid-session settings change needs an app restart.)
    private static let keyRepeatTickSeconds = 0.015
    private static func systemInitialKeyRepeat() -> TimeInterval {
        max(0.05, globalRepeatTicks("InitialKeyRepeat", fallback: 25) * keyRepeatTickSeconds)   // default ≈ 375 ms
    }
    private static func systemKeyRepeatInterval() -> TimeInterval {
        max(0.008, globalRepeatTicks("KeyRepeat", fallback: 6) * keyRepeatTickSeconds)           // default ≈ 90 ms
    }
    private static func globalRepeatTicks(_ key: String, fallback: Double) -> Double {
        (CFPreferencesCopyAppValue(key as CFString, kCFPreferencesAnyApplication) as? NSNumber)?.doubleValue ?? fallback
    }
    /// Interval between held-KEYSTROKE repeats (Delete, arrows) — matches the keyboard rate above. Media
    /// keeps the slower discrete `autoRepeatInterval` below, since each media tick steps one notch and 66/s
    /// would make volume/brightness fly.
    private let keystrokeRepeatInterval: TimeInterval = RemoteInputHandler.systemKeyRepeatInterval()
    /// A `.taphold*` key DEFERS its tap (see `handleTapPress`), so for it the held-key repeat is what
    /// delivers the FIRST delete of a plain hold — engage it this fast rather than after the full
    /// `autoRepeatDelay`, so holding to delete stays responsive (~130 ms, not 300 ms). Must stay LONGER
    /// than a deliberate quick tap, or the "tap" half of tap-then-hold would fire a delete before the
    /// hold is recognised. This is the tap-vs-hold discrimination point for taphold keys.
    private let tapholdHoldOnset: TimeInterval = 0.13
    /// ~16 repeats/second once it starts, roughly matching the system key-repeat feel.
    private let autoRepeatInterval: TimeInterval = 0.06

    /// Hold-to-repeat for keys that never asked for it: if a button has a tap binding and no
    /// `.hold*` binding, nothing else claims the hold, so holding it repeats the tap.
    ///
    /// Restricted to actions where repeating is *meaningful and harmless* — a real keystroke or a
    /// media key, or relative brightness step. Repeating the others would be actively wrong:
    /// `applescript`/`shell` would re-run
    /// a side effect dozens of times (a bound Mute toggle would flap on and off), `launch` would
    /// reopen an app, `mode`/`layer` would thrash the active layer, `brightness` would re-set the
    /// same value. A modifier-only chord ("hyperkey") is excluded too: it has no main key, so it is
    /// held rather than tapped, and repeating it means nothing.
    ///
    /// Opting out is already possible without new config: bind any `.hold` stage to the button and
    /// that claims the hold instead.
    private func startAutoRepeatIfEligible(_ buttonName: String, tapKey: String) {
        guard let controller = controller,
              let action = controller.resolvedAction(for: tapKey) else { return }

        switch action {
        case .keystroke(let keys):
            // mainKey == nil ⇒ modifier-only chord; there is no key to repeat.
            guard KeyMap.parse(keys)?.mainKey != nil else { return }
        case .media, .brightnessStep:
            break
        default:
            return
        }

        // A KEYSTROKE holds down and repeats as a genuine key (the initial tap already typed the
        // first character with the key up, so the hold begins after `autoRepeatDelay`). MEDIA and
        // BRIGHTNESS STEP keep the discrete re-tap below, which is correct for them — each press
        // moves one notch, so "repeating" means stepping, not holding.
        if case .keystroke(let keys) = action {
            // A taphold key deferred its tap, so this repeat delivers the FIRST delete of a plain hold —
            // engage it fast (`tapholdHoldOnset`). A quick tap releases before then and is deferred.
            let onset = hasAnyHoldStage(tapKey, family: .taphold) ? tapholdHoldOnset : autoRepeatDelay
            startHeldKeyRepeat(buttonName, tapKey: tapKey, keys: keys,
                               delay: onset, interval: keystrokeRepeatInterval, pressNow: false)
            return
        }

        stopKeyRepeat(buttonName)   // never stack two repeats on one button
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + autoRepeatDelay, repeating: autoRepeatInterval)
        // Re-dispatch through the controller rather than synthesizing directly, so each repeat
        // resolves against the CURRENT mode/layer — holding a key while the frontmost app changes
        // then does the right thing instead of replaying a stale keystroke.
        rmDebug("🔁 media-repeat ARM \(buttonName) → \(tapKey)")
        timer.setEventHandler { [weak self] in
            guard let self = self, let controller = self.controller else { return }
            // Check against ground truth before every repeat. `remoteButtonState` is maintained by the
            // HID decoder from real transitions, so if the button is not actually held any more,
            // this timer has outlived its press and must die — whatever desynchronised it.
            //
            // A repeat that survives its release is unbounded: it types forever with no way to stop
            // it short of unpairing the remote. That has been seen and could not be reproduced on
            // demand, so rather than guess at the cause, the damage is bounded to one interval.
            guard self.remoteButtonState.isPressed(buttonName) else {
                rmDebug("🔁 media-repeat ORPHANED \(buttonName) — button not held, stopping")
                self.stopKeyRepeat(buttonName)
                return
            }
            _ = controller.handle(InputEvent(key: tapKey))
        }
        repeatTimers[buttonName] = timer
        timer.resume()
    }

    private func startKeyRepeat(_ buttonName: String, tapKey: String, keys: String,
                                delay: Double, interval: Double) {
        // `.repeatKey`: the press itself is the first character, so the key goes down NOW and holds.
        startHeldKeyRepeat(buttonName, tapKey: tapKey, keys: keys,
                           delay: delay, interval: interval, pressNow: true)
    }

    /// Hold a keystroke DOWN and let it auto-repeat as a GENUINE held key — not the old rapid
    /// press-release re-tap. `holdBegin` presses it down (and, when `pressNow`, that IS the first
    /// character); each tick re-fires it with the OS auto-repeat flag while the key stays down;
    /// `stopKeyRepeat` lifts it. `pressNow` is true for `.repeatKey` (the press = the first char) and
    /// false when auto-repeating a plain tap (the tap already typed once with the key up, so the hold
    /// only begins after `delay` — that keeps a quick tap a single character).
    ///
    /// The held key is released ONLY by `stopKeyRepeat`, and every teardown path funnels there, so a
    /// held key can never outlive its button and stick down — the one failure mode a held key adds
    /// over the old re-tap. If you add a new teardown path, it MUST call `stopKeyRepeat`.
    private func startHeldKeyRepeat(_ buttonName: String, tapKey: String, keys: String,
                                    delay: TimeInterval, interval: TimeInterval, pressNow: Bool) {
        stopKeyRepeat(buttonName)   // releases any prior held key AND cancels its timer

        if pressNow {
            guard let held = Keys.holdBegin(keys) else { return }
            heldRepeatKeys[buttonName] = held
            heldKeyEngaged.insert(buttonName)
            print("🔘 \(tapKey) ⤓ hold (config)")
        }

        // `.strict` stops the system COALESCING / DEFERRING this timer for power savings. WITHOUT it a
        // ~15 ms timer on the main queue actually fires at ~36 ms and wildly uneven (measured: avg 36 ms,
        // spikes to 74 ms) — precisely the "slower + choppy than the keyboard" the held keys felt. WITH
        // `.strict` + tight leeway it holds ~15 ms / 67 per second, matching the keyboard's own repeat.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now() + delay, repeating: interval, leeway: .nanoseconds(100_000))
        rmDebug("🔁 held-repeat ARM \(buttonName) keys=\(keys) pressNow=\(pressNow)")
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            // Ground truth: `remoteButtonState` comes from real HID transitions. A timer outliving its
            // press must die — and because `stopKeyRepeat` also LIFTS the held key, an orphaned
            // repeat can never leave a key stuck down (unbounded typing until the remote unpairs).
            guard self.remoteButtonState.isPressed(buttonName) else {
                rmDebug("🔁 held-repeat ORPHANED \(buttonName) — button not held, stopping")
                self.stopKeyRepeat(buttonName)
                return
            }
            // Re-resolve each tick: if the binding moved (app switch / hot-reload) or is gone, stop —
            // which releases the key — rather than hold a key whose meaning changed out from under it.
            let sameKeys: String?
            switch self.controller?.resolvedAction(for: tapKey) {
            case .repeatKey(let cur, _, _)?: sameKeys = cur
            case .keystroke(let cur)?:       sameKeys = cur
            default:                         sameKeys = nil
            }
            guard sameKeys == keys else {
                rmDebug("🔁 held-repeat STALE \(buttonName) — binding changed, stopping")
                self.stopKeyRepeat(buttonName)
                return
            }
            if let held = self.heldRepeatKeys[buttonName] {
                Keys.holdRepeat(held)                        // key stays down, OS auto-repeat flag
            } else if let held = Keys.holdBegin(keys) {
                self.heldRepeatKeys[buttonName] = held       // first repeat of a plain-tap hold
                self.heldKeyEngaged.insert(buttonName)       // this press became a hold, not a tap
            }
        }
        repeatTimers[buttonName] = timer
        timer.resume()
    }

    /// Stop a button's repeat: LIFT its held key (if any) AND cancel its timer. This is the single
    /// release point for `heldRepeatKeys` — every teardown path calls it, which is what guarantees a
    /// held key never outlives its button. Safe on a button with nothing armed.
    private func stopKeyRepeat(_ buttonName: String) {
        if let held = heldRepeatKeys.removeValue(forKey: buttonName) {
            Keys.holdEnd(held)   // release the genuinely-held key, or it sticks down
            rmDebug("🔁 held-repeat RELEASE \(buttonName)")
        }
        if let timer = repeatTimers.removeValue(forKey: buttonName) {
            rmDebug("🔁 repeat STOP \(buttonName)")
            timer.cancel()
        }
    }

    private func stopAllKeyRepeats() {
        // Route every armed button through stopKeyRepeat so held keys are LIFTED, not just timers
        // cancelled — a cancelled timer that left a key down would stick it forever.
        for name in Set(repeatTimers.keys).union(heldRepeatKeys.keys) { stopKeyRepeat(name) }
    }

    // MARK: - Spaces Mode (Feature 2)

    /// Arm Spaces Mode (called right after ring.up.hold opens Mission Control) and start the
    /// inactivity timer.
    private func armSpacesMode() {
        spacesModeActive = true
        restartSpacesModeTimer()
        rmDebug("🖥 Spaces Mode armed (\(spacesModeWindow)s window)")
    }

    /// Restart the inactivity timer: after `spacesModeWindow` seconds with no left/right switch,
    /// Spaces Mode disarms on its own (Mission Control is left as-is on a timeout — not closed).
    private func restartSpacesModeTimer() {
        spacesModeTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.spacesModeTimer = nil
            self.spacesModeActive = false
            rmDebug("🖥 Spaces Mode timed out")
        }
        spacesModeTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + spacesModeWindow, execute: work)
    }

    private func disarmSpacesMode() {
        spacesModeActive = false
        spacesModeTimer?.cancel()
        spacesModeTimer = nil
    }

    /// The event key for the nth consecutive tap: 1 → `<key>`, 2 → `.double`, 3 → `.triple`.
    private func tapVariant(_ tapKey: String, _ n: Int) -> String {
        switch n {
        case 2:  return tapKey + ".double"
        case 3:  return tapKey + ".triple"
        default: return tapKey
        }
    }

    /// How many taps this key is worth waiting for — its deepest BOUND multi-tap variant. 1 means
    /// nothing to disambiguate, so the tap need not be held at all. This is what keeps the cost of
    /// `.triple` local to the keys that use it.
    private func deepestTapCount(_ tapKey: String) -> Int {
        guard let controller = controller else { return 1 }
        if controller.hasBinding(for: tapKey + ".triple") { return 3 }
        if controller.hasBinding(for: tapKey + ".double") { return 2 }
        return 1
    }

    /// Resolve the run after the window elapses: whatever count we reached is what the user meant.
    private func scheduleTapResolution(_ buttonName: String, tapKey: String) {
        pendingTap[buttonName]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, let controller = self.controller else { return }
            let n = self.tapRun.removeValue(forKey: buttonName) ?? 1
            self.pendingTap[buttonName] = nil
            let key = self.tapVariant(tapKey, n)
            if controller.handle(InputEvent(key: key)) { print("🔘 \(key) (config)") }
        }
        pendingTap[buttonName] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapWindow, execute: work)
    }

    /// Press half of the multi-tap machine, for keys with NO hold stages.
    ///
    /// A press landing while a run is pending advances that run, and reaching the deepest bound
    /// count fires HERE rather than waiting for the release — which is what keeps a double as
    /// immediate as it has always been on keys that bind no triple.
    private func handleTapPress(_ buttonName: String, tapKey: String) {
        guard let controller = controller else { return }
        tapFiredThisPress.remove(buttonName)
        heldKeyEngaged.remove(buttonName)      // fresh press — a prior hold no longer applies

        pendingTap.removeValue(forKey: buttonName)?.cancel()
        let n = (tapRun[buttonName] ?? 0) + 1
        tapRun[buttonName] = n

        // Deepest bound count reached — nothing further to wait for … UNLESS this key has a `.taphold*`
        // menu. Then the next press could be the hold half of tap-then-hold, so firing the tap NOW would
        // leak it (e.g. Back sending Delete before its close-window menu). Defer instead: a QUICK release
        // schedules it via `handleTapRelease` (cancelled if a taphold follows); a HELD press fires it
        // fast through the repeat's short `tapholdHoldOnset`. Non-taphold keys are unchanged (immediate).
        if n >= deepestTapCount(tapKey) && !hasAnyHoldStage(tapKey, family: .taphold) {
            tapRun.removeValue(forKey: buttonName)
            tapFiredThisPress.insert(buttonName)
            let key = tapVariant(tapKey, n)
            if controller.handle(InputEvent(key: key)) { print("🔘 \(key) (config)") }
        }
    }

    /// Release half: open the next window, timed from HERE.
    private func handleTapRelease(_ buttonName: String, tapKey: String) {
        // A tap just ended here — start the tap-then-hold watch window (harmless on keys with no
        // `.taphold*`, since `isTapholdCandidate` checks for that binding before using this).
        lastTapTime[buttonName] = CACurrentMediaTime()
        // If this press was HELD long enough to engage the repeat (a plain hold, not a quick tap), the
        // hold already delivered its deletes — the DEFERRED tap of a `.taphold*` key must not ALSO fire.
        let wasHold = heldKeyEngaged.remove(buttonName) != nil
        // The press that just ended already fired its variant; it must not start a fresh run.
        guard tapFiredThisPress.remove(buttonName) == nil else { return }
        guard tapRun[buttonName] != nil, !wasHold else { tapRun.removeValue(forKey: buttonName); return }
        scheduleTapResolution(buttonName, tapKey: tapKey)
    }

    /// Multi-tap for keys that DO have hold stages, where every half necessarily happens on release
    /// — a further press cannot be called a tap until it is known not to be a hold.
    private func fireTapOrDouble(_ buttonName: String, tapKey: String) {
        guard let controller = controller else { return }

        pendingTap.removeValue(forKey: buttonName)?.cancel()
        let n = (tapRun[buttonName] ?? 0) + 1
        tapRun[buttonName] = n

        if n >= deepestTapCount(tapKey) {
            tapRun.removeValue(forKey: buttonName)
            let key = tapVariant(tapKey, n)
            if controller.handle(InputEvent(key: key)) { print("🔘 \(key) (config)") }
        } else {
            scheduleTapResolution(buttonName, tapKey: tapKey)
        }
    }
    
    /// A permission change interrupts the physical press. A later Select-up must
    /// never click a permission dialog or start a drag when the permission returns.
    func setPointerEnabled(_ enabled: Bool) {
        guard enabled != pointerEnabled else { return }
        pointerEnabled = enabled
        if isSelectPressed || clickActiveClearWork != nil { endPressScopedWork("select") }
        endStickyDrag()
    }

    /// Drop whatever sticky drag is carrying. Safe to call when not dragging.
    func endStickyDrag() {
        guard isStickyDragging else { return }
        print("🔘 Select button: sticky drag ended")
        isStickyDragging = false
        dragReporters.removeAll()
        isDragging = false
        cursorController.isDragging = false
        cursorController.mouseUp()
        onStickyDrag?(false)
    }

    private let dumpPress = CommandLine.arguments.contains("--dump-press")

    private func handleSelectButton(pressed: Bool) {
        if dumpPress {
            rmDebug(String(format: "PRESSLOG t=%.4f BUTTON %@",
                           CACurrentMediaTime(), pressed ? "DOWN" : "UP"))
        }
        if pressed { noteLayerUsedByOtherInput() }   // center-click while holding a layer = momentary use
        if pressed && !isSelectPressed {
            // Already carrying something → this press is the drop, and nothing else.
            if isStickyDragging {
                endStickyDrag()
                isSelectPressed = true
                isDropPress = true
                return
            }
            isDropPress = false
            isSelectPressed = true
            isDragging = false
            selectPressTime = mach_absolute_time()
            cursorController.isClickActive = true

            // A pending clear from the PREVIOUS release would otherwise land 0.1s into this press
            // and drop isClickActive while the button is physically down — which opens the
            // press-freeze (so a resting finger drifts the cursor mid-click) and defeats the
            // "don't tap while the physical click is active" guard on the touch side.
            clickActiveClearWork?.cancel()
            clickActiveClearWork = nil

            // Start drag after threshold. Held in a cancellable item so it belongs to THIS press:
            // checking `isSelectPressed` alone is not enough, because a quick click-then-press
            // (release at 0.10s, press again at 0.20s) leaves the first press's closure to fire at
            // 0.25s and start a drag 0.05s into the second press — breaking double-click and
            // micro-dragging whatever is under the cursor.
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.isSelectPressed, !self.isDragging else { return }
                self.dragStartWork = nil
                guard self.pointerEnabled, self.cursorController.mouseDown() else { return }
                print("🔘 Select button: sticky drag started")
                self.isDragging = true
                self.isStickyDragging = true
                self.cursorController.isDragging = true
                self.onStickyDrag?(true)
            }
            dragStartWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + stickyDragThreshold, execute: work)

            // Same card as any other hold. Not emitted for a drop press, which schedules nothing —
            // a filling track there would promise a drag that is not coming.
            onHoldBegan?(CACurrentMediaTime(),
                         (key: "button.select", action: .mouse(op: "click"),
                          presentation: RemoteInputHandler.selectTapPresentation),
                         [(stickyDragThreshold, "button.select.hold", Action.mouse(op: "click"),
                           RemoteInputHandler.selectDragPresentation, false)])
        } else if !pressed && isSelectPressed {
            isSelectPressed = false

            // This press is over — its drag must not start after the fact.
            dragStartWork?.cancel()
            dragStartWork = nil
            if !isDropPress { onHoldEnded?(isStickyDragging ? 1 : 0) }

            if isStickyDragging {
                // Carrying something: releasing the button must NOT drop it. That is the point.
            } else if isDropPress {
                isDropPress = false      // this press only dropped; it is not also a click
            } else {
                print("🔘 Select button: Click")
                cursorController.performClick()
            }

            let clear = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.clickActiveClearWork = nil
                self.cursorController.isClickActive = false
            }
            clickActiveClearWork = clear
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: clear)
        }
    }
    
    /// Map an identified HID button name to a config event key (`ring.*` for the
    /// click-ring, `button.*` for everything else).
    static func configKey(for buttonName: String) -> String {
        switch buttonName {
        case "ringUp":    return "ring.up"
        case "ringDown":  return "ring.down"
        case "ringLeft":  return "ring.left"
        case "ringRight": return "ring.right"
        default:          return "button.\(buttonName)"
        }
    }

    /// Enabling App-native dictation claims only the physical Siri/side button. This deliberately
    /// does not inspect the resolved binding: the Settings switch must work with a fresh, empty
    /// config, while every other button continues through the ordinary mapping engine.
    static func nativeDictationClaims(_ tapKey: String, enabled: Bool) -> Bool {
        enabled && tapKey == "button.siri"
    }

    /// Pure routing decision used by the raw-edge state machine and its headless regression test.
    /// `.busy` always wins over an external binding; `.unavailable` deliberately falls back.
    static func nativeDictationPressRoute(
        admission: VoiceDictationAdmission,
        configuredPushToTalk: Bool
    ) -> NativeDictationPressRoute {
        switch admission {
        case .accepted: return .native
        case .busy, .misconfigured: return .busyConsumed
        case .unavailable: return configuredPushToTalk ? .external : .ordinary
        }
    }

    // MARK: - Button Identification

    private func identifyButton(page: UInt32, usage: UInt32) -> String? {
        switch (page, usage) {
        // Generic Desktop Page (0x01)
        case (0x01, 0x86): return "menu"          // System Menu Main
        case (0x01, 0x40): return "menu"          // Menu (alternative)
        
        // Consumer Page (0x0C)
        case (0x0C, 0x42): return "ringUp"        // Menu Up — click-ring up
        case (0x0C, 0x43): return "ringDown"      // Menu Down — click-ring down
        case (0x0C, 0x44): return "ringLeft"      // Menu Left — click-ring left
        case (0x0C, 0x45): return "ringRight"     // Menu Right — click-ring right
        case (0x0C, 0x04): return "siri"          // Siri button (actual)
        case (0x0C, 0x60): return "tv"            // TV button (actual)
        case (0x0C, 0x80): return "select"        // Selection
        case (0x0C, 0x41): return "select"        // Menu Select (alternative)
        case (0x0C, 0xCD): return "playPause"     // Play/Pause
        case (0x0C, 0xE9): return "volumeUp"      // Volume Increment
        case (0x0C, 0xEA): return "volumeDown"    // Volume Decrement
        case (0x0C, 0xB5): return "nextTrack"     // Scan Next Track
        case (0x0C, 0xB6): return "prevTrack"     // Scan Previous Track
        case (0x0C, 0x223): return "tv"           // AC Home (TV button alternative)
        case (0x0C, 0x224): return "back"         // AC Back
        case (0x0C, 0x40): return "menu"          // Menu
        case (0x0C, 0x30): return "power"         // Power
        // 0xE2 is the Consumer Page's standard Mute usage and what the 3rd-gen Siri Remote actually
        // sends; only 0x20 was mapped, so this button was <unmapped> and every `button.mute`
        // binding silently did nothing while the native mute still fired — which looks like the
        // button "working" until you try to bind a .double/.hold variant to it.
        case (0x0C, 0xE2): return "mute"          // Mute (HID Consumer Page standard)
        case (0x0C, 0x20): return "mute"          // Mute (some other remotes)
        
        // Button Page (0x09)
        case (0x09, 0x01): return "select"        // Button 1
        
        // Apple Vendor Page (0xFF00) - Siri button
        case (0xFF00, 0x01): return "siri"        // Siri button
        case (0xFF00, 0x02): return "siri"        // Siri button (alternative)
        case (0xFF00, 0x03): return "siri"        // Siri button (alternative)
        case (0xFF00, _): return "siri"           // Any Apple vendor usage = likely Siri
        
        // Telephony Page (0x0B) - sometimes used for Siri
        case (0x0B, 0x21): return "siri"          // Flash
        case (0x0B, 0x2F): return "siri"          // Phone Mute
        
        default: return nil
        }
    }
    
    /// Called on device removal, to make sure nothing this handler started outlives the device.
    /// (It does not release keyboard modifiers, despite what this comment used to claim —
    /// `Keys.synthesize` posts down and up in one synchronous call, so a disconnect cannot land
    /// between them.)
    private func releaseAllHeldKeys() {
        // Before clearing the state, end every press that is still open. Losing the device ends a
        // press with no release at all, so nothing it armed would otherwise be cancelled — a Select
        // press interrupted inside its 0.5s drag window posted mouseDown AFTER this cleanup ran,
        // leaving the left button down with no remote attached.
        for name in remoteButtonState.heldButtons.union(["select"]) {
            endPressScopedWork(name)
        }
        remoteButtonState.removeAll()
        selectReporters.removeAll()
        voiceModeChord.reset()
        onPhysicalButtonStateReset?()
        // Sticky drag is designed to outlive letting go of the button AND the pad, so nothing else
        // would ever end it — and a BLE remote disconnects on idle. Picking something up and
        // walking away would otherwise leave the left mouse button held down across the whole
        // system, with no way back short of clicking manually.
        endStickyDrag()
        stopAllKeyRepeats()   // don't leak auto-repeat timers if the remote disconnects mid-hold
        cancelHoldStages()    // and don't leave release-to-select stage timers pending
        cancelPendingSingles()   // and don't let a delayed single fire after disconnect
        disarmSpacesMode()    // and don't leave Spaces Mode armed with no device attached
        // A physically-held momentary layer can't survive the device going away — unwind it and
        // revert to the sticky layer (if any). KEEP the sticky layer: BLE remotes disconnect on
        // idle, and a sticky toggle should persist across an idle reconnect, not silently drop.
        if layerButton != nil {
            if let s = stickyLayer { controller?.pushLayer(s) } else { controller?.popLayer() }
            layerButton = nil
            layerGesture = nil
            layerUsed = false
        }
    }

    /// Cancel any window-delayed multi-tap work items (so a pending tap can't fire after a
    /// disconnect / device swap). The run counters go with them — a half-finished run resuming
    /// against a different device would count the next tap as a second.
    private func cancelPendingSingles() {
        for (_, item) in pendingTap { item.cancel() }
        pendingTap.removeAll()
        tapRun.removeAll()
        tapFiredThisPress.removeAll()
    }

    /// Withdraw one physical press from every gesture recognizer without selecting or starting a
    /// new base, multi-tap, hold, repeat, or PTT action. Used only after the Mute+Side chord has
    /// taken ownership; normal releases continue through the ordinary state machines unchanged.
    ///
    /// Full press-scoped teardown is essential here. A user-authored Mute binding may already have
    /// opened external/native PTT or pushed a momentary Layer before Side is pressed; merely
    /// cancelling pending timers would swallow Mute-up and leave that state latched indefinitely.
    /// `endPressScopedWork` closes/unwinds only work that this physical press already opened.
    private func cancelGestureWithoutAction(_ buttonName: String) {
        endPressScopedWork(buttonName)
        pendingTap.removeValue(forKey: buttonName)?.cancel()
        tapRun.removeValue(forKey: buttonName)
        tapFiredThisPress.remove(buttonName)
        lastTapTime[buttonName] = nil
        heldKeyEngaged.remove(buttonName)
    }

    /// Clear a sticky layer + its Controller state (used by config hot-reload when the layer's mode
    /// no longer exists, so bindings don't all resolve to nil with no way to pop).
    func clearStickyLayer() {
        let had = stickyLayer
        stickyLayer = nil
        stickyButton = nil
        layerButton = nil
        layerGesture = nil
        layerUsed = false
        controller?.popLayer()
        if let name = had { onLayerToggle?(false, name) }
    }

    /// Cancel all pending multi-stage hold timers and reset the reached-stage tracking.
    /// End every piece of deferred work this press started, firing nothing.
    ///
    /// The normal release path does this as a side effect of dispatching an action — but there are
    /// paths where a release never reaches it, and each of them leaked something different: the
    /// Power input guard returns on release as well as press, and a disconnect ends a press with no
    /// release at all. Doing it in ONE place is the point: otherwise the next path to skip the
    /// release leaks whatever has been added since, which is exactly how this went wrong twice.
    /// Does this key have any bound hold stage? Decides whether a layer key keeps consuming its
    /// own press or falls through to have those stages armed.
    private func hasAnyHoldStage(_ tapKey: String, family: HoldFamily = .hold) -> Bool {
        guard let controller = controller else { return false }
        return (1...3).contains {
            controller.hasBinding(for: RemoteInputHandler.holdStageKey(tapKey, $0, family))
        }
    }

    /// Drop a momentary layer without the tap/toggle decision — used when the press turned out to
    /// be a hold rather than a layer gesture.
    private func unwindMomentaryLayer() {
        guard layerButton != nil else { return }
        if let sticky = stickyLayer { controller?.pushLayer(sticky) } else { controller?.popLayer() }
        layerButton = nil
        layerGesture = nil
        layerUsed = false
    }

    private func endPressScopedWork(_ buttonName: String) {
        stopKeyRepeat(buttonName)
        cancelChatGPTDictationHold(buttonName, closeIfOpen: true)

        // An open push-to-talk pair holds a toggle hotkey "on" between its edges the way a held
        // repeat key holds a key down — and like the key-up inside `stopKeyRepeat` above, the
        // closing combo must fire on every teardown path (a release swallowed by the input guard,
        // a disconnect mid-hold). Dropping it silently would leave the toggle latched on with the
        // button long gone.
        // A not-yet-fired opener (button torn down during the activation delay): cancel it — nothing
        // was sent, so there is nothing to close.
        pushToTalkPending.removeValue(forKey: buttonName)?.cancel()
        if nativePushToTalkPending.remove(buttonName) != nil {
            onNativeDictationCancelled?()
        }
        nativeBusyHoldPending.remove(buttonName)
        if nativePushToTalkOpen.remove(buttonName) != nil {
            onNativeDictationEnded?()
        }
        nativeBusyHoldOpen.remove(buttonName)
        nativePushToTalkUsesBaseTap.remove(buttonName)
        pushToTalkSingleTapPending.removeValue(forKey: buttonName)?.cancel()
        pushToTalkTapTime[buttonName] = nil
        pushToTalkSecondTapCandidate.remove(buttonName)
        if let keys = pushToTalkOpen.removeValue(forKey: buttonName) {
            Keys.synthesize(keys)
            onContinuousActionEnded?(RemoteInputHandler.configKey(for: buttonName))
        }

        // Select's drag timer. Left running, it posts mouseDown at +0.5s with nothing physically
        // held, and the left button then stays down across the whole system. `isSelectPressed` must
        // be cleared too, or the timer's own guard reads it as still-pressed and fires anyway — and
        // the NEXT press falls through both branches, needing two clicks to recover.
        if buttonName == "select" {
            dragStartWork?.cancel()
            dragStartWork = nil
            isSelectPressed = false
            isDropPress = false
            // `isClickActive` gates the press-freeze; stuck true it freezes the cursor outright and
            // kills tap-to-click until a full press/release gets through again.
            clickActiveClearWork?.cancel()
            clickActiveClearWork = nil
            cursorController.isClickActive = false
            // Sticky drag is deliberately NOT ended here: it is built to outlive the button. Only
            // losing the device (releaseAllHeldKeys) or a deliberate press drops it.
        }

        // Hold selection is derived from this press's immutable clock anchor; removing the record
        // makes it impossible for a torn-down press to affect a later one.
        armedHolds.removeValue(forKey: buttonName)
        tapFiredThisPress.remove(buttonName)

        // A momentary layer is engaged on press and released only in the release branch. Swallow
        // that release and every key resolves inside the layer indefinitely, with no indication —
        // the layer button has to be cycled to escape. Unwind to the sticky layer if there is one,
        // exactly as a real release would, but without the tap/toggle decision: this was not a tap.
        if layerButton == buttonName { unwindMomentaryLayer() }

        // The progress card is dismissed only by an end notification. Without one it stays pinned
        // above every Space, with a 60 Hz repaint behind it, until the next hold or a restart.
        onHoldEnded?(0)
    }

    private func cancelHoldStages() {
        armedHolds.removeAll()
    }

    private func postKey(keyCode: Int, flags: CGEventFlags, keyDown: Bool) {
        guard let src = RemoteEventSource.make(.hidSystemState) else { return }
        let event = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(keyCode), keyDown: keyDown)
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
    }

    private func sendKey(_ keyCode: Int, flags: CGEventFlags = []) {
        postKey(keyCode: keyCode, flags: flags, keyDown: true)
        usleep(10000)
        postKey(keyCode: keyCode, flags: flags, keyDown: false)
    }
}

// C callback
/// Raw HID input-report callback (mic/voice capture). Logs report id, length, and the leading bytes
/// so we can see the remote's large voice reports when the Siri button is held.
private func inputReportCallback(context: UnsafeMutableRawPointer?, result: IOReturn,
                                 sender: UnsafeMutableRawPointer?, type: IOHIDReportType,
                                 reportID: UInt32, report: UnsafeMutablePointer<UInt8>,
                                 reportLength: CFIndex) {
    guard let context else { return }
    let captureContext = Unmanaged<MicReportCaptureContext>.fromOpaque(context).takeUnretainedValue()
    let n = Int(reportLength)
    let hex = (0..<min(n, 40)).map { String(format: "%02x", report[$0]) }.joined(separator: " ")
    rmDebug(String(format: "🎤 raw %@ type=%d id=%u len=%ld result=0x%X: %@%@",
                   captureContext.label, type.rawValue, reportID, reportLength, result,
                   hex, n > 40 ? " …" : ""))
}

private func inputValueCallback(context: UnsafeMutableRawPointer?, result: IOReturn, sender: UnsafeMutableRawPointer?, value: IOHIDValue) {
    guard let context = context else { return }
    Unmanaged<RemoteInputHandler>.fromOpaque(context).takeUnretainedValue().handleInputValue(value)
}
