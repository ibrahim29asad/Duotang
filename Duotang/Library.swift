import SwiftUI
import UIKit
import Combine

struct NoteFolder: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var created = Date()
}

struct NoteMeta: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var created = Date()
    var modified = Date()
    var folderID: UUID?
}

/// The library: which notes and folders exist. Each note's content lives in its own folder,
/// Documents/Notes/<id>/, with a first-page preview saved as thumb.jpg.
@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var folders: [NoteFolder] = []
    @Published private(set) var notes: [NoteMeta] = []
    /// Bumped when a preview is redrawn, so cards refresh.
    @Published private(set) var thumbnailVersion = 0

    private static let docs = AppFolders.root          // iCloud when available, else the iPad
    private static let notesFolder = docs.appendingPathComponent("Notes", isDirectory: true)
    private static let libraryURL = notesFolder.appendingPathComponent("library.json")

    private struct Saved: Codable {
        var folders: [NoteFolder]
        var notes: [NoteMeta]
    }

    private var thumbnails: [UUID: UIImage] = [:]

    init() {
        try? FileManager.default.createDirectory(at: Self.notesFolder, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: Self.libraryURL),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            folders = saved.folders
            notes = saved.notes
        } else {
            importOriginalNotebook()
        }
    }

    // MARK: Lookups

    func directory(for id: UUID) -> URL {
        Self.notesFolder.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func thumbnailURL(for id: UUID) -> URL {
        directory(for: id).appendingPathComponent("thumb.jpg")
    }

    func note(_ id: UUID) -> NoteMeta? { notes.first { $0.id == id } }
    func folder(_ id: UUID) -> NoteFolder? { folders.first { $0.id == id } }

    /// Notes in a folder (nil = not in any folder), newest change first.
    func notes(in folderID: UUID?) -> [NoteMeta] {
        notes.filter { $0.folderID == folderID }.sorted { $0.modified > $1.modified }
    }

    /// Every note, in or out of folders, newest change first (the main library page).
    var allNotes: [NoteMeta] { notes.sorted { $0.modified > $1.modified } }

    func count(in folderID: UUID) -> Int { notes.filter { $0.folderID == folderID }.count }

    func thumbnail(for id: UUID) -> UIImage? {
        if let hit = thumbnails[id] { return hit }
        guard let image = UIImage(contentsOfFile: thumbnailURL(for: id).path) else { return nil }
        thumbnails[id] = image
        return image
    }

    // MARK: Notes

    func createNote(in folderID: UUID?) -> NoteMeta {
        let now = Date()
        let title = "Note " + now.formatted(.dateTime.month(.abbreviated).day().year())
        let note = NoteMeta(title: title, created: now, modified: now, folderID: folderID)
        try? FileManager.default.createDirectory(at: directory(for: note.id), withIntermediateDirectories: true)
        notes.append(note)
        save()
        return note
    }

    /// Makes a new note from an uploaded PDF: one attachment page per PDF page.
    func importPDF(from url: URL, into folderID: UUID?) -> NoteMeta? {
        var note = createNote(in: folderID)
        let dir = directory(for: note.id)
        let folder = dir.appendingPathComponent(DrawingStore.Files.attachments, isDirectory: true)
        guard let imported = AttachmentStore.importPDF(from: url, into: folder) else {
            delete(notes: [note.id])
            return nil
        }
        let pages = (0..<imported.pages).map { NotePage.attachment(imported.file, page: $0) }
        if let data = try? JSONEncoder().encode(pages) {
            try? data.write(to: dir.appendingPathComponent(DrawingStore.Files.pages), options: .atomic)
        }
        note.title = url.deletingPathExtension().lastPathComponent
        rename(note: note.id, to: note.title)
        return note
    }

    func rename(note id: UUID, to title: String) {
        guard let i = notes.firstIndex(where: { $0.id == id }) else { return }
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        notes[i].title = clean.isEmpty ? "Untitled" : title
        save()
    }

    func move(_ ids: Set<UUID>, to folderID: UUID?) {
        for i in notes.indices where ids.contains(notes[i].id) { notes[i].folderID = folderID }
        save()
    }

    /// Deletes notes, their saved content, their images and their previews.
    func delete(notes ids: Set<UUID>) {
        for id in ids {
            let dir = directory(for: id)
            let imagesFile = dir.appendingPathComponent(DrawingStore.Files.images)
            if let data = try? Data(contentsOf: imagesFile),
               let images = try? JSONDecoder().decode([ImageBox].self, from: data) {
                for img in images { ImageStore.delete(img.file) }
            }
            try? FileManager.default.removeItem(at: dir)
            thumbnails[id] = nil
            UserDefaults.standard.removeObject(forKey: "inkMatchesDarkPaper-\(id.uuidString)")
        }
        notes.removeAll { ids.contains($0.id) }
        save()
    }

    /// Called when you leave a note: saves it and, if it changed, refreshes its preview and date.
    func noteClosed(_ id: UUID, store: DrawingStore, paperDark: Bool) {
        store.saveNow()
        let missing = !FileManager.default.fileExists(atPath: thumbnailURL(for: id).path)
        guard store.isDirty || missing else { return }

        let image = HandwritingPDF.thumbnail(PageContent(store: store, paperDark: paperDark), slot: 0, width: 360)
        if let data = image.jpegData(compressionQuality: 0.8) {
            try? data.write(to: thumbnailURL(for: id), options: .atomic)
            thumbnails[id] = image
            thumbnailVersion += 1
        }
        if store.isDirty, let i = notes.firstIndex(where: { $0.id == id }) {
            notes[i].modified = Date()
            save()
        }
        store.markClean()
    }

    // MARK: Folders

    @discardableResult
    func createFolder(named name: String) -> NoteFolder {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = NoteFolder(name: clean.isEmpty ? "New Folder" : clean)
        folders.append(folder)
        save()
        return folder
    }

    func rename(folder id: UUID, to name: String) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { folders[i].name = clean }
        save()
    }

    /// Deletes a folder. Its notes either move out to the main library or are deleted too.
    func delete(folder id: UUID, keepingNotes: Bool) {
        let inside = Set(notes.filter { $0.folderID == id }.map(\.id))
        if keepingNotes {
            move(inside, to: nil)
        } else {
            delete(notes: inside)
        }
        folders.removeAll { $0.id == id }
        save()
    }

    // MARK: Saving

    private func save() {
        if let data = try? JSONEncoder().encode(Saved(folders: folders, notes: notes)) {
            try? data.write(to: Self.libraryURL, options: .atomic)
        }
    }

    /// First launch with the library: move the original single notebook in as "My first note".
    private func importOriginalNotebook() {
        let fm = FileManager.default
        let old = DrawingStore.Files.all.map { Self.docs.appendingPathComponent($0) }
        guard old.contains(where: { fm.fileExists(atPath: $0.path) }) else {
            save()
            return
        }
        let created = (try? fm.attributesOfItem(atPath: old[0].path)[.creationDate] as? Date) ?? Date()
        let note = NoteMeta(title: "My first note", created: created, modified: Date(), folderID: nil)
        let dir = directory(for: note.id)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, url) in zip(DrawingStore.Files.all, old) where fm.fileExists(atPath: url.path) {
            try? fm.moveItem(at: url, to: dir.appendingPathComponent(name))
        }
        notes = [note]
        save()
    }
}
