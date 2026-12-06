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

// MARK: - One note

/// The note screen: handwriting / LaTeX / PDF for one note from the library.
struct NoteEditor: View {
    let noteID: UUID
    @ObservedObject var library: LibraryStore
    @StateObject private var store: DrawingStore
    @StateObject private var canvasController = CanvasController()
    @Environment(\.scenePhase) private var scenePhase

    init(noteID: UUID, library: LibraryStore) {
        self.noteID = noteID
        self.library = library
        _store = StateObject(wrappedValue: DrawingStore(directory: library.directory(for: noteID), noteID: noteID))
    }

    /// The note's name (rename it from the library: long-press the note).
    private var title: String { library.note(noteID)?.title ?? "" }

    @State private var mode: NoteMode = .handwriting
    @State private var boxSelect = false
    @State private var tool: InkTool = .pen
    @State private var focusedText: UUID?
    @State private var textStyle = TextStyle()       // under the cursor, for the format bar
    @State private var textAlign: TextAlign = .left
    @State private var barDrag: CGSize = .zero
    @State private var photoItem: PhotosPickerItem?
    @State private var importingImage = false
    @State private var pickingPhoto = false
    @State private var showPages = true
    @State private var currentPage = 0
    @State private var exporting = false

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
        content
                .overlay {
                    if store.isCompiling {
                        ProgressView("Compiling…")
                            .padding(20)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                .navigationTitle(title)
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
                .sheet(isPresented: $exporting) {
                    ExportComposer(store: store, paperDark: paperDark)
                }
                // Leaving the note (or the app) saves it and refreshes its preview in the library.
                .onDisappear { library.noteClosed(noteID, store: store, paperDark: paperDark) }
                .onChange(of: scenePhase) { _, phase in
                    if phase != .active { library.noteClosed(noteID, store: store, paperDark: paperDark) }
                }
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .handwriting:
            HStack(spacing: 0) {
                if showPages {
                    PageSidebar(store: store, currentPage: currentPage, paperDark: paperDark) { k in
                        canvasController.scroll(toPage: k)
                    }
                    .frame(width: 150)
                    Divider()
                }
                canvasArea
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

    /// The page itself, with the tool bar floating over it.
    private var canvasArea: some View {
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
                            pages: store.pages,
                            attachmentFolder: store.attachmentsFolder,
                            controller: canvasController,
                            onTextFocus: { id in
                                focusedText = id
                                if id == nil { store.removeEmptyTextBoxes() }
                            },
                            onTextStyle: { textStyle = $0; textAlign = $1 },
                            onVisiblePage: { currentPage = $0 })
                .background(Color(uiColor: HandwritingPDF.paperColor(dark: paperDark)).ignoresSafeArea())
                .ignoresSafeArea(edges: .bottom)

            penBar

            if focusedText != nil {
                TextFormatBar(style: textStyle, align: textAlign, controller: canvasController)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: focusedText != nil)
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
                       // Recolour the selected text (or the whole box) you're typing in.
                       if focusedText != nil { canvasController.styleText { $0.color = i } }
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
        let data = HandwritingPDF.render(PageContent(store: store, paperDark: paperDark))
        ShareSheet.share(data, named: "Notebook.pdf")
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if mode == .handwriting {
                Button { withAnimation { showPages.toggle() } } label: {
                    Label("Pages", systemImage: "sidebar.left")
                }
            }
        }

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

                Menu {
                    Button { exporting = true } label: {
                        Label("Export with LaTeX…", systemImage: "function")
                    }
                    Button(action: shareHandwriting) {
                        Label("Pages as They Look", systemImage: "doc.richtext")
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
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
