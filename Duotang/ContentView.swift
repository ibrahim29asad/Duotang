import SwiftUI
import PencilKit
import PhotosUI
import UniformTypeIdentifiers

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
    @StateObject private var canvasController = CanvasController()

    @State private var mode: NoteMode = .handwriting
    @State private var boxSelect = false
    @State private var tool: InkTool = .pen
    @State private var focusedText: UUID?
    @State private var confirmClear = false
    @State private var barDrag: CGSize = .zero
    @State private var photoItem: PhotosPickerItem?
    @State private var importingImage = false
    @State private var pickingPhoto = false

    @AppStorage("penColor3") private var penColorIndex = 0         // Ink (black or white)
    @AppStorage("annotColor2") private var annotColorIndex = 0     // Yellow
    @AppStorage("penEraserWhole") private var penEraserWhole = false
    @AppStorage("annotEraserWhole") private var annotEraserWhole = true
    @AppStorage("paperStyle") private var paperStyle = "auto"     // auto / dark / light
    @Environment(\.colorScheme) private var colorScheme

    /// Automatic follows the iPad's Dark Mode setting.
    private var paperDark: Bool {
        switch paperStyle {
        case "dark": return true
        case "light": return false
        default: return colorScheme == .dark
        }
    }
    @AppStorage("barEdge") private var barEdgeRaw = BarEdge.bottom.rawValue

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
                // Opened from the screen, not from inside the menu (a picker inside a menu won't open).
                .photosPicker(isPresented: $pickingPhoto, selection: $photoItem, matching: .images)
                .onChange(of: photoItem) { _, item in
                    guard let item else { return }
                    Task {
                        if let data = try? await item.loadTransferable(type: Data.self),
                           let image = UIImage(data: data) {
                            placeImage(image)
                        }
                        photoItem = nil
                    }
                }
                .fileImporter(isPresented: $importingImage, allowedContentTypes: [.image]) { result in
                    guard case .success(let url) = result else { return }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
                        placeImage(image)
                    }
                }
                // Ink is the opposite of the paper: flip black/white strokes when the paper changes.
                .onAppear { store.matchInk(toDarkPaper: paperDark) }
                .onChange(of: paperDark) { _, dark in store.matchInk(toDarkPaper: dark) }
                .confirmationDialog("Clear the whole page?", isPresented: $confirmClear, titleVisibility: .visible) {
                    Button("Clear page", role: .destructive) { store.clearPage() }
                } message: {
                    Text("This removes all handwriting, annotations and text boxes.")
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .handwriting:
            ZStack {
                ScrollingCanvas(drawing: $store.drawing,
                                annotations: $store.annotations,
                                textBoxes: $store.textBoxes,
                                images: $store.images,
                                tool: $tool,
                                boxSelect: boxSelect,
                                penColorIndex: penColorIndex,
                                annotColorIndex: annotColorIndex,
                                penEraserWhole: penEraserWhole,
                                annotEraserWhole: annotEraserWhole,
                                paperDark: paperDark,
                                pageWidth: store.pageWidth,
                                inkRevision: store.inkRevision,
                                controller: canvasController,
                                onTextFocus: { id in
                                    focusedText = id
                                    if id == nil { store.removeEmptyTextBoxes() }
                                })
                    .background(Color(uiColor: HandwritingPDF.paperColor(dark: paperDark)).ignoresSafeArea())
                    .ignoresSafeArea(edges: .bottom)

                penBar
            }
        case .latex:
            LaTeXView(store: store)
        case .pdf:
            if let data = store.pdfData, store.hasContent {
                PDFPreview(data: data)
            } else {
                ContentUnavailableView("Nothing to show yet",
                                       systemImage: "doc",
                                       description: Text("Write something in Handwriting mode."))
            }
        }
    }

    /// The tool bar, snapped to whichever edge it was last dragged to.
    private var penBar: some View {
        GeometryReader { geo in
            let edge = BarEdge(rawValue: barEdgeRaw) ?? .bottom
            PenBar(tool: $tool,
                   penColorIndex: $penColorIndex,
                   annotColorIndex: $annotColorIndex,
                   penEraserWhole: $penEraserWhole,
                   annotEraserWhole: $annotEraserWhole,
                   vertical: edge.isVertical,
                   controller: canvasController,
                   onColorPicked: { i in
                       // Recolour the text box you're typing in.
                       if let id = focusedText, let k = store.textBoxes.firstIndex(where: { $0.id == id }) {
                           store.textBoxes[k].colorIndex = i
                       }
                   },
                   onDrag: { barDrag = $0 },
                   onDragEnd: { translation in
                       let start = edge.anchor(in: geo.size)
                       let end = CGPoint(x: start.x + translation.width, y: start.y + translation.height)
                       withAnimation(.spring(duration: 0.35)) {
                           barEdgeRaw = BarEdge.nearest(to: end, in: geo.size).rawValue
                           barDrag = .zero
                       }
                   })
                .fixedSize()
                .offset(barDrag)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge.alignment)
                .padding(16)
        }
    }

    /// Drops a picked image in the middle of what you're looking at, then switches to the
    /// Text & images tool so you can move, resize or caption it straight away.
    private func placeImage(_ image: UIImage) {
        mode = .handwriting
        let center = canvasController.visibleCenter() ?? CGPoint(x: store.pageWidth / 2, y: 200)
        if store.addImage(image, center: center) { tool = .text }
    }

    /// Builds the handwriting PDF (ink, images, text, annotations) and opens the share sheet.
    private func shareHandwriting() {
        let data = HandwritingPDF.render(drawing: store.drawing,
                                         annotations: store.annotations,
                                         texts: store.textBoxes,
                                         images: store.images,
                                         pageWidth: store.pageWidth,
                                         paperDark: paperDark)
        ShareSheet.share(data, named: "Notebook.pdf")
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

                Menu {
                    Button { pickingPhoto = true } label: {
                        Label("From Photos", systemImage: "photo.on.rectangle")
                    }
                    Button { importingImage = true } label: {
                        Label("From Files", systemImage: "folder")
                    }
                } label: {
                    Label("Add image", systemImage: "photo.badge.plus")
                }

                Button(action: shareHandwriting) {
                    Label("Export handwriting as PDF", systemImage: "square.and.arrow.up")
                }

                Menu {
                    Picker("Paper", selection: $paperStyle) {
                        Label("Automatic (match iPad)", systemImage: "circle.lefthalf.filled").tag("auto")
                        Label("Dark", systemImage: "moon").tag("dark")
                        Label("Light", systemImage: "sun.max").tag("light")
                    }
                } label: {
                    Label("Paper", systemImage: "doc.richtext")
                }

                Button("Clear", role: .destructive) {
                    confirmClear = true
                }
            case .latex:
                if let url = store.texURL {
                    Button {
                        // The .tex plus the image files it refers to, so it compiles as-is.
                        ShareSheet.present([url] + store.images.map { ImageStore.url($0.file) })
                    } label: {
                        Label("Export .tex", systemImage: "square.and.arrow.up")
                    }
                }
            case .pdf:
                if let url = store.pdfURL {
                    Button { ShareSheet.present(url) } label: {
                        Label("Export PDF", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
    }
}

#Preview {
    ContentView()
}
