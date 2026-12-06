import SwiftUI
import PDFKit
import UniformTypeIdentifiers

// MARK: - Page side bar

/// Every page of the note, top to bottom. Tap to jump; long-press to add or delete pages.
struct PageSidebar: View {
    @ObservedObject var store: DrawingStore
    let currentPage: Int
    let paperDark: Bool
    var onSelect: (Int) -> Void

    @State private var importingPDF = false
    @State private var insertAt = 0
    @State private var importFailed = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 16) {
                    ForEach(Array(store.pages.enumerated()), id: \.element.id) { index, page in
                        PageThumb(store: store, index: index, page: page, paperDark: paperDark,
                                  current: index == currentPage)
                            .id(page.id)
                            .onTapGesture { onSelect(index) }
                            .contextMenu { pageMenu(index) }
                    }
                    Button {
                        store.insertPages([.written()], at: store.pages.count)
                        onSelect(store.pages.count - 1)
                    } label: {
                        Label("Add Page", systemImage: "plus")
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
                .padding(12)
            }
            .onChange(of: currentPage) { _, k in
                guard store.pages.indices.contains(k) else { return }
                withAnimation { proxy.scrollTo(store.pages[k].id, anchor: .center) }
            }
        }
        .background(Color(uiColor: .secondarySystemBackground))
        .fileImporter(isPresented: $importingPDF, allowedContentTypes: [.pdf]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if store.insertPDF(from: url, at: insertAt) { onSelect(insertAt) } else { importFailed = true }
        }
        .alert("Couldn't open that PDF", isPresented: $importFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    @ViewBuilder
    private func pageMenu(_ index: Int) -> some View {
        Button { store.insertPages([.written()], at: index); onSelect(index) } label: {
            Label("New Page Before", systemImage: "arrow.up.doc")
        }
        Button { store.insertPages([.written()], at: index + 1); onSelect(index + 1) } label: {
            Label("New Page After", systemImage: "arrow.down.doc")
        }
        Button { insertAt = index + 1; importingPDF = true } label: {
            Label("Insert PDF After…", systemImage: "doc.badge.plus")
        }
        Divider()
        Button(role: .destructive) { store.deletePage(at: index) } label: {
            Label("Delete Page", systemImage: "trash")
        }
    }
}

/// One page preview, with its number and what kind of page it is.
struct PageThumb: View {
    @ObservedObject var store: DrawingStore
    let index: Int
    let page: NotePage
    let paperDark: Bool
    let current: Bool

    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: 4) {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Rectangle().fill(Color(uiColor: HandwritingPDF.paperColor(dark: paperDark)))
                }
            }
            .aspectRatio(PageMetrics.size.width / PageMetrics.size.height, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(current ? Color.accentColor : Color.gray.opacity(0.4), lineWidth: current ? 3 : 1)
            )

            HStack(spacing: 4) {
                Text("\(index + 1)").font(.caption.weight(.semibold))
                if page.isWritten {
                    if let n = store.sectionNumber(forPage: index) {
                        Text("LaTeX \(n)")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color(uiColor: PenBar.nyuPurple).opacity(0.25), in: Capsule())
                    }
                } else {
                    Label("PDF", systemImage: "paperclip")
                        .font(.caption2.weight(.semibold))
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(.secondary)
                }
            }
        }
        // Redraw shortly after changes stop (not on every stroke).
        .task(id: "\(page.id)-\(index)-\(store.contentRevision)-\(paperDark)") {
            try? await Task.sleep(for: .milliseconds(image == nil ? 0 : 400))
            guard !Task.isCancelled else { return }
            image = HandwritingPDF.thumbnail(PageContent(store: store, paperDark: paperDark), slot: index, width: 120)
        }
    }
}

// MARK: - Export screen

/// One piece of the exported PDF.
struct ExportPart: Identifiable {
    enum Kind {
        case attachment(slots: [Int])   // uploaded-PDF pages, with your ink on them
        case section(Int)               // a LaTeX section
        case blank                      // an empty page you added
    }
    let id = UUID()
    var kind: Kind
    var included = true

    var isBlank: Bool { if case .blank = kind { return true } else { return false } }
    var isAttachment: Bool { if case .attachment = kind { return true } else { return false } }
}

/// Lists everything in page order — attachment pages and LaTeX sections — with tick boxes,
/// "+ Blank page" between parts, and exports one combined PDF (or the ticked LaTeX as .tex).
struct ExportComposer: View {
    @ObservedObject var store: DrawingStore
    let paperDark: Bool
    @Environment(\.dismiss) private var dismiss

    @State private var parts: [ExportPart] = []
    @State private var preset = Preset.everything
    @State private var loading = true

    enum Preset: String, CaseIterable, Identifiable {
        case everything = "Everything in order"
        case latexOnly = "LaTeX only"
        var id: Self { self }
    }

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    ProgressView("Reading your pages…")
                } else if parts.isEmpty {
                    ContentUnavailableView("Nothing to export", systemImage: "doc",
                                           description: Text("Write on a page or upload a PDF first."))
                } else {
                    list
                }
            }
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button("Export .tex") { exportTeX() }
                        .disabled(!parts.contains { $0.included && !$0.isAttachment && !$0.isBlank })
                    Button("Export PDF") { exportPDF() }
                        .bold()
                        .disabled(!parts.contains { $0.included })
                }
            }
        }
        .task {
            await store.compile()
            parts = defaultParts()
            loading = false
        }
    }

    private var list: some View {
        List {
            Section {
                Picker("Include", selection: $preset) {
                    ForEach(Preset.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: preset) { _, p in
                    for i in parts.indices where parts[i].isAttachment { parts[i].included = (p == .everything) }
                }
            } footer: {
                Text("Untick any part to leave it out. LaTeX comes only from your own written pages; each run of them is its own section.")
            }

            Section("In this order") {
                addBlankButton(at: 0)
                ForEach(Array(parts.enumerated()), id: \.element.id) { i, part in
                    row(i, part)
                    addBlankButton(at: i + 1)
                }
            }
        }
    }

    private func row(_ i: Int, _ part: ExportPart) -> some View {
        HStack(spacing: 12) {
            Button {
                parts[i].included.toggle()
            } label: {
                Image(systemName: part.included ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(part.included ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)

            Image(systemName: icon(part)).frame(width: 24).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title(part)).font(.body.weight(.medium))
                Text(subtitle(part)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if part.isBlank {
                Button(role: .destructive) { parts.remove(at: i) } label: {
                    Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                }
                .buttonStyle(.plain)
            }
        }
        .opacity(part.included ? 1 : 0.5)
    }

    private func addBlankButton(at index: Int) -> some View {
        Button {
            parts.insert(ExportPart(kind: .blank), at: index)
        } label: {
            Label("Blank page here", systemImage: "plus")
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .buttonStyle(.borderless)
        .listRowSeparator(.hidden)
    }

    private func icon(_ part: ExportPart) -> String {
        switch part.kind {
        case .attachment: return "paperclip"
        case .section: return "function"
        case .blank: return "doc"
        }
    }

    private func title(_ part: ExportPart) -> String {
        switch part.kind {
        case .attachment(let slots): return slots.count == 1 ? "Attachment page" : "Attachment pages"
        case .section(let id): return "LaTeX section \(id)"
        case .blank: return "Blank page"
        }
    }

    private func subtitle(_ part: ExportPart) -> String {
        switch part.kind {
        case .attachment(let slots):
            guard let a = slots.first, let b = slots.last else { return "" }
            return a == b ? "Page \(a + 1), with your ink" : "Pages \(a + 1)–\(b + 1), with your ink"
        case .section(let id):
            return store.sections.first { $0.id == id }?.title ?? ""
        case .blank:
            return "An empty page"
        }
    }

    /// Page order: each run of attachment pages, and each run of written pages as its LaTeX section.
    private func defaultParts() -> [ExportPart] {
        var result: [ExportPart] = []
        var attachRun: [Int] = []
        func flush() {
            if !attachRun.isEmpty { result.append(ExportPart(kind: .attachment(slots: attachRun))) }
            attachRun = []
        }
        var sectionIndex = 0
        var i = 0
        while i < store.pages.count {
            if store.pages[i].isWritten {
                flush()
                let runs = store.writtenRuns
                if sectionIndex < runs.count {
                    let id = sectionIndex + 1
                    if let s = store.sections.first(where: { $0.id == id }), !s.isEmpty {
                        result.append(ExportPart(kind: .section(id)))
                    }
                    i = runs[sectionIndex].upperBound + 1
                    sectionIndex += 1
                    continue
                }
            } else {
                attachRun.append(i)
            }
            i += 1
        }
        flush()
        return result
    }

    private func exportPDF() {
        let content = PageContent(store: store, paperDark: paperDark)
        let out = PDFDocument()
        for part in parts where part.included {
            switch part.kind {
            case .attachment(let slots):
                PDFBuilder.append(HandwritingPDF.render(content, slots: slots), to: out)
            case .section(let id):
                if let s = store.sections.first(where: { $0.id == id }) {
                    PDFBuilder.append(PDFBuilder.render(rows: s.rows, texts: s.texts, images: s.images,
                                                        pageWidth: store.pageWidth), to: out)
                }
            case .blank:
                PDFBuilder.append(PDFBuilder.blankPage(), to: out)
            }
        }
        guard let data = out.dataRepresentation() else { return }
        ShareSheet.share(data, named: "Notebook.pdf")   // opens over this screen; Cancel when done
    }

    /// The ticked LaTeX sections as one .tex (with any blank pages you added between them),
    /// plus the image files it uses.
    private func exportTeX() {
        var chosen: [LatexSection] = []
        var blankBefore: [Int: Int] = [:]
        var pendingBlanks = 0
        for part in parts where part.included {
            switch part.kind {
            case .blank:
                pendingBlanks += 1
            case .section(let id):
                if let s = store.sections.first(where: { $0.id == id }) {
                    if pendingBlanks > 0 { blankBefore[chosen.count] = pendingBlanks }
                    pendingBlanks = 0
                    chosen.append(s)
                }
            case .attachment:
                break   // attachments aren't LaTeX
            }
        }
        let tex = LaTeXDocument.document(sections: chosen, pageWidth: store.pageWidth,
                                         blankBefore: blankBefore, blankAfter: pendingBlanks)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Notebook.tex")
        guard (try? tex.write(to: url, atomically: true, encoding: .utf8)) != nil else { return }
        let imageFiles = chosen.flatMap(\.images).map { ImageStore.url($0.file) }
        ShareSheet.present([url] + imageFiles)
    }
}
