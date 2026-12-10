import Foundation

/// One block of a model's answer. The reader is deliberately small: paragraphs, headings, bullet and numbered lists (nested by
/// indent), quotes, fenced code, rules and simple tables (shown as lines). No HTML is read, and a link or image is never a block.
public enum MarkdownBlock: Equatable, Sendable {
    public enum Marker: Equatable, Sendable {
        case bullet
        case number(Int)
    }

    case paragraph(String)
    case heading(level: Int, text: String)
    case listItem(depth: Int, marker: Marker, text: String)
    /// `isOpen` is true while the closing fence has not arrived (a streaming answer): it is shown as code all the same.
    case code(language: String?, text: String, isOpen: Bool)
    case quote(String)
    case tableRow(cells: [String], isHeader: Bool)
    case rule
}

/// Reads Markdown line by line. Never throws, never loops on its input, and reads a half-written answer the way the finished one
/// will read, so a streaming answer does not change shape while it arrives.
public enum MarkdownParser {
    public static let maxDepth = 3

    public static func parse(_ source: String) -> [MarkdownBlock] {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var quote: [String] = []

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: "\n"))) }
            paragraph = []
            quote = []
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            index += 1
            if trimmed.isEmpty {
                flush()
                continue
            }
            if let fence = fenceOpening(trimmed) {
                flush()
                var body: [String] = []
                var closed = false
                while index < lines.count {
                    let next = lines[index]
                    index += 1
                    if next.trimmingCharacters(in: .whitespaces).hasPrefix(fence.marker) {
                        closed = true
                        break
                    }
                    body.append(next)
                }
                blocks.append(.code(language: fence.language, text: body.joined(separator: "\n"), isOpen: !closed))
                continue
            }
            if isRule(trimmed) {
                flush()
                blocks.append(.rule)
                continue
            }
            if let heading = headingLine(trimmed) {
                flush()
                if let heading { blocks.append(heading) }
                continue
            }
            if trimmed.hasPrefix(">") {
                if !paragraph.isEmpty { flush() }
                quote.append(String(trimmed.dropFirst().drop(while: { $0 == " " })))
                continue
            }
            if let item = listLine(line) {
                flush()
                if let item { blocks.append(item) }
                continue
            }
            if trimmed.hasPrefix("|"), trimmed.filter({ $0 == "|" }).count >= 2 {
                flush()
                let cells = trimmed.split(separator: "|", omittingEmptySubsequences: false).dropFirst()
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                var row = Array(cells)
                if row.last == "" { row.removeLast() }
                if row.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } }) {
                    // The line under the header: the row before it is the header, and the line itself is not shown.
                    if case .tableRow(let header, _)? = blocks.last { blocks[blocks.count - 1] = .tableRow(cells: header, isHeader: true) }
                } else {
                    blocks.append(.tableRow(cells: row, isHeader: false))
                }
                continue
            }
            // An indented line right under a list item belongs to that item.
            if paragraph.isEmpty, quote.isEmpty, line.hasPrefix("  ") || line.hasPrefix("\t"),
                case .listItem(let depth, let marker, let text)? = blocks.last
            {
                blocks[blocks.count - 1] = .listItem(depth: depth, marker: marker, text: text + "\n" + trimmed)
                continue
            }
            if !quote.isEmpty { flush() }
            paragraph.append(trimmed)
        }
        flush()
        return blocks
    }

    /// The text without markup: lists as "- " lines, emphasis marks and code fences gone. What Copy puts on the pasteboard.
    public static func plainText(_ source: String) -> String {
        var out: [String] = []
        for block in parse(source) {
            switch block {
            case .paragraph(let text), .quote(let text), .heading(_, let text): out.append(stripInline(text))
            case .listItem(let depth, let marker, let text):
                let prefix: String
                switch marker {
                case .bullet: prefix = "- "
                case .number(let n): prefix = "\(n). "
                }
                out.append(String(repeating: "  ", count: depth) + prefix + stripInline(text))
            case .code(_, let text, _): out.append(text)
            case .tableRow(let cells, _): out.append(cells.map(stripInline).joined(separator: " | "))
            case .rule: out.append("")
            }
        }
        // One blank line between paragraphs, none inside a list.
        var result = ""
        var previousWasItem = false
        for (offset, line) in out.enumerated() {
            let isItem = line.hasPrefix("- ") || line.hasPrefix("  ") || (line.first?.isNumber ?? false) && line.contains(". ")
            if offset > 0 { result += (isItem && previousWasItem) ? "\n" : "\n\n" }
            result += line
            previousWasItem = isItem
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func stripInline(_ text: String) -> String {
        var out = text
        for mark in ["**", "__", "`"] { out = out.replacingOccurrences(of: mark, with: "") }
        return out
    }

    // MARK: Lines

    private static func fenceOpening(_ trimmed: String) -> (marker: String, language: String?)? {
        for marker in ["```", "~~~"] where trimmed.hasPrefix(marker) {
            let rest = trimmed.drop(while: { $0 == marker.first }).trimmingCharacters(in: .whitespaces)
            let language = rest.prefix(24).filter { $0.isLetter || $0.isNumber || "+-#._".contains($0) }
            return (marker, language.isEmpty ? nil : String(language))
        }
        return nil
    }

    private static func isRule(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3, let first = trimmed.first, "-*_".contains(first) else { return false }
        return trimmed.allSatisfy { $0 == first || $0 == " " } && trimmed.filter({ $0 == first }).count >= 3
    }

    /// `nil` is not a heading; `.some(nil)` is a heading mark with nothing after it yet (streaming), which shows nothing.
    private static func headingLine(_ trimmed: String) -> MarkdownBlock?? {
        guard trimmed.hasPrefix("#") else { return nil }
        let hashes = trimmed.prefix(while: { $0 == "#" })
        guard hashes.count <= 6 else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        if rest.isEmpty { return .some(nil) }
        guard rest.first == " " else { return nil }
        let text = rest.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#")).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? .some(nil) : .some(.heading(level: hashes.count, text: text))
    }

    /// `- item`, `* item`, `+ item`, `1. item`, `1) item`; two spaces of indent per level. A marker with no text yet shows nothing.
    private static func listLine(_ line: String) -> MarkdownBlock?? {
        var spaces = 0
        var rest = Substring(line)
        while let first = rest.first, first == " " || first == "\t" {
            spaces += first == "\t" ? 2 : 1
            rest = rest.dropFirst()
        }
        let depth = min(spaces / 2, maxDepth)
        if let first = rest.first, "-*+\u{2022}".contains(first) {
            let after = rest.dropFirst()
            if after.isEmpty { return .some(nil) }
            guard after.first == " " else { return nil }
            let text = after.trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? .some(nil) : .some(.listItem(depth: depth, marker: .bullet, text: text))
        }
        let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty, digits.count <= 9, let number = Int(digits) else { return nil }
        let after = rest.dropFirst(digits.count)
        guard let punctuation = after.first, punctuation == "." || punctuation == ")" else { return nil }
        let tail = after.dropFirst()
        if tail.isEmpty { return .some(nil) }
        guard tail.first == " " else { return nil }
        let text = tail.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? .some(nil) : .some(.listItem(depth: depth, marker: .number(number), text: text))
    }
}

/// An answer split at the general-knowledge paragraph. The part before it speaks about the recording; the part after it does not.
public struct AnswerSections: Equatable, Sendable {
    public var grounded: String
    public var general: String?

    /// `marker` starts a paragraph (after a blank line, a line start, or bold marks). A sentence that merely mentions it does not
    /// split. While the marker is still arriving ("From gen"), the unfinished tail is held back so it does not flash.
    public static func split(_ text: String, marker: String) -> AnswerSections {
        guard let range = text.range(of: marker, options: .caseInsensitive) else {
            return AnswerSections(grounded: holdBack(text, marker: marker), general: nil)
        }
        let before = text[..<range.lowerBound]
        let lineStart = before.lastIndex(of: "\n").map { before[before.index(after: $0)...] } ?? before[...]
        guard lineStart.allSatisfy({ "*_ \t".contains($0) }) else { return AnswerSections(grounded: text, general: nil) }
        let cut = CharacterSet(charactersIn: "*_").union(.whitespacesAndNewlines)
        return AnswerSections(
            grounded: String(before).trimmingCharacters(in: cut), general: String(text[range.upperBound...]).trimmingCharacters(in: cut))
    }

    private static func holdBack(_ text: String, marker: String) -> String {
        let lastLine = text.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let trimmed = lastLine.trimmingCharacters(in: CharacterSet(charactersIn: "*_ \t"))
        guard trimmed.count >= 3, marker.lowercased().hasPrefix(trimmed.lowercased()), trimmed.count < marker.count else { return text }
        return String(text.dropLast(lastLine.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
