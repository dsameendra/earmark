// glass-layer: floater (the optional floating meeting controls: the one glass surface of their own window)
import AppKit
import DesignSystem
import FeatureSupport
import Observation
import SwiftUI

// The optional companion: a small panel over other apps while a meeting is captured. It deviates from the HIG Panels
// guidance on purpose (shown while the app is inactive, with a field to type in), as the caption panel does. It is not
// hidden from screen sharing, and nothing here claims so; it is off until the user turns it on.

/// Never main, and key only when the note field needs it, so the meeting app keeps focus.
private final class CompanionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Shows and hides the companion as the meeting, the setting and the front app change.
@MainActor
public final class MeetingCompanionController {
    private let model: MeetingsModel
    private var panel: NSPanel?
    private var mover: CompanionMover?
    private var observers: [any NSObjectProtocol] = []

    public init(model: MeetingsModel) {
        self.model = model
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.update() }
                })
        }
        // A display added, removed or rearranged: keep the panel fully on a visible display.
        observers.append(
            center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in self?.mover?.reconcile() }
            })
        follow()
    }

    static func shows(enabled: Bool, capturing: Bool, appActive: Bool, closed: Bool) -> Bool {
        enabled && capturing && !appActive && !closed
    }

    private func follow() {
        withObservationTracking {
            _ = (model.companionEnabled, model.isCapturing, model.isCompanionClosed)
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.update()
                self?.follow()
            }
        }
    }

    private func update() {
        let wanted = Self.shows(
            enabled: model.companionEnabled, capturing: model.isCapturing, appActive: NSApplication.shared.isActive,
            closed: model.isCompanionClosed)
        if wanted, panel == nil {
            show()
        } else if !wanted, let shown = panel {
            // Released, so its level polling stops with it.
            shown.orderOut(nil)
            shown.contentViewController = nil
            panel = nil
            mover = nil
        }
    }

    private func show() {
        let panel = CompanionPanel(
            contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // The cause of "cannot be moved": this was `isMovableByWindowBackground = true`, which a borderless panel only
        // honours when the view under the pointer says `mouseDownCanMoveWindow`; NSHostingView does not, so the flag did
        // nothing. The move is now its own drag (`CompanionMover`), which also clamps, snaps and remembers the position.
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        let mover = CompanionMover(panel: panel)
        let content = NSHostingController(rootView: CompanionView(model: model, mover: mover))
        content.sizingOptions = .preferredContentSize
        panel.contentViewController = content
        panel.setContentSize(content.view.fittingSize)
        mover.placeInitially()
        panel.orderFrontRegardless()
        self.panel = panel
        self.mover = mover
    }
}

/// Moves the companion panel: by its background or its grip, clamped to a visible display, snapped to eight places with
/// one haptic tick, remembered per display, and returned to a visible display when displays change (1.2.4 N3).
@MainActor @Observable
final class CompanionMover {
    private(set) var isDragging = false
    /// The panel is locked to an edge or corner: shown as an outline, never by colour alone elsewhere (the grip also lights).
    private(set) var isSnapped = false

    @ObservationIgnored private weak var panel: NSPanel?
    @ObservationIgnored private let store: FloatingPlacementStore
    @ObservationIgnored private var startOrigin = CGPoint.zero
    @ObservationIgnored private var startMouse = CGPoint.zero
    @ObservationIgnored private var lastPlace = ""

    init(panel: NSPanel, store: FloatingPlacementStore = FloatingPlacementStore()) {
        self.panel = panel
        self.store = store
    }

    private var screens: [PlacementScreen] { NSScreen.screens.compactMap(\.placementScreen) }

    func placeInitially() {
        guard let panel, let spot = FloatingPlacement.resolve(size: panel.frame.size, screens: screens, store: store)
        else { return }
        panel.setFrameOrigin(spot.origin)
    }

    /// Displays changed: only moves the panel when it is no longer fully visible.
    func reconcile() {
        guard let panel, let origin = FloatingPlacement.reconcile(frame: panel.frame, screens: screens, store: store)
        else { return }
        if origin != panel.frame.origin { panel.setFrameOrigin(origin) }
    }

    // MARK: Dragging

    /// `translation` is the pointer's travel in the gesture's own space; only the first call uses it, to find where the
    /// pointer was when the press began. Later calls read the pointer in screen coordinates, so the moving window does not
    /// disturb the measure. Control-drag stays with the resize.
    func dragChanged(translation: CGSize) {
        guard let panel, !NSEvent.modifierFlags.contains(.control) else { return }
        let mouse = NSEvent.mouseLocation
        if !isDragging {
            isDragging = true
            startOrigin = panel.frame.origin
            startMouse = CGPoint(x: mouse.x - translation.width, y: mouse.y + translation.height)
            lastPlace = ""
        }
        let proposed = CGPoint(x: startOrigin.x + mouse.x - startMouse.x, y: startOrigin.y + mouse.y - startMouse.y)
        let frame = CGRect(origin: proposed, size: panel.frame.size)
        guard let screen = FloatingPlacement.screen(for: frame, in: screens) else { return }
        let snap = FloatingPlacement.snap(proposed, size: panel.frame.size, visible: screen.visibleFrame)
        // One tap when the panel arrives at a snap place, none while it stays or when it leaves.
        if snap.isSnapped, snap.place != lastPlace { DSHaptics.alignment() }
        lastPlace = snap.isSnapped ? snap.place : ""
        isSnapped = snap.isSnapped
        panel.setFrameOrigin(snap.origin)
    }

    func dragEnded() {
        guard isDragging else { return }
        isDragging = false
        isSnapped = false
        lastPlace = ""
        remember()
    }

    // MARK: Keyboard and VoiceOver

    func nudge(_ move: FloatingPlacement.Move) {
        guard let panel, let screen = FloatingPlacement.screen(for: panel.frame, in: screens) else { return }
        panel.setFrameOrigin(
            FloatingPlacement.nudged(panel.frame.origin, move, size: panel.frame.size, visible: screen.visibleFrame))
        remember()
    }

    /// "Return Home": the default place (top right) on the display the panel is on.
    func returnHome() {
        guard let panel, let screen = FloatingPlacement.screen(for: panel.frame, in: screens) else { return }
        store.forget(screen.id)
        panel.setFrameOrigin(FloatingPlacement.defaultOrigin(size: panel.frame.size, visible: screen.visibleFrame))
        remember()
    }

    private func remember() {
        guard let panel, let screen = FloatingPlacement.screen(for: panel.frame, in: screens) else { return }
        store.save(origin: panel.frame.origin, on: screen)
    }
}

extension NSScreen {
    /// A stable id for the display (its UUID, not the number macOS may change), with its frames.
    var placementScreen: PlacementScreen? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
            let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue(),
            let text = CFUUIDCreateString(nil, uuid) as String?
        else { return nil }
        return PlacementScreen(id: text, frame: frame, visibleFrame: visibleFrame)
    }
}

/// Timer, levels, captions, video state, bookmark, a quick note, Stop and Open.
struct CompanionView: View {
    let model: MeetingsModel
    var mover: CompanionMover?
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            if let mover { CompanionGrip(mover: mover) }
            header
            state
            MeetingLevelMeters(model: model, identifier: "companion.level", stacked: true)
            MeetingWarnings(model: model)
            Divider()
            Toggle(
                isOn: Binding(get: { model.showsTranscriptPanel }, set: { model.setShowsTranscriptPanel($0) })
            ) { SwitchLabel("Show transcript") }
            .toggleStyle(.switch).controlSize(.small)
            .accessibilityIdentifier("companion.showTranscript")
            OverlayToggle(model: model, identifier: "companion.overlay")
            note
            actions
        }
        .padding(DSSpacing.md)
        .frame(width: 280)
        .dsGlass(.regular, radius: DSRadius.panel)
        .overlay {
            if mover?.isSnapped == true {
                RoundedRectangle(cornerRadius: DSRadius.panel, style: .continuous)
                    .strokeBorder(DSColor.accent, lineWidth: 2).allowsHitTesting(false)
            }
        }
        // The background drags too; buttons and switches keep their own clicks because their gestures win.
        .gesture(moveGesture)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Earmark meeting controls")
        .accessibilityIdentifier("companion")
    }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { mover?.dragChanged(translation: $0.translation) }
            .onEnded { _ in mover?.dragEnded() }
    }

    private var header: some View {
        HStack(spacing: DSSpacing.sm) {
            Text(model.meetingTitle.isEmpty ? model.currentMeeting?.app.occurrenceName ?? "Meeting" : model.meetingTitle)
                .font(DSTypography.headline).lineLimit(1)
            Spacer(minLength: DSSpacing.xs)
            if case .capturing(_, _, let since) = model.captureState { MeetingTimer(since: since) }
            Button("Close", systemImage: "xmark") { model.closeCompanion() }  // stock-chrome: close glyph
                .labelStyle(.iconOnly).buttonStyle(.dsHoverIcon)
                .foregroundStyle(DSColor.secondaryText)
                .help("Close for this meeting")
                .accessibilityIdentifier("companion.close")
        }
    }

    private var state: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            if case .capturing(_, let mode, _) = model.captureState {
                MeetingStateLabel(mode: mode, video: model.isRecordingVideo)
            }
            // A problem is shown with its ways out below, so it is not said twice.
            if model.videoState != .off && model.videoState != .unavailable && model.videoState.problem == nil {
                Label(model.videoState.title, systemImage: "video")  // stock-chrome: video glyph
                    .font(DSTypography.caption)
                    .accessibilityIdentifier("companion.video")
            }
        }
    }

    @ViewBuilder private var note: some View {
        if model.workspace != nil {
            TextField(
                "Quick note, then Return",
                text: Binding(get: { model.quickNoteDraft }, set: { model.quickNoteDraft = $0 })
            )
            .textFieldStyle(.roundedBorder)
            .onSubmit { Task { await model.saveQuickNote() } }
            .accessibilityIdentifier("companion.note")
        }
    }

    private var actions: some View {
        HStack(spacing: DSSpacing.sm) {
            Button("Open Earmark") { open() }.accessibilityIdentifier("companion.open")
            Spacer(minLength: DSSpacing.xs)
            Button("Bookmark", systemImage: "bookmark") { Task { await model.bookmark() } }  // stock-chrome: bookmark glyph
                .labelStyle(.iconOnly).help("Bookmark this moment")
                .accessibilityIdentifier("companion.bookmark")
            Button("Stop", systemImage: MeetingsSymbol.stop) { Task { await model.stopCapture() } }
                .buttonStyle(DSSolidButtonStyle(fill: DSColor.recording))  // no glass inside the glass panel
                .accessibilityIdentifier("companion.stop")
        }
    }

    private func open() {
        model.showMeetingScreen()
        model.navigate?()
        NSApplication.shared.activate()
    }
}

/// A quiet six-dot grip that invites a drag, and the keyboard and VoiceOver way to move the panel.
struct CompanionGrip: View {
    let mover: CompanionMover
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: DSSpacing.xxs + 1) {
            ForEach(0..<2, id: \.self) { _ in
                HStack(spacing: DSSpacing.xxs + 1) {
                    ForEach(0..<3, id: \.self) { _ in Circle().frame(width: 3, height: 3) }
                }
            }
        }
        .foregroundStyle(lit ? DSColor.accent : DSColor.tertiaryText)
        .frame(maxWidth: .infinity, minHeight: DSSpacing.lg)
        .overlay {
            if focused { Capsule().strokeBorder(DSColor.accent, lineWidth: 2).frame(width: 40, height: 20) }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .pointerStyle(mover.isDragging ? .grabActive : .grabIdle)
        .dsAnimation(.glide, value: lit)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(phases: [.down, .repeat]) { press in
            guard press.modifiers.contains(.option) else { return .ignored }
            switch press.key {
            case .leftArrow: mover.nudge(.left)
            case .rightArrow: mover.nudge(.right)
            case .upArrow: mover.nudge(.up)
            case .downArrow: mover.nudge(.down)
            case .home: mover.returnHome()
            default: return .ignored
            }
            return .handled
        }
        .accessibilityElement()
        .accessibilityLabel("Move meeting controls")
        .accessibilityHint("Drag, use the actions, or hold Option and press an arrow key. Option-Home puts them back.")
        .accessibilityAction(named: "Move Left") { mover.nudge(.left) }
        .accessibilityAction(named: "Move Right") { mover.nudge(.right) }
        .accessibilityAction(named: "Move Up") { mover.nudge(.up) }
        .accessibilityAction(named: "Move Down") { mover.nudge(.down) }
        .accessibilityAction(named: "Return Home") { mover.returnHome() }
        .accessibilityIdentifier("companion.grip")
        .help("Drag to move. Option with an arrow key moves it, Option-Home returns it")
    }

    private var lit: Bool { hovering || mover.isDragging || mover.isSnapped || focused }
}
