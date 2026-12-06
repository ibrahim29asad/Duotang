import UIKit

// MARK: - Text styles for text boxes

/// How one stretch of text in a text box looks. Sizes are in page points (20 = the normal size).
struct TextStyle: Codable, Equatable {
    var font = "system"
    var size: CGFloat = 20
    var bold = false
    var italic = false
    var underline = false
    var strike = false
    var color = 0           // pen colour index (0 = Ink: black on light paper, white on dark)

    static let sizes: [CGFloat] = [12, 14, 16, 18, 20, 24, 28, 32, 40, 48, 64]
}

/// `length` characters (UTF-16, as UIKit counts them) in one style.
struct TextRun: Codable, Equatable {
    var length: Int
    var style: TextStyle
}

enum TextAlign: Int, Codable, CaseIterable {
    case left, center, right

    var nsAlignment: NSTextAlignment {
        switch self {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        }
    }
    var symbol: String {
        switch self {
        case .left: return "text.alignleft"
        case .center: return "text.aligncenter"
        case .right: return "text.alignright"
        }
    }
}

/// The fonts on offer. "system", "serif", "rounded" and "mono" are the iPad's own designs;
/// the rest are font families that ship with iPadOS.
enum TextFonts {
    static let choices: [(key: String, name: String)] = [
        ("system", "San Francisco"),
        ("serif", "New York"),
        ("rounded", "Rounded"),
        ("mono", "Monospaced"),
        ("Helvetica Neue", "Helvetica Neue"),
        ("Avenir Next", "Avenir Next"),
        ("Gill Sans", "Gill Sans"),
        ("Georgia", "Georgia"),
        ("Times New Roman", "Times New Roman"),
        ("Palatino", "Palatino"),
        ("Baskerville", "Baskerville"),
        ("Courier New", "Courier New"),
        ("Noteworthy", "Noteworthy"),
        ("Marker Felt", "Marker Felt"),
        ("Chalkboard SE", "Chalkboard SE"),
    ]

    static func name(_ key: String) -> String {
        choices.first { $0.key == key }?.name ?? key
    }

    /// The font for a style, scaled (page zoom, or the smaller LaTeX-PDF text).
    static func font(_ s: TextStyle, scale: CGFloat = 1) -> UIFont {
        let size = max(1, s.size * scale)
        let base: UIFont
        switch s.font {
        case "system":
            base = .systemFont(ofSize: size)
        case "serif", "rounded", "mono":
            let design: UIFontDescriptor.SystemDesign = s.font == "serif" ? .serif : s.font == "rounded" ? .rounded : .monospaced
            let d = UIFont.systemFont(ofSize: size).fontDescriptor.withDesign(design)
            base = d.map { UIFont(descriptor: $0, size: size) } ?? .systemFont(ofSize: size)
        default:
            let d = UIFontDescriptor(fontAttributes: [.family: s.font])
            base = UIFont(descriptor: d, size: size)
        }
        var traits = base.fontDescriptor.symbolicTraits
        if s.bold { traits.insert(.traitBold) }
        if s.italic { traits.insert(.traitItalic) }
        if let d = base.fontDescriptor.withSymbolicTraits(traits) {
            return UIFont(descriptor: d, size: size)
        }
        if s.bold, let d = base.fontDescriptor.withSymbolicTraits([.traitBold]) {   // no bold-italic: bold
            return UIFont(descriptor: d, size: size)
        }
        return base
    }
}

/// Marks each stretch of on-screen text with the style it came from, so edits can be read back.
final class StyleTag: NSObject {
    let style: TextStyle
    init(_ style: TextStyle) { self.style = style }
    override func isEqual(_ object: Any?) -> Bool { (object as? StyleTag)?.style == style }
    override var hash: Int { style.font.hashValue ^ Int(style.size) }
}

extension NSAttributedString.Key {
    static let duotangStyle = NSAttributedString.Key("DuotangTextStyle")
}

// MARK: - Styled text (what the PDF and LaTeX are built from)

struct StyledText {
    var pieces: [(text: String, style: TextStyle)]
    var align: TextAlign = .left

    var plain: String { pieces.map(\.text).joined() }
    var isBlank: Bool { plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Leading and trailing spaces and blank lines removed.
    func trimmed() -> StyledText {
        var p = pieces.filter { !$0.text.isEmpty }
        while let first = p.first {
            let t = String(first.text.drop { $0.isWhitespace || $0.isNewline })
            if t.isEmpty { p.removeFirst() } else { p[0].text = t; break }
        }
        while let last = p.last {
            var t = last.text
            while let c = t.last, c.isWhitespace || c.isNewline { t.removeLast() }
            if t.isEmpty { p.removeLast() } else { p[p.count - 1].text = t; break }
        }
        return StyledText(pieces: p, align: align)
    }

    /// Several bits of text on one line, separated by spaces (text beside a row of math).
    static func joined(_ items: [StyledText]) -> StyledText {
        var pieces: [(text: String, style: TextStyle)] = []
        for (i, item) in items.enumerated() {
            if i > 0, let s = item.pieces.first?.style { pieces.append((" ", s)) }
            pieces += item.pieces
        }
        return StyledText(pieces: pieces, align: items.first?.align ?? .left)
    }

    /// For drawing. `scale` shrinks or grows every size; `dark` picks Ink's colour;
    /// `tagged` adds the style marks the on-page editor reads back.
    func attributed(scale: CGFloat = 1, dark: Bool, tagged: Bool = false,
                    align alignment: TextAlign? = nil) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.alignment = (alignment ?? align).nsAlignment
        let out = NSMutableAttributedString()
        for piece in pieces {
            var attrs: [NSAttributedString.Key: Any] = [
                .font: TextFonts.font(piece.style, scale: scale),
                .foregroundColor: PenBar.color(piece.style.color, dark: dark),
                .paragraphStyle: para,
            ]
            if piece.style.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if piece.style.strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if tagged { attrs[.duotangStyle] = StyleTag(piece.style) }
            out.append(NSAttributedString(string: piece.text, attributes: attrs))
        }
        return out
    }

    /// LaTeX for this text. `inMath` = inside \text{…} on a math line (no paragraph breaks).
    func latex(inMath: Bool = false) -> String {
        var out = ""
        for piece in pieces {
            let lines = piece.text.components(separatedBy: "\n")
            let parts = lines.map { line -> String in
                line.isEmpty ? "" : Self.wrap(LaTeXDocument.escape(line), in: piece.style)
            }
            out += parts.joined(separator: inMath ? " " : "\n\n")
        }
        guard !inMath else { return out }
        switch align {
        case .left: return out
        case .center: return "\\begin{center}\n" + out + "\n\\end{center}"
        case .right: return "\\begin{flushright}\n" + out + "\n\\end{flushright}"
        }
    }

    private static func wrap(_ text: String, in s: TextStyle) -> String {
        var t = text
        if s.font == "mono" || s.font == "Courier New" { t = "\\texttt{\(t)}" }   // others: the document's font
        if s.bold { t = "\\textbf{\(t)}" }
        if s.italic { t = "\\textit{\(t)}" }
        if s.underline { t = "\\underline{\(t)}" }
        if s.strike { t = "\\sout{\(t)}" }
        if s.color != 0, let hex = PenBar.hex(s.color) { t = "\\textcolor[HTML]{\(hex)}{\(t)}" }
        let r = s.size / 20
        let size: String? = r <= 0.65 ? "\\footnotesize" : r <= 0.85 ? "\\small" : r < 1.15 ? nil
            : r <= 1.3 ? "\\large" : r <= 1.6 ? "\\Large" : r <= 2.1 ? "\\LARGE" : "\\huge"
        if let size { t = "{\(size) \(t)}" }
        return t
    }
}

// MARK: - Text box ⇄ styled text

extension TextBox {
    /// The style of text with no saved styles (boxes from before styles existed).
    var baseStyle: TextStyle { TextStyle(color: colorIndex) }

    var styled: StyledText {
        let utf16 = Array(text.utf16)
        guard let runs, !runs.isEmpty, runs.map(\.length).reduce(0, +) == utf16.count else {
            return StyledText(pieces: [(text, runs?.first?.style ?? baseStyle)], align: align ?? .left)
        }
        var pieces: [(text: String, style: TextStyle)] = []
        var at = 0
        for run in runs where run.length > 0 {
            let piece = String(decoding: utf16[at..<(at + run.length)], as: UTF16.self)
            pieces.append((text: piece, style: run.style))
            at += run.length
        }
        return StyledText(pieces: pieces, align: align ?? .left)
    }

    /// Reads text and styles back from the on-page editor.
    /// `typing` is the style new text will get (kept for an empty box, so a size picked before
    /// typing isn't lost).
    mutating func update(from s: NSAttributedString, typing: TextStyle? = nil) {
        text = s.string
        var out: [TextRun] = []
        let fallback = typing ?? runs?.last?.style ?? baseStyle
        s.enumerateAttribute(.duotangStyle, in: NSRange(location: 0, length: s.length)) { value, range, _ in
            let style = (value as? StyleTag)?.style ?? fallback
            if let last = out.last, last.style == style {
                out[out.count - 1].length += range.length
            } else {
                out.append(TextRun(length: range.length, style: style))
            }
        }
        if out.isEmpty { out = [TextRun(length: 0, style: fallback)] }
        if s.length > 0, let para = s.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle {
            switch para.alignment {
            case .center: align = .center
            case .right: align = .right
            default: align = .left
            }
        }
        runs = out
        colorIndex = out[0].style.color
    }
}
