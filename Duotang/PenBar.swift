import SwiftUI
import PencilKit
import Combine

/// Lets the SwiftUI bar reach the canvas for undo / redo.
@MainActor
final class CanvasController: ObservableObject {
    weak var canvas: PKCanvasView?
    func undo() { canvas?.undoManager?.undo() }
    func redo() { canvas?.undoManager?.redo() }
}

/// Bottom bar: undo, redo, pen, eraser, colours.
struct PenBar: View {
    @Binding var isErasing: Bool
    @Binding var colorIndex: Int
    let controller: CanvasController

    /// Ink colours. Black shows as white in dark mode (PencilKit does that automatically).
    static let colors: [UIColor] = [.black, .systemBlue, .systemGreen, .systemYellow, .systemRed, .systemPurple]

    var body: some View {
        HStack(spacing: 16) {
            Button { controller.undo() } label: { Image(systemName: "arrow.uturn.backward") }
            Button { controller.redo() } label: { Image(systemName: "arrow.uturn.forward") }

            Divider().frame(height: 28)

            tool("pencil.tip", label: "Pen", active: !isErasing) { isErasing = false }
            tool("eraser", label: "Eraser", active: isErasing) { isErasing = true }

            Divider().frame(height: 28)

            ForEach(Self.colors.indices, id: \.self) { i in
                Button {
                    colorIndex = i
                    isErasing = false
                } label: {
                    Circle()
                        .fill(i == 0 ? Color.primary : Color(uiColor: Self.colors[i]))
                        .frame(width: 26, height: 26)
                        .overlay(
                            Circle()
                                .stroke(Color.accentColor, lineWidth: 3)
                                .padding(-5)
                                .opacity(i == colorIndex && !isErasing ? 1 : 0)
                        )
                }
                .accessibilityLabel("Colour \(i + 1)")
            }
        }
        .font(.title3)
        .buttonStyle(.plain)
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule())
        .shadow(radius: 6, y: 2)
        .padding(.bottom, 24)
    }

    private func tool(_ symbol: String, label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 40, height: 40)
                .background(active ? Color.accentColor.opacity(0.25) : .clear, in: Circle())
        }
        .accessibilityLabel(label)
    }
}
