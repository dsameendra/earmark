import AppKit
import DesignSystem
import FeatureSupport
import SwiftUI

/// The divider between the notes and the right panel on the running meeting screen (1.2.4 N1). Drag to resize, snap to
/// the default with one haptic tick, double-click or Home to reset, arrow keys when focused (Shift for larger steps),
/// and adjustable for VoiceOver. The width itself lives in the caller (`MeetingPanelWidth` holds the rules).
struct MeetingPanelDivider: View {
    /// The stored width in points; written live while dragging, so every window follows.
    @Binding var storedWidth: Double
    /// The width of the row holding notes, divider and panel.
    let container: CGFloat
    let label: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var dragStart: CGFloat?
    @State private var wasAtRest = false
    @State private var hovering = false
    @State private var readout: Readout?
    @FocusState private var focused: Bool
    /// The first time the divider appears it says what it is for, once.
    @AppStorage(SettingsKey.meetingPanelDividerHintSeen) private var hintSeen = false

    private struct Readout: Equatable {
        var title: String
        var detail: String
        var isDefault: Bool
    }

    private var gap: CGFloat { DSSpacing.md }
    private var width: CGFloat { MeetingPanelWidth.resolve(stored: storedWidth, container: container, gap: gap) }
    private var dragging: Bool { dragStart != nil }
    private var highContrast: Bool { contrast == .increased }

    var body: some View {
        Color.clear
            .frame(width: gap)
            .overlay { hitArea }
            .accessibilityElement()
            .accessibilityLabel("\(label) width")
            .accessibilityValue(MeetingPanelWidth.valueText(width))
            .accessibilityHint("Adjust to resize. With the divider focused, the left and right arrow keys resize it and Home resets.")
            .accessibilityAdjustableAction { direction in
                move(direction == .increment ? .wider : .narrower, large: false)
            }
            .accessibilityIdentifier("meetings.panelDivider")
    }

    private var hitArea: some View {
        Color.clear
            .frame(width: MeetingPanelWidth.hitWidth)
            .contentShape(Rectangle())
            .overlay { line }
            .overlay(alignment: .center) { readoutView }
            .onHover { hovering = $0 }
            .pointerStyle(.columnResize)
            .gesture(drag)
            .onTapGesture(count: 2) { reset() }
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat]) { press in key(press) }
            .help("Drag to resize, double-click to reset")
            .task { await showHintOnce() }
    }

    private static let hint = Readout(title: "Drag to resize", detail: "Double-click resets", isDefault: false)

    private func showHintOnce() async {
        guard !hintSeen else { return }
        hintSeen = true
        readout = Self.hint
        try? await Task.sleep(for: .seconds(5))
        if readout == Self.hint { readout = nil }
    }

    // MARK: Drawing

    @ViewBuilder private var line: some View {
        let active = hovering || dragging || focused
        ZStack {
            if dragging {
                // The full-height ember line follows the pointer.
                Capsule().fill(highContrast ? DSColor.primaryText : DSColor.accent)
                    .frame(width: highContrast ? 2 : 3)
                    .frame(maxHeight: .infinity)
            }
            Capsule()
                .fill(handleFill)
                .frame(width: dragging ? 5 : 4, height: active ? 44 : 24)
                .opacity(active ? 1 : 0)
                .overlay {
                    // At rest a grip of three dots (a bar this size reads as a scroll bar); the bar appears on hover and focus.
                    if !active {
                        VStack(spacing: 3) { ForEach(0..<3, id: \.self) { _ in Circle().fill(handleFill).frame(width: 3, height: 3) } }
                    }
                }
                .overlay {
                    if focused && !dragging {
                        Capsule().strokeBorder(DSColor.accent, lineWidth: 2).padding(-4)
                    }
                }
        }
        // A faint grip is always there, so the divider can be found before it is hovered.
        .opacity(active || highContrast ? 1 : 0.55)
        .dsAnimation(.glide, value: active)
        .allowsHitTesting(false)
    }

    private var handleFill: Color {
        if dragging { return highContrast ? DSColor.primaryText : DSColor.accent }
        return highContrast ? DSColor.primaryText : DSColor.hairlineStrong
    }

    @ViewBuilder private var readoutView: some View {
        if let readout {
            VStack(alignment: .leading, spacing: 0) {
                Text(readout.title).font(DSTypography.caption.weight(.semibold))
                Text(readout.detail).font(DSTypography.caption)
            }
            .padding(.horizontal, DSSpacing.sm).padding(.vertical, DSSpacing.xs)
            .foregroundStyle(readout.isDefault ? DSColor.onAccent : DSColor.contentBackground)
            .background(
                RoundedRectangle(cornerRadius: DSRadius.medium, style: .continuous)
                    .fill(readout.isDefault ? DSColor.accent : DSColor.primaryText)
            )
            .fixedSize()
            // Sits over the panel side of the line, away from the notes text.
            .offset(x: DSSpacing.xl * 3)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    // MARK: Behaviour

    private var drag: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { value in
                let start = dragStart ?? width
                dragStart = start
                let next = MeetingPanelWidth.drag(
                    startWidth: start, translation: value.translation.width, container: container, gap: gap)
                // One tap on arriving at the default width or a limit, never on every point of travel.
                if next.atRest, !wasAtRest { DSHaptics.alignment() }
                wasAtRest = next.atRest
                storedWidth = Double(next.width)
                readout = readout(for: next)
            }
            .onEnded { _ in
                dragStart = nil
                wasAtRest = false
                readout = nil
            }
    }

    private func readout(for drag: MeetingPanelWidth.Drag) -> Readout {
        let upper = MeetingPanelWidth.maximum(container: container, gap: gap)
        let notes = max(0, container - drag.width - gap)
        let widths = "Panel \(Int(drag.width.rounded())), notes \(Int(notes.rounded()))"
        if drag.atDefault { return Readout(title: "Default", detail: widths, isDefault: true) }
        if drag.width == MeetingPanelWidth.minimum { return Readout(title: "Smallest", detail: widths, isDefault: false) }
        if drag.width == upper { return Readout(title: "Largest", detail: widths, isDefault: false) }
        return Readout(title: widths, detail: "", isDefault: false)
    }

    private func move(_ direction: MeetingPanelWidth.Direction, large: Bool) {
        let next = MeetingPanelWidth.step(width, direction: direction, large: large, container: container, gap: gap)
        guard next != width else { return }
        set(next)
    }

    private func reset() {
        set(CGFloat(MeetingPanelWidth.resetStored))
    }

    /// A keyboard or reset change glides, and cuts under Reduce Motion. No haptic: it is not a drag.
    private func set(_ value: CGFloat) {
        if reduceMotion {
            storedWidth = Double(value)
        } else {
            withAnimation(DSMotion.glide.animation()) { storedWidth = Double(value) }
        }
    }

    private func key(_ press: KeyPress) -> KeyPress.Result {
        let large = press.modifiers.contains(.shift)
        switch press.key {
        // The divider moves with the arrow: left makes the panel wider.
        case .leftArrow: move(.wider, large: large)
        case .rightArrow: move(.narrower, large: large)
        case .home: reset()
        default: return .ignored
        }
        return .handled
    }
}
