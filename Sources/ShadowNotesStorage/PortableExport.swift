import Foundation
import Darwin
import ShadowNotesCore

extension Store {
    public enum TextExportFormat: String, CaseIterable, Sendable {
        case markdown, plainText

        public var fidelityNotice: String {
            switch self {
            case .markdown:
                return "Markdown copies note attachments into an attachments folder. Board layout and media become an outline. Some formatting, image sizes and internal links depend on the reader. Use a backup to keep every detail."
            case .plainText:
                return "Plain text omits formatting, link destinations and attachments. Boards become outlines. Use a backup to keep every detail."
            }
        }
    }

    /// Exports notes as Markdown (with an `attachments` folder holding the original files) or plain text.
    /// Markdown cannot represent underline exactly, table cell formatting, image sizes or board layout; plain text drops all formatting.
    @discardableResult
    public func exportNotes(_ ids: [UUID], to directory: URL, format: TextExportFormat,
                            isCancelled: () -> Bool = { false }) throws -> [URL] {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let batch = try PortableExport(directory: directory)
        defer { batch.close() }
        var written: [URL] = []
        var names: [UUID: String] = [:]
        var revisions: [UUID: Int] = [:]
        func checkCancellation() throws {
            if isCancelled() { throw StorageError("cancelled", "Export cancelled.") }
        }
        for id in ids {
            try checkCancellation()
            guard let item = item(id) else { throw StorageError("not_found", "An item selected for export is no longer available.") }
            revisions[id] = item.revision
            var base = Validation.sanitizeFilename(item.displayTitle), n = 2
            let ext = format == .markdown ? "md" : "txt"
            while try batch.existing(base + "." + ext) != nil {
                base = Validation.sanitizeFilename(item.displayTitle) + " \(n)"
                n += 1
            }
            let dest = directory.appendingPathComponent(base + "." + ext)
            let text: String
            switch item.kind {
            case .board:
                let doc = try board(id).document
                let linkedTitle: (UUID) -> String? = { target in
                    guard let linked = self.item(target), linked.trashedAt == nil else { return "Note unavailable" }
                    return linked.displayTitle
                }
                text = format == .markdown ? BoardOutline.markdown(title: item.title, doc: doc, itemTitle: linkedTitle)
                    : BoardOutline.plainText(title: item.title, doc: doc, itemTitle: linkedTitle)
            case .note:
                let blocks = try note(id).blocks
                if format == .plainText { text = Markdown.plainText(title: item.title, blocks: blocks) } else {
                    for attachmentID in blocks.compactMap(\.attachmentID) where names[attachmentID] == nil {
                        guard let a = attachment(attachmentID), let source = resolve(a).url,
                              try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                            throw StorageError("file_missing", "“\(item.displayTitle)” has a missing file. Relink or restore it before exporting Markdown.")
                        }
                        try checkCancellation()
                        try batch.prepareAttachments()
                        let filename = Validation.sanitizeFilename(a.filename)
                        let stem = (filename as NSString).deletingPathExtension
                        let ext = (filename as NSString).pathExtension
                        var name = filename, k = 2
                        let checksum = try ArchiveTool.sha256(of: source, isCancelled: isCancelled)
                        guard a.storage == .linked || checksum == a.sha256 else {
                            throw StorageError("object_damaged", "“\(filename)” is damaged. Restore a verified copy before exporting.")
                        }
                        while let existing = try batch.existing("attachments/" + name) {
                            let values = try existing.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                            if values.isRegularFile == true, values.isSymbolicLink != true,
                               try ArchiveTool.sha256(of: existing, isCancelled: isCancelled) == checksum { break }
                            name = ext.isEmpty ? "\(stem) \(k)" : "\(stem) \(k).\(ext)"
                            k += 1
                        }
                        if try batch.existing("attachments/" + name) == nil {
                            let staged = batch.staged("attachments/" + name)
                            try batch.copy(source, to: staged, checkCancellation: checkCancellation)
                            guard try ArchiveTool.sha256(of: staged, isCancelled: isCancelled) == checksum else {
                                throw StorageError("source_changed", "“\(filename)” changed during export. Try again.")
                            }
                        }
                        names[a.id] = "attachments/" + name
                    }
                    text = Markdown.export(title: item.title, blocks: blocks, attachmentPath: { names[$0] }, itemTitle: { self.item($0)?.displayTitle })
                }
            }
            try Data(text.utf8).write(to: batch.staged(dest.lastPathComponent), options: .withoutOverwriting)
            written.append(dest)
        }
        try checkCancellation()
        for (id, revision) in revisions where item(id)?.revision != revision {
            throw StorageError("source_changed", "An item changed during export. Try again to include the latest edits.")
        }
        try batch.publish()
        return written
    }
}

/// Stage a whole selection beside its destination. Missing links, cancellation
/// or a full volume during copying must leave no apparent successful subset.
private final class PortableExport {
    private let directory: URL
    private let staging: URL
    private let fm = FileManager.default
    private var files = [String]()

    init(directory: URL) throws {
        self.directory = directory
        staging = directory.appendingPathComponent(".ShadowNotes-\(UUID().uuidString).partial", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    func close() { try? fm.removeItem(at: staging) }

    func existing(_ name: String) throws -> URL? {
        for parent in [staging, directory] {
            let url = parent.appendingPathComponent(name)
            var entry = stat()
            if lstat(url.path, &entry) == 0 { return url }
            if errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return nil
    }

    func staged(_ name: String) -> URL {
        files.append(name)
        return staging.appendingPathComponent(name)
    }

    func prepareAttachments() throws {
        let media = directory.appendingPathComponent("attachments")
        var entry = stat()
        if lstat(media.path, &entry) == 0, (entry.st_mode & S_IFMT) != S_IFDIR {
            throw StorageError("export_unsafe", "The attachments folder is a link or a file. Choose a different export folder.")
        }
        try fm.createDirectory(at: staging.appendingPathComponent("attachments"), withIntermediateDirectories: true)
    }

    func copy(_ source: URL, to output: URL, checkCancellation: () throws -> Void) throws {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        try Data().write(to: output, options: .withoutOverwriting)
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }
        while true {
            try checkCancellation()
            let chunk = try autoreleasepool { try reader.read(upToCount: 1 << 20) } ?? Data()
            if chunk.isEmpty { break }
            try writer.write(contentsOf: chunk)
        }
        try writer.synchronize()
    }

    func publish() throws {
        let base = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard base >= 0 else { throw POSIXError(.EACCES) }
        var media: Int32 = -1
        defer {
            if media >= 0 { Darwin.close(media) }
            Darwin.close(base)
        }
        var createdFolder = false
        var moves = [(fd: Int32, name: String, inode: ino_t, device: dev_t)]()
        do {
            // Publish the bytes before exposing any Markdown that refers to them.
            for relative in files.sorted(by: { $0.hasPrefix("attachments/") && !$1.hasPrefix("attachments/") }) {
                let isMedia = relative.hasPrefix("attachments/")
                if isMedia && media < 0 {
                    createdFolder = mkdirat(base, "attachments", 0o700) == 0
                    if !createdFolder && errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    media = openat(base, "attachments", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard media >= 0 else { throw StorageError("export_unsafe", "The attachments folder changed. Try another folder.") }
                }
                let fd = isMedia ? media : base
                let source = staging.appendingPathComponent(relative)
                let name = source.lastPathComponent
                var entry = stat()
                guard lstat(source.path, &entry) == 0, (entry.st_mode & S_IFMT) == S_IFREG,
                      renameatx_np(AT_FDCWD, source.path, fd, name, UInt32(RENAME_EXCL)) == 0 else {
                    throw StorageError("export_failed", "Couldn’t save “\(name)”. Check the folder and try again.")
                }
                moves.append((fd, name, entry.st_ino, entry.st_dev))
            }
        } catch {
            // Never delete a pre-existing file or a replacement by another writer.
            for move in moves.reversed() {
                var live = stat()
                if fstatat(move.fd, move.name, &live, AT_SYMLINK_NOFOLLOW) == 0,
                   live.st_ino == move.inode && live.st_dev == move.device {
                    unlinkat(move.fd, move.name, 0)
                }
            }
            if createdFolder { unlinkat(base, "attachments", AT_REMOVEDIR) }
            throw error
        }
    }
}
