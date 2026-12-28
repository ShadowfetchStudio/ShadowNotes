import Darwin
import Foundation

/// A move preserves the staged file's identity. A digest alone cannot prove
/// ownership when another process may have installed the same content.
struct ArchiveInstallJournal {
    struct Identity: Codable, Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let birthSeconds, birthNanos, modifiedSeconds, modifiedNanos: Int

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_uid == geteuid() else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanos = info.st_birthtimespec.tv_nsec
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
        }
    }

    let key = "restoreInstall:v1:" + UUID().uuidString
    var staged = [String: Identity]()

    // Autocommit before the first move. Rollback or process death restores
    // the journal row alongside the original attachment table.
    func prepare(_ db: Database) throws {
        guard !staged.isEmpty else { return }
        guard !db.isInTransaction else {
            throw StorageError("invalid_state", "Finish the current operation before restoring media.")
        }
        try db.run("INSERT INTO meta(key, value) VALUES(?, ?)", [key, try JSON.string(staged)])
    }

    func claim(_ db: Database) throws {
        guard !staged.isEmpty else { return }
        // Another opener can reconcile between prepare and BEGIN IMMEDIATE.
        // Never install without a durable rollback record.
        try db.run("DELETE FROM meta WHERE key = ?", [key])
        guard db.changes == 1 else {
            throw StorageError("archive_changed", "Another recovery started. Please retry the restore.")
        }
    }
}

extension Store {
    /// Before extracting another archive, recover only installs proven to be
    /// ours. No scan of unrelated objects, legacy orphans or user directories.
    func recoverInterruptedArchiveImports() throws {
        try sync {
            guard !db.isInTransaction else { return }
            let keys = try db.query("SELECT key FROM meta WHERE key GLOB 'restoreInstall:v1:*'") { $0.string("key") }
            for key in keys {
                try db.transaction {
                    guard let encoded = try db.first("SELECT value FROM meta WHERE key = ?", [key], { $0.string("value") }),
                          let staged = try? JSON.decode([String: ArchiveInstallJournal.Identity].self, encoded) else { return }
                    for (digest, identity) in staged where ArchiveTool.isDigest(digest) {
                        let file = objectURL(sha: digest)
                        var directory = stat()
                        guard lstat(paths.objects.path, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
                              lstat(file.deletingLastPathComponent().path, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
                              ArchiveInstallJournal.Identity(file) == identity,
                              try db.scalarInt("SELECT COUNT(*) FROM attachments WHERE sha256 = ?", [digest]) == 0,
                              try ArchiveTool.sha256(of: file) == digest,
                              ArchiveInstallJournal.Identity(file) == identity else { continue }
                        guard unlink(file.path) == 0 || errno == ENOENT else {
                            throw StorageError("archive_cleanup", "Could not release temporary restore media. Check workspace permissions and retry.")
                        }
                    }
                    try db.run("DELETE FROM meta WHERE key = ?", [key])
                }
            }
        }
    }
}
