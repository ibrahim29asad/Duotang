import SwiftUI
import PencilKit

// MARK: - Modes

enum NoteMode: String, CaseIterable, Identifiable {
    case handwriting = "Handwriting"
    case latex = "LaTeX"
    case pdf = "PDF"
    var id: Self { self }
}

// MARK: - Main screen

struct ContentView: View {
    @StateObject private var store = DrawingStore()
    @State private var mode: NoteMode = .handwriting
    @State private var boxSelect = false
    @State private var isErasing = false
    @AppStorage("inkColor") private var colorIndex = 0
    @StateObject private var canvasController = CanvasController()

    var body: some View {
        NavigationStack {
            content
                .overlay {
                    if store.isCompiling {
                        ProgressView("Compiling…")
                            .padding(20)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
                // Every time you switch away from the handwriting, it recompiles from the
                // current strokes, so anything you moved shows up in the LaTeX and PDF.
                .onChange(of: mode) { _, newMode in
                    boxSelect = false
                    if newMode != .handwriting {
                        Task { await store.compile() }
                    }
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .handwriting:
            ScrollingCanvas(drawing: $store.drawing,
                            boxSelect: boxSelect,
                            isErasing: $isErasing,
                            inkColor: PenBar.colors[min(colorIndex, PenBar.colors.count - 1)],
                            controller: canvasController)
                .ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .bottom) {
                    PenBar(isErasing: $isErasing, colorIndex: $colorIndex, controller: canvasController)
                }
        case .latex:
            LaTeXView(store: store)
        case .pdf:
            if let data = store.pdfData, !store.rows.isEmpty {
                PDFPreview(data: data)
            } else {
                ContentUnavailableView("Nothing to show yet",
                                       systemImage: "doc",
                                       description: Text("Write something in Handwriting mode."))
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("Mode", selection: $mode) {
                ForEach(NoteMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 360)
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            switch mode {
            case .handwriting:
                Toggle(isOn: $boxSelect) {
                    Label("Box select", systemImage: "rectangle.dashed")
                }
                .toggleStyle(.button)

                Button {
                    mode = .latex          // onChange above runs the model
                } label: {
                    Label("Convert", systemImage: "function")
                }

                Button("Clear", role: .destructive) {
                    store.drawing = PKDrawing()
                }
            case .latex:
                if let url = store.texURL {
                    ShareLink(item: url) { Label("Export .tex", systemImage: "square.and.arrow.up") }
                }
            case .pdf:
                if let url = store.pdfURL {
                    ShareLink(item: url) { Label("Export PDF", systemImage: "square.and.arrow.up") }
                }
            }
        }
    }
}

#Preview {
    ContentView()
}
