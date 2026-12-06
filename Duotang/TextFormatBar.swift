import SwiftUI

/// Shown above the page while you type in a text box: font, size, bold / italic / underline /
/// strikethrough and alignment. Changes the selected text, or the whole box when nothing is
/// selected. Colour comes from the pen bar's swatches as before.
struct TextFormatBar: View {
    let style: TextStyle
    let align: TextAlign
    let controller: CanvasController

    var body: some View {
        HStack(spacing: 6) {
            fontMenu
            divider
            sizeControls
            divider
            toggle("bold", \.bold)
            toggle("italic", \.italic)
            toggle("underline", \.underline)
            toggle("strikethrough", \.strike)
            divider
            ForEach(TextAlign.allCases, id: \.self) { a in
                button(a.symbol, on: align == a) { controller.alignText(a) }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(PenBar.nyuPurple.swiftUI.opacity(0.5), lineWidth: 1))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
    }

    private var fontMenu: some View {
        Menu {
            ForEach(TextFonts.choices, id: \.key) { choice in
                Button {
                    controller.styleText { $0.font = choice.key }
                } label: {
                    if choice.key == style.font {
                        Label(choice.name, systemImage: "checkmark")
                    } else {
                        Text(choice.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(TextFonts.name(style.font))
                    .font(Font(TextFonts.font(TextStyle(font: style.font, size: 16)) as CTFont))
                    .lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .frame(minWidth: 120, alignment: .leading)
            .padding(.horizontal, 8)
            .frame(height: 34)
        }
    }

    private var sizeControls: some View {
        HStack(spacing: 2) {
            button("minus", on: false) { step(-1) }
            Menu {
                ForEach(TextStyle.sizes, id: \.self) { size in
                    Button("\(Int(size))") { controller.styleText { $0.size = size } }
                }
            } label: {
                Text("\(Int(style.size))")
                    .monospacedDigit()
                    .frame(width: 34, height: 34)
            }
            button("plus", on: false) { step(1) }
        }
    }

    /// Next size up or down the list.
    private func step(_ d: Int) {
        let sizes = TextStyle.sizes
        let current = style.size
        let next: CGFloat
        if d > 0 {
            next = sizes.first { $0 > current } ?? sizes.last!
        } else {
            next = sizes.last { $0 < current } ?? sizes.first!
        }
        controller.styleText { $0.size = next }
    }

    private var divider: some View {
        Divider().frame(height: 22)
    }

    /// Turns a style on or off for the whole selection (mixed selections all switch the same way).
    private func toggle(_ symbol: String, _ key: WritableKeyPath<TextStyle, Bool>) -> some View {
        let on = style[keyPath: key]
        return button(symbol, on: on) { controller.styleText { $0[keyPath: key] = !on } }
    }

    private func button(_ symbol: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 34, height: 34)
                .foregroundStyle(on ? Color.white : Color.primary)
                .background(on ? PenBar.nyuPurple.swiftUI : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

extension UIColor {
    var swiftUI: Color { Color(uiColor: self) }
}
