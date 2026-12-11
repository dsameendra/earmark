import Foundation

/// Connects to Obsidian through its documented local command-line interface.
public enum ObsidianCLI {
    /// How long Earmark waits for Obsidian before giving up. A frozen Obsidian must never freeze a save.
    static let timeout: TimeInterval = 5

    /// Returns the path of the active vault reported by Obsidian.
    public static func activeVault() async throws -> URL {
        guard let executable = executableURL() else { throw ObsidianCLIError.notInstalled }
        let outputText = try await run(executable, arguments: ["vault", "info=path"], timeout: timeout)
        guard let path = parseVaultPath(outputText) else {
            throw ObsidianCLIError.invalidVaultPath(outputText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ObsidianCLIError.vaultUnavailable
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Runs a command and returns what it printed. Stops the process and throws if it has not finished within `timeout`.
    static func run(_ executable: URL, arguments: [String], timeout: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let output = Pipe()
                let finished = DispatchSemaphore(value: 0)
                process.executableURL = executable
                process.arguments = arguments
                process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                process.standardOutput = output
                process.standardError = output
                process.terminationHandler = { _ in finished.signal() }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: ObsidianCLIError.commandFailed(error.localizedDescription))
                    return
                }
                if finished.wait(timeout: .now() + timeout) == .timedOut {
                    process.terminate()
                    continuation.resume(throwing: ObsidianCLIError.timedOut)
                    return
                }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                let text = String(decoding: data, as: UTF8.self)
                guard process.terminationStatus == 0 else {
                    continuation.resume(throwing: ObsidianCLIError.commandFailed(text.trimmingCharacters(in: .whitespacesAndNewlines)))
                    return
                }
                continuation.resume(returning: text)
            }
        }
    }

    static func parseVaultPath(_ output: String) -> String? {
        let cleaned = output.replacingOccurrences(
            of: "\u{001B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        let lines = cleaned.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        for line in lines {
            if let fileURL = URL(string: line), fileURL.isFileURL, !fileURL.path.isEmpty {
                return fileURL.standardizedFileURL.path
            }
            if line.hasPrefix("/") { return line }

            for separator in ["\t", ":", "="] {
                guard let range = line.range(of: separator) else { continue }
                let key = line[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard key == "path", !value.isEmpty else { continue }
                if let fileURL = URL(string: value), fileURL.isFileURL { return fileURL.standardizedFileURL.path }
                if value.hasPrefix("/") { return value }
                if value.hasPrefix("~") { return (value as NSString).expandingTildeInPath }
            }

            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count > 1, fields[0].lowercased() == "path" {
                let value = fields.dropFirst().joined(separator: " ")
                if value.hasPrefix("/") { return value }
                if value.hasPrefix("~") { return (value as NSString).expandingTildeInPath }
            }
        }

        if let data = cleaned.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let path = object["path"] as? String
        {
            if path.hasPrefix("/") { return path }
            if path.hasPrefix("~") { return (path as NSString).expandingTildeInPath }
        }
        return nil
    }

    private static func executableURL() -> URL? {
        let candidates = [
            "/usr/local/bin/obsidian",
            "/opt/homebrew/bin/obsidian",
            (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/obsidian"),
            "/Applications/Obsidian.app/Contents/MacOS/obsidian-cli"
        ]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            .map { URL(fileURLWithPath: $0) }
    }
}

enum ObsidianCLIError: LocalizedError, Equatable {
    case notInstalled
    case commandFailed(String)
    case invalidVaultPath(String)
    case vaultUnavailable
    case timedOut

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            "Obsidian CLI is not installed. Enable Command line interface in Obsidian Settings → General."
        case .commandFailed(let detail):
            detail.isEmpty ? "Obsidian CLI could not connect. Keep Obsidian open and enable Command line interface in Settings → General." : detail
        case .invalidVaultPath(let output):
            output.isEmpty
                ? "Obsidian CLI returned no vault path. Open a vault in Obsidian and try again."
                : "Obsidian CLI returned an unexpected vault response: \(output)"
        case .vaultUnavailable:
            "The active Obsidian vault folder is unavailable."
        case .timedOut:
            "Obsidian did not respond. Check that Obsidian is running and not busy, then try again."
        }
    }
}
