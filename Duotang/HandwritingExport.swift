import SwiftUI
import PencilKit
import PDFKit

/// Page size and shape (US Letter). Every page of a note, written or attachment, is this shape.
enum PageMetrics {
    static let size = CGSize(width: 612, height: 792)

    /// Width of a new page in page points (about an iPad held upright).
    static let defaultWidth: CGFloat = 820

    /// Height of one page, for a page of this width.
    static func pageHeight(forWidth width: CGFloat) -> CGFloat {
        width * size.height / size.width
    }
}

/// One page of a note: your own written page, or a page from an uploaded PDF.
struct NotePage: Codable, Identifiable, Equatable {
    var id = UUID()
    var attachmentFile: String?      // nil = a written page (the only kind the LaTeX reads)
    var attachmentPage: Int = 0      // 0-based page in that PDF

    var isWritten: Bool { attachmentFile == nil }

    static func written() -> NotePage { NotePage() }
    static func attachment(_ file: String, page: Int) -> NotePage {
        NotePage(attachmentFile: file, attachmentPage: page)
    }
}

/// Uploaded PDFs, copied into each note's "attachments" folder.
enum AttachmentStore {
    private static var documents: [String: CGPDFDocument] = [:]

    static func document(at url: URL) -> CGPDFDocument? {
        if let hit = documents[url.path] { return hit }
        guard let doc = CGPDFDocument(url as CFURL) else { return nil }
        documents[url.path] = doc
        return doc
    }

    static func page(_ p: NotePage, folder: URL) -> CGPDFPage? {
        guard let file = p.attachmentFile else { return nil }
        return document(at: folder.appendingPathComponent(file))?.page(at: p.attachmentPage + 1)
    }

    /// Copies a PDF into the folder. Returns its new file name and how many pages it has.
    static func importPDF(from url: URL, into folder: URL) -> (file: String, pages: Int)? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = url.deletingPathExtension().lastPathComponent
            .components(separatedBy: CharacterSet.alphanumerics.union(.init(charactersIn: " -_")).inverted).joined()
        let name = (base.isEmpty ? "Attachment" : base) + "-" + UUID().uuidString.prefix(6) + ".pdf"
        let dest = folder.appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: url, to: dest)
        } catch {
            return nil
        }
        guard let doc = document(at: dest), doc.numberOfPages > 0 else { return nil }
        return (name, doc.numberOfPages)
    }

    /// Draws a PDF page centred inside `rect` (UIKit coordinates), on white.
    static func draw(_ page: CGPDFPage, in rect: CGRect, cg: CGContext) {
        let box = page.getBoxRect(.mediaBox)
        let turned = page.rotationAngle % 180 != 0
        let w = turned ? box.height : box.width
        let h = turned ? box.width : box.height
        guard w > 0, h > 0 else { return }
        let s = min(rect.width / w, rect.height / h)
        let dw = w * s, dh = h * s
        cg.saveGState()
        cg.translateBy(x: rect.minX + (rect.width - dw) / 2, y: rect.minY + (rect.height - dh) / 2 + dh)
        cg.scaleBy(x: s, y: -s)
        cg.concatenate(page.getDrawingTransform(.mediaBox, rect: CGRect(x: 0, y: 0, width: w, height: h),
                                                rotate: 0, preserveAspectRatio: true))
        cg.setFillColor(UIColor.white.cgColor)
        cg.fill(box)
        cg.drawPDFPage(page)
        cg.restoreGState()
    }
}

/// Everything needed to draw a note's pages, copied out of the store.
struct PageContent {
    var drawing: PKDrawing
    var annotations: PKDrawing
    var texts: [TextBox]
    var images: [ImageBox]
    var pages: [NotePage]
    var pageWidth: CGFloat
    var paperDark: Bool
    var attachmentFolder: URL

    @MainActor
    init(store: DrawingStore, paperDark: Bool) {
        drawing = store.drawing
        annotations = store.annotations
        texts = store.textBoxes
        images = store.images
        pages = store.pages
        pageWidth = store.pageWidth
        self.paperDark = paperDark
        attachmentFolder = store.attachmentsFolder
    }

    var pageHeight: CGFloat { PageMetrics.pageHeight(forWidth: pageWidth) }

    func slotRect(_ k: Int) -> CGRect {
        CGRect(x: 0, y: CGFloat(k) * pageHeight, width: pageWidth, height: pageHeight)
    }

    /// Has anything been written, typed or placed on this page?
    func hasContent(slot k: Int) -> Bool {
        let r = slotRect(k)
        func inside(_ y: CGFloat) -> Bool { y >= r.minY && y < r.maxY }
        return drawing.strokes.contains { inside($0.renderBounds.midY) }
            || annotations.strokes.contains { inside($0.renderBounds.midY) }
            || texts.contains { inside($0.y + 10) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            || images.contains { inside($0.imageRect.midY) }
    }

    /// All pages, minus empty written pages at the very end.
    var usefulSlots: [Int] {
        var last = pages.count - 1
        while last > 0 && pages[last].isWritten && !hasContent(slot: last) { last -= 1 }
        return Array(0...max(last, 0))
    }
}

/// Draws note pages exactly as they look on screen: paper, attachment page, images, ink,
/// text boxes, then the annotation layer on top.
enum HandwritingPDF {
    static let textFont = UIFont.systemFont(ofSize: 20)

    static func paperColor(dark: Bool) -> UIColor {
        dark ? UIColor(white: 0.08, alpha: 1) : .white
    }

    /// Draws page `k` into `cg`, in page points with the page's top-left at (0, 0).
    @MainActor
    static func draw(slot k: Int, of c: PageContent, in cg: CGContext, inkScale: CGFloat = 2) {
        let rect = c.slotRect(k)
        cg.saveGState()
        cg.translateBy(x: 0, y: -rect.minY)

        paperColor(dark: c.paperDark).setFill()
        cg.fill(rect)

        if k < c.pages.count, let pdfPage = AttachmentStore.page(c.pages[k], folder: c.attachmentFolder) {
            AttachmentStore.draw(pdfPage, in: rect, cg: cg)
        }

        let captionStyle = NSMutableParagraphStyle()
        captionStyle.alignment = .center
        let captionAttrs: [NSAttributedString.Key: Any] = [
            .font: ImageBox.captionFont, .foregroundColor: PenBar.color(0, dark: c.paperDark),
            .paragraphStyle: captionStyle,
        ]
        for img in c.images where img.fullRect.intersects(rect) {      // images sit under the ink
            ImageStore.load(img.file)?.draw(in: img.imageRect)
            let caption = img.caption.trimmingCharacters(in: .whitespacesAndNewlines)
            if !caption.isEmpty {
                NSAttributedString(string: caption, attributes: captionAttrs)
                    .draw(with: img.captionRect.insetBy(dx: 0, dy: 4), options: .usesLineFragmentOrigin, context: nil)
            }
        }

        var ink = UIImage(), notes = UIImage()
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {   // true colours, no dark-mode swap
            ink = c.drawing.image(from: rect, scale: inkScale)
            notes = c.annotations.image(from: rect, scale: inkScale)
        }
        ink.draw(in: rect)

        for t in c.texts {
            let text = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let s = NSAttributedString(string: t.text, attributes: [
                .font: textFont, .foregroundColor: PenBar.color(t.colorIndex, dark: c.paperDark),
            ])
            let h = s.boundingRect(with: CGSize(width: t.width - 10, height: .greatestFiniteMagnitude),
                                   options: .usesLineFragmentOrigin, context: nil).height
            let r = CGRect(x: t.x + 5, y: t.y + 8, width: t.width - 10, height: ceil(h))
            if r.intersects(rect) { s.draw(with: r, options: .usesLineFragmentOrigin, context: nil) }
        }

        notes.draw(in: rect)
        cg.restoreGState()
    }

    /// The pages as a PDF (Letter size). `slots` nil = every page except empty ones at the end.
    @MainActor
    static func render(_ c: PageContent, slots: [Int]? = nil) -> Data {
        let chosen = slots ?? c.usefulSlots
        let pageRect = CGRect(origin: .zero, size: PageMetrics.size)
        let scale = PageMetrics.size.width / max(c.pageWidth, 1)
        return UIGraphicsPDFRenderer(bounds: pageRect).pdfData { ctx in
            for k in chosen where k < max(c.pages.count, 1) {
                ctx.beginPage()
                let cg = ctx.cgContext
                cg.saveGState()
                cg.scaleBy(x: scale, y: scale)
                draw(slot: k, of: c, in: cg)
                cg.restoreGState()
            }
        }
    }

    /// A small picture of one page (side bar and library previews).
    @MainActor
    static func thumbnail(_ c: PageContent, slot k: Int, width: CGFloat) -> UIImage {
        let size = CGSize(width: width, height: width * PageMetrics.size.height / PageMetrics.size.width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let s = width / max(c.pageWidth, 1)
            cg.scaleBy(x: s, y: s)
            draw(slot: k, of: c, in: cg, inkScale: max(0.5, 2 * s))
        }
    }
}

/// Opens the iPad share sheet (Save to Files, AirDrop, Messages, Mail …) for files.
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
