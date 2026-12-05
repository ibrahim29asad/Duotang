import SwiftUI
import PencilKit
import Combine

/// One recognized expression on the page.
struct MathBlock: Identifiable, Equatable {
    let id: String          // position in reading order ("row-col"), unique
    let key: String         // content key: same strokes + same internal layout → same key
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
}

@MainActor
final class DrawingStore: ObservableObject {
    private static let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private static let drawingURL = docs.appendingPathComponent("notebook.drawing")
    private static let cacheURL = docs.appendingPathComponent("recognitions.json")
    private static let annotationsURL = docs.appendingPathComponent("annotations.drawing")
    private static let textURL = docs.appendingPathComponent("textboxes.json")

    /// Main ink: the only thing the model reads.
    @Published var drawing: PKDrawing {
        didSet { scheduleSave() }
    }
    /// Annotation layer (blue/red): drawn on top, never read by the model or put in the LaTeX.
    @Published var annotations: PKDrawing {
        didSet { scheduleSave() }
    }
    /// Typed text boxes: included in the LaTeX and PDF as normal text.
    @Published var textBoxes: [TextBox] {
        didSet { scheduleSave() }
    }

    /// Width of the page in page points. The page zooms to fit the screen, so rotating the iPad
    /// scales the page instead of cutting writing off. Wider only for notes written before this existed.
    @Published private(set) var pageWidth: CGFloat = PageMetrics.defaultWidth

    var hasText: Bool {
        textBoxes.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Expressions in reading order: rows top→bottom, each row left→right.
    @Published private(set) var rows: [[MathBlock]] = []
    @Published private(set) var latexSource = ""
    @Published private(set) var pdfData: Data?
    @Published private(set) var isCompiling = false
    @Published private(set) var texURL: URL?
    @Published private(set) var pdfURL: URL?

    /// group key → LaTeX. Holds model output and your manual corrections. Because the key
    /// doesn't depend on where an expression sits, moving an expression doesn't re-run the model,
    /// and your corrections stay with it.
    private var cache: [String: String]
    private let recognizer: any MathRecognizer
    private var saveWork: DispatchWorkItem?

    init() {
        if let data = try? Data(contentsOf: Self.drawingURL),
           let saved = try? PKDrawing(data: data) {
            drawing = saved
        } else {
            drawing = PKDrawing()
        }

        if let data = try? Data(contentsOf: Self.annotationsURL),
           let saved = try? PKDrawing(data: data) {
            annotations = saved
        } else {
            annotations = PKDrawing()
        }

        if let data = try? Data(contentsOf: Self.textURL),
           let saved = try? JSONDecoder().decode([TextBox].self, from: data) {
            textBoxes = saved
        } else {
            textBoxes = []
        }

        if let data = try? Data(contentsOf: Self.cacheURL),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            cache = saved
        } else {
            cache = [:]
        }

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
        pageWidth = max(PageMetrics.defaultWidth, widest + 40)
    }

    func clearPage() {
        drawing = PKDrawing()
        annotations = PKDrawing()
        textBoxes = []
        pageWidth = PageMetrics.defaultWidth
    }

    func removeEmptyTextBoxes() {
        let kept = textBoxes.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if kept.count != textBoxes.count { textBoxes = kept }
    }

    // MARK: Compile: strokes → expressions → LaTeX → PDF

    func compile() async {
        isCompiling = true
        defer { isCompiling = false }

        let snapshot = drawing
        var newRows: [[MathBlock]] = []

        for (r, row) in InkGrouping.rows(in: snapshot).enumerated() {
            var blocks: [MathBlock] = []
            for (c, group) in row.enumerated() {
                let latex: String
                if let known = cache[group.key] {
                    latex = known
                } else {
                    let ink = InkGrouping.ink(for: group.strokeIndices, in: snapshot)
                    latex = (try? await recognizer.recognize(ink)) ?? #"\text{?}"#
                    cache[group.key] = latex
                }
                blocks.append(MathBlock(id: "\(r)-\(c)", key: group.key, bounds: group.bounds, latex: latex))
            }
            newRows.append(blocks)
        }

        rows = newRows
        rebuildOutputs()
        saveCache()
    }

    /// Manual fix from the LaTeX screen. Applies to every copy of that expression.
    func setLatex(_ latex: String, for block: MathBlock) {
        cache[block.key] = latex
        for r in rows.indices {
            for c in rows[r].indices where rows[r][c].key == block.key {
                rows[r][c].latex = latex
            }
        }
        rebuildOutputs()
        saveCache()
    }

    private func rebuildOutputs() {
        latexSource = LaTeXDocument.source(rows: rows, texts: textBoxes)
        let pdf = PDFBuilder.render(rows: rows, texts: textBoxes)
        pdfData = pdf

        let tmp = FileManager.default.temporaryDirectory
        let tex = tmp.appendingPathComponent("Notebook.tex")
        let pdfFile = tmp.appendingPathComponent("Notebook.pdf")
        texURL = (try? latexSource.write(to: tex, atomically: true, encoding: .utf8)) != nil ? tex : nil
        pdfURL = (try? pdf.write(to: pdfFile, options: .atomic)) != nil ? pdfFile : nil
    }

    // MARK: Saving

    /// Waits until you stop writing for half a second, then saves in the background.
    private func scheduleSave() {
        saveWork?.cancel()
        let ink = drawing, notes = annotations, texts = textBoxes
        let inkURL = Self.drawingURL, notesURL = Self.annotationsURL, textURL = Self.textURL
        let work = DispatchWorkItem {
            try? ink.dataRepresentation().write(to: inkURL, options: .atomic)
            try? notes.dataRepresentation().write(to: notesURL, options: .atomic)
            if let data = try? JSONEncoder().encode(texts) {
                try? data.write(to: textURL, options: .atomic)
            }
        }
        saveWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func saveCache() {
        if let data = try? JSONEncoder().encode(cache) {
            try? data.write(to: Self.cacheURL, options: .atomic)
        }
    }
}
