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

@MainActor
final class DrawingStore: ObservableObject {
    private static let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private static let drawingURL = docs.appendingPathComponent("notebook.drawing")
    private static let cacheURL = docs.appendingPathComponent("recognitions.json")

    @Published var drawing: PKDrawing {
        didSet { scheduleSave() }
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
        latexSource = LaTeXDocument.source(rows: rows)
        let pdf = PDFBuilder.render(rows: rows)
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
        let snapshot = drawing
        let url = Self.drawingURL
        let work = DispatchWorkItem {
            try? snapshot.dataRepresentation().write(to: url, options: .atomic)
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
