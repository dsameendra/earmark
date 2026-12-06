import Foundation

/// Model output is untrusted: a transcript can ask a model to write a link or image that carries data away. Link targets and
/// image syntax are removed from everything a model writes, partial answers included, before it is shown or saved. Earmark's own
/// timestamps are added afterwards. The result never contains `](` or `![`.
enum OutputSanitizer {
    static func clean(_ text: String) -> String {
        guard text.contains("[") || text.contains("<") || text.contains("](") else { return text }
        var out = replace(definition, in: text, with: "")
        // Whatever a definition could still be (a list ordinal in front, an entity-encoded scheme) stops being one, and a
        // reference link `[text][label]` stops being one, so nothing can resolve to a target.
        out = neutralizeDefinitions(out)
        out = splitReferenceLinks(out)
        // Removing one tag can join the pieces of another.
        while true {
            let next = replace(htmlTag, in: out, with: "")
            if next == out { break }
            out = next
        }
        out = replace(autolink, in: out, with: "$1")
        out = removeInlineTargets(out)
        return out.replacingOccurrences(of: "](", with: "] (").replacingOccurrences(of: "![", with: "! [")
    }

    /// `[label]: https://…`. A timestamped line such as `[12:52]: Ana agreed` is not one.
    private static let definition = #"(?im)^[ \t>*+\-]*\[[^\]\n]+\]:[ \t]*(?:\n[ \t]*)?<?(?:[a-z][a-z0-9+.\-]*://|//|www\.|mailto:|data:|javascript:|file:|tel:).*$"#
    /// Any line that starts `[label]:` after quote, list or ordinal marks. A timestamp label (`[12:52]:`) is left alone.
    private static let definitionLine = #"^((?:[ \t>*+\-]|\d{1,9}[.)])*\[(?![\d:.\- ]+\])[^\]\n]+\]):(.*)$"#
    /// `[text][label]` that starts a word, not an index such as `a[i][j]`; the first bracket pair is the one that must not join.
    private static let referenceLink = #"(?<![\w)\]])(\[[^\[\]\n]*\])\["#
    private static let htmlTag =
        #"(?i)</?(?:a|img|image|iframe|frame|script|link|source|video|audio|object|embed|svg|form|input|button|meta|style|base|area|picture)(?=[\s/>]|$)[^>\n]*>?"#
    private static let autolink = #"<((?:[A-Za-z][A-Za-z0-9+.\-]{1,31}:|www\.)[^<>\s]*|[^<>\s@]+@[^<>\s@]+\.[^<>\s@]+)>"#

    /// A line `[label]: target` could be a definition a reference link resolves to: the colon is pulled away from the label so it is
    /// not one. A line such as `[Ana]: hello` has no target in it and stays as written.
    private static func neutralizeDefinitions(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: definitionLine) else { return text }
        let lines = text.components(separatedBy: "\n")
        var out: [String] = []
        for (index, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            guard let match = regex.firstMatch(in: line, range: range), let rest = Range(match.range(at: 2), in: line) else {
                out.append(line)
                continue
            }
            let remainder = String(line[rest])
            let next = index + 1 < lines.count ? lines[index + 1] : ""
            // A destination may sit on the next line, so an empty remainder counts.
            let hasTarget = remainder.trimmingCharacters(in: .whitespaces).isEmpty ? !next.isEmpty : mayBeTarget(remainder)
            out.append(hasTarget ? regex.stringByReplacingMatches(in: line, range: range, withTemplate: "$1 :$2") : line)
        }
        return out.joined(separator: "\n")
    }

    /// Reference links `[text][label]` stop being links; indexing such as `a[i][j]` is left alone.
    private static func splitReferenceLinks(_ text: String) -> String {
        var out = text
        while true {
            let next = replace(referenceLink, in: out, with: "$1 [")
            if next == out { return out }
            out = next
        }
    }

    private static func mayBeTarget(_ remainder: String) -> Bool {
        let first = remainder.trimmingCharacters(in: CharacterSet(charactersIn: " \t<")).split(separator: " ").first.map(String.init) ?? ""
        if first.contains("&") { return true }
        return looksLikeTarget(first)
    }

    private static func replace(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    /// `[label](target)` and `![alt](target)` become the label. A target cut off by streaming takes the rest of its line.
    private static func removeInlineTargets(_ text: String) -> String {
        var characters = Array(text)
        var index = 0
        while index + 1 < characters.count {
            guard characters[index] == "]", characters[index + 1] == "(", let open = opening(characters, closingAt: index) else {
                index += 1
                continue
            }
            var depth = 0
            var end = index + 1
            while end < characters.count, characters[end] != "\n" {
                if characters[end] == "(" { depth += 1 }
                if characters[end] == ")" {
                    depth -= 1
                    if depth == 0 { break }
                }
                end += 1
            }
            let closed = end < characters.count && characters[end] == ")"
            let target = String(characters[(index + 2)..<end])
            let isImage = open > 0 && characters[open - 1] == "!"
            guard isImage || looksLikeTarget(target) else {
                index += 1
                continue
            }
            let start = isImage ? open - 1 : open
            let label = Array(characters[(open + 1)..<index])
            characters.replaceSubrange(start..<(closed ? end + 1 : end), with: label)
            // The label may itself hold an image or a link.
            index = start
        }
        return String(characters)
    }

    private static func opening(_ characters: [Character], closingAt close: Int) -> Int? {
        var depth = 0
        var index = close - 1
        while index >= 0, characters[index] != "\n" {
            if characters[index] == "]" { depth += 1 }
            if characters[index] == "[" {
                if depth == 0 { return index }
                depth -= 1
            }
            index -= 1
        }
        return nil
    }

    private static func looksLikeTarget(_ target: String) -> Bool {
        let first = target.trimmingCharacters(in: CharacterSet(charactersIn: " \t<")).split(separator: " ").first.map(String.init) ?? ""
        guard !first.isEmpty else { return false }
        if first.contains("/") || first.contains(".") || first.hasPrefix("#") || first.hasPrefix("?") { return true }
        return first.range(of: #"^[A-Za-z][A-Za-z0-9+.\-]*:"#, options: .regularExpression) != nil
    }
}
