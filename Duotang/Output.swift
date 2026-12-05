import UIKit
import SwiftUI
import PDFKit
import SwiftMath   // Swift Package: https://github.com/mgriebling/SwiftMath

// MARK: - LaTeX source

/// One line of the output document, in page order.
enum DocLine {
    case math([MathBlock])
    case text(String)

    /// Math rows and typed text merged top-to-bottom by where they sit on the page.
    /// The annotation layer is never included.
    static func merge(rows: [[MathBlock]], texts: [TextBox]) -> [DocLine] {
        var items: [(y: CGFloat, line: DocLine)] = rows.map { row in
            (row.map(\.bounds.minY).min() ?? 0, .math(row))
        }
        for t in texts {
            let text = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { items.append((t.y, .text(text))) }
        }
        return items.sorted { $0.y < $1.y }.map(\.line)
    }
}

enum LaTeXDocument {
    /// One display equation per handwritten row (side-by-side expressions separated by \qquad),
    /// typed text as normal paragraphs. Compiles with pdflatex / Overleaf.
    static func source(rows: [[MathBlock]], texts: [TextBox]) -> String {
        let body = DocLine.merge(rows: rows, texts: texts).map { line -> String in
            switch line {
            case .math(let row):
                return "\\[\n  " + row.map(\.latex).joined(separator: " \\qquad ") + "\n\\]"
            case .text(let text):
                return escape(text).replacingOccurrences(of: "\n", with: "\n\n")
            }
        }.joined(separator: "\n\n")

        return """
        \\documentclass{article}
        \\usepackage{amsmath,amssymb}
        \\begin{document}

        \(body)

        \\end{document}

        """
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
    static let page = CGRect(x: 0, y: 0, width: 612, height: 792)   // US Letter
    static let margin: CGFloat = 54
    static let fontSize: CGFloat = 20

    static func render(rows: [[MathBlock]], texts: [TextBox]) -> Data {
        UIGraphicsPDFRenderer(bounds: page).pdfData { ctx in
            ctx.beginPage()
            let maxX = page.width - margin
            var y = margin

            for line in DocLine.merge(rows: rows, texts: texts) {
                switch line {
                case .text(let text):
                    let s = NSAttributedString(string: text, attributes: [
                        .font: UIFont.systemFont(ofSize: 13), .foregroundColor: UIColor.black,
                    ])
                    let r = s.boundingRect(with: CGSize(width: page.width - 2 * margin, height: .greatestFiniteMagnitude),
                                           options: .usesLineFragmentOrigin, context: nil).integral
                    if y + r.height > page.height - margin { ctx.beginPage(); y = margin }
                    s.draw(with: CGRect(x: margin, y: y, width: page.width - 2 * margin, height: r.height),
                           options: .usesLineFragmentOrigin, context: nil)
                    y += r.height + 16

                case .math(let row):
                    var x = margin
                    var lineHeight: CGFloat = 0
                    for block in row {
                        let item = drawable(for: block.latex)

                        // Wrap if the row is wider than the page.
                        if x > margin && x + item.size.width > maxX {
                            y += lineHeight + 12; x = margin; lineHeight = 0
                        }
                        if y + item.size.height > page.height - margin {
                            ctx.beginPage(); y = margin
                        }

                        let cg = ctx.cgContext
                        cg.saveGState()
                        cg.translateBy(x: x, y: y)
                        item.draw()
                        cg.restoreGState()

                        x += item.size.width + 28
                        lineHeight = max(lineHeight, item.size.height)
                    }
                    y += lineHeight + 22
                }
            }
        }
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
        if store.rows.isEmpty && !store.hasText {
            ContentUnavailableView("Nothing to show yet",
                                   systemImage: "function",
                                   description: Text("Write something in Handwriting mode."))
        } else {
            List {
                if !store.rows.isEmpty {
                    Section("Expressions — edit to fix a misread") {
                        ForEach(store.rows.flatMap { $0 }) { block in
                            BlockRow(block: block) { store.setLatex($0, for: block) }
                        }
                    }
                }
                Section("Document") {
                    Text(store.latexSource)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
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
