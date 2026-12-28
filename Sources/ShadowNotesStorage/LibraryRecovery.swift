import Foundation
import Darwin

extension Store {
    /// Recovery does not need an open source store. Only publish a new directory
    /// after closing and independently reopening the imported database.
    public static func recoverLibrary(from archive: URL, in parent: URL, outside original: WorkspacePaths,
                                      imageTextEnabled: Bool) throws -> (paths: WorkspacePaths, summary: ImportSummary) {
        let folder = parent.resolvingSymlinksInPath().standardizedFileURL
        guard archive.isFileURL, parent.isFileURL,
              try archive.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
              try folder.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
            throw StorageError("recovery_location", "Choose a backup ZIP and a folder on a local disk.")
        }
        let id = UUID().uuidString
        let staging = folder.appendingPathComponent(".ShadowNotes-Recovery-" + id, isDirectory: true)
        let destination = folder.appendingPathComponent("Recovered ShadowNotes " + id, isDirectory: true)
        try SingleFileExport.checkDestination(destination, outside: original)
        guard mkdir(staging.path, 0o700) == 0 else {
            if errno == ENOSPC { throw StorageError.diskFull }
            throw StorageError("recovery_location", "Couldn’t create a private recovery folder. Check permissions or choose another location.")
        }
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: staging) } }
        let summary: ImportSummary
        do {
            let store = try Store(root: staging)
            defer { store.close() }
            try store.setImageTextEnabled(imageTextEnabled)
            summary = try store.importArchive(from: archive)
        }
        do {
            let check = try Store(root: staging)
            defer { check.close() }
            guard check.integrityProblem() == nil,
                  try check.db.scalarInt("SELECT COUNT(*) FROM items") == summary.notes + summary.boards,
                  try check.db.scalarInt("SELECT COUNT(*) FROM attachments") == summary.attachments else {
                throw StorageError("recovery_failed", "The restored library failed verification. Keep the original folder and try another backup.")
            }
        }
        guard renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw StorageError("recovery_location", "Couldn’t save the recovered folder. Check free space and try another location.")
        }
        published = true
        return (WorkspacePaths(root: destination), summary)
    }
}
