import SwiftUI

extension View {
    /// The app's prominent button: system prominent capsule with a label colour that passes contrast on the ember fill in both
    /// appearances (white on dark ember is only 2.5:1).
    public func dsProminentButton() -> some View {
        modifier(DSProminentButtonModifier())
    }
}

/// In a window that is not active, and when disabled, the system draws the prominent button without its fill, where the
/// on-accent colour cannot be read. The label then takes an ordinary text colour.
extension View {
    /// A plain secondary button: a neutral bordered capsule with primary text, for the quiet action beside a prominent one
    /// (the default style takes the accent and reads as a link on a tinted card).
    public func dsSecondaryButton() -> some View {
        buttonStyle(.bordered).tint(DSColor.secondaryText).foregroundStyle(DSColor.primaryText)
    }
}

private struct DSProminentButtonModifier: ViewModifier {
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled

    private var label: Color {
        if !isEnabled { return DSColor.secondaryText }
        return appearsActive ? DSColor.onAccent : DSColor.primaryText
    }

    func body(content: Content) -> some View {
        content.buttonStyle(.borderedProminent).foregroundStyle(label)
    }
}

/// A solid button that keeps its fill in a window that is not active, for panels shown over other apps, where the system's
/// prominent button draws without one.
public struct DSSolidButtonStyle: ButtonStyle {
    private let fill: Color
    @Environment(\.isEnabled) private var isEnabled

    public init(fill: Color) { self.fill = fill }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DSTypography.body.weight(.medium))
            .foregroundStyle(DSColor.onAccent)
            .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.xs)
            .background(Capsule().fill(fill))
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.5)
            .contentShape(Capsule())
    }
}

/// Inline text link in the app accent (the system `.link` style ignores the tint and draws system blue).
public struct DSLinkButtonStyle: ButtonStyle {
    public init() {}
    @State private var hovering = false
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(DSColor.accentText)
            .underline(hovering)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .onHover { hovering = $0 }
            .contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == DSLinkButtonStyle {
    public static var dsLink: DSLinkButtonStyle { DSLinkButtonStyle() }
}
