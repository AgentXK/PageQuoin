import Foundation

/// A literal source target. Hit testing uses the same UTF-16 offsets as NSTextView.
struct SourceLink: Sendable {
    struct Destination: Sendable {
        let file: URL?
        let range: NSRange?
    }

    private enum Kind: Sendable {
        case reference(ProjectReferenceKind), source, bibliography, graphic

        init?(_ command: String) {
            switch command {
            case "input", "include", "subfile": self = .source
            case "bibliography", "addbibresource": self = .bibliography
            case "includegraphics": self = .graphic
            default:
                guard let kind = LaTeXCompletion.referenceKind(for: command) else { return nil }
                self = .reference(kind)
            }
        }

        var extensions: [String] {
            switch self {
            case .source: ["tex"]
            case .bibliography: ["bib"]
            case .graphic: ["pdf", "png", "jpg", "jpeg"]
            case .reference: []
            }
        }
    }

    private let kind: Kind
    let value: String
    let range: NSRange

    var menuTitle: String {
        switch kind {
        case .reference(.label): "Go to Label Definition"
        case .reference(.citation): "Go to Citation Definition"
        case .source: "Open Included File"
        case .bibliography: "Open Bibliography"
        case .graphic: "Open Figure"
        }
    }

    static func at(_ index: Int, in source: NSString) -> SourceLink? {
        guard index > 0, index <= source.length else { return nil }
        // Keep a context-menu click local even in a book-length source file.
        let start = source.lineRange(for: NSRange(location: max(0, index - 2048), length: 0)).location
        let window = NSRange(location: start, length: min(index + 2048, source.length) - start)
        var scanner = TeXScanner(source.substring(with: window))
        let offset = index - start
        while scanner.offset < offset, let command = scanner.nextCommand(), scanner.offset <= offset {
            if command == "verb" || command == "lstinline" {
                scanner.skipInlineVerbatim(allowsOptions: command == "lstinline")
                continue
            }
            if command == "begin" {
                scanner.skipTrivia()
                if let group = scanner.readGroup() {
                    let environment = scanner.source.substring(with: group)
                    if TeXScanner.verbatimEnvironments.contains(environment) { scanner.skipVerbatimEnvironment(environment) }
                }
                continue
            }
            guard let kind = Kind(command) else { continue }
            // Keep scanning nested references even if this is an outer command's option.
            var argument = scanner
            argument.skipTrivia()
            _ = argument.consume(TeXScanner.star)
            argument.skipTrivia()
            while argument.readGroup(optional: true) != nil { argument.skipTrivia() }
            let group: NSRange
            if command == "input", argument.current != TeXScanner.leftBrace {
                let pathStart = argument.offset
                guard argument.readPath(allowsUngrouped: true) != nil else { continue }
                group = NSRange(location: pathStart, length: argument.offset - pathStart)
            } else if let range = argument.readGroup() {
                group = range
            } else { continue }
            let list: Bool
            if case .reference = kind { list = true } else { list = command == "bibliography" }
            guard group.location <= offset, offset <= NSMaxRange(group),
                  let range = token(in: scanner.source, group: group, at: offset, list: list)
            else { continue }
            let value = scanner.source.substring(with: range)
            if case .reference = kind, value == "*" || value.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
                continue
            }
            return SourceLink(kind: kind, value: value, range: NSRange(location: start + range.location, length: range.length))
        }
        return nil
    }

    private static func token(in source: NSString, group: NSRange, at index: Int, list: Bool) -> NSRange? {
        var start = group.location
        var end = NSMaxRange(group)
        var cursor = start
        while cursor < end {
            let character = source.character(at: cursor)
            if character == TeXScanner.comment {
                if cursor >= index { end = cursor; break }
                cursor = NSMaxRange(source.lineRange(for: NSRange(location: cursor, length: 0)))
                if cursor > index { return nil }
                start = cursor
            } else {
                if list && character == 0x2C {
                    if cursor >= index { end = cursor; break }
                    start = cursor + 1
                }
                cursor += 1
            }
        }
        let region = NSRange(location: start, length: end - start)
        var value = source.substring(with: region).trimmingCharacters(in: .whitespacesAndNewlines)
        if value.count >= 2, value.first == "\"", value.last == "\"" { value = String(value.dropFirst().dropLast()) }
        guard !value.isEmpty, value.rangeOfCharacter(from: CharacterSet(charactersIn: "\\{}#%\n\r\0")) == nil else { return nil }
        let range = source.range(of: value, options: .literal, range: region)
        return range.location <= index && index <= NSMaxRange(range) ? range : nil
    }

    func resolve(in input: ProjectReferenceIndex.Input, main: URL?) async -> Destination? {
        let root = input.root?.standardizedFileURL.resolvingSymlinksInPath()
        func insideProject(_ file: URL) -> Bool {
            guard let root else { return false }
            let components = file.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            return components.count > root.pathComponents.count && components.starts(with: root.pathComponents)
        }
        if case let .reference(reference) = kind {
            guard let definition = await ProjectReferenceIndex.shared.definition(of: value, kind: reference, in: input),
                  definition.file.map(insideProject) ?? true
            else { return nil }
            return Destination(file: definition.file, range: definition.range)
        }
        guard let root else { return nil }
        let driver = main ?? input.currentFile
        let base = driver?.deletingLastPathComponent() ?? root
        var directories = [base]
        if case .graphic = kind, let driver, insideProject(driver) {
            directories += Self.graphicsDirectories(in: driver, buffer: input.openSources[driver])
        }
        directories += [input.currentFile?.deletingLastPathComponent(), root].compactMap { $0 }
        var checked = Set<URL>()
        for directory in directories where checked.insert(directory).inserted {
            let path = URL(fileURLWithPath: value, isDirectory: false, relativeTo: directory).absoluteURL
            let files = path.pathExtension.isEmpty ? kind.extensions.map { path.appendingPathExtension($0) } + [path] : [path]
            for file in files {
                guard insideProject(file) else { continue }
                let url = file.standardizedFileURL.resolvingSymlinksInPath()
                guard let fileKind = ProjectFileKind.detect(for: url),
                      input.openSources[url] != nil || (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                else { continue }
                if case .graphic = kind {
                    guard fileKind == .image || fileKind == .pdf else { continue }
                } else if !fileKind.isEditable { continue }
                return Destination(file: url, range: nil)
            }
        }
        return nil
    }

    private static func graphicsDirectories(in main: URL, buffer: String?) -> [URL] {
        let source: String
        if let buffer { source = buffer }
        else {
            guard let file = try? FileHandle(forReadingFrom: main) else { return [] }
            defer { try? file.close() }
            guard let data = try? file.read(upToCount: 512 * 1024) else { return [] }
            source = ProjectTextEncoding.decode(data)?.text ?? String(decoding: data, as: UTF8.self)
        }
        guard source.contains("\\graphicspath") else { return [] }
        var scanner = TeXScanner(source)
        var directories: [URL] = []
        while let command = scanner.nextCommand() {
            guard command == "graphicspath" else { continue }
            scanner.skipTrivia()
            guard scanner.consume(TeXScanner.leftBrace) else { continue }
            directories.removeAll()
            while directories.count < 32, let path = scanner.readPath() {
                directories.append(URL(fileURLWithPath: path, isDirectory: true,
                                       relativeTo: main.deletingLastPathComponent()).absoluteURL)
            }
        }
        return directories
    }
}
