import AppKit
import Testing
@testable import LocalTeX

struct BibliographyTests {
    @Test func citationChangesOnly() {
        let root = URL(fileURLWithPath: "/example", isDirectory: true)
        let target = root.appendingPathComponent("paper.tex")
        let chapter = root.appendingPathComponent("parts/chapter.tex")
        let database = root.appendingPathComponent("library.bib")
        func inputs(_ body: String, style: String = "plainnat", bib: String = "database") -> BibliographyInputs {
            let source = "\\input{parts/chapter}\n\\bibliographystyle{\(style)}\n\\bibliography{library,articles}"
            return BibliographyInputs(target: target, root: root, source: source, buffers: [chapter: body, database: bib])
        }
        let cited = inputs(#"A paper \citep[see][pp. 1-2]{smith,jones}."#)
        #expect(cited.hasDatabase)
        #expect(cited == inputs(#"New prose \citep{smith,jones}. % \cite{ignored}"#))
        #expect(cited != inputs(#"\citep{jones,smith}"#))
        #expect(cited != inputs(#"\citep{smith,jones}"#, style: "unsrtnat"))
        #expect(cited != inputs(#"\citep{smith,jones}"#, bib: "edited database"))
        #expect(inputs(#"\nocite{*}"#) != inputs(""))
        #expect(inputs(#"\verb|\cite{x}|"#) == inputs(""))
        #expect(inputs(#"\begin{verbatim}\cite{x}\end{verbatim}"#) == inputs(""))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PAGEQUOIN_TEST_TEXPRESSO"] == "1"))
    @MainActor func externalDatabaseAndVirtualBibliography() async throws {
        _ = NSApplication.shared
        let engine = try #require(TectonicCompiler.findEngine())
        let executable = try #require(TeXpressoPreview.findEngine())
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("论文 \(UUID())", isDirectory: true)
        let main = root.appendingPathComponent("paper.tex")
        let child = root.appendingPathComponent("chapter.tex")
        let bib = root.appendingPathComponent("library.bib")
        let bbl = root.appendingPathComponent("paper.bbl")
        let pdf = root.appendingPathComponent("paper.pdf")
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        // A bibliography must add a second rendered page, proving that TeXpresso
        // actually consumed the virtual file despite a stale copy on disk.
        let source = #"""
        \documentclass{article}
        \let\originalrefs\thebibliography
        \renewcommand{\thebibliography}{\clearpage\originalrefs}
        \begin{document}
        \input{chapter}
        \bibliographystyle{plain}
        \bibliography{library}
        \end{document}
        """#
        let text = #"Paper \cite{one}."#
        let books = #"""
        @book{one, author={Ada Lovelace}, title={First book}, publisher={Press}, year={1843}}
        @book{two, author={Isaac Newton}, title={Second book}, publisher={Press}, year={1687}}
        """#
        let originalBBL = "% Existing file\n"
        for (file, contents) in [(main, source), (child, text), (bib, books), (bbl, originalBBL)] {
            try contents.write(to: file, atomically: true, encoding: .utf8)
        }
        let live = TeXpressoPreview(target: main)
        defer { live.stop() }
        live.view.frame = CGRect(x: 0, y: 0, width: 440, height: 780)
        live.view.layoutSubtreeIfNeeded()
        var failure: String?
        live.onFailure = { failure = $0 }
        func waitForPreview(_ expected: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while !expected() && failure == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(failure == nil)
            try #require(expected(), "Unexpected live bibliography or page count")
        }
        live.start(executable: executable, tectonic: engine, sources: [main: source, child: text])
        try await waitForPreview {
            live.bibliographyText?.contains("Lovelace") == true && live.hasFrame && live.pageCount == 2 && live.complete
        }
        #expect(!files.fileExists(atPath: pdf.path))
        let edit = #"Next \cite{two}."#
        let changed = books.replacingOccurrences(of: "Newton", with: "Huygens")
        let buffers = [main: source, child: edit, bib: changed]
        live.update(buffers, rescan: false)
        try await waitForPreview { live.bibliographyText?.contains("Huygens") == true }
        #expect(live.bibliographyText?.contains("Lovelace") == false)
        let export = try await TectonicCompiler.compile(source: source, fileURL: main, engineURL: engine,
                                                        projectRoot: root, unsavedSources: buffers)
        #expect(export.bibliography == live.bibliographyText)
        #expect(export.exportedPDF != nil)
        live.update([main: source, child: "No references."], rescan: false)
        try await waitForPreview { live.bibliographyText?.contains("bibitem") == false }
        #expect(try Data(contentsOf: pdf) == export.pdfData)
        #expect(try String(contentsOf: bbl, encoding: .utf8) == originalBBL)
        #expect(try String(contentsOf: bib, encoding: .utf8) == books)
        #expect(try Set(files.contentsOfDirectory(atPath: root.path)) ==
                ["paper.tex", "chapter.tex", "library.bib", "paper.bbl", "paper.pdf"])
    }
}
