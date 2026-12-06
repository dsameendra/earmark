import Foundation

/// When the on-device model may work without being asked, such as an automatic summary (plan 4.6).
public enum BackgroundGeneration {
    /// Not on a Mac with 8 GB of memory or less.
    public static func isAllowed(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Bool {
        physicalMemory > 8 * 1_073_741_824
    }

    public static let notAllowedNote = "This Mac has 8 GB of memory or less, so Earmark does not summarise on its own."

    /// Returns once nothing is being captured: transcription has priority.
    public static func waitForQuiet(
        isCapturing: @Sendable () async -> Bool,
        pause: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(15)) }
    ) async throws {
        while await isCapturing() { try await pause() }
    }
}
