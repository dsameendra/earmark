import AppCore
import DesignSystem
import SwiftUI

/// What a capture state offers (plan 3.3).
public enum CaptureStateAction: String, Sendable, CaseIterable {
    case openSettings, retry, switchSource, stop

    public var title: String {
        switch self {
        case .openSettings: "Open System Settings"
        case .retry: "Retry"
        case .switchSource: "Switch source"
        case .stop: "Stop"
        }
    }

    public static func actions(for health: AudioSourceHealth) -> [CaptureStateAction] {
        switch health {
        case .waitingForApp: [.stop, .switchSource]
        case .quiet: [.switchSource]
        case .permissionSuspected: [.openSettings, .retry]
        case .interrupted: [.retry, .stop, .switchSource]
        case .reconnecting, .running, .silent, .deviceChanged, .stopped: []
        }
    }
}

extension CaptureStateText {
    /// The second line under a state, where there is one.
    public static func detail(for health: AudioSourceHealth, microphone: Bool) -> String? {
        switch health {
        case .waitingForApp: microphone ? "Your microphone is still being captured." : nil
        case .reconnecting: "The gap is kept as silence, so times stay aligned."
        case .quiet, .permissionSuspected, .interrupted, .running, .silent, .deviceChanged, .stopped: nil
        }
    }
}

/// One capture state with its words and actions, shared by Live, Meetings and the menu bar. Quiet is neutral.
public struct CaptureStateBanner: View {
    private let health: AudioSourceHealth
    private let name: String
    private let microphone: Bool
    private let identifier: String
    private let offered: Set<CaptureStateAction>
    private let perform: (CaptureStateAction) -> Void

    public init(
        health: AudioSourceHealth, name: String, microphone: Bool, identifier: String,
        offered: Set<CaptureStateAction> = Set(CaptureStateAction.allCases), perform: @escaping (CaptureStateAction) -> Void
    ) {
        self.health = health
        self.name = name
        self.microphone = microphone
        self.identifier = identifier
        self.offered = offered
        self.perform = perform
    }

    private var isWarning: Bool { health == .permissionSuspected || health == .interrupted || health == .reconnecting }

    public var body: some View {
        if let message = CaptureStateText.message(for: health, name: name) {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                HStack(alignment: .firstTextBaseline, spacing: DSSpacing.sm) {
                    Image(systemName: isWarning ? "exclamationmark.triangle" : "hourglass")  // stock-chrome: state indicator
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                        Text(message).font(DSTypography.body.weight(.medium))
                            .accessibilityIdentifier("\(identifier).message")
                        if let detail = CaptureStateText.detail(for: health, microphone: microphone) {
                            Text(detail).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                let actions = CaptureStateAction.actions(for: health).filter { offered.contains($0) }
                if !actions.isEmpty {
                    WrappingChips(spacing: DSSpacing.sm) {
                        ForEach(actions, id: \.self) { action in
                            Button(action.title) { perform(action) }
                                .controlSize(.small)
                                .accessibilityIdentifier("\(identifier).\(action.rawValue)")
                        }
                    }
                }
            }
            .padding(DSSpacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DSColor.insetBackground, in: RoundedRectangle(cornerRadius: DSRadius.large))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier)
        }
    }
}
