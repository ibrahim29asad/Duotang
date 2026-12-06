import SwiftUI
import PencilKit

/// Page size and shape, shared by the page-break lines and the handwriting PDF (US Letter).
enum PageMetrics {
    static let size = CGSize(width: 612, height: 792)

    /// Width of a new page in page points (about an iPad held upright).
    static let defaultWidth: CGFloat = 820

    /// Height of one page, for a page of this width.
    static func pageHeight(forWidth width: CGFloat) -> CGFloat {
        width * size.height / size.width
    }
}

/// Renders the page as you see it: ink, text boxes, then the annotation layer on top.
enum HandwritingPDF {
    static let textFont = UIFont.systemFont(ofSize: 20)

    static func paperColor(dark: Bool) -> UIColor {
        dark ? UIColor(white: 0.08, alpha: 1) : .white
    }

    @MainActor
    static func render(drawing: PKDrawing, annotations: PKDrawing, texts: [TextBox], images: [ImageBox] = [],
                       pageWidth: CGFloat, paperDark: Bool) -> Data {
        let width = max(pageWidth, 1)
        let pageH = PageMetrics.pageHeight(forWidth: width)
        let scale = PageMetrics.size.width / width

        // Text laid out exactly like the text boxes (8 pt top inset, 5 pt side padding).
        let textItems: [(NSAttributedString, CGRect)] = texts.compactMap { t in
            guard !t.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let s = NSAttributedString(string: t.text, attributes: [
                .font: textFont, .foregroundColor: PenBar.color(t.colorIndex, dark: paperDark),
            ])
            let h = s.boundingRect(with: CGSize(width: t.width - 10, height: .greatestFiniteMagnitude),
                                   options: .usesLineFragmentOrigin, context: nil).height
            return (s, CGRect(x: t.x + 5, y: t.y + 8, width: t.width - 10, height: ceil(h)))
        }

        var bottom: CGFloat = 0
        if !drawing.strokes.isEmpty { bottom = max(bottom, drawing.bounds.maxY) }
        if !annotations.strokes.isEmpty { bottom = max(bottom, annotations.bounds.maxY) }
        for (_, r) in textItems { bottom = max(bottom, r.maxY) }
        for img in images { bottom = max(bottom, img.fullRect.maxY) }

        let captionStyle = NSMutableParagraphStyle()
        captionStyle.alignment = .center
        let captionAttrs: [NSAttributedString.Key: Any] = [
            .font: ImageBox.captionFont, .foregroundColor: PenBar.color(0, dark: paperDark),
            .paragraphStyle: captionStyle,
        ]
        let pages = max(1, Int(ceil(bottom / pageH)))

        let light = UITraitCollection(userInterfaceStyle: .light)   // true colours, no dark-mode swap
        let pageRect = CGRect(origin: .zero, size: PageMetrics.size)

        return UIGraphicsPDFRenderer(bounds: pageRect).pdfData { ctx in
            for p in 0..<pages {
                ctx.beginPage()
                let cg = ctx.cgContext
                paperColor(dark: paperDark).setFill()
                cg.fill(pageRect)

                let rect = CGRect(x: 0, y: CGFloat(p) * pageH, width: width, height: pageH)
                var ink = UIImage(), notes = UIImage()
                light.performAsCurrent {
                    ink = drawing.image(from: rect, scale: 2)
                    notes = annotations.image(from: rect, scale: 2)
                }

                cg.saveGState()
                cg.scaleBy(x: scale, y: scale)
                cg.translateBy(x: 0, y: -rect.minY)
                for img in images where img.fullRect.intersects(rect) {   // images sit under the ink
                    ImageStore.load(img.file)?.draw(in: img.imageRect)
                    let caption = img.caption.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !caption.isEmpty {
                        NSAttributedString(string: caption, attributes: captionAttrs)
                            .draw(with: img.captionRect.insetBy(dx: 0, dy: 4), options: .usesLineFragmentOrigin, context: nil)
                    }
                }
                ink.draw(in: rect)
                for (s, r) in textItems where r.intersects(rect) {
                    s.draw(with: r, options: .usesLineFragmentOrigin, context: nil)
                }
                notes.draw(in: rect)
                cg.restoreGState()
            }
        }
    }
}

/// Opens the iPad share sheet (Save to Files, AirDrop, Messages, Mail …) for a file.
enum ShareSheet {
    @MainActor
    static func present(_ url: URL) { present([url]) }

    @MainActor
    static func present(_ urls: [URL]) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
              let root = scene.keyWindow?.rootViewController ?? scene.windows.first?.rootViewController
        else { return }

        var top = root
        while let shown = top.presentedViewController { top = shown }

        let sheet = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        if let pop = sheet.popoverPresentationController {   // iPad shows it as a popover by the top-right buttons
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.maxX - 120, y: top.view.safeAreaInsets.top + 4, width: 1, height: 1)
            pop.permittedArrowDirections = .up
        }
        top.present(sheet, animated: true)
    }

    /// Writes data to a temporary file with a friendly name and shares it.
    @MainActor
    static func share(_ data: Data, named name: String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            present(url)
        } catch {
            print("Share failed:", error)
        }
    }
}
