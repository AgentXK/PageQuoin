import Foundation

enum TypstSyntax {
    enum Kind { case heading, command, argument, comment, math }

    // Use UTF-16 ranges for both NSTextView colors and outline navigation.
    private static let tokens = try! NSRegularExpression(
        pattern: #"(?m)^[ \t]*(?<heading>=+)(?=[ \t])|(?<!:)(?<line>//)|(?<open>/\*)|(?<close>\*/)"#
            + #"|(?<raw>\x60+)|(?<math>\$)|(?<command>[#@][\p{L}\p{N}_:.-]+)"#
            + #"|\\[^\r\n]|"(?:[^"\\\r\n]|\\[^\r\n])*"|<[\p{L}\p{N}_:.-]+>|[()\[\]{}]"#
    )

    static func enumerate(in text: String, _ visit: @escaping (Kind, NSRange) -> Void) {
        let source = text as NSString
        let fullRange = NSRange(location: 0, length: source.length)
        var lineCommentEnd = 0
        var blockDepth = 0
        var blockStart = 0
        var rawStart: NSRange?
        var inMath = false
        tokens.enumerateMatches(in: text, range: fullRange) { match, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            guard let match, match.range.location >= lineCommentEnd else { return }
            let range = match.range
            if let opening = rawStart {
                if match.range(withName: "raw").length == opening.length {
                    visit(.argument, NSUnionRange(opening, range))
                    rawStart = nil
                }
                return
            }
            if match.range(withName: "open").length > 0 {
                if blockDepth == 0 { blockStart = range.location }
                blockDepth += 1
            } else if blockDepth > 0 {
                if match.range(withName: "close").length > 0 {
                    blockDepth -= 1
                    if blockDepth == 0 {
                        visit(.comment, NSRange(location: blockStart, length: NSMaxRange(range) - blockStart))
                    }
                }
            } else if match.range(withName: "line").length > 0 {
                source.getLineStart(nil, end: nil, contentsEnd: &lineCommentEnd, for: range)
                visit(.comment, NSRange(location: range.location, length: lineCommentEnd - range.location))
            } else if match.range(withName: "raw").length > 0 {
                rawStart = range
            } else if match.range(withName: "math").length > 0 {
                inMath.toggle()
                visit(.math, range)
            } else if match.range(withName: "heading").length > 0 {
                if !inMath { visit(.heading, match.range(withName: "heading")) }
            } else {
                visit(match.range(withName: "command").length > 0 ? .command : .argument, range)
            }
        }
        if let rawStart {
            visit(.argument, NSRange(location: rawStart.location, length: source.length - rawStart.location))
        } else if blockDepth > 0 {
            visit(.comment, NSRange(location: blockStart, length: source.length - blockStart))
        }
    }

    static func headings(in text: String, file: URL?) -> [TeXOutlineHeading] {
        let source = text as NSString
        var headings: [TeXOutlineHeading] = []
        enumerate(in: text) { kind, marker in
            guard kind == .heading, headings.count < 8_000 else { return }
            var end = 0
            source.getLineStart(nil, end: nil, contentsEnd: &end, for: marker)
            var start = NSMaxRange(marker)
            while start < end, source.character(at: start) == 0x20 || source.character(at: start) == 0x09 {
                start += 1
            }
            let line = source.substring(with: NSRange(location: start, length: end - start))
            let title = line.replacingOccurrences(of: #"(?:^|\h+)//.*$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\h*<[\p{L}\p{N}_:.-]+>\h*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty else { return }
            let range = NSRange(location: start, length: title.utf16.count)
            headings.append(TeXOutlineHeading(level: marker.length, title: title, range: range, file: file))
        }
        return headings
    }
}
