import Foundation

/// Server-sent events, split from the bytes here: `AsyncBytes.lines` drops the blank lines that end events. An event cut off
/// before its blank line is not delivered.
struct SSEEvent: Sendable, Equatable {
    var name: String
    var data: String
}

struct SSEParser: Sendable {
    private var line: [UInt8] = []
    private var name = ""
    private var data: [String] = []
    private var skipNewline = false

    mutating func consume(_ bytes: Data) -> [SSEEvent] {
        var events: [SSEEvent] = []
        for byte in bytes {
            if skipNewline {
                skipNewline = false
                if byte == 0x0A { continue }
            }
            switch byte {
            case 0x0A: finishLine(into: &events)
            case 0x0D:
                skipNewline = true
                finishLine(into: &events)
            default: line.append(byte)
            }
        }
        return events
    }

    private mutating func finishLine(into events: inout [SSEEvent]) {
        // Decoded a whole line at a time, so a character split across two reads is whole again.
        let text = String(decoding: line, as: UTF8.self)
        line.removeAll(keepingCapacity: true)
        if text.isEmpty {
            if !data.isEmpty { events.append(SSEEvent(name: name, data: data.joined(separator: "\n"))) }
            name = ""
            data = []
            return
        }
        guard !text.hasPrefix(":") else { return }
        let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        var value = parts.count > 1 ? parts[1] : ""
        if value.hasPrefix(" ") { value = value.dropFirst() }
        if parts[0] == "event" { name = String(value) }
        if parts[0] == "data" { data.append(String(value)) }
    }
}
