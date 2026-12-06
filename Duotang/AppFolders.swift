import Foundation

/// Where the app keeps your notes: your iCloud Drive (the app's own private iCloud folder) when
/// you're signed in to iCloud and the iCloud capability is on; otherwise on the iPad.
/// The first time iCloud is available, everything already on the iPad is moved into it.
enum AppFolders {
    static let root: URL = {
        let fm = FileManager.default
        let local = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard fm.ubiquityIdentityToken != nil,                       // signed in to iCloud
              let container = fm.url(forUbiquityContainerIdentifier: nil) else {
            return local
        }
        let cloud = container.appendingPathComponent("Documents", isDirectory: true)
        try? fm.createDirectory(at: cloud, withIntermediateDirectories: true)
        moveIntoCloud(from: local, to: cloud)
        downloadEverything(in: cloud)
        return cloud
    }()

    static var isICloud: Bool {
        !root.path.hasPrefix(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path)
    }

    /// Moves the library, its images and the original single notebook files into iCloud once.
    private static func moveIntoCloud(from local: URL, to cloud: URL) {
        let fm = FileManager.default
        let names = ["Notes", "images"] + DrawingStore.Files.all
        for name in names {
            let src = local.appendingPathComponent(name)
            let dst = cloud.appendingPathComponent(name)
            guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else { continue }
            try? fm.moveItem(at: src, to: dst)
        }
    }

    /// Files made on another device may still be in the cloud only; ask iCloud to fetch them.
    private static func downloadEverything(in folder: URL) {
        let fm = FileManager.default
        guard let items = fm.enumerator(at: folder, includingPropertiesForKeys: nil, options: []) else { return }
        for case let url as URL in items {
            let name = url.lastPathComponent
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                // ".notebook.drawing.icloud" → "notebook.drawing"
                let real = url.deletingLastPathComponent()
                    .appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count)))
                try? fm.startDownloadingUbiquitousItem(at: real)
            }
        }
    }
}
