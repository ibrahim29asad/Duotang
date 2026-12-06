import SwiftUI
import PencilKit

// MARK: - Tools

enum InkTool: String {
    case pen, penEraser, annotate, annotateEraser, text, lasso, hand

    /// What a Pencil double-tap switches to.
    var partner: InkTool {
        switch self {
        case .pen: return .penEraser
        case .penEraser: return .pen
        case .annotate: return .annotateEraser
        case .annotateEraser: return .annotate
        case .text, .lasso, .hand: return .pen
        }
    }

    var isPen: Bool { self == .pen || self == .penEraser }
    var isAnnotate: Bool { self == .annotate || self == .annotateEraser }
}

struct CanvasConfig: Equatable {
    var tool: InkTool
    var selecting: Bool          // box select or lasso is active
    var lasso: Bool              // freehand shape instead of a box
    var penColorIndex: Int
    var annotColorIndex: Int
    var penEraserWhole: Bool
    var annotEraserWhole: Bool
    var paperDark: Bool
}

// MARK: - The page

/// A fixed-width page that zooms to fit the screen (rotate and it scales, like Notability).
/// Holds the main ink (read by the model), the annotation layer on top (blue/red, ignored by
/// the model), text boxes, page-break lines and box/lasso selection.
///
/// Coordinates: drawings, text boxes and selection are in *page* points. On screen everything is
/// multiplied by `zoomScale`.
final class NotebookCanvas: PKCanvasView {

    var onDrawingEdited: ((PKDrawing) -> Void)?
    var onAnnotationsEdited: ((PKDrawing) -> Void)?
    var onTextCreated: ((TextBox) -> Void)?
    var onTextChanged: ((UUID, NSAttributedString, TextStyle) -> Void)?
    var onTextStyle: ((TextStyle, TextAlign) -> Void)?
    var onTextMoved: ((UUID, CGPoint) -> Void)?
    var onTextResized: ((UUID, CGFloat) -> Void)?
    var onImageChanged: ((ImageBox) -> Void)?
    var onImageDeleted: ((UUID) -> Void)?
    var onImageAdded: ((ImageBox) -> Void)?
    var onTextDeleted: ((UUID) -> Void)?
    var onTextFocus: ((UUID?) -> Void)?
    var onVisiblePage: ((Int) -> Void)?

    /// The note's pages (written or attachment) and where attachment PDFs are kept.
    var pages: [NotePage] = [.written()] {
        didSet { if oldValue != pages { attachmentKeys = [:]; setNeedsLayout() } }
    }
    var attachmentFolder: URL?
    private var attachmentViews: [Int: UIImageView] = [:]
    private var attachmentKeys: [Int: String] = [:]
    private var lastVisiblePage = -1

    /// How far you can zoom in past "page fits the screen width".
    static let maxZoom: CGFloat = 3
    private var baseZoom: CGFloat = 0       // zoom at which the page exactly fills the width
    private var relativeZoom: CGFloat = 1   // your pinch zoom on top of that (1 … maxZoom)

    /// Width of the page in page points. The page zooms so this fills the screen width.
    var pageWidth: CGFloat = PageMetrics.defaultWidth {
        didSet { if oldValue != pageWidth { setNeedsLayout() } }
    }

    /// Annotation layer: its own canvas, always above the ink.
    let annotationCanvas = PKCanvasView()

    private var config: CanvasConfig?
    private var textViews: [UUID: TextBoxView] = [:]
    private var knownText: [UUID: TextBox] = [:]   // latest text box data, for copy
    private var imageViews: [UUID: ImageBoxView] = [:]
    private var pendingFocus: UUID?

    private let pageLayer: CAShapeLayer = {
        let l = CAShapeLayer()
        l.lineWidth = 1.5
        l.lineDashPattern = [10, 8]
        l.fillColor = nil
        l.zPosition = 2           // above PencilKit's own background
        return l
    }()
    private var pageLinesKey = CGRect.zero

    func setUp() {
        overrideUserInterfaceStyle = .light   // true colours; the paper colour is set explicitly
        alwaysBounceVertical = true
        bouncesZoom = false
        showsHorizontalScrollIndicator = false

        #if targetEnvironment(simulator)
        drawingPolicy = .anyInput
        annotationCanvas.drawingPolicy = .anyInput
        #else
        drawingPolicy = .pencilOnly           // Pencil writes, finger scrolls
        annotationCanvas.drawingPolicy = .pencilOnly
        panGestureRecognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        #endif

        annotationCanvas.backgroundColor = .clear
        annotationCanvas.isOpaque = false
        annotationCanvas.isScrollEnabled = false
        annotationCanvas.bouncesZoom = false
        annotationCanvas.overrideUserInterfaceStyle = .light
        annotationCanvas.isUserInteractionEnabled = false
        annotationCanvas.layer.zPosition = 10
        addSubview(annotationCanvas)

        layer.addSublayer(pageLayer)
        layer.addSublayer(selectionLayer)
        addGestureRecognizer(boxPan)
        addGestureRecognizer(textTap)
        addInteraction(editMenu)
    }

    // MARK: Tools and paper

    func configure(_ c: CanvasConfig) {
        guard c != config else { return }   // only touch PencilKit when something changed
        let old = config
        config = c

        // Transparent, so images can sit *under* the ink. The paper colour is drawn behind the canvas.
        backgroundColor = .clear
        isOpaque = false
        pageLayer.strokeColor = (c.paperDark ? UIColor.white : UIColor.black).withAlphaComponent(0.3).cgColor

        // Set the tools FIRST: PencilKit can switch its drawing gesture back on when the tool changes.
        tool = c.tool == .penEraser
            ? PKEraserTool(c.penEraserWhole ? .vector : .bitmap)
            : PKInkingTool(.pen, color: PenBar.color(c.penColorIndex, dark: c.paperDark))
        annotationCanvas.tool = c.tool == .annotateEraser
            ? PKEraserTool(c.annotEraserWhole ? .vector : .bitmap)
            : PKInkingTool(.pen, color: PenBar.annotationColor(c.annotColorIndex))

        let free = !c.selecting
        drawingGestureRecognizer.isEnabled = free && c.tool.isPen
        annotationCanvas.drawingGestureRecognizer.isEnabled = free && c.tool.isAnnotate
        annotationCanvas.isUserInteractionEnabled = free && c.tool.isAnnotate

        #if !targetEnvironment(simulator)
        // Hand tool: the Pencil scrolls and moves around like a finger.
        var scrollTouches = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        if c.tool == .hand { scrollTouches.append(NSNumber(value: UITouch.TouchType.pencil.rawValue)) }
        panGestureRecognizer.allowedTouchTypes = scrollTouches
        #endif

        boxPan.isEnabled = c.selecting
        let typing = free && c.tool == .text
        textTap.isEnabled = typing
        for v in textViews.values { v.setTyping(typing) }
        for v in imageViews.values { arrange(v, editing: typing) }
        if !typing { endEditing(true) }
        if old?.selecting == true && !c.selecting { clearSelection() }
    }

    private var isTyping: Bool {
        guard let c = config else { return false }
        return !c.selecting && c.tool == .text
    }

    // MARK: Zoom to fit, growing, page lines

    override func layoutSubviews() {
        super.layoutSubviews()
        fitPageToWidth()
        growIfNeeded()
        updateAttachmentPages()
        reportVisiblePage()
    }

    // MARK: Pages

    /// Scrolls so page `k` is at the top.
    func scrollTo(page k: Int) {
        let pageH = PageMetrics.pageHeight(forWidth: pageWidth) * zoomScale
        let maxY = max(contentSize.height - bounds.height + adjustedContentInset.bottom, -adjustedContentInset.top)
        let y = min(max(CGFloat(k) * pageH - 8, -adjustedContentInset.top), maxY)
        setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: true)
    }

    private func reportVisiblePage() {
        let pageH = PageMetrics.pageHeight(forWidth: pageWidth) * zoomScale
        guard pageH > 0 else { return }
        let middle = contentOffset.y + bounds.height / 2
        let k = min(max(Int(middle / pageH), 0), max(pages.count - 1, 0))
        if k != lastVisiblePage {
            lastVisiblePage = k
            onVisiblePage?(k)
        }
    }

    /// Draws uploaded-PDF pages behind the ink — only those near the screen, to save memory.
    private func updateAttachmentPages() {
        guard let folder = attachmentFolder, pageWidth > 0 else { return }
        let z = zoomScale
        let pageH = PageMetrics.pageHeight(forWidth: pageWidth)
        let screen = bounds.height / max(z, 0.01)
        let near = CGRect(x: 0, y: contentOffset.y / max(z, 0.01) - screen, width: pageWidth, height: screen * 3)

        for k in Array(attachmentViews.keys) where k >= pages.count || pages[k].isWritten {
            attachmentViews[k]?.removeFromSuperview()
            attachmentViews[k] = nil
        }
        for (k, page) in pages.enumerated() where !page.isWritten {
            let slot = CGRect(x: 0, y: CGFloat(k) * pageH, width: pageWidth, height: pageH)
            guard slot.intersects(near), let pdfPage = AttachmentStore.page(page, folder: folder) else {
                attachmentViews[k]?.removeFromSuperview()
                attachmentViews[k] = nil
                attachmentKeys[k] = nil
                continue
            }
            let v: UIImageView
            if let existing = attachmentViews[k] {
                v = existing
            } else {
                v = UIImageView()
                v.isUserInteractionEnabled = false
                v.layer.zPosition = -2              // under images and ink
                addSubview(v)
                sendSubviewToBack(v)
                attachmentViews[k] = v
            }
            v.frame = CGRect(x: 0, y: slot.minY * z, width: slot.width * z, height: slot.height * z)

            // Re-render when the zoom settles at a new level (stretch while pinching).
            guard !isZooming else { continue }
            let key = "\(page.id)@\(Int(z * 20))"
            if attachmentKeys[k] != key {
                attachmentKeys[k] = key
                let size = slot.size
                let format = UIGraphicsImageRendererFormat()
                format.scale = min(traitCollection.displayScale * z, 3)
                format.opaque = false
                v.image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                    AttachmentStore.draw(pdfPage, in: CGRect(origin: .zero, size: size), cg: ctx.cgContext)
                }
            }
        }
    }

    /// The page fills the screen width; rotating just changes the zoom. You can pinch to zoom in
    /// up to `maxZoom` times that (and back out to fit), like Notability.
    private func fitPageToWidth() {
        guard bounds.width > 0, pageWidth > 0 else { return }
        let base = bounds.width / pageWidth
        guard abs(base - baseZoom) > 0.0005 else { return }
        baseZoom = base
        minimumZoomScale = base
        maximumZoomScale = base * Self.maxZoom
        zoomScale = base * min(max(relativeZoom, 1), Self.maxZoom)
        zoomDidChange()
    }

    /// Keeps the annotation layer, text boxes, page lines and selection in step with the zoom.
    func zoomDidChange() {
        let z = zoomScale
        if baseZoom > 0 { relativeZoom = z / baseZoom }

        annotationCanvas.minimumZoomScale = z
        annotationCanvas.maximumZoomScale = z
        annotationCanvas.zoomScale = z

        for v in textViews.values { v.setZoom(z) }
        for v in imageViews.values { v.setZoom(z) }
        pageLinesKey = .zero
        if let r = selectionRect { showSelection(r) }
        growIfNeeded()
    }

    /// Keeps at least a screen of space below the last thing on the page, in whole pages.
    func growIfNeeded() {
        let z = zoomScale
        guard bounds.width > 0, bounds.height > 0, z > 0, pageWidth > 0 else { return }

        // The page list decides the length (a fresh page is added for you as you fill the last one).
        let pageH = PageMetrics.pageHeight(forWidth: pageWidth)
        let pages = CGFloat(max(self.pages.count, 1))
        let target = CGSize(width: pageWidth * z, height: pages * pageH * z)

        if abs(contentSize.width - target.width) > 1 || abs(contentSize.height - target.height) > 1 {
            contentSize = target
        }
        let full = CGRect(origin: .zero, size: target)
        if annotationCanvas.frame != full {
            annotationCanvas.frame = full
            annotationCanvas.contentSize = target
            annotationCanvas.contentOffset = .zero
        }
        updatePageLines(zoom: z, pageHeight: pageH, pages: Int(pages))
    }

    /// Faint dashed line wherever a new PDF page starts.
    private func updatePageLines(zoom z: CGFloat, pageHeight pageH: CGFloat, pages: Int) {
        let key = CGRect(x: z, y: CGFloat(pages), width: pageWidth, height: pageH)
        guard key != pageLinesKey else { return }
        pageLinesKey = key

        let path = UIBezierPath()
        if pages > 1 {
            for k in 1..<pages {
                let y = CGFloat(k) * pageH * z
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: pageWidth * z, y: y))
            }
        }
        pageLayer.path = path.cgPath
    }

    /// A touch location on screen → page points.
    private func pagePoint(_ g: UIGestureRecognizer) -> CGPoint {
        let p = g.location(in: self)
        let z = max(zoomScale, 0.01)
        return CGPoint(x: p.x / z, y: p.y / z)
    }

    // MARK: Text boxes

    private lazy var textTap: UITapGestureRecognizer = {
        let g = UITapGestureRecognizer(target: self, action: #selector(handleTextTap(_:)))
        g.cancelsTouchesInView = false
        g.isEnabled = false
        return g
    }()

    @objc private func handleTextTap(_ g: UITapGestureRecognizer) {
        let p = pagePoint(g)
        if textViews.values.contains(where: { $0.pageRect.insetBy(dx: -16, dy: -16).contains(p) }) { return }
        if imageViews.values.contains(where: { $0.pageRect.insetBy(dx: -16, dy: -16).contains(p) }) { return }
        if let editing = textViews.values.first(where: { $0.textView.isFirstResponder }) {
            editing.textView.resignFirstResponder()   // a tap outside just finishes typing
            return
        }
        let width = max(160, min(360, pageWidth - p.x - 16))
        let box = TextBox(x: p.x, y: p.y - 22, width: width, text: "", colorIndex: config?.penColorIndex ?? 0)
        pendingFocus = box.id
        onTextCreated?(box)
    }

    /// Makes the on-page text boxes match the store.
    func syncTextBoxes(_ boxes: [TextBox]) {
        let ids = Set(boxes.map(\.id))
        for (id, v) in Array(textViews) where !ids.contains(id) {
            v.removeFromSuperview()
            textViews[id] = nil
        }
        let typing = isTyping
        knownText = Dictionary(uniqueKeysWithValues: boxes.map { ($0.id, $0) })
        for b in boxes {
            let v = textViews[b.id] ?? makeBox(b.id)
            v.apply(b, dark: config?.paperDark ?? true, zoom: zoomScale, moveIt: drag == nil)
            v.setTyping(typing)
            if pendingFocus == b.id {
                pendingFocus = nil
                DispatchQueue.main.async { v.textView.becomeFirstResponder() }
            }
        }
    }

    private func makeBox(_ id: UUID) -> TextBoxView {
        let v = TextBoxView()
        v.onChange = { [weak self] text, typing in
            self?.onTextChanged?(id, text, typing)
            self?.growIfNeeded()
        }
        v.onMoved = { [weak self] origin in
            self?.onTextMoved?(id, origin)
            self?.growIfNeeded()
        }
        v.onResized = { [weak self] width in
            self?.onTextResized?(id, width)
            self?.growIfNeeded()
        }
        v.maxWidth = { [weak self, weak v] in
            guard let self, let v else { return 2000 }
            return max(80, self.pageWidth - v.pageOrigin.x)
        }
        v.onFocus = { [weak self] focused in self?.onTextFocus?(focused ? id : nil) }
        v.onSelectionStyle = { [weak self] style, align in self?.onTextStyle?(style, align) }
        textViews[id] = v
        addSubview(v)
        return v
    }

    /// Format bar: restyle the selection in the box you're typing in (or the whole box).
    func styleFocusedText(_ change: (inout TextStyle) -> Void, align: TextAlign? = nil) {
        textViews.values.first { $0.textView.isFirstResponder }?.applyStyle(change, align: align)
    }

    // MARK: Images

    /// Makes the on-page images match the store.
    func syncImages(_ images: [ImageBox]) {
        let ids = Set(images.map(\.id))
        for (id, v) in Array(imageViews) where !ids.contains(id) {
            v.removeFromSuperview()
            imageViews[id] = nil
        }
        let editing = isTyping
        let captionColor = PenBar.color(0, dark: config?.paperDark ?? true)
        for b in images {
            let v = imageViews[b.id] ?? makeImage(b.id)
            v.apply(b, zoom: zoomScale, captionColor: captionColor, moveIt: drag == nil)
            arrange(v, editing: editing)
        }
    }

    private func makeImage(_ id: UUID) -> ImageBoxView {
        let v = ImageBoxView()
        v.onChanged = { [weak self] box in
            self?.onImageChanged?(box)
            self?.growIfNeeded()
        }
        v.onDelete = { [weak self] in self?.onImageDeleted?(id) }
        imageViews[id] = v
        addSubview(v)
        return v
    }

    /// While editing (Text & images tool) images come to the front so you can grab them;
    /// otherwise they go to the back, under the ink, so you can write on them.
    private func arrange(_ v: ImageBoxView, editing: Bool) {
        v.setEditing(editing)
        if editing {
            bringSubviewToFront(v)
            v.layer.zPosition = 4
        } else {
            sendSubviewToBack(v)
            v.layer.zPosition = -1
        }
    }

    // MARK: Box / lasso select (moves ink, annotations, text and images together)

    /// Starts the moment the Pencil touches (a pan waits for ~10 pt of movement first),
    /// and doubles as the "tap" that brings up the Cut / Copy / Paste menu.
    private lazy var boxPan: UILongPressGestureRecognizer = {
        let g = UILongPressGestureRecognizer(target: self, action: #selector(handleSelect(_:)))
        g.minimumPressDuration = 0
        g.allowableMovement = .greatestFiniteMagnitude
        #if !targetEnvironment(simulator)
        g.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]   // finger still scrolls
        #endif
        g.isEnabled = false
        return g
    }()

    private let selectionLayer: CAShapeLayer = {
        let l = CAShapeLayer()
        l.strokeColor = UIColor.systemBlue.cgColor
        l.fillColor = UIColor.systemBlue.withAlphaComponent(0.06).cgColor
        l.lineWidth = 1.5
        l.lineDashPattern = [6, 4]
        l.zPosition = 1000
        return l
    }()

    private enum Drag {
        case rubberBand(origin: CGPoint)
        case lasso(points: [CGPoint])
        case move(last: CGPoint)
    }
    private var drag: Drag?
    private var pressStart: CGPoint = .zero
    private var pressMoved = false

    private var selectedInk: [Int] = []
    private var selectedAnnot: [Int] = []
    private var selectedText: [UUID] = []
    private var selectedImages: [UUID] = []
    private var selectionRect: CGRect?   // page points
    private var hasSelection: Bool {
        !selectedInk.isEmpty || !selectedAnnot.isEmpty || !selectedText.isEmpty || !selectedImages.isEmpty
    }

    // While dragging, the selected ink is lifted out and shown as one picture, so the drag is smooth.
    private var moveOverlay: UIImageView?
    private var liftedInk: [PKStroke] = []
    private var liftedAnnot: [PKStroke] = []
    private var moveTotal: CGPoint = .zero

    private lazy var editMenu = UIEditMenuInteraction(delegate: self)
    private var pastePoint: CGPoint?   // page points: where Paste puts things

    func clearSelection() {
        if moveOverlay != nil { finishMove() }
        selectedInk = []
        selectedAnnot = []
        selectedText = []
        selectedImages = []
        selectionRect = nil
        drag = nil
        selectionLayer.path = nil
        editMenu.dismissMenu()
    }

    @objc private func handleSelect(_ g: UILongPressGestureRecognizer) {
        let p = pagePoint(g)
        switch g.state {
        case .began:
            pressStart = p
            pressMoved = false
            editMenu.dismissMenu()
            if let rect = selectionRect, rect.contains(p) { drag = .move(last: p) } else { drag = nil }

        case .changed:
            if !pressMoved {
                guard hypot(p.x - pressStart.x, p.y - pressStart.y) > 3 else { return }   // still a tap
                pressMoved = true
                if case .move = drag {
                    liftSelection()
                } else {
                    clearSelection()
                    drag = (config?.lasso ?? false) ? .lasso(points: [pressStart]) : .rubberBand(origin: pressStart)
                }
            }
            switch drag {
            case .rubberBand(let o):
                showSelection(CGRect(x: o.x, y: o.y, width: p.x - o.x, height: p.y - o.y).standardized)
            case .lasso(var points):
                points.append(p)
                drag = .lasso(points: points)
                showLasso(points)
            case .move(let last):
                dragSelection(by: CGPoint(x: p.x - last.x, y: p.y - last.y))
                drag = .move(last: p)
            case nil:
                break
            }

        case .ended:
            guard pressMoved else {
                drag = nil
                tapped(at: p)
                return
            }
            switch drag {
            case .rubberBand(let o):
                select(in: CGRect(x: o.x, y: o.y, width: p.x - o.x, height: p.y - o.y).standardized)
            case .lasso(let points):
                selectInside(lasso: points + [p])
            case .move:
                finishMove()
            case nil:
                break
            }
            drag = nil
            if hasSelection, let r = selectionRect { showMenu(at: CGPoint(x: r.midX, y: r.minY), paste: nil) }

        default:   // cancelled / failed
            if moveOverlay != nil { finishMove() }
            drag = nil
        }
    }

    /// Tap inside the selection: show the menu again. Tap elsewhere: drop the selection,
    /// and offer Paste there if something was copied.
    private func tapped(at p: CGPoint) {
        if let rect = selectionRect, rect.contains(p), hasSelection {
            showMenu(at: CGPoint(x: rect.midX, y: rect.minY), paste: nil)
            return
        }
        clearSelection()
        if LassoClipboard.shared.hasContent { showMenu(at: p, paste: p) }
    }

    private func select(in rect: CGRect) {
        select(strokes: { $0.renderBounds.intersects(rect) }, text: { $0.intersects(rect) })
    }

    /// Freehand lasso: strokes with any point inside the shape, text boxes whose centre is inside.
    private func selectInside(lasso points: [CGPoint]) {
        guard points.count > 2 else { clearSelection(); return }
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        select(strokes: { stroke in
            guard path.boundingBox.intersects(stroke.renderBounds) else { return false }
            return stroke.path.interpolatedPoints(by: .distance(6)).contains { pt in
                path.contains(pt.location.applying(stroke.transform))
            }
        }, text: { path.contains(CGPoint(x: $0.midX, y: $0.midY)) })
    }

    private func select(strokes test: (PKStroke) -> Bool, text textTest: (CGRect) -> Bool) {
        let ink = drawing.strokes
        let annot = annotationCanvas.drawing.strokes
        selectedInk = ink.indices.filter { test(ink[$0]) }
        selectedAnnot = annot.indices.filter { test(annot[$0]) }
        selectedText = textViews.filter { textTest($0.value.pageRect) }.map(\.key)
        selectedImages = imageViews.filter { textTest($0.value.pageRect) }.map(\.key)
        updateSelectionRect()
    }

    private func updateSelectionRect() {
        let ink = drawing.strokes
        let annot = annotationCanvas.drawing.strokes
        var bounds = CGRect.null
        for i in selectedInk where i < ink.count { bounds = bounds.union(ink[i].renderBounds) }
        for i in selectedAnnot where i < annot.count { bounds = bounds.union(annot[i].renderBounds) }
        for id in selectedText { if let v = textViews[id] { bounds = bounds.union(v.pageRect) } }
        for id in selectedImages { if let v = imageViews[id] { bounds = bounds.union(v.pageRect) } }
        guard !bounds.isNull else {
            selectionRect = nil
            selectionLayer.path = nil
            return
        }
        selectionRect = bounds.insetBy(dx: -8, dy: -8)
        showSelection(selectionRect!)
    }

    // MARK: Smooth dragging

    /// Takes the selected strokes out of the drawings and shows them as a single picture.
    private func liftSelection() {
        moveTotal = .zero
        let ink = drawing.strokes
        let annot = annotationCanvas.drawing.strokes
        liftedInk = selectedInk.filter { $0 < ink.count }.map { ink[$0] }
        liftedAnnot = selectedAnnot.filter { $0 < annot.count }.map { annot[$0] }
        let bounds = (liftedInk + liftedAnnot).reduce(CGRect.null) { $0.union($1.renderBounds) }
        guard !bounds.isNull else { return }

        let z = zoomScale
        let scale = traitCollection.displayScale * z
        var picture = UIImage()
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            let inkImage = PKDrawing(strokes: liftedInk).image(from: bounds, scale: scale)
            let annotImage = PKDrawing(strokes: liftedAnnot).image(from: bounds, scale: scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            picture = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
                let r = CGRect(origin: .zero, size: bounds.size)
                inkImage.draw(in: r)
                annotImage.draw(in: r)
            }
        }
        let overlay = UIImageView(image: picture)
        overlay.frame = CGRect(x: bounds.minX * z, y: bounds.minY * z, width: bounds.width * z, height: bounds.height * z)
        overlay.layer.zPosition = 20
        addSubview(overlay)
        moveOverlay = overlay

        let liftInk = Set(selectedInk), liftAnnot = Set(selectedAnnot)
        if !liftInk.isEmpty {
            drawing.strokes = ink.indices.filter { !liftInk.contains($0) }.map { ink[$0] }
        }
        if !liftAnnot.isEmpty {
            annotationCanvas.drawing.strokes = annot.indices.filter { !liftAnnot.contains($0) }.map { annot[$0] }
        }
    }

    /// Moves the picture (and any text / images) — no drawing rewrites while you drag.
    private func dragSelection(by d: CGPoint) {
        moveTotal.x += d.x
        moveTotal.y += d.y
        let z = zoomScale
        moveOverlay?.frame.origin.x += d.x * z
        moveOverlay?.frame.origin.y += d.y * z
        for id in selectedText { textViews[id]?.move(by: d) }
        for id in selectedImages { imageViews[id]?.move(by: d) }
        selectionRect = selectionRect?.offsetBy(dx: d.x, dy: d.y)
        if let r = selectionRect { showSelection(r) }
    }

    /// Puts the strokes back at their new place, once, and tells SwiftUI.
    private func finishMove() {
        let shift = CGAffineTransform(translationX: moveTotal.x, y: moveTotal.y)
        func moved(_ s: PKStroke) -> PKStroke {
            var s = s
            s.transform = s.transform.concatenating(shift)
            return s
        }
        if !liftedInk.isEmpty {
            let start = drawing.strokes.count
            drawing.strokes.append(contentsOf: liftedInk.map(moved))
            selectedInk = Array(start..<(start + liftedInk.count))
            onDrawingEdited?(drawing)
        }
        if !liftedAnnot.isEmpty {
            let start = annotationCanvas.drawing.strokes.count
            annotationCanvas.drawing.strokes.append(contentsOf: liftedAnnot.map(moved))
            selectedAnnot = Array(start..<(start + liftedAnnot.count))
            onAnnotationsEdited?(annotationCanvas.drawing)
        }
        for id in selectedText { if let v = textViews[id] { onTextMoved?(id, v.pageOrigin) } }
        for id in selectedImages { if let v = imageViews[id] { onImageChanged?(v.box) } }
        moveOverlay?.removeFromSuperview()
        moveOverlay = nil
        liftedInk = []
        liftedAnnot = []
        moveTotal = .zero
        growIfNeeded()
    }

    // MARK: Cut / Copy / Duplicate / Delete / Paste

    private func showMenu(at pagePoint: CGPoint, paste: CGPoint?) {
        pastePoint = paste
        let z = zoomScale
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil,
                                                               sourcePoint: CGPoint(x: pagePoint.x * z, y: pagePoint.y * z)))
    }

    private func copySelection() {
        let clip = LassoClipboard.shared
        let ink = drawing.strokes
        let annot = annotationCanvas.drawing.strokes
        clip.ink = selectedInk.filter { $0 < ink.count }.map { ink[$0] }
        clip.annot = selectedAnnot.filter { $0 < annot.count }.map { annot[$0] }
        clip.texts = selectedText.compactMap { id -> TextBox? in
            guard var box = knownText[id], let v = textViews[id] else { return nil }
            box.x = v.pageOrigin.x
            box.y = v.pageOrigin.y
            return box
        }
        clip.images = selectedImages.compactMap { imageViews[$0]?.box }
        clip.bounds = selectionRect ?? .null
    }

    private func deleteSelection() {
        let dropInk = Set(selectedInk), dropAnnot = Set(selectedAnnot)
        if !dropInk.isEmpty {
            let ink = drawing.strokes
            drawing.strokes = ink.indices.filter { !dropInk.contains($0) }.map { ink[$0] }
            onDrawingEdited?(drawing)
        }
        if !dropAnnot.isEmpty {
            let annot = annotationCanvas.drawing.strokes
            annotationCanvas.drawing.strokes = annot.indices.filter { !dropAnnot.contains($0) }.map { annot[$0] }
            onAnnotationsEdited?(annotationCanvas.drawing)
        }
        for id in selectedText { onTextDeleted?(id) }
        for id in selectedImages { onImageDeleted?(id) }
        clearSelection()
    }

    /// Pastes what's on the lasso clipboard with its top-left corner at `point`, and selects it.
    private func paste(at point: CGPoint) {
        let clip = LassoClipboard.shared
        guard clip.hasContent, !clip.bounds.isNull else { return }
        clearSelection()
        let dx = point.x - clip.bounds.minX, dy = point.y - clip.bounds.minY
        let shift = CGAffineTransform(translationX: dx, y: dy)
        func moved(_ s: PKStroke) -> PKStroke {
            var s = s
            s.transform = s.transform.concatenating(shift)
            return s
        }

        if !clip.ink.isEmpty {
            let start = drawing.strokes.count
            drawing.strokes.append(contentsOf: clip.ink.map(moved))
            selectedInk = Array(start..<(start + clip.ink.count))
            onDrawingEdited?(drawing)
        }
        if !clip.annot.isEmpty {
            let start = annotationCanvas.drawing.strokes.count
            annotationCanvas.drawing.strokes.append(contentsOf: clip.annot.map(moved))
            selectedAnnot = Array(start..<(start + clip.annot.count))
            onAnnotationsEdited?(annotationCanvas.drawing)
        }
        for t in clip.texts {
            var box = t
            box.id = UUID()
            box.x += dx
            box.y += dy
            selectedText.append(box.id)
            onTextCreated?(box)
        }
        for img in clip.images {
            guard let file = ImageStore.duplicate(img.file) else { continue }   // each copy owns its file
            var box = img
            box.id = UUID()
            box.file = file
            box.x += dx
            box.y += dy
            selectedImages.append(box.id)
            onImageAdded?(box)
        }

        selectionRect = clip.bounds.offsetBy(dx: dx, dy: dy)
        showSelection(selectionRect!)
        growIfNeeded()
    }

    private func showLasso(_ points: [CGPoint]) {
        guard let first = points.first else { return }
        let z = zoomScale
        let path = UIBezierPath()
        path.move(to: CGPoint(x: first.x * z, y: first.y * z))
        for q in points.dropFirst() { path.addLine(to: CGPoint(x: q.x * z, y: q.y * z)) }
        selectionLayer.path = path.cgPath
    }

    private func showSelection(_ pageRect: CGRect) {
        let z = zoomScale
        let r = CGRect(x: pageRect.minX * z, y: pageRect.minY * z, width: pageRect.width * z, height: pageRect.height * z)
        selectionLayer.path = UIBezierPath(roundedRect: r, cornerRadius: 6).cgPath
    }
}

extension NotebookCanvas: UIEditMenuInteractionDelegate {
    func editMenuInteraction(_ interaction: UIEditMenuInteraction,
                             menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        var actions: [UIMenuElement] = []
        if hasSelection && pastePoint == nil {
            actions.append(UIAction(title: "Cut", image: UIImage(systemName: "scissors")) { [weak self] _ in
                self?.copySelection()
                self?.deleteSelection()
            })
            actions.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                self?.copySelection()
            })
            actions.append(UIAction(title: "Duplicate", image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in
                guard let self, let r = self.selectionRect else { return }
                self.copySelection()
                self.paste(at: CGPoint(x: r.minX + 24, y: r.minY + 24))
            })
            actions.append(UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                self?.deleteSelection()
            })
        }
        if let p = pastePoint, LassoClipboard.shared.hasContent {
            actions.append(UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
                self?.paste(at: p)
            })
        }
        return actions.isEmpty ? nil : UIMenu(children: actions)
    }
}

/// What the lasso last copied (ink, annotations, text boxes, images). Shared across notes,
/// so you can copy in one note and paste in another.
@MainActor
final class LassoClipboard {
    static let shared = LassoClipboard()
    var ink: [PKStroke] = []
    var annot: [PKStroke] = []
    var texts: [TextBox] = []
    var images: [ImageBox] = []
    var bounds: CGRect = .null
    var hasContent: Bool { !ink.isEmpty || !annot.isEmpty || !texts.isEmpty || !images.isEmpty }
}

// MARK: - Text box

/// A typed text box: purple dashed rounded border, drag it by the handle (or anywhere on it
/// while you're not typing in it). Laid out in page points × zoom so it scales with the page.
final class TextBoxView: UIView, UITextViewDelegate {
    let textView = UITextView()
    var onChange: ((NSAttributedString, TextStyle) -> Void)?   // text + the style you're typing in
    /// The style under the cursor (or at the start of the selection), for the format bar.
    var onSelectionStyle: ((TextStyle, TextAlign) -> Void)?
    var onMoved: ((CGPoint) -> Void)?
    var onResized: ((CGFloat) -> Void)?
    var onFocus: ((Bool) -> Void)?
    var maxWidth: () -> CGFloat = { 2000 }

    private(set) var pageOrigin: CGPoint = .zero
    private var pageWidth: CGFloat = 360
    private var zoom: CGFloat = 1
    private var dragging = false
    private var dragStart: CGPoint = .zero
    private var resizing = false
    private var resizeStart: CGFloat = 0

    private let border: CAShapeLayer = {
        let l = CAShapeLayer()
        l.fillColor = nil
        l.strokeColor = PenBar.nyuPurple.cgColor
        l.lineWidth = 1.5
        l.lineDashPattern = [6, 4]
        return l
    }()

    private let handle: UIImageView = {
        let v = UIImageView(image: UIImage(systemName: "arrow.up.and.down.and.arrow.left.and.right"))
        v.tintColor = .white
        v.backgroundColor = PenBar.nyuPurple
        v.contentMode = .center
        v.layer.cornerRadius = 13
        v.isUserInteractionEnabled = true
        return v
    }()
    /// Drag the right edge to make the box wider or narrower (text re-wraps, height follows).
    private let sizeHandle: UIView = {
        let v = UIView()
        v.backgroundColor = PenBar.nyuPurple
        v.layer.cornerRadius = 4
        v.layer.borderColor = UIColor.white.cgColor
        v.layer.borderWidth = 1.5
        return v
    }()
    private lazy var bodyPan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))

    /// Position and size on the page, in page points.
    var pageRect: CGRect {
        CGRect(x: pageOrigin.x, y: pageOrigin.y, width: pageWidth, height: bounds.height / max(zoom, 0.01))
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.zPosition = 5           // above the ink, below the annotation layer
        textView.backgroundColor = .clear
        textView.isScrollEnabled = false
        textView.delegate = self
        addSubview(textView)
        layer.addSublayer(border)
        addSubview(handle)
        handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(pan(_:))))
        addSubview(sizeHandle)
        sizeHandle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(resize(_:))))
        addGestureRecognizer(bodyPan)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The box as last shown, and how (zoom, paper), so it's only redrawn when something changed.
    private var shown: TextBox?
    private var shownZoom: CGFloat = 0
    private var shownDark: Bool?
    private var dark = true

    func apply(_ box: TextBox, dark d: Bool, zoom z: CGFloat, moveIt: Bool) {
        dark = d
        if !resizing { pageWidth = box.width }
        if moveIt && !dragging { pageOrigin = CGPoint(x: box.x, y: box.y) }
        // While you type, the text view is the truth; only zoom or paper changes redraw it.
        if !textView.isFirstResponder, box != shown { render(box) }
        setZoom(z)
    }

    func setZoom(_ z: CGFloat) {
        zoom = z
        if shownZoom != z || shownDark != dark { render(current) }
        // Same layout as the PDF, scaled: 8 pt top/bottom inset, 5 pt side padding.
        textView.textContainerInset = UIEdgeInsets(top: 8 * z, left: 0, bottom: 8 * z, right: 0)
        textView.textContainer.lineFragmentPadding = 5 * z
        layoutBox()
    }

    /// The box as it is now in the text view (text and styles).
    private var current: TextBox {
        guard var box = shown else { return TextBox(x: 0, y: 0, text: "", colorIndex: 0) }
        box.update(from: textView.attributedText, typing: typingStyle)
        return box
    }

    /// Draws `box` into the text view at the current zoom, keeping the cursor where it was.
    private func render(_ box: TextBox) {
        let selection = textView.selectedRange
        let styled = box.styled
        textView.attributedText = styled.attributed(scale: zoom, dark: dark, tagged: true)
        let typing = box.runs?.last?.style ?? box.baseStyle
        textView.typingAttributes = attributes(for: typing, align: styled.align)
        if textView.isFirstResponder, NSMaxRange(selection) <= textView.attributedText.length {
            textView.selectedRange = selection
        }
        shown = box
        shownZoom = zoom
        shownDark = dark
    }

    private func attributes(for style: TextStyle, align: TextAlign) -> [NSAttributedString.Key: Any] {
        StyledText(pieces: [("x", style)], align: align)
            .attributed(scale: zoom, dark: dark, tagged: true)
            .attributes(at: 0, effectiveRange: nil)
    }

    private var typingStyle: TextStyle {
        (textView.typingAttributes[.duotangStyle] as? StyleTag)?.style ?? shown?.baseStyle ?? TextStyle()
    }

    private var currentAlign: TextAlign {
        let p = textView.typingAttributes[.paragraphStyle] as? NSParagraphStyle
        switch p?.alignment { case .center: return .center; case .right: return .right; default: return .left }
    }

    /// Changes the style of the selected text, or of the whole box when nothing is selected.
    func applyStyle(_ change: (inout TextStyle) -> Void, align: TextAlign? = nil) {
        let text = NSMutableAttributedString(attributedString: textView.attributedText)
        let selection = textView.selectedRange
        let range = selection.length > 0 ? selection : NSRange(location: 0, length: text.length)
        let newAlign = align ?? currentAlign
        let fallback = shown?.baseStyle ?? TextStyle()

        if range.length > 0 {
            var pieces: [(NSRange, TextStyle)] = []
            text.enumerateAttribute(.duotangStyle, in: range) { value, r, _ in
                var st = (value as? StyleTag)?.style ?? fallback
                change(&st)
                pieces.append((r, st))
            }
            for (r, st) in pieces { text.setAttributes(attributes(for: st, align: newAlign), range: r) }
            if align != nil {   // alignment is for the whole box
                let para = NSMutableParagraphStyle()
                para.alignment = newAlign.nsAlignment
                text.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: text.length))
            }
            textView.attributedText = text
            textView.selectedRange = selection
        }
        var typing = (textView.typingAttributes[.duotangStyle] as? StyleTag)?.style ?? fallback
        change(&typing)
        textView.typingAttributes = attributes(for: typing, align: newAlign)

        layoutBox()
        var box = shown ?? TextBox(x: 0, y: 0, text: "", colorIndex: 0)
        box.update(from: textView.attributedText, typing: typing)
        if align != nil { box.align = newAlign }
        shown = box
        onChange?(textView.attributedText, typing)
        reportStyle()
    }

    private func reportStyle() {
        let style: TextStyle
        let sel = textView.selectedRange
        if sel.length > 0, sel.location < textView.attributedText.length,
           let tag = textView.attributedText.attribute(.duotangStyle, at: sel.location, effectiveRange: nil) as? StyleTag {
            style = tag.style
        } else {
            style = (textView.typingAttributes[.duotangStyle] as? StyleTag)?.style ?? shown?.baseStyle ?? TextStyle()
        }
        onSelectionStyle?(style, currentAlign)
    }

    func setTyping(_ typing: Bool) {
        isUserInteractionEnabled = typing          // otherwise the Pencil writes straight over it
        textView.isEditable = typing
        handle.isHidden = !typing
        sizeHandle.isHidden = !typing
        bodyPan.isEnabled = typing && !textView.isFirstResponder
    }

    func move(by d: CGPoint) {
        pageOrigin.x += d.x
        pageOrigin.y += d.y
        layoutBox()
    }

    private func layoutBox() {
        let w = pageWidth * zoom
        let h = max(textView.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height, 44 * zoom)
        frame = CGRect(x: pageOrigin.x * zoom, y: pageOrigin.y * zoom, width: w, height: h)
        textView.frame = bounds
        border.path = UIBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 10).cgPath
        handle.frame = CGRect(x: bounds.maxX - 13, y: -13, width: 26, height: 26)
        sizeHandle.frame = CGRect(x: bounds.maxX - 5, y: bounds.midY - 14, width: 10, height: 28)
    }

    // The handle sticks out past the corner; let it receive touches.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event)
            || (!handle.isHidden && handle.frame.insetBy(dx: -8, dy: -8).contains(point))
            || (!sizeHandle.isHidden && sizeHandle.frame.insetBy(dx: -12, dy: -8).contains(point))
    }

    @objc private func resize(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: superview)
        switch g.state {
        case .began:
            resizing = true
            resizeStart = pageWidth
        case .changed:
            pageWidth = min(max(80, resizeStart + t.x / zoom), maxWidth())
            layoutBox()
        case .ended, .cancelled:
            resizing = false
            onResized?(pageWidth)
        default:
            break
        }
    }

    @objc private func pan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: superview)
        switch g.state {
        case .began:
            dragging = true
            dragStart = pageOrigin
        case .changed:
            pageOrigin = CGPoint(x: dragStart.x + t.x / zoom, y: dragStart.y + t.y / zoom)
            layoutBox()
        case .ended, .cancelled:
            dragging = false
            onMoved?(pageOrigin)
        default:
            break
        }
    }

    // UITextViewDelegate
    func textViewDidBeginEditing(_ tv: UITextView) {
        bodyPan.isEnabled = false
        onFocus?(true)
        reportStyle()
    }
    func textViewDidChange(_ tv: UITextView) {
        layoutBox()
        shown = current
        onChange?(tv.attributedText, typingStyle)
    }
    func textViewDidChangeSelection(_ tv: UITextView) {
        if tv.isFirstResponder { reportStyle() }
    }
    func textViewDidEndEditing(_ tv: UITextView) {
        bodyPan.isEnabled = isUserInteractionEnabled
        onFocus?(false)
    }
}

// MARK: - SwiftUI wrapper

struct ScrollingCanvas: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    @Binding var annotations: PKDrawing
    @Binding var textBoxes: [TextBox]
    @Binding var images: [ImageBox]
    @Binding var tool: InkTool
    var boxSelect: Bool
    var penColorIndex: Int
    var annotColorIndex: Int
    var penEraserWhole: Bool
    var annotEraserWhole: Bool
    var paperDark: Bool
    var pageWidth: CGFloat
    var inkRevision: Int        // bumps when the app rewrites the ink itself (e.g. Ink colour flip, page insert)
    var pages: [NotePage]
    var attachmentFolder: URL
    var controller: CanvasController
    var onTextFocus: (UUID?) -> Void
    var onTextStyle: (TextStyle, TextAlign) -> Void = { _, _ in }
    var onVisiblePage: (Int) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> NotebookCanvas {
        context.coordinator.inkRevision = inkRevision
        let canvas = NotebookCanvas()
        canvas.setUp()
        canvas.pageWidth = pageWidth
        canvas.attachmentFolder = attachmentFolder
        canvas.pages = pages
        canvas.drawing = drawing
        canvas.annotationCanvas.drawing = annotations
        canvas.delegate = context.coordinator
        canvas.annotationCanvas.delegate = context.coordinator

        let co = context.coordinator
        canvas.onDrawingEdited = { [weak co] d in co?.parent.drawing = d }
        canvas.onAnnotationsEdited = { [weak co] d in co?.parent.annotations = d }
        canvas.onTextCreated = { [weak co] box in co?.parent.textBoxes.append(box) }
        canvas.onTextChanged = { [weak co] id, text, typing in
            guard let co, let i = co.parent.textBoxes.firstIndex(where: { $0.id == id }) else { return }
            co.parent.textBoxes[i].update(from: text, typing: typing)
        }
        canvas.onTextMoved = { [weak co] id, origin in
            guard let co, let i = co.parent.textBoxes.firstIndex(where: { $0.id == id }) else { return }
            co.parent.textBoxes[i].x = origin.x
            co.parent.textBoxes[i].y = origin.y
        }
        canvas.onTextResized = { [weak co] id, width in
            guard let co, let i = co.parent.textBoxes.firstIndex(where: { $0.id == id }) else { return }
            co.parent.textBoxes[i].width = width
        }
        canvas.onImageChanged = { [weak co] box in
            guard let co, let i = co.parent.images.firstIndex(where: { $0.id == box.id }) else { return }
            co.parent.images[i] = box
        }
        canvas.onImageDeleted = { [weak co] id in
            co?.parent.images.removeAll { $0.id == id }
        }
        canvas.onImageAdded = { [weak co] box in co?.parent.images.append(box) }
        canvas.onVisiblePage = { [weak co] k in
            DispatchQueue.main.async { co?.parent.onVisiblePage(k) }
        }
        canvas.onTextDeleted = { [weak co] id in co?.parent.textBoxes.removeAll { $0.id == id } }
        canvas.onTextStyle = { [weak co] style, align in
            DispatchQueue.main.async { co?.parent.onTextStyle(style, align) }
        }
        canvas.onTextFocus = { [weak co] id in
            DispatchQueue.main.async { co?.parent.onTextFocus(id) }   // may fire during a SwiftUI update
        }

        // Apple Pencil double-tap: pen ⇄ pen eraser, annotation pen ⇄ its eraser, text / lasso / hand → pen.
        let pencil = UIPencilInteraction()
        pencil.delegate = co
        canvas.addInteraction(pencil)

        controller.canvas = canvas
        return canvas
    }

    func updateUIView(_ canvas: NotebookCanvas, context: Context) {
        let co = context.coordinator
        co.parent = self
        canvas.pageWidth = pageWidth
        canvas.attachmentFolder = attachmentFolder
        canvas.pages = pages

        // Only push changes that came from outside the canvas (Clear, etc.)
        co.isPushing = true
        let rewritten = co.inkRevision != inkRevision
        co.inkRevision = inkRevision
        if canvas.drawing.strokes.count != drawing.strokes.count || rewritten {
            canvas.clearSelection()
            canvas.drawing = drawing
        }
        if canvas.annotationCanvas.drawing.strokes.count != annotations.strokes.count || rewritten {
            canvas.clearSelection()
            canvas.annotationCanvas.drawing = annotations
        }
        co.isPushing = false

        let selecting = boxSelect || tool == .lasso
        canvas.configure(CanvasConfig(tool: tool, selecting: selecting, lasso: tool == .lasso && !boxSelect,
                                      penColorIndex: penColorIndex, annotColorIndex: annotColorIndex,
                                      penEraserWhole: penEraserWhole, annotEraserWhole: annotEraserWhole,
                                      paperDark: paperDark))
        canvas.syncTextBoxes(textBoxes)
        canvas.syncImages(images)
        canvas.growIfNeeded()
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate, UIPencilInteractionDelegate {
        var parent: ScrollingCanvas
        var isPushing = false   // true while SwiftUI is setting a drawing itself
        var inkRevision = 0

        init(_ parent: ScrollingCanvas) { self.parent = parent }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard !isPushing else { return }   // don't echo SwiftUI's own change back
            if let main = canvasView as? NotebookCanvas {
                parent.drawing = main.drawing
                main.growIfNeeded()
            } else {
                parent.annotations = canvasView.drawing
                (canvasView.superview as? NotebookCanvas)?.growIfNeeded()
            }
        }

        // Pinch zoom on the page: keep the overlays in step.
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? NotebookCanvas)?.zoomDidChange()
        }

        // Re-draw attachment pages sharply once a pinch finishes.
        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            scrollView.setNeedsLayout()
        }

        // iPadOS 17.5 and later
        @available(iOS 17.5, *)
        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
            parent.tool = parent.tool.partner
        }

        // iPadOS 17.0 – 17.4
        func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
            parent.tool = parent.tool.partner
        }
    }
}
