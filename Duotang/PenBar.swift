import SwiftUI
import PencilKit
import Combine

/// Lets the SwiftUI side reach the canvas for undo / redo.
@MainActor
final class CanvasController: ObservableObject {
    weak var canvas: PKCanvasView?
    func undo() { canvas?.undoManager?.undo() }
    func redo() { canvas?.undoManager?.redo() }

    /// Scrolls the page so page `k` (0-based) is at the top.
    func scroll(toPage k: Int) {
        (canvas as? NotebookCanvas)?.scrollTo(page: k)
    }

    /// Restyles the selected text in the box you're typing in (the whole box if nothing's selected).
    func styleText(_ change: (inout TextStyle) -> Void) {
        (canvas as? NotebookCanvas)?.styleFocusedText(change)
    }
    func alignText(_ align: TextAlign) {
        (canvas as? NotebookCanvas)?.styleFocusedText({ _ in }, align: align)
    }

    /// Middle of what's on screen, in page points.
    func visibleCenter() -> CGPoint? {
        guard let c = canvas, c.zoomScale > 0 else { return nil }
        return CGPoint(x: (c.contentOffset.x + c.bounds.width / 2) / c.zoomScale,
                       y: (c.contentOffset.y + c.bounds.height / 2) / c.zoomScale)
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: 1)
    }
}

/// Which side of the screen the bar sits on.
enum BarEdge: String {
    case top, bottom, leading, trailing

    var isVertical: Bool { self == .leading || self == .trailing }

    var alignment: Alignment {
        switch self {
        case .top: return .top
        case .bottom: return .bottom
        case .leading: return .leading
        case .trailing: return .trailing
        }
    }

    /// Roughly where the bar's centre is when it sits on this edge.
    func anchor(in size: CGSize) -> CGPoint {
        switch self {
        case .top: return CGPoint(x: size.width / 2, y: 40)
        case .bottom: return CGPoint(x: size.width / 2, y: size.height - 40)
        case .leading: return CGPoint(x: 40, y: size.height / 2)
        case .trailing: return CGPoint(x: size.width - 40, y: size.height / 2)
        }
    }

    static func nearest(to p: CGPoint, in size: CGSize) -> BarEdge {
        let distances: [(BarEdge, CGFloat)] = [
            (.top, p.y), (.bottom, size.height - p.y),
            (.leading, p.x), (.trailing, size.width - p.x),
        ]
        return distances.min { $0.1 < $1.1 }!.0
    }
}

/// The tool bar: grip, undo/redo, pen + eraser, annotation pen + eraser, text, lasso, colours.
struct PenBar: View {
    @Binding var tool: InkTool
    @Binding var penColorIndex: Int
    @Binding var annotColorIndex: Int
    @Binding var penEraserWhole: Bool
    @Binding var annotEraserWhole: Bool
    var vertical: Bool
    let controller: CanvasController
    var onColorPicked: (Int) -> Void
    var onDrag: (CGSize) -> Void
    var onDragEnd: (CGSize) -> Void

    static let nyuPurple = UIColor(hex: 0x57068C)

    /// Main pen (and text) colours. Index 0 is "Ink": black on light paper, white on dark paper,
    /// and it flips automatically when the paper changes.
    static let colors: [UIColor] = [
        UIColor(hex: 0x000000),   // Ink (auto) — placeholder, see color(_:dark:)
        UIColor(hex: 0x8E8E93),   // Grey
        nyuPurple,                // NYU purple
        UIColor(hex: 0xD6001C),   // University of Calgary red
        UIColor(hex: 0x2763fb),   // Blue
        UIColor(hex: 0x449f21),   // Green
        UIColor(hex: 0xff53d1),   // Pink
    ]
    static let names = ["Ink (black or white)", "Grey", "NYU purple", "Calgary red", "Blue", "Green", "Pink"]

    /// Annotation pen colours (the model never reads these): Arthur-style yellow and brown.
    static let annotationColors: [UIColor] = [
        UIColor(hex: 0xF7C948),   // Yellow
        UIColor(hex: 0x8B5A2B),   // Brown
    ]
    static let annotationNames = ["Yellow", "Brown"]

    static func color(_ i: Int, dark: Bool) -> UIColor {
        let i = min(max(i, 0), colors.count - 1)
        if i == 0 { return dark ? .white : .black }
        return colors[i]
    }
    /// "57068C" style hex for LaTeX's \textcolor (nil for Ink, which stays the document's black).
    static func hex(_ i: Int) -> String? {
        guard i > 0, i < colors.count else { return nil }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        colors[i].getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "%02X%02X%02X", Int(round(r * 255)), Int(round(g * 255)), Int(round(b * 255)))
    }
    static func annotationColor(_ i: Int) -> UIColor {
        annotationColors[min(max(i, 0), annotationColors.count - 1)]
    }

    var body: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            grip

            iconButton("arrow.uturn.backward", label: "Undo") { controller.undo() }
            iconButton("arrow.uturn.forward", label: "Redo") { controller.redo() }

            separator

            toolButton(.pen, symbol: "pencil.tip", badge: nil, label: "Pen")
            eraserButton(.penEraser, whole: $penEraserWhole, badge: nil, label: "Pen eraser")
            toolButton(.annotate, symbol: "pencil.tip.crop.circle", badge: nil, label: "Annotation pen")
            eraserButton(.annotateEraser, whole: $annotEraserWhole, badge: "pencil.tip.crop.circle",
                         label: "Annotation eraser")
            toolButton(.text, symbol: "textformat", badge: nil, label: "Text and images")
            toolButton(.lasso, symbol: "lasso", badge: nil, label: "Lasso")
            toolButton(.hand, symbol: "hand.point.up.left", badge: nil, label: "Scroll with Pencil")

            separator

            if tool.isAnnotate {
                ForEach(Self.annotationColors.indices, id: \.self) { i in
                    swatch(Self.annotationColors[i], selected: i == annotColorIndex, name: Self.annotationNames[i]) {
                        annotColorIndex = i
                        tool = .annotate
                    }
                }
            } else {
                ForEach(Self.colors.indices, id: \.self) { i in
                    swatch(Self.colors[i], selected: i == penColorIndex, name: Self.names[i], auto: i == 0) {
                        penColorIndex = i
                        if tool == .penEraser || tool == .lasso || tool == .hand { tool = .pen }
                        onColorPicked(i)
                    }
                }
            }
        }
        .font(.title3)
        .buttonStyle(.plain)
        .padding(vertical ? 10 : 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .shadow(radius: 6, y: 2)
    }

    // MARK: Pieces

    /// Drag this to move the bar; it snaps to the nearest side when you let go.
    private var grip: some View {
        Image(systemName: "line.3.horizontal")
            .rotationEffect(.degrees(vertical ? 90 : 0))
            .foregroundStyle(.secondary)
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { onDrag($0.translation) }
                    .onEnded { onDragEnd($0.translation) }
            )
            .accessibilityLabel("Move tool bar")
    }

    private var separator: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.4))
            .frame(width: vertical ? 26 : 1, height: vertical ? 1 : 26)
    }

    private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 36, height: 36)
        }
        .accessibilityLabel(label)
    }

    private func toolIcon(_ symbol: String, active: Bool, badge: String?) -> some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: symbol)
            if let badge {
                Image(systemName: badge)
                    .font(.system(size: 10, weight: .bold))
                    .offset(x: 6, y: 4)
            }
        }
        .frame(width: 38, height: 38)
        .background(active ? Color.accentColor.opacity(0.3) : .clear, in: Circle())
    }

    private func toolButton(_ t: InkTool, symbol: String, badge: String?, label: String) -> some View {
        Button { tool = t } label: { toolIcon(symbol, active: tool == t, badge: badge) }
            .accessibilityLabel(label)
    }

    /// Tap: pick this eraser. Long-press: choose partial or whole-stroke erasing.
    private func eraserButton(_ t: InkTool, whole: Binding<Bool>, badge: String?, label: String) -> some View {
        Menu {
            Picker("Eraser mode", selection: whole) {
                Label("Partial (rub out)", systemImage: "eraser").tag(false)
                Label("Whole stroke", systemImage: "eraser.fill").tag(true)
            }
        } label: {
            toolIcon(whole.wrappedValue ? "eraser.fill" : "eraser", active: tool == t, badge: badge)
        } primaryAction: {
            tool = t
        }
        .menuIndicator(.hidden)
        .accessibilityLabel(label)
    }

    private func swatch(_ ui: UIColor, selected: Bool, name: String, auto: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Circle()
                .fill(auto
                      ? AnyShapeStyle(LinearGradient(stops: [.init(color: .black, location: 0.5),
                                                             .init(color: .white, location: 0.5)],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                      : AnyShapeStyle(Color(uiColor: ui)))
                .frame(width: 24, height: 24)
                .overlay(Circle().stroke(Color.gray.opacity(0.6), lineWidth: 1))
                .overlay(
                    Circle()
                        .stroke(Color.accentColor, lineWidth: 3)
                        .padding(-5)
                        .opacity(selected ? 1 : 0)
                )
                .frame(width: 30, height: 30)
        }
        .accessibilityLabel(name)
    }
}
