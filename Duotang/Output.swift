import UIKit
import SwiftUI
import PDFKit
import SwiftMath   // Swift Package: https://github.com/mgriebling/SwiftMath

// MARK: - LaTeX source

/// One line of the output document, in page order.
enum DocLine {
    /// A row of handwritten math (centred), with any typed text placed beside it.
    case math([MathBlock], left: StyledText?, right: StyledText?)
    /// A typed paragraph on its own line (with its fonts and styles).
    case text(StyledText)
    /// An image (centred) with its caption.
    case figure(ImageBox)

    /// Lays the page out top to bottom (the annotation layer is never included):
    /// - text beside a row of math, not touching its strokes → on that line, on the side it's on
    /// - text that overlaps strokes → its own line, under the lowest row of math it touches
    /// - any other text → its own paragraph, in page order
    /// Images are never placed beside math: under the lowest row they overlap, or on their own.
    static func merge(rows: [[MathBlock]], texts: [TextBox], images: [ImageBox] = []) -> [DocLine] {
        struct Row { var blocks: [MathBlock]; var rect: CGRect; var left: [(CGFloat, StyledText)] = []; var right: [(CGFloat, StyledText)] = []; var under: [(CGFloat, DocLine)] = [] }
        var mathRows: [Row] = rows.map { row in
            Row(blocks: row, rect: row.map(\.bounds).reduce(CGRect.null) { $0.union($1) })
        }
        var paragraphs: [(y: CGFloat, line: DocLine)] = []

        func lowestTouched(_ rect: CGRect) -> Int? {
            let touched = mathRows.indices.filter { r in mathRows[r].blocks.contains { $0.bounds.intersects(rect) } }
            return touched.max { mathRows[$0].rect.maxY < mathRows[$1].rect.maxY }
        }

        for img in images {
            if let lowest = lowestTouched(img.fullRect) {
                mathRows[lowest].under.append((img.y, .figure(img)))
            } else {
                paragraphs.append((img.y, .figure(img)))
            }
        }

        for t in texts {
            let text = t.styled.trimmed()
            guard !text.isBlank else { continue }
            let rect = textRect(t)

            // 1. Overlapping strokes → under the lowest row it touches.
            if let lowest = lowestTouched(rect) {
                mathRows[lowest].under.append((rect.minY, .text(text)))
                continue
            }

            // 2. Beside a row (shares most of its height with the row) → on that line.
            let beside = mathRows.indices.filter { r in
                let row = mathRows[r].rect
                let overlap = min(row.maxY, rect.maxY) - max(row.minY, rect.minY)
                return overlap > 0.5 * min(row.height, rect.height)
            }
            if let r = beside.min(by: { abs(mathRows[$0].rect.midY - rect.midY) < abs(mathRows[$1].rect.midY - rect.midY) }) {
                if rect.midX < mathRows[r].rect.midX {
                    mathRows[r].left.append((rect.minX, text))
                } else {
                    mathRows[r].right.append((rect.minX, text))
                }
                continue
            }

            // 3. Anywhere else → its own paragraph.
            paragraphs.append((rect.minY, .text(text)))
        }

        func joined(_ items: [(CGFloat, StyledText)]) -> StyledText? {
            items.isEmpty ? nil : StyledText.joined(items.sorted { $0.0 < $1.0 }.map { $0.1 })
        }

        var items: [(y: CGFloat, order: Int, lines: [DocLine])] = []
        for row in mathRows {
            var lines: [DocLine] = [.math(row.blocks, left: joined(row.left), right: joined(row.right))]
            lines += row.under.sorted { $0.0 < $1.0 }.map { $0.1 }
            items.append((row.rect.minY, 0, lines))
        }
        for p in paragraphs { items.append((p.y, 1, [p.line])) }
        return items.sorted { ($0.y, $0.order) < ($1.y, $1.order) }.flatMap { $0.lines }
    }

    /// Where a text box sits on the page (same measurements as the on-page box).
    static func textRect(_ t: TextBox) -> CGRect {
        let s = t.styled.attributed(dark: false)
        let h = s.boundingRect(with: CGSize(width: max(t.width - 10, 10), height: .greatestFiniteMagnitude),
                               options: .usesLineFragmentOrigin, context: nil).height
        return CGRect(x: t.x, y: t.y, width: t.width, height: max(ceil(h) + 16, 44))
    }
}

enum LaTeXDocument {
    /// One display equation per handwritten row (side-by-side expressions separated by \qquad),
    /// typed text as normal paragraphs. Compiles with pdflatex / Overleaf.
    static func source(rows: [[MathBlock]], texts: [TextBox], images: [ImageBox] = [],
                       pageWidth: CGFloat = PageMetrics.defaultWidth) -> String {
        wrap(body(rows: rows, texts: texts, images: images, pageWidth: pageWidth))
    }

    /// Several sections in one document, each starting on a new page.
    /// `blankBefore[i]` adds that many empty pages before section i (from the export screen).
    static func document(sections: [LatexSection], pageWidth: CGFloat, blankBefore: [Int: Int] = [:],
                         blankAfter: Int = 0) -> String {
        var parts: [String] = []
        for (i, section) in sections.enumerated() {
            let blanks = String(repeating: "\\null\\clearpage\n", count: blankBefore[i] ?? 0)
            parts.append(blanks + "% " + section.title + "\n"
                         + body(rows: section.rows, texts: section.texts, images: section.images, pageWidth: pageWidth))
        }
        var all = parts.joined(separator: "\n\n\\clearpage\n\n")
        if blankAfter > 0 { all += "\n\n\\clearpage\n" + String(repeating: "\\null\\clearpage\n", count: blankAfter) }
        return wrap(all)
    }

    private static func wrap(_ body: String) -> String {
        """
        \\documentclass{article}
        \\usepackage{amsmath,amssymb,graphicx,xcolor}
        \\usepackage[normalem]{ulem}
        \\begin{document}

        \(body)

        \\end{document}

        """
    }

    /// The LaTeX for one section's lines (no preamble).
    static func body(rows: [[MathBlock]], texts: [TextBox], images: [ImageBox],
                     pageWidth: CGFloat) -> String {
        DocLine.merge(rows: rows, texts: texts, images: images).map { line -> String in
            switch line {
            case .math(let row, let left, let right):
                var parts: [String] = []
                if let left { parts.append("\\text{" + left.latex(inMath: true) + "}") }
                parts += row.map(\.latex)
                if let right { parts.append("\\text{" + right.latex(inMath: true) + "}") }
                return "\\[\n  " + parts.joined(separator: " \\qquad ") + "\n\\]"
            case .text(let text):
                return text.latex()
            case .figure(let img):
                let fraction = min(1, max(0.1, img.width / max(pageWidth, 1)))
                var lines = ["\\begin{figure}[h!]",
                             "  \\centering",
                             "  \\includegraphics[width=" + String(format: "%.2f", fraction) + "\\linewidth]{" + img.file + "}"]
                let caption = img.caption.trimmingCharacters(in: .whitespacesAndNewlines)
                if !caption.isEmpty { lines.append("  \\caption{" + escape(caption) + "}") }
                lines.append("\\end{figure}")
                return lines.joined(separator: "\n")
            }
        }.joined(separator: "\n\n")
    }

    /// Makes typed text safe inside LaTeX.
    static func escape(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "\\": out += "\\textbackslash{}"
            case "{", "}", "$", "&", "#", "_", "%": out += "\\" + String(ch)
            case "^": out += "\\textasciicircum{}"
            case "~": out += "\\textasciitilde{}"
            default: out.append(ch)
            }
        }
        return out
    }
}

// MARK: - PDF (rendered on the iPad, no TeX installation needed)

enum PDFBuilder {
    /// Each section on its own pages, one after another.
    static func render(sections: [LatexSection], pageWidth: CGFloat) -> Data {
        let out = PDFDocument()
        for s in sections {
            append(render(rows: s.rows, texts: s.texts, images: s.images, pageWidth: pageWidth), to: out)
        }
        return out.dataRepresentation() ?? Data()
    }

    /// One empty Letter page.
    static func blankPage() -> Data {
        UIGraphicsPDFRenderer(bounds: page).pdfData { ctx in ctx.beginPage() }
    }

    /// Adds every page of a PDF to the end of another.
    static func append(_ data: Data, to out: PDFDocument) {
        guard let doc = PDFDocument(data: data) else { return }
        for i in 0..<doc.pageCount {
            if let p = doc.page(at: i)?.copy() as? PDFPage { out.insert(p, at: out.pageCount) }
        }
    }

    static let page = CGRect(x: 0, y: 0, width: 612, height: 792)   // US Letter
    static let margin: CGFloat = 54
    static let fontSize: CGFloat = 20
    /// Typed text: normal (20 pt on the page) comes out at 13 pt, other sizes in proportion.
    static let textScale: CGFloat = 13.0 / 20.0

    static func render(rows: [[MathBlock]], texts: [TextBox], images: [ImageBox] = [],
                       pageWidth: CGFloat = PageMetrics.defaultWidth) -> Data {
        UIGraphicsPDFRenderer(bounds: page).pdfData { ctx in
            ctx.beginPage()
            let maxX = page.width - margin
            var y = margin
            var figureNumber = 0

            for line in DocLine.merge(rows: rows, texts: texts, images: images) {
                switch line {
                case .figure(let img):
                    // Centred, same share of the width as on your page; caption underneath.
                    guard let picture = ImageStore.load(img.file) else { continue }
                    let available = maxX - margin
                    let w = available * min(1, max(0.1, img.width / max(pageWidth, 1)))
                    var h = w * img.height / max(img.width, 1)
                    if h > page.height - 2 * margin { h = page.height - 2 * margin }   // very tall: fit a page
                    let drawW = h * img.width / max(img.height, 1)

                    let caption = img.caption.trimmingCharacters(in: .whitespacesAndNewlines)
                    var captionText: NSAttributedString?
                    var captionH: CGFloat = 0
                    if !caption.isEmpty {
                        figureNumber += 1
                        let style = NSMutableParagraphStyle()
                        style.alignment = .center
                        captionText = NSAttributedString(string: "Figure \(figureNumber): \(caption)", attributes: [
                            .font: UIFont.italicSystemFont(ofSize: 11), .foregroundColor: UIColor.darkGray,
                            .paragraphStyle: style,
                        ])
                        captionH = captionText!.boundingRect(with: CGSize(width: available, height: .greatestFiniteMagnitude),
                                                             options: .usesLineFragmentOrigin, context: nil).integral.height + 6
                    }

                    if y + h + captionH > page.height - margin { ctx.beginPage(); y = margin }
                    picture.draw(in: CGRect(x: margin + (available - drawW) / 2, y: y, width: drawW, height: h))
                    y += h
                    if let captionText {
                        captionText.draw(with: CGRect(x: margin, y: y + 6, width: available, height: captionH),
                                         options: .usesLineFragmentOrigin, context: nil)
                        y += captionH
                    }
                    y += 22

                case .text(let text):
                    let s = text.attributed(scale: textScale, dark: false)
                    let r = s.boundingRect(with: CGSize(width: page.width - 2 * margin, height: .greatestFiniteMagnitude),
                                           options: .usesLineFragmentOrigin, context: nil).integral
                    if y + r.height > page.height - margin { ctx.beginPage(); y = margin }
                    s.draw(with: CGRect(x: margin, y: y, width: page.width - 2 * margin, height: r.height),
                           options: .usesLineFragmentOrigin, context: nil)
                    y += r.height + 16

                case .math(let row, let left, let right):
                    // Everything on this line: [text] math … math [text], centred as a group.
                    var items: [(size: CGSize, draw: () -> Void)] = []
                    if let left { items.append(textItem(left, maxWidth: (maxX - margin) * 0.4)) }
                    items += row.map { drawable(for: $0.latex) }
                    if let right { items.append(textItem(right, maxWidth: (maxX - margin) * 0.4)) }

                    let gap: CGFloat = 24
                    let total = items.map { $0.size.width }.reduce(0, +) + gap * CGFloat(max(items.count - 1, 0))
                    let available = maxX - margin
                    var x = total <= available ? margin + (available - total) / 2 : margin
                    var lineHeight = items.map { $0.size.height }.max() ?? 0

                    if y + lineHeight > page.height - margin { ctx.beginPage(); y = margin }

                    for item in items {
                        // Too wide for one line: wrap (left-aligned) like before.
                        if x > margin && x + item.size.width > maxX {
                            y += lineHeight + 12; x = margin; lineHeight = item.size.height
                            if y + item.size.height > page.height - margin { ctx.beginPage(); y = margin }
                        }
                        let cg = ctx.cgContext
                        cg.saveGState()
                        cg.translateBy(x: x, y: y + (lineHeight - item.size.height) / 2)   // centre vertically
                        item.draw()
                        cg.restoreGState()
                        x += item.size.width + gap
                    }
                    y += lineHeight + 22
                }
            }
        }
    }

    /// Plain text that sits on a math line.
    private static func textItem(_ text: StyledText, maxWidth: CGFloat) -> (size: CGSize, draw: () -> Void) {
        let s = text.attributed(scale: textScale, dark: false, align: .left)
        let size = s.boundingRect(with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
                                  options: .usesLineFragmentOrigin, context: nil).integral.size
        return (size, { s.draw(with: CGRect(origin: .zero, size: size), options: .usesLineFragmentOrigin, context: nil) })
    }

    /// The PDF always gets built: LaTeX the renderer can't parse is shown as red source text
    /// instead of failing.
    private static func drawable(for latex: String) -> (size: CGSize, draw: () -> Void) {
        let label = MTMathUILabel()
        label.latex = latex
        label.fontSize = fontSize
        label.labelMode = .display
        label.textAlignment = .left
        label.textColor = .black

        if label.error == nil {
            let size = label.sizeThatFits(CGSize(width: page.width - 2 * margin,
                                                 height: .greatestFiniteMagnitude))
            label.frame = CGRect(origin: .zero, size: size)
            label.setNeedsLayout()
            label.layoutIfNeeded()
            return (size, {
                // SwiftMath draws upside down outside its own view, so flip it back.
                guard let cg = UIGraphicsGetCurrentContext() else { return }
                cg.saveGState()
                cg.translateBy(x: 0, y: size.height)
                cg.scaleBy(x: 1, y: -1)
                // Text drawn earlier on the page (typed text) leaves a flipped text matrix behind,
                // which turned every glyph upside down. Always start the math from a clean one.
                cg.textMatrix = .identity
                label.draw(label.bounds)
                cg.restoreGState()
            })
        }

        let text = NSAttributedString(string: latex, attributes: [
            .font: UIFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            .foregroundColor: UIColor.systemRed,
        ])
        let size = text.boundingRect(with: CGSize(width: page.width - 2 * margin, height: .greatestFiniteMagnitude),
                                     options: .usesLineFragmentOrigin, context: nil).integral.size
        return (size, { text.draw(with: CGRect(origin: .zero, size: size),
                                  options: .usesLineFragmentOrigin, context: nil) })
    }
}

struct PDFPreview: UIViewRepresentable {
    let data: Data

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.backgroundColor = .secondarySystemBackground
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        guard context.coordinator.shown != data else { return }
        context.coordinator.shown = data
        view.document = PDFDocument(data: data)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var shown: Data? }
}

// MARK: - LaTeX screen

struct LaTeXView: View {
    @ObservedObject var store: DrawingStore

    var body: some View {
        if !store.hasContent {
            ContentUnavailableView("Nothing to show yet",
                                   systemImage: "function",
                                   description: Text("Write something in Handwriting mode."))
        } else {
            List {
                // One group per LaTeX section (each run of your written pages).
                ForEach(store.sections.filter { !$0.rows.isEmpty }) { section in
                    Section(section.title + " — edit to fix a misread") {
                        ForEach(section.rows.flatMap { $0 }) { block in
                            BlockRow(block: block) { store.setLatex($0, for: block) }
                        }
                    }
                }
                DocumentSection(store: store)
            }
        }
    }
}

/// The whole .tex, editable. Your edit is what "Export .tex" shares. The expression rows above
/// still work (they fix what the model read and stick to the strokes).
private struct DocumentSection: View {
    @ObservedObject var store: DrawingStore
    @State private var text = ""
    @FocusState private var editing: Bool

    var body: some View {
        Section {
            if store.documentOutdated {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Your handwriting changed since you edited this.", systemImage: "exclamationmark.triangle")
                        .font(.subheadline.weight(.semibold))
                    Text("Keep your edited version, or replace it with a fresh one from the handwriting (your edits here are lost).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Keep my edits") { store.keepDocumentEdit() }
                            .buttonStyle(.bordered)
                        Button("Use new version", role: .destructive) { store.resetDocument() }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(.vertical, 4)
            }

            TextEditor(text: $text)
                .font(.system(.footnote, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .scrollDisabled(true)
                .frame(minHeight: 240)
                .focused($editing)
        } header: {
            HStack {
                Text(store.documentEdit == nil ? "Document" : "Document · edited")
                Spacer()
                if editing {
                    Button("Done") { editing = false }
                        .textCase(nil)
                } else if store.documentEdit != nil {
                    Button("Revert to generated", role: .destructive) { store.resetDocument() }
                        .textCase(nil)
                }
            }
        } footer: {
            Text("Edits here go into Export .tex. The PDF tab is drawn from the handwriting, so it doesn't show them.")
        }
        .onAppear { text = store.latexSource }
        .onChange(of: store.latexSource) { _, new in if !editing { text = new } }
        .onChange(of: editing) { _, now in if !now { save() } }
        .onDisappear(perform: save)
    }

    private func save() {
        if text != store.latexSource { store.setDocument(text) }
    }
}

private struct BlockRow: View {
    let block: MathBlock
    let commit: (String) -> Void
    @State private var text = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MathLabel(latex: editing ? text : block.latex)   // preview updates as you type
            TextField("LaTeX", text: $text)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($editing)
                .onSubmit(save)
        }
        .padding(.vertical, 4)
        .onAppear { text = block.latex }
        .onChange(of: block.latex) { _, new in if !editing { text = new } }
        .onChange(of: editing) { _, now in if !now { save() } }   // tapping away saves too
        .onDisappear(perform: save)                               // so does switching tabs
    }

    private func save() {
        if text != block.latex { commit(text) }
    }
}

private struct MathLabel: UIViewRepresentable {
    let latex: String

    func makeUIView(context: Context) -> MTMathUILabel {
        let label = MTMathUILabel()
        label.fontSize = 22
        label.labelMode = .display
        label.textAlignment = .left
        label.textColor = .label
        label.setContentHuggingPriority(.required, for: .vertical)
        return label
    }

    func updateUIView(_ label: MTMathUILabel, context: Context) {
        label.latex = latex
    }
}
