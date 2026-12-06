import AppKit
import FeatureSupport
import Meetings
import os
@preconcurrency import ScreenCaptureKit

/// The system content picker (`SCContentSharingPicker`) behind the Meetings seam. A window, an app's windows or a whole
/// screen picked here is recorded without Screen Recording access (reported; spike S1 has not run), so nothing on this
/// path asks for it or lists the windows through ScreenCaptureKit.
///
/// Compile-checked only: the picker has never been shown by this code.
final class SystemVideoPicker: NSObject, SCContentSharingPickerObserver, MeetingVideoPicking, @unchecked Sendable {
    private struct State {
        var waiting: CheckedContinuation<PickedVideoContent?, any Error>?
        /// Filters cannot be saved, so a pick lasts as long as the app.
        var picks: [UUID: PickedVideoContent] = [:]
        var observing = false
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func pick() async throws -> MeetingVideoPick? {
        let content: PickedVideoContent? = try await withCheckedThrowingContinuation { continuation in
            let previous = state.withLockUnchecked { value in
                let waiting = value.waiting
                value.waiting = continuation
                return waiting
            }
            previous?.resume(returning: nil)
            Task { @MainActor in self.present() }
        }
        guard let content else { return nil }
        return MeetingVideoPick(id: content.id, label: content.label, isWholeScreen: content.kind == .display)
    }

    /// The content behind a pick, for the recorder.
    func content(for pick: MeetingVideoPick) -> PickedVideoContent? {
        state.withLockUnchecked { $0.picks[pick.id] }
    }

    @MainActor private func present() {
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow, .singleApplication, .singleDisplay]
        configuration.excludedBundleIDs = [Bundle.main.bundleIdentifier].compactMap { $0 }
        // What is recorded is changed from Earmark only, where it is labelled.
        configuration.allowsChangingSelectedContent = false
        picker.defaultConfiguration = configuration
        let first = state.withLockUnchecked { value in
            let first = !value.observing
            value.observing = true
            return first
        }
        if first { picker.add(self) }
        picker.isActive = true
        picker.present()
    }

    private func finish(_ result: Result<PickedVideoContent?, any Error>) {
        let waiting = state.withLockUnchecked { value in
            let waiting = value.waiting
            value.waiting = nil
            if case .success(let content?) = result, waiting != nil { value.picks[content.id] = content }
            return waiting
        }
        waiting?.resume(with: result)
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        finish(.success(nil))
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        let kind: PickedVideoContent.Kind
        let appName: String?
        switch filter.style {
        case .display:
            kind = .display
            appName = nil
        case .application:
            kind = .application
            appName = filter.includedApplications.first?.applicationName
        default:
            kind = .window
            appName = filter.includedWindows.first?.owningApplication?.applicationName
        }
        let label = PickedVideoContent.label(for: kind, appName: appName)
        finish(.success(PickedVideoContent(kind: kind, label: label, filter: filter)))
    }

    func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        finish(.failure(error))
    }
}
