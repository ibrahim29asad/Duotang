import SwiftUI
import UniformTypeIdentifiers

/// Where you can go from the library.
enum LibraryRoute: Hashable {
    case folder(UUID)
    case note(UUID)
}

// MARK: - App root: the library

struct ContentView: View {
    @StateObject private var library = LibraryStore()
    @State private var path: [LibraryRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            LibraryGrid(library: library, folderID: nil, path: $path)
                .navigationDestination(for: LibraryRoute.self) { route in
                    switch route {
                    case .folder(let id):
                        LibraryGrid(library: library, folderID: id, path: $path)
                    case .note(let id):
                        NoteEditor(noteID: id, library: library)
                    }
                }
        }
    }
}

// MARK: - Library grid (top level, or inside a folder)

struct LibraryGrid: View {
    @ObservedObject var library: LibraryStore
    let folderID: UUID?
    @Binding var path: [LibraryRoute]

    @State private var selecting = false
    @State private var selection: Set<UUID> = []
    @State private var confirmDeleteNotes = false

    @State private var newFolderName = ""
    @State private var showingNewFolder = false

    @State private var renamingNote: NoteMeta?
    @State private var renamingFolder: NoteFolder?
    @State private var renameText = ""

    @State private var folderToDelete: NoteFolder?

    @State private var importingPDF = false
    @State private var importFailed = false

    private let columns = [GridItem(.adaptive(minimum: 180, maximum: 230), spacing: 28)]

    /// Main page: every note. Inside a folder: just that folder's notes.
    private var notes: [NoteMeta] { folderID == nil ? library.allNotes : library.notes(in: folderID) }
    private var allSelected: Bool { !notes.isEmpty && selection.count == notes.count }

    // Split into small pieces: one long modifier chain is too much for the Swift compiler.
    var body: some View {
        dialogs(alerts(page))
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                folderSection
                noteSection
            }
            .padding(28)
        }
        .navigationTitle(screenTitle)
        .toolbar { toolbar }
        .onChange(of: selecting) { _, on in if !on { selection = [] } }
        .fileImporter(isPresented: $importingPDF, allowedContentTypes: [.pdf]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let note = library.importPDF(from: url, into: folderID) {
                path.append(.note(note.id))
            } else {
                importFailed = true
            }
        }
        .alert("Couldn't open that PDF", isPresented: $importFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private var screenTitle: String {
        if let id = folderID, let folder = library.folder(id) { return folder.name }
        return "Notes"
    }

    private var showsFolders: Bool { folderID == nil && !library.folders.isEmpty }

    @ViewBuilder
    private var folderSection: some View {
        if showsFolders {
            sectionTitle("Folders")
            LazyVGrid(columns: columns, alignment: .leading, spacing: 28) {
                ForEach(library.folders) { folder in
                    folderCard(folder)
                }
            }
            sectionTitle("Notes")
        }
    }

    private func folderCard(_ folder: NoteFolder) -> some View {
        FolderCard(folder: folder, count: library.count(in: folder.id))
            .onTapGesture { if !selecting { path.append(.folder(folder.id)) } }
            .contextMenu {
                Button { renameText = folder.name; renamingFolder = folder } label: {
                    Label("Rename", systemImage: "pencil")
                }
                Button(role: .destructive) { folderToDelete = folder } label: {
                    Label("Delete Folder", systemImage: "trash")
                }
            }
    }

    @ViewBuilder
    private var noteSection: some View {
        if notes.isEmpty {
            ContentUnavailableView("No notes yet", systemImage: "square.and.pencil",
                                   description: Text("Tap the pencil-and-paper button to start one."))
                .frame(maxWidth: .infinity)
                .padding(.top, 60)
        } else {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 28) {
                ForEach(notes) { note in
                    noteCard(note)
                }
            }
        }
    }

    private func noteCard(_ note: NoteMeta) -> some View {
        let picture = library.thumbnail(for: note.id)
        let ticked = selection.contains(note.id)
        // On the main page, show which folder a note lives in.
        let badge: String? = folderID == nil ? note.folderID.flatMap { library.folder($0)?.name } : nil
        return NoteCard(note: note, thumbnail: picture, folderName: badge, selecting: selecting, selected: ticked)
            .id("\(note.id)-\(library.thumbnailVersion)")
            .onTapGesture { tap(note) }
            .contextMenu { noteMenu(note) }
    }

    // MARK: Pop-ups

    private var renamingNoteShown: Binding<Bool> {
        Binding(get: { renamingNote != nil }, set: { if !$0 { renamingNote = nil } })
    }
    private var renamingFolderShown: Binding<Bool> {
        Binding(get: { renamingFolder != nil }, set: { if !$0 { renamingFolder = nil } })
    }
    private var folderDeleteShown: Binding<Bool> {
        Binding(get: { folderToDelete != nil }, set: { if !$0 { folderToDelete = nil } })
    }
    private var deleteNotesTitle: String {
        selection.count == 1 ? "Delete 1 note?" : "Delete \(selection.count) notes?"
    }
    private var deleteFolderTitle: String {
        "Delete “" + (folderToDelete?.name ?? "") + "”?"
    }

    private func alerts<V: View>(_ view: V) -> some View {
        view
            .alert("New Folder", isPresented: $showingNewFolder) {
                TextField("Folder name", text: $newFolderName)
                Button("Create") { createFolder() }
                Button("Cancel", role: .cancel) { newFolderName = "" }
            }
            .alert("Rename Note", isPresented: renamingNoteShown) {
                TextField("Title", text: $renameText)
                Button("Save") { saveNoteName() }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Rename Folder", isPresented: renamingFolderShown) {
                TextField("Name", text: $renameText)
                Button("Save") { saveFolderName() }
                Button("Cancel", role: .cancel) {}
            }
    }

    private func dialogs<V: View>(_ view: V) -> some View {
        view
            .confirmationDialog(deleteNotesTitle, isPresented: $confirmDeleteNotes, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { deleteSelectedNotes() }
            } message: {
                Text("This can't be undone.")
            }
            .confirmationDialog(deleteFolderTitle, isPresented: folderDeleteShown, titleVisibility: .visible) {
                Button("Delete Folder, Keep Notes") { deleteFolder(keepingNotes: true) }
                Button("Delete Folder and Its Notes", role: .destructive) { deleteFolder(keepingNotes: false) }
            }
    }

    private func createFolder() {
        library.createFolder(named: newFolderName)
        newFolderName = ""
    }

    private func saveNoteName() {
        if let n = renamingNote { library.rename(note: n.id, to: renameText) }
    }

    private func saveFolderName() {
        if let f = renamingFolder { library.rename(folder: f.id, to: renameText) }
    }

    private func deleteSelectedNotes() {
        library.delete(notes: selection)
        selection = []
        selecting = false
    }

    private func deleteFolder(keepingNotes: Bool) {
        if let f = folderToDelete { library.delete(folder: f.id, keepingNotes: keepingNotes) }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.title3.bold()).foregroundStyle(.secondary)
    }

    private func tap(_ note: NoteMeta) {
        if selecting {
            if selection.contains(note.id) { selection.remove(note.id) } else { selection.insert(note.id) }
        } else {
            path.append(.note(note.id))
        }
    }

    @ViewBuilder
    private func noteMenu(_ note: NoteMeta) -> some View {
        Button { renameText = note.title; renamingNote = note } label: {
            Label("Rename", systemImage: "pencil")
        }
        moveMenu(for: [note.id])
        Button(role: .destructive) {
            selection = [note.id]
            confirmDeleteNotes = true
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    /// "Move to…" with every folder, plus taking notes out of folders.
    private func moveMenu(for ids: Set<UUID>) -> some View {
        Menu {
            Button { library.move(ids, to: nil); finishMove() } label: {
                Label("No Folder", systemImage: "tray.and.arrow.up")
            }
            ForEach(library.folders.filter { $0.id != folderID }) { folder in
                Button { library.move(ids, to: folder.id); finishMove() } label: {
                    Label(folder.name, systemImage: "folder")
                }
            }
            Divider()
            Button {
                let folder = library.createFolder(named: "New Folder")
                library.move(ids, to: folder.id)
                finishMove()
            } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }
        } label: {
            Label("Move to…", systemImage: "folder")
        }
    }

    private func finishMove() {
        selection = []
        selecting = false
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if selecting {
                Button(allSelected ? "Deselect All" : "Select All") {
                    selection = allSelected ? [] : Set(notes.map(\.id))
                }
                moveMenu(for: selection)
                    .disabled(selection.isEmpty)
                Button(role: .destructive) { confirmDeleteNotes = true } label: {
                    Label("Delete", systemImage: "trash")
                }
                .disabled(selection.isEmpty)
                Button("Done") { selecting = false }
                    .bold()
            } else {
                if folderID == nil {
                    Button { showingNewFolder = true } label: {
                        Label("New Folder", systemImage: "folder.badge.plus")
                    }
                }
                Button { importingPDF = true } label: {
                    Label("Import PDF", systemImage: "doc.badge.plus")
                }
                Button("Select") { selection = []; selecting = true }
                    .disabled(notes.isEmpty)
                Button {
                    let note = library.createNote(in: folderID)
                    path.append(.note(note.id))
                } label: {
                    Label("New Note", systemImage: "square.and.pencil")
                }
            }
        }
    }
}

// MARK: - Cards

struct NoteCard: View {
    let note: NoteMeta
    let thumbnail: UIImage?
    var folderName: String? = nil
    let selecting: Bool
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Rectangle()
                            .fill(Color(uiColor: .secondarySystemBackground))
                            .overlay(Image(systemName: "doc.text").font(.largeTitle).foregroundStyle(.tertiary))
                    }
                }
                .aspectRatio(PageMetrics.size.width / PageMetrics.size.height, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(selected ? Color.accentColor : Color.gray.opacity(0.35), lineWidth: selected ? 3 : 1)
                )
                .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
                .overlay(alignment: .topLeading) {
                    if let folderName {
                        Label(folderName, systemImage: "folder.fill")
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color(uiColor: PenBar.nyuPurple).opacity(0.9), in: Capsule())
                            .padding(8)
                            .padding(.trailing, selecting ? 36 : 0)   // leave room for the tick
                    }
                }

                if selecting {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                        .background(Circle().fill(.background).padding(2))
                        .padding(8)
                }
            }

            Text(note.title)
                .font(.headline)
                .lineLimit(2)
            Text(note.created, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}

struct FolderCard: View {
    let folder: NoteFolder
    let count: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(uiColor: PenBar.nyuPurple).opacity(0.18))
                .overlay(
                    Image(systemName: "folder.fill")
                        .font(.system(size: 54))
                        .foregroundStyle(Color(uiColor: PenBar.nyuPurple))
                )
                .aspectRatio(1.3, contentMode: .fit)
            Text(folder.name)
                .font(.headline)
                .lineLimit(1)
            Text("\(count) note\(count == 1 ? "" : "s")")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}

#Preview {
    ContentView()
}
