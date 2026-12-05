import SwiftUI
import PencilKit

// MARK: - Canvas that keeps growing downward, with Notability-style box selection

final class NotebookCanvas: PKCanvasView {

    /// Called once after a box-select move finishes, so the store gets the new positions.
    var onDrawingEdited: ((PKDrawing) -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        growIfNeeded()
    }

    /// Keeps at least one screen of blank space below your last stroke.
    func growIfNeeded() {
        let width = bounds.width
        let screen = bounds.height
        guard width > 0, screen > 0 else { return }

        let lastInk = drawing.strokes.isEmpty ? 0 : drawing.bounds.maxY
        let targetHeight = max(lastInk + screen, screen * 2)

        if abs(contentSize.width - width) > 1 || abs(contentSize.height - targetHeight) > 1 {
            contentSize = CGSize(width: width, height: targetHeight)
        }
    }

    // MARK: Box select

    private lazy var boxPan: UIPanGestureRecognizer = {
        let g = UIPanGestureRecognizer(target: self, action: #selector(handleBoxPan(_:)))
        g.maximumNumberOfTouches = 1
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
        case move(last: CGPoint)
    }
    private var drag: Drag?
    private var selected: [Int] = []
    private var selectionRect: CGRect?

    var isBoxSelecting = false {
        didSet {
            guard oldValue != isBoxSelecting else { return }
            if boxPan.view == nil {
                addGestureRecognizer(boxPan)
                layer.addSublayer(selectionLayer)
            }
            drawingGestureRecognizer.isEnabled = !isBoxSelecting
            boxPan.isEnabled = isBoxSelecting
            if !isBoxSelecting { clearSelection() }
        }
    }

    func clearSelection() {
        selected = []
        selectionRect = nil
        drag = nil
        selectionLayer.path = nil
    }

    @objc private func handleBoxPan(_ g: UIPanGestureRecognizer) {
        // In a scroll view this point is already in page (drawing) coordinates.
        let p = g.location(in: self)

        switch g.state {
        case .began:
            if let rect = selectionRect, rect.contains(p) {
                drag = .move(last: p)
            } else {
                clearSelection()
                drag = .rubberBand(origin: p)
            }

        case .changed:
            switch drag {
            case .rubberBand(let origin):
                showSelection(CGRect(x: origin.x, y: origin.y, width: p.x - origin.x, height: p.y - origin.y).standardized)
            case .move(let last):
                moveSelection(by: CGPoint(x: p.x - last.x, y: p.y - last.y))
                drag = .move(last: p)
            case nil:
                break
            }

        case .ended:
            switch drag {
            case .rubberBand(let origin):
                let rect = CGRect(x: origin.x, y: origin.y, width: p.x - origin.x, height: p.y - origin.y).standardized
                selectStrokes(touching: rect)
            case .move:
                onDrawingEdited?(drawing)
                growIfNeeded()
            case nil:
                break
            }
            drag = nil

        default:
            drag = nil
        }
    }

    private func selectStrokes(touching rect: CGRect) {
        selected = drawing.strokes.indices.filter { drawing.strokes[$0].renderBounds.intersects(rect) }
        guard !selected.isEmpty else { clearSelection(); return }
        let bounds = selected.map { drawing.strokes[$0].renderBounds }.reduce(CGRect.null) { $0.union($1) }
        selectionRect = bounds.insetBy(dx: -8, dy: -8)
        showSelection(selectionRect!)
    }

    private func moveSelection(by d: CGPoint) {
        guard !selected.isEmpty else { return }
        var strokes = drawing.strokes
        let shift = CGAffineTransform(translationX: d.x, y: d.y)
        for i in selected where i < strokes.count {
            strokes[i].transform = strokes[i].transform.concatenating(shift)
        }
        drawing.strokes = strokes
        selectionRect = selectionRect?.offsetBy(dx: d.x, dy: d.y)
        if let r = selectionRect { showSelection(r) }
    }

    private func showSelection(_ rect: CGRect) {
        selectionLayer.path = UIBezierPath(roundedRect: rect, cornerRadius: 6).cgPath
    }
}

// MARK: - SwiftUI wrapper around PencilKit

struct ScrollingCanvas: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    var boxSelect: Bool
    @Binding var isErasing: Bool
    var inkColor: UIColor
    var controller: CanvasController

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> NotebookCanvas {
        let canvas = NotebookCanvas()
        canvas.drawing = drawing
        canvas.delegate = context.coordinator
        canvas.backgroundColor = .systemBackground
        canvas.alwaysBounceVertical = true

        #if targetEnvironment(simulator)
        canvas.drawingPolicy = .anyInput      // draw with the mouse in the Simulator
        #else
        canvas.drawingPolicy = .pencilOnly    // Pencil writes, finger scrolls
        canvas.panGestureRecognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        #endif

        canvas.onDrawingEdited = { [weak coordinator = context.coordinator] newDrawing in
            coordinator?.parent.drawing = newDrawing
        }

        // Apple Pencil double-tap: switch between pen and eraser.
        let pencil = UIPencilInteraction()
        pencil.delegate = context.coordinator
        canvas.addInteraction(pencil)

        controller.canvas = canvas
        DispatchQueue.main.async { canvas.becomeFirstResponder() }   // keeps undo working
        return canvas
    }

    func updateUIView(_ canvas: NotebookCanvas, context: Context) {
        context.coordinator.parent = self

        // Only push changes that came from outside the canvas (e.g. the Clear button)
        if canvas.drawing.strokes.count != drawing.strokes.count {
            canvas.clearSelection()
            canvas.drawing = drawing
        }
        canvas.tool = isErasing ? PKEraserTool(.bitmap) : PKInkingTool(.pen, color: inkColor)
        canvas.isBoxSelecting = boxSelect
        canvas.growIfNeeded()
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate, UIPencilInteractionDelegate {
        var parent: ScrollingCanvas

        init(_ parent: ScrollingCanvas) { self.parent = parent }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            parent.drawing = canvasView.drawing
            (canvasView as? NotebookCanvas)?.growIfNeeded()
        }

        // iPadOS 17.5 and later
        @available(iOS 17.5, *)
        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
            parent.isErasing.toggle()
        }

        // iPadOS 17.0 – 17.4
        func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
            parent.isErasing.toggle()
        }
    }
}
