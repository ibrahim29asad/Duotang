import SwiftUI
import UIKit
import PencilKit
import Combine

/// One recognized expression on the page.
struct MathBlock: Identifiable, Equatable {
    let id: String          // position in reading order ("row-col"), unique
    let key: String         // content key: same strokes + same internal layout → same key
    let strokeKey: String   // the exact strokes: your LaTeX fixes are stored under this
    var bounds: CGRect      // where it sits on the page
    var latex: String
}

/// Typed text on the page. Position and width are in page (canvas) points.
struct TextBox: Codable, Identifiable, Equatable {
    var id = UUID()
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat = 360
    var text = ""
    var colorIndex: Int
    /// Fonts and styles, in order along the text (nil = all in the plain style). See TextStyle.swift.
    var runs: [TextRun]? = nil
    var align: TextAlign? = nil
}

/// One run of your own written pages. Each run is its own LaTeX section: an attachment in
/// between starts a fresh section.
struct LatexSection: Identifiable {
    let id: Int                     // 1, 2, 3 …
    let pages: ClosedRange<Int>     // 0-based page indices
    var rows: [[MathBlock]]
    var texts: [TextBox]
    var images: [ImageBox]

    var isEmpty: Bool {
        rows.isEmpty && images.isEmpty
            && texts.allSatisfy { $0.styled.isBlank }
    }
    var title: String {
        pages.count == 1
            ? "Section \(id) · page \(pages.lowerBound + 1)"
            : "Section \(id) · pages \(pages.lowerBound + 1)–\(pages.upperBound + 1)"
    }
}

@MainActor
final class DrawingStore: ObservableObject {
    /// File names inside a note's folder (the same names the original single notebook used).
    enum Files {
        static let drawing = "notebook.drawing"
        static let cache = "recognitions.json"
        static let corrections = "corrections.json"
        static let annotations = "annotations.drawing"
        static let text = "textboxes.json"
        static let images = "images.json"
        static let pages = "pages.json"
        static let attachments = "attachments"
        static let document = "document.tex"            // your edited Document, if you edited it
        static let documentBase = "document-base.tex"   // what was generated when you last edited
        static let all = [drawing, cache, corrections, annotations, text, images]
    }

    /// This note's folder (Documents/Notes/<id>).
    let directory: URL
    let noteID: UUID
    private var drawingURL: URL { directory.appendingPathComponent(Files.drawing) }
    private var cacheURL: URL { directory.appendingPathComponent(Files.cache) }
    private var correctionsURL: URL { directory.appendingPathComponent(Files.corrections) }
    private var annotationsURL: URL { directory.appendingPathComponent(Files.annotations) }
    private var textURL: URL { directory.appendingPathComponent(Files.text) }
    private var imagesURL: URL { directory.appendingPathComponent(Files.images) }
    private var pagesURL: URL { directory.appendingPathComponent(Files.pages) }
    /// Uploaded PDFs used by this note's attachment pages.
    var attachmentsFolder: URL { directory.appendingPathComponent(Files.attachments, isDirectory: true) }

    /// Something changed since the note was opened (the library then refreshes its preview).
    private(set) var isDirty = false

    /// Main ink: the only thing the model reads.
    @Published var drawing: PKDrawing {
        didSet { scheduleSave(); ensureTrailingPage() }
    }
    /// Annotation layer (blue/red): drawn on top, never read by the model or put in the LaTeX.
    @Published var annotations: PKDrawing {
        didSet { scheduleSave(); ensureTrailingPage() }
    }
    /// Typed text boxes: included in the LaTeX and PDF as normal text.
    @Published var textBoxes: [TextBox] {
        didSet { scheduleSave(); ensureTrailingPage() }
    }
    /// Images on the page (files live in Documents/images). Deleting one removes its file.
    @Published var images: [ImageBox] {
        didSet {
            let gone = Set(oldValue.map(\.file)).subtracting(images.map(\.file))
            for file in gone { ImageStore.delete(file) }
            scheduleSave()
            ensureTrailingPage()
        }
    }

    /// The note's pages in order: your written pages and pages from uploaded PDFs.
    @Published private(set) var pages: [NotePage] = [] {
        didSet { scheduleSave() }
    }

    /// Goes up on every change (the page side bar redraws its previews from this).
    @Published private(set) var contentRevision = 0

    /// Anything for the LaTeX / PDF views to show.
    var hasContent: Bool { sections.contains { !$0.isEmpty } }

    /// Width of the page in page points. The page zooms to fit the screen, so rotating the iPad
    /// scales the page instead of cutting writing off. Wider only for notes written before this existed.
    @Published private(set) var pageWidth: CGFloat = PageMetrics.defaultWidth

    /// Goes up whenever the app rewrites the ink itself, so the canvas knows to reload it.
    @Published private(set) var inkRevision = 0

    var hasText: Bool {
        textBoxes.contains { !$0.styled.isBlank }
    }

    /// LaTeX sections (one per run of written pages), filled in by `compile()`.
    @Published private(set) var sections: [LatexSection] = []
    /// Every expression, all sections, in reading order.
    var rows: [[MathBlock]] { sections.flatMap(\.rows) }
    /// The .tex that's shown and exported: your edited Document if you edited it, else generated.
    @Published private(set) var latexSource = ""
    /// What the app makes from the handwriting.
    @Published private(set) var generatedSource = ""
    /// Your own edit of the whole Document (nil = not edited).
    @Published private(set) var documentEdit: String?
    /// The generated source at the time of your edit (or when you chose to keep it).
    @Published private(set) var documentBase: String?
    /// You edited the Document, and the handwriting has changed since.
    var documentOutdated: Bool {
        documentEdit != nil && documentBase != nil && documentBase != generatedSource && !generatedSource.isEmpty
    }
    @Published private(set) var pdfData: Data?
    @Published private(set) var isCompiling = false
    @Published private(set) var texURL: URL?
    @Published private(set) var pdfURL: URL?

    /// group key → LaTeX. Holds model output and your manual corrections. Because the key
    /// doesn't depend on where an expression sits, moving an expression doesn't re-run the model,
    /// and your corrections stay with it.
    private var cache: [String: String]
    /// Your LaTeX fixes, tied to the strokes themselves: they follow the handwriting wherever you
    /// move it, and only go away once you erase or add to those strokes.
    private var corrections: [String: String]
    private let recognizer: any MathRecognizer
    private var saveWork: DispatchWorkItem?

    init(directory: URL, noteID: UUID) {
        self.directory = directory
        self.noteID = noteID
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        if let data = try? Data(contentsOf: directory.appendingPathComponent(Files.drawing)),
           let saved = try? PKDrawing(data: data) {
            drawing = saved
        } else {
            drawing = PKDrawing()
        }

        if let data = try? Data(contentsOf: directory.appendingPathComponent(Files.annotations)),
           let saved = try? PKDrawing(data: data) {
            annotations = saved
        } else {
            annotations = PKDrawing()
        }

        if let data = try? Data(contentsOf: directory.appendingPathComponent(Files.text)),
           let saved = try? JSONDecoder().decode([TextBox].self, from: data) {
            textBoxes = saved
        } else {
            textBoxes = []
        }

        if let data = try? Data(contentsOf: directory.appendingPathComponent(Files.images)),
           let saved = try? JSONDecoder().decode([ImageBox].self, from: data) {
            images = saved
        } else {
            images = []
        }

        if let data = try? Data(contentsOf: directory.appendingPathComponent(Files.cache)),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            cache = saved
        } else {
            cache = [:]
        }

        if let data = try? Data(contentsOf: directory.appendingPathComponent(Files.corrections)),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            corrections = saved
        } else {
            corrections = [:]
        }

        documentEdit = try? String(contentsOf: directory.appendingPathComponent(Files.document), encoding: .utf8)
        documentBase = try? String(contentsOf: directory.appendingPathComponent(Files.documentBase), encoding: .utf8)

        if let model = CoreMLMathRecognizer() {
            recognizer = model
        } else {
            recognizer = PlaceholderRecognizer()   // until the trained model is added to the app
        }

        // Notes written before the fixed page width existed may be wider; keep them fully visible.
        var widest: CGFloat = 0
        if !drawing.strokes.isEmpty { widest = max(widest, drawing.bounds.maxX) }
        if !annotations.strokes.isEmpty { widest = max(widest, annotations.bounds.maxX) }
        for t in textBoxes { widest = max(widest, t.x + t.width) }
        for i in images { widest = max(widest, i.x + i.width) }
        pageWidth = max(PageMetrics.defaultWidth, widest + 40)

        // Pages: saved list, or (notes made before pages existed) enough written pages for the content.
        if let data = try? Data(contentsOf: directory.appendingPathComponent(Files.pages)),
           let saved = try? JSONDecoder().decode([NotePage].self, from: data), !saved.isEmpty {
            pages = saved
        } else {
            var bottom: CGFloat = 0
            if !drawing.strokes.isEmpty { bottom = max(bottom, drawing.bounds.maxY) }
            if !annotations.strokes.isEmpty { bottom = max(bottom, annotations.bounds.maxY) }
            for t in textBoxes { bottom = max(bottom, t.y + 60) }
            for i in images { bottom = max(bottom, i.fullRect.maxY) }
            let count = max(1, Int(ceil(bottom / PageMetrics.pageHeight(forWidth: pageWidth))))
            pages = (0..<count).map { _ in .written() }
        }
        ensureTrailingPage()
    }

    func clearPage() {
        drawing = PKDrawing()
        annotations = PKDrawing()
        textBoxes = []
        images = []
        pageWidth = PageMetrics.defaultWidth
        pages = [.written()]
    }

    /// "Ink" is black on light paper and white on dark paper. When the paper flips, flip existing
    /// black/white strokes to match. Other colours are left alone. Remembers which paper the ink
    /// was last matched to, so it only runs when the paper actually changed.
    func matchInk(toDarkPaper dark: Bool) {
        let key = "inkMatchesDarkPaper-\(noteID.uuidString)"
        let current = UserDefaults.standard.object(forKey: key) as? Bool
            ?? UserDefaults.standard.object(forKey: "inkMatchesDarkPaper") as? Bool   // the original notebook
            ?? true
        guard current != dark else { return }
        UserDefaults.standard.set(dark, forKey: key)

        var changed = false
        let strokes = drawing.strokes.map { stroke -> PKStroke in
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            stroke.ink.color.getRed(&r, green: &g, blue: &b, alpha: &a)
            let isBlack = r < 0.03 && g < 0.03 && b < 0.03
            let isWhite = r > 0.97 && g > 0.97 && b > 0.97
            guard (dark && isBlack) || (!dark && isWhite) else { return stroke }
            changed = true
            let ink = PKInk(stroke.ink.inkType, color: dark ? .white : .black)
            // Same path → same stroke identity, so LaTeX fixes stay attached.
            return PKStroke(ink: ink, path: stroke.path, transform: stroke.transform, mask: stroke.mask)
        }
        if changed {
            drawing = PKDrawing(strokes: strokes)
            inkRevision += 1
        }
    }

    /// Adds a picked image, centred on `center` (page points), about half the page wide.
    @discardableResult
    func addImage(_ image: UIImage, center: CGPoint) -> Bool {
        guard let file = ImageStore.save(image), image.size.width > 0 else { return false }
        let width = min(360, pageWidth * 0.5)
        let height = width * image.size.height / image.size.width
        let x = min(max(16, center.x - width / 2), max(16, pageWidth - width - 16))
        let y = max(16, center.y - height / 2)
        images.append(ImageBox(file: file, x: x, y: y, width: width, height: height))
        return true
    }

    // MARK: Pages

    private var pageHeight: CGFloat { PageMetrics.pageHeight(forWidth: pageWidth) }

    /// Runs of consecutive written pages (each becomes one LaTeX section).
    var writtenRuns: [ClosedRange<Int>] {
        var runs: [ClosedRange<Int>] = []
        var start: Int?
        for (i, p) in pages.enumerated() {
            if p.isWritten {
                if start == nil { start = i }
            } else if let s = start {
                runs.append(s...(i - 1))
                start = nil
            }
        }
        if let s = start { runs.append(s...(pages.count - 1)) }
        return runs
    }

    /// Which LaTeX section a written page belongs to (1-based), nil for attachment pages.
    func sectionNumber(forPage index: Int) -> Int? {
        writtenRuns.firstIndex { $0.contains(index) }.map { $0 + 1 }
    }

    /// Inserts pages before `index`, pushing everything from there down to make room.
    func insertPages(_ new: [NotePage], at index: Int) {
        guard !new.isEmpty else { return }
        let at = min(max(index, 0), pages.count)
        shiftContent(from: CGFloat(at) * pageHeight, by: CGFloat(new.count) * pageHeight)
        pages.insert(contentsOf: new, at: at)
    }

    /// Deletes a page and everything on it, pulling the pages below it up.
    func deletePage(at index: Int) {
        guard pages.indices.contains(index) else { return }
        let top = CGFloat(index) * pageHeight, bottom = top + pageHeight
        func on(_ y: CGFloat) -> Bool { y >= top && y < bottom }

        drawing = PKDrawing(strokes: drawing.strokes.filter { !on($0.renderBounds.midY) })
        annotations = PKDrawing(strokes: annotations.strokes.filter { !on($0.renderBounds.midY) })
        textBoxes.removeAll { on($0.y + 10) }
        images.removeAll { on($0.imageRect.midY) }
        shiftContent(from: bottom, by: -pageHeight)
        pages.remove(at: index)
        if pages.isEmpty { pages = [.written()] }
    }

    /// Adds an uploaded PDF's pages before `index`. Returns false if the file couldn't be read.
    @discardableResult
    func insertPDF(from url: URL, at index: Int) -> Bool {
        guard let imported = AttachmentStore.importPDF(from: url, into: attachmentsFolder) else { return false }
        insertPages((0..<imported.pages).map { NotePage.attachment(imported.file, page: $0) }, at: index)
        return true
    }

    /// Moves everything at or below `y` by `dy` (ink keeps its identity, so LaTeX fixes stay).
    private func shiftContent(from y: CGFloat, by dy: CGFloat) {
        let shift = CGAffineTransform(translationX: 0, y: dy)
        func moved(_ s: PKStroke) -> PKStroke {
            guard s.renderBounds.midY >= y else { return s }
            var s = s
            s.transform = s.transform.concatenating(shift)
            return s
        }
        drawing = PKDrawing(strokes: drawing.strokes.map(moved))
        annotations = PKDrawing(strokes: annotations.strokes.map(moved))
        textBoxes = textBoxes.map { t in var t = t; if t.y + 10 >= y { t.y += dy }; return t }
        images = images.map { i in var i = i; if i.imageRect.midY >= y { i.y += dy }; return i }
        inkRevision += 1
    }

    /// Like Notability: once you use the last written page, a fresh one appears after it.
    private func ensureTrailingPage() {
        guard let last = pages.last, last.isWritten else { return }
        let top = CGFloat(pages.count - 1) * pageHeight + pageHeight * 0.1
        let used = drawing.strokes.contains { $0.renderBounds.maxY > top }
            || annotations.strokes.contains { $0.renderBounds.maxY > top }
            || textBoxes.contains { $0.y + 20 > top }
            || images.contains { $0.imageRect.maxY > top }
        if used { pages.append(.written()) }
    }

    func removeEmptyTextBoxes() {
        let kept = textBoxes.filter { !$0.styled.isBlank }
        if kept.count != textBoxes.count { textBoxes = kept }
    }

    // MARK: Compile: strokes → expressions → LaTeX → PDF

    func compile() async {
        isCompiling = true
        defer { isCompiling = false }

        let snapshot = drawing
        let pageH = pageHeight
        var result: [LatexSection] = []

        // Only your own written pages are read, one run at a time: an attachment in between
        // starts a fresh section.
        for (n, run) in writtenRuns.enumerated() {
            let top = CGFloat(run.lowerBound) * pageH
            let bottom = CGFloat(run.upperBound + 1) * pageH
            func inside(_ y: CGFloat) -> Bool { y >= top && y < bottom }

            let part = PKDrawing(strokes: snapshot.strokes.filter { inside($0.renderBounds.midY) })
            var sectionRows: [[MathBlock]] = []
            for (r, row) in InkGrouping.rows(in: part).enumerated() {
                var blocks: [MathBlock] = []
                for (c, group) in row.enumerated() {
                    let latex: String
                    if let fixed = corrections[group.strokeKey] {
                        latex = fixed                       // your edit wins, wherever the ink has moved
                    } else if let known = cache[group.key] {
                        latex = known
                    } else {
                        let ink = InkGrouping.ink(for: group.strokeIndices, in: part)
                        latex = (try? await recognizer.recognize(ink)) ?? #"\text{?}"#
                        cache[group.key] = latex
                    }
                    blocks.append(MathBlock(id: "\(n)-\(r)-\(c)", key: group.key, strokeKey: group.strokeKey,
                                            bounds: group.bounds, latex: latex))
                }
                sectionRows.append(blocks)
            }
            result.append(LatexSection(id: n + 1, pages: run, rows: sectionRows,
                                       texts: textBoxes.filter { inside($0.y + 10) },
                                       images: images.filter { inside($0.imageRect.midY) }))
        }

        sections = result
        rebuildOutputs()
        saveCache()
    }

    /// Manual fix from the LaTeX screen. Sticks to those exact strokes: move them anywhere and it
    /// stays; erase or add a stroke and the model reads the expression fresh.
    func setLatex(_ latex: String, for block: MathBlock) {
        corrections[block.strokeKey] = latex
        for s in sections.indices {
            for r in sections[s].rows.indices {
                for c in sections[s].rows[r].indices where sections[s].rows[r][c].strokeKey == block.strokeKey {
                    sections[s].rows[r][c].latex = latex
                }
            }
        }
        rebuildOutputs()
        saveCache()
    }

    private func rebuildOutputs() {
        let filled = sections.filter { !$0.isEmpty }
        generatedSource = LaTeXDocument.document(sections: filled, pageWidth: pageWidth)
        if documentEdit != nil && documentBase == nil { documentBase = generatedSource }
        let pdf = PDFBuilder.render(sections: filled, pageWidth: pageWidth)
        pdfData = pdf
        let pdfFile = FileManager.default.temporaryDirectory.appendingPathComponent("Notebook.pdf")
        pdfURL = (try? pdf.write(to: pdfFile, options: .atomic)) != nil ? pdfFile : nil
        refreshTeX()
    }

    /// Shown / exported .tex: your edit wins over the generated one.
    private func refreshTeX() {
        latexSource = documentEdit ?? generatedSource
        let tex = FileManager.default.temporaryDirectory.appendingPathComponent("Notebook.tex")
        texURL = (try? latexSource.write(to: tex, atomically: true, encoding: .utf8)) != nil ? tex : nil
    }

    // MARK: Editing the whole Document

    /// Saves your edit of the Document. Editing it back to exactly the generated text drops the edit.
    func setDocument(_ text: String) {
        if text == generatedSource {
            documentEdit = nil
            documentBase = nil
        } else {
            documentEdit = text
            documentBase = generatedSource
        }
        refreshTeX()
        saveDocument()
    }

    /// Handwriting changed after your edit: keep your version (and stop asking until it changes again).
    func keepDocumentEdit() {
        documentBase = generatedSource
        saveDocument()
    }

    /// Throw your edit away and go back to what's generated from the handwriting.
    func resetDocument() {
        documentEdit = nil
        documentBase = nil
        refreshTeX()
        saveDocument()
    }

    private func saveDocument() {
        let edit = directory.appendingPathComponent(Files.document)
        let base = directory.appendingPathComponent(Files.documentBase)
        if let documentEdit, let documentBase {
            try? documentEdit.write(to: edit, atomically: true, encoding: .utf8)
            try? documentBase.write(to: base, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(at: edit)
            try? FileManager.default.removeItem(at: base)
        }
        isDirty = true
    }

    // MARK: Saving

    /// Waits until you stop writing for half a second, then saves in the background.
    /// The library has picked up the latest changes (preview + date).
    func markClean() { isDirty = false }

    /// Writes any pending changes straight away (used when you leave the note).
    func saveNow() {
        saveWork?.cancel()
        saveWork = nil
        if let job = pendingSave {
            pendingSave = nil
            job()
        }
    }
    private var pendingSave: (() -> Void)?

    private func scheduleSave() {
        isDirty = true
        contentRevision &+= 1
        saveWork?.cancel()
        let ink = drawing, notes = annotations, texts = textBoxes, pics = images, pageList = pages
        let picsURL = self.imagesURL, pageListURL = self.pagesURL
        let inkURL = self.drawingURL, notesURL = self.annotationsURL, textURL = self.textURL
        let job: () -> Void = {
            try? ink.dataRepresentation().write(to: inkURL, options: .atomic)
            try? notes.dataRepresentation().write(to: notesURL, options: .atomic)
            if let data = try? JSONEncoder().encode(texts) {
                try? data.write(to: textURL, options: .atomic)
            }
            if let data = try? JSONEncoder().encode(pics) {
                try? data.write(to: picsURL, options: .atomic)
            }
            if let data = try? JSONEncoder().encode(pageList) {
                try? data.write(to: pageListURL, options: .atomic)
            }
        }
        pendingSave = job
        let work = DispatchWorkItem { job() }
        saveWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func saveCache() {
        if let data = try? JSONEncoder().encode(cache) {
            try? data.write(to: self.cacheURL, options: .atomic)
        }
        if let data = try? JSONEncoder().encode(corrections) {
            try? data.write(to: self.correctionsURL, options: .atomic)
        }
    }
}
