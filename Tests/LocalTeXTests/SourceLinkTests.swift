import Foundation
import Testing
@testable import LocalTeX

struct SourceLinkTests {
    private func link(_ text: String, _ token: String) -> SourceLink? {
        let source = text as NSString
        let range = source.range(of: token)
        return SourceLink.at(range.location, in: source)
    }

    @Test func preciseKeyRanges() throws {
        let text = #"""
        中文 🚢 \citep*[see][§3]{ first, % ignore this, key
            second:2026, third } and \Cref{sec:a, sec:b}
        \includegraphics[width={0.7\textwidth}]{figures/船 速, time.pdf}
        \input "chapters/A B.tex"
        \bibliography{library, data/papers}
        """#
        for value in ["first", "second:2026", "third", "sec:a", "sec:b", "figures/船 速, time.pdf", "chapters/A B.tex", "data/papers"] {
            let range = (text as NSString).range(of: value)
            for index in [range.location, NSMaxRange(range) - 1, NSMaxRange(range)] {
                let item = try #require(SourceLink.at(index, in: text as NSString))
                #expect(item.range == range)
                #expect(item.value == value)
            }
        }
        #expect(link(text, "ignore") == nil)
        #expect(link(text, "see") == nil)
    }

    @Test func ignoreNonLinks() {
        for source in [#"% \cite{x}"#, #"\\input{x}"#, #"\verb|\ref{x}|"#, #"\begin{verbatim}\include{x}\end{verbatim}"#,
                       #"\includegraphics{\path/x}"#, #"\label{x}"#, #"\input{x"#] {
            #expect(link(source, "x") == nil)
        }
        #expect(link(#"\nocite{*}"#, "*") == nil)
        #expect(link(#"\% \eqref{x}"#, "x")?.menuTitle == "Go to Label Definition")
    }

    @Test func referencesPreferLiveBuffers() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let bib = root.appendingPathComponent("library.bib")
        let main = root.appendingPathComponent("paper.tex")
        try "@book{old, title={Outdated}}".write(to: bib, atomically: true, encoding: .utf8)
        let library = "@book{new:2026, title={Edited}}"
        let source = #"\label{sec:a} \bibitem[Smith]{manual}"#
        let input = ProjectReferenceIndex.Input(root: root, openSources: [bib: library, main: source],
                                                untitledSource: nil, currentFile: main)
        let text = #"\cite{old,new:2026,manual} \ref{sec:a}"#
        for (key, file, buffer) in [("new:2026", bib, library), ("manual", main, source), ("sec:a", main, source)] {
            let item = try #require(link(text, key))
            let result = await item.resolve(in: input, main: main)
            #expect(result?.file == file)
            #expect(result?.range == (buffer as NSString).range(of: key))
        }
        let old = try #require(link(text, "old"))
        let missing = await old.resolve(in: input, main: main)
        #expect(missing == nil)
    }

    @Test func resolveOnlyInsideProject() async throws {
        let files = FileManager.default
        let container = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = container.appendingPathComponent("Project", isDirectory: true)
        let chapters = root.appendingPathComponent("chapters", isDirectory: true)
        try files.createDirectory(at: chapters, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: container) }
        let main = root.appendingPathComponent("main.tex")
        let child = chapters.appendingPathComponent("a.tex")
        let outside = container.appendingPathComponent("other.tex")
        try Data().write(to: outside)
        try files.createSymbolicLink(at: root.appendingPathComponent("alias.tex"), withDestinationURL: outside)
        try #"\graphicspath{{unused/}{chapters/}}"#.write(to: main, atomically: true, encoding: .utf8)
        let input = ProjectReferenceIndex.Input(root: root, openSources: [:], untitledSource: nil, currentFile: child)
        for (source, token, relative) in [(#"\subfile{chapters/b}"#, "chapters/b", "chapters/b.tex"),
                                           (#"\input{local}"#, "local", "chapters/local.tex"),
                                           (#"\addbibresource{lib.bib}"#, "lib.bib", "lib.bib"),
                                           (#"\includegraphics[width=2cm]{图 1}"#, "图 1", "图 1.png")] {
            let file = root.appendingPathComponent(relative)
            try Data().write(to: file)
            let item = try #require(link(source, token))
            let result = await item.resolve(in: input, main: main)
            #expect(result?.file == file.standardizedFileURL.resolvingSymlinksInPath())
            #expect(result?.range == nil)
        }
        let graphic = try #require(link(#"\includegraphics{photo}"#, "photo"))
        let image = chapters.appendingPathComponent("photo.jpg")
        try Data().write(to: image)
        let graphicInput = ProjectReferenceIndex.Input(root: root, openSources: [:], untitledSource: nil, currentFile: main)
        let found = await graphic.resolve(in: graphicInput, main: main)
        #expect(found?.file == image.standardizedFileURL.resolvingSymlinksInPath())
        for token in ["../../other.tex", "alias", "missing"] {
            let item = try #require(link("\\input{\(token)}", token))
            let result = await item.resolve(in: input, main: main)
            #expect(result == nil)
        }
    }
}
