import Foundation

enum QuickOpenQuery: Equatable, Sendable {
    case files(String, line: Int?)
    case sections(String)
    case currentLine(Int)
    case missingLine

    init(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@") {
            self = .sections(value.dropFirst().trimmingCharacters(in: .whitespaces))
            return
        }
        if let separator = value.lastIndex(of: ":") {
            let suffix = value[value.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if suffix.allSatisfy(\.isNumber) {
                guard let line = Int(suffix), line > 0 else {
                    self = .missingLine
                    return
                }
                let name = value[..<separator].trimmingCharacters(in: .whitespaces)
                self = name.isEmpty ? .currentLine(line) : .files(name, line: line)
                return
            }
        }
        self = value.hasPrefix(":") ? .missingLine : .files(value, line: nil)
    }
}

/// Prefer literal names, then words in a path, then abbreviated names such as
/// "chres" for "chapter_results.tex". Keep the original order for equal ranks.
struct QuickOpenMatcher {
    private let query: String
    private let words: [Substring]

    init(_ input: String) {
        query = Self.fold(input)
        words = query.split(whereSeparator: \.isWhitespace)
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    func rank(name: String, path: String) -> (Int, Int)? {
        if name == query || path == query { return (0, 0) }
        if name.hasPrefix(query) { return (1, 0) }
        if name.contains(query) { return (2, 0) }
        if path.hasPrefix(query) { return (3, 0) }
        if path.contains(query) { return (4, 0) }
        if words.count > 1, words.allSatisfy({ path.contains($0) }) { return (5, 0) }
        if let cost = subsequenceCost(in: name) { return (6, cost) }
        if path != name, let cost = subsequenceCost(in: path) { return (7, cost) }
        return nil
    }

    private func subsequenceCost(in value: String) -> Int? {
        guard !query.isEmpty else { return 0 }
        var next = query.startIndex
        var boundary = true
        var gap = 0
        var cost = 0
        for character in value {
            if character == query[next] {
                // Favour adjacent initials and word boundaries over scattered letters.
                if gap > 0 { cost += gap + (boundary ? 0 : 12) }
                next = query.index(after: next)
                if next == query.endIndex { return cost }
                gap = 0
            } else {
                gap += 1
            }
            boundary = !character.isLetter && !character.isNumber
        }
        return nil
    }
}
