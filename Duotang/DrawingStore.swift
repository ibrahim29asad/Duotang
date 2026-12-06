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
}

@MainActor
final class DrawingStore: ObservableObject {
    private static let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private static let drawingURL = docs.appendingPathComponent("notebook.drawing")
    private static let cacheURL = docs.appendingPathComponent("recognitions.json")
    private static let correctionsURL = docs.appendingPathComponent("corrections.json")
    private static let annotationsURL = docs.appendingPathComponent("annotations.drawing")
    private static let textURL = docs.appendingPathComponent("textboxes.json")
    private static let imagesURL = docs.appendingPathComponent("images.json")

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
    /// Images on the page (files live in Documents/images). Deleting one removes its file.
    @Published var images: [ImageBox] {
        didSet {
            let gone = Set(oldValue.map(\.file)).subtracting(images.map(\.file))
            for file in gone { ImageStore.delete(file) }
            scheduleSave()
        }
    }

    /// Anything for the LaTeX / PDF views to show.
    var hasContent: Bool { !rows.isEmpty || hasText || !images.isEmpty }

    /// Width of the page in page points. The page zooms to fit the screen, so rotating the iPad
    /// scales the page instead of cutting writing off. Wider only for notes written before this existed.
    @Published private(set) var pageWidth: CGFloat = PageMetrics.defaultWidth

    /// Goes up whenever the app rewrites the ink itself, so the canvas knows to reload it.
    @Published private(set) var inkRevision = 0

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
    /// Your LaTeX fixes, tied to the strokes themselves: they follow the handwriting wherever you
    /// move it, and only go away once you erase or add to those strokes.
    private var corrections: [String: String]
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

        if let data = try? Data(contentsOf: Self.imagesURL),
           let saved = try? JSONDecoder().decode([ImageBox].self, from: data) {
            images = saved
        } else {
            images = []
        }

        if let data = try? Data(contentsOf: Self.cacheURL),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            cache = saved
        } else {
            cache = [:]
        }

        if let data = try? Data(contentsOf: Self.correctionsURL),
           let saved = try? JSONDecoder().decode([String: String].self, from: data) {
            corrections = saved
        } else {
            corrections = [:]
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
        for i in images { widest = max(widest, i.x + i.width) }
        pageWidth = max(PageMetrics.defaultWidth, widest + 40)
    }

    func clearPage() {
        drawing = PKDrawing()
        annotations = PKDrawing()
        textBoxes = []
        images = []
        pageWidth = PageMetrics.defaultWidth
    }

    /// "Ink" is black on light paper and white on dark paper. When the paper flips, flip existing
    /// black/white strokes to match. Other colours are left alone. Remembers which paper the ink
    /// was last matched to, so it only runs when the paper actually changed.
    func matchInk(toDarkPaper dark: Bool) {
        let key = "inkMatchesDarkPaper"
        let current = UserDefaults.standard.object(forKey: key) as? Bool ?? true   // notes so far were on dark paper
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
                if let fixed = corrections[group.strokeKey] {
                    latex = fixed                       // your edit wins, wherever the ink has moved
                } else if let known = cache[group.key] {
                    latex = known
                } else {
                    let ink = InkGrouping.ink(for: group.strokeIndices, in: snapshot)
                    latex = (try? await recognizer.recognize(ink)) ?? #"\text{?}"#
                    cache[group.key] = latex
                }
                blocks.append(MathBlock(id: "\(r)-\(c)", key: group.key, strokeKey: group.strokeKey,
                                        bounds: group.bounds, latex: latex))
            }
            newRows.append(blocks)
        }

        rows = newRows
        rebuildOutputs()
        saveCache()
    }

    /// Manual fix from the LaTeX screen. Sticks to those exact strokes: move them anywhere and it
    /// stays; erase or add a stroke and the model reads the expression fresh.
    func setLatex(_ latex: String, for block: MathBlock) {
        corrections[block.strokeKey] = latex
        for r in rows.indices {
            for c in rows[r].indices where rows[r][c].strokeKey == block.strokeKey {
                rows[r][c].latex = latex
            }
        }
        rebuildOutputs()
        saveCache()
    }

    private func rebuildOutputs() {
        latexSource = LaTeXDocument.source(rows: rows, texts: textBoxes, images: images, pageWidth: pageWidth)
        let pdf = PDFBuilder.render(rows: rows, texts: textBoxes, images: images, pageWidth: pageWidth)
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
        let ink = drawing, notes = annotations, texts = textBoxes, pics = images
        let picsURL = Self.imagesURL
        let inkURL = Self.drawingURL, notesURL = Self.annotationsURL, textURL = Self.textURL
        let work = DispatchWorkItem {
            try? ink.dataRepresentation().write(to: inkURL, options: .atomic)
            try? notes.dataRepresentation().write(to: notesURL, options: .atomic)
            if let data = try? JSONEncoder().encode(texts) {
                try? data.write(to: textURL, options: .atomic)
            }
            if let data = try? JSONEncoder().encode(pics) {
                try? data.write(to: picsURL, options: .atomic)
            }
        }
        saveWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func saveCache() {
        if let data = try? JSONEncoder().encode(cache) {
            try? data.write(to: Self.cacheURL, options: .atomic)
        }
        if let data = try? JSONEncoder().encode(corrections) {
            try? data.write(to: Self.correctionsURL, options: .atomic)
        }
    }
}
