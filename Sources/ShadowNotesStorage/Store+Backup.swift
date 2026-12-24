import Foundation
import CryptoKit
import ShadowNotesCore

/// Portable archive format, version 1. Documented in Docs/ARCHIVE_FORMAT.md.
public struct ArchiveManifest: Codable, Equatable {
    public struct FileEntry: Codable, Equatable { public var path: String; public var sha256: String; public var size: Int64 }
    public var format = "shadownotes-archive"
    public var version = 1
    public var schemaVersion = shadowNotesSchemaVersion
    public var createdAt = Date()
    public var createdBy = "ShadowNotes"
    public var notebookCount = 0
    public var noteCount = 0
    public var boardCount = 0
    public var attachmentCount = 0
    /// Linked files are referenced, not embedded; their names are listed so the user knows what is external.
    public var externalFiles: [String] = []
    public var files: [FileEntry] = []
}

struct ArchiveItem: Codable {
    var summary: ItemSummary
    var blocks: [ContentBlock]?
    var board: BoardDocument?
}

struct ArchiveAttachment: Codable {
    var attachment: Attachment
    var originalPath: String?
}

public enum CollisionPolicy: String, CaseIterable, Sendable {
    /// Keep what is already here and skip the archived copy.
    case skip
    /// Import the archived copy next to the existing one, with a new identity.
    case keepBoth
    /// Replace the existing item (a revision of the current note is saved first).
    case replace
}

public struct ImportSummary: Equatable, Sendable {
    public var notebooks = 0, notes = 0, boards = 0, attachments = 0, skipped = 0, replaced = 0, duplicated = 0
    public var missingMedia: [String] = []
}

enum ArchiveTool {
    static let maxEntries = 500_000
    static let maxUncompressedBytes: Int64 = 200 * 1024 * 1024 * 1024

    static func run(_ tool: String, _ args: [String]) throws -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice // Never block a child on an unread error pipe.
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func zip(directory: URL, to destination: URL) throws {
        // Keep the previous backup intact until a complete replacement is ready.
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let r = try run("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--noextattr", directory.path, temporary.path])
        guard r.status == 0, rename(temporary.path, destination.path) == 0 else { throw StorageError("archive_failed", "The backup file could not be written. Check that there is enough free space.") }
    }

    /// Inspects the archive listing before extracting anything, so traversal names and decompression bombs are refused up front.
    static func unzipValidated(_ archive: URL, to destination: URL) throws {
        let listing = try run("/usr/bin/zipinfo", ["-1", archive.path])
        guard listing.status == 0 else { throw StorageError("archive_invalid", "That file is not a ShadowNotes backup (it is not a readable archive).") }
        let names = listing.output.split(separator: "\n").map(String.init)
        guard names.count <= maxEntries else { throw StorageError("archive_invalid", "That archive contains too many files to be a ShadowNotes backup.") }
        for name in names {
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            if name.hasPrefix("/") || name.hasPrefix("~") || parts.contains("..") || name.contains("\\") || name.unicodeScalars.contains(where: { $0.value < 0x20 }) {
                throw StorageError("archive_unsafe", "That archive contains unsafe file paths and was not opened.")
            }
        }
        let totals = try run("/usr/bin/zipinfo", ["-t", archive.path])
        // "N files, X bytes uncompressed, Y bytes compressed: Z%"
        let numbers = totals.output.split(whereSeparator: { !$0.isNumber }).compactMap { Int64($0) }
        guard totals.status == 0, numbers.count >= 3 else {
            throw StorageError("archive_invalid", "Cannot verify the expanded size of this archive.")
        }
        do {
            let uncompressed = numbers[1], compressed = max(numbers[2], 1)
            let free = (try? destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? Int64.max
            if uncompressed > maxUncompressedBytes || (uncompressed > 512 * 1024 * 1024 && uncompressed / compressed > 200) {
                throw StorageError("archive_unsafe", "That archive expands to an unreasonable size and was not opened.")
            }
            if uncompressed > free { throw StorageError.diskFull }
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let r = try run("/usr/bin/ditto", ["-x", "-k", archive.path, destination.path])
        guard r.status == 0 else { throw StorageError("archive_invalid", "That backup could not be unpacked. It may be damaged or incomplete.") }
        try rejectUnsafeEntries(in: destination)
    }

    /// After extraction: nothing but regular files and directories, and nothing that resolves outside the destination.
    static func rejectUnsafeEntries(in root: URL) throws {
        let base = root.resolvingSymlinksInPath().path
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey], options: []) else { return }
        for case let url as URL in e {
            let v = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey])
            if v.isSymbolicLink == true || !(v.isRegularFile == true || v.isDirectory == true) || !url.resolvingSymlinksInPath().path.hasPrefix(base) {
                throw StorageError("archive_unsafe", "That archive contains links or special files and was not opened.")
            }
        }
    }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // Use the same complete file inventory for writing and verification. Ignore only
    // the root manifest, which cannot include a digest of itself.
    static func inventory(in root: URL) throws -> [ArchiveManifest.FileEntry] {
        var failure: Error?
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                        errorHandler: { _, error in failure = error; return false }) else {
            throw StorageError("archive_invalid", "The backup folder cannot be read.")
        }
        var entries: [ArchiveManifest.FileEntry] = []
        let prefix = root.resolvingSymlinksInPath().pathComponents.count
        for case let file as URL in files {
            let info = try file.resourceValues(forKeys: keys)
            guard info.isSymbolicLink != true else { throw StorageError("archive_unsafe", "A backup cannot contain symbolic links.") }
            if info.isDirectory == true { continue }
            let path = file.resolvingSymlinksInPath().pathComponents.dropFirst(prefix).joined(separator: "/")
            if path == "manifest.json" { continue }
            guard info.isRegularFile == true, let size = info.fileSize, entries.count < maxEntries else {
                throw StorageError("archive_invalid", "The backup contains unreadable files or too many entries.")
            }
            let digest = try sha256(of: file)
            if path.hasPrefix("media/"), path != "media/\(digest)/data" {
                throw StorageError("archive_corrupt", "A copied attachment has changed or is damaged. Check your original files.")
            }
            entries.append(.init(path: path, sha256: digest, size: Int64(size)))
        }
        if let failure { throw failure }
        return entries.sorted { $0.path < $1.path }
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: 1 << 20) } ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension Store {
    // MARK: - Backup

    /// Writes a portable `.shadownotes` archive: manifest, JSON records, original media bytes, checksums and a readable Markdown copy.
    /// - Parameter notebookIDs: limit to these notebooks (and their sub-notebooks); `nil` backs up everything including the Inbox and Trash.
    @discardableResult
    public func exportArchive(to destination: URL, notebookIDs: Set<UUID>? = nil, progress: ((Double) -> Void)? = nil) throws -> ArchiveManifest {
        flushIndex()
        let fm = FileManager.default
        let work = paths.staging.appendingPathComponent("export-" + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        for sub in ["records/notes", "records/boards", "media", "readable"] { try fm.createDirectory(at: work.appendingPathComponent(sub), withIntermediateDirectories: true) }

        // Detect writes from this connection and other processes without holding the
        // writer queue during media I/O. Never replace a backup with mixed revisions.
        func revision() throws -> (Int, Int) {
            try sync { (try db.scalarInt("SELECT total_changes()"), try db.scalarInt("PRAGMA data_version")) }
        }
        let startRevision = try revision()
        var manifest = ArchiveManifest()
        manifest.createdAt = now()
        let (allNotebooks, summaries): ([Notebook], [ItemSummary]) = try sync {
            var nbs = try db.query("SELECT * FROM notebooks ORDER BY sort_index, name COLLATE NOCASE") { Self.notebook($0) }
            var scopeIDs: Set<UUID>?
            if let notebookIDs {
                var s = Set<UUID>()
                for id in notebookIDs { s.formUnion(descendantNotebookIDs(of: id)) }
                scopeIDs = s
                nbs = nbs.filter { s.contains($0.id) }
            }
            let all = try db.query("SELECT \(Self.itemColumns) FROM items ORDER BY created_at") { Self.item($0) }
            return (nbs, all.filter { item in scopeIDs.map { ids in item.notebookID.map(ids.contains) ?? false } ?? true })
        }
        func write<T: Encodable>(_ value: T, _ path: String) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(value).write(to: work.appendingPathComponent(path), options: .atomic)
        }
        try write(allNotebooks, "records/notebooks.json")
        try write(summaries, "records/items.json")
        try write(notebookIDs == nil ? smartCollections() : [], "records/smart_collections.json")

        var attachmentIDs = Set<UUID>()
        let titles = Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, $0.displayTitle) })
        var usedNames = Set<String>()
        for (index, summary) in summaries.enumerated() {
            var record = ArchiveItem(summary: summary)
            let readableName: String = {
                var stem = Validation.sanitizeFilename(summary.displayTitle, fallback: "Untitled")
                while stem.utf8.count > 200 { stem.removeLast() }
                if stem.isEmpty { stem = "Untitled" }
                if summary.kind == .board { stem += " (board)" }
                var candidate = stem, n = 2
                while !usedNames.insert(candidate.lowercased()).inserted {
                    candidate = stem + " \(n)"
                    n += 1
                }
                return candidate
            }()
            switch summary.kind {
            case .note:
                let blocks = try sync { try self.blocks(of: summary.id) }
                record.blocks = blocks
                attachmentIDs.formUnion(blocks.compactMap(\.attachmentID))
                try write(record, "records/notes/\(summary.id.uuidString).json")
                let md = Markdown.export(title: summary.title, blocks: blocks, attachmentPath: { id in
                    self.attachment(id).flatMap { a in a.sha256.map { "../media/\($0)/data" } }
                }, itemTitle: { titles[$0] })
                try md.write(to: work.appendingPathComponent("readable/\(readableName).md"), atomically: true, encoding: .utf8)
            case .board:
                let doc = try sync { try boardDocument(summary.id) }
                record.board = doc
                attachmentIDs.formUnion(doc.nodes.compactMap(\.attachmentID))
                try write(record, "records/boards/\(summary.id.uuidString).json")
                try BoardOutline.markdown(title: summary.title, doc: doc, itemTitle: { titles[$0] })
                    .write(to: work.appendingPathComponent("readable/\(readableName).md"), atomically: true, encoding: .utf8)
            }
            progress?(0.4 * Double(index + 1) / Double(max(summaries.count, 1)))
        }

        var archived: [ArchiveAttachment] = []
        let ordered = attachmentIDs.sorted { $0.uuidString < $1.uuidString }
        for (index, id) in ordered.enumerated() {
            let missing = StorageError("file_missing", "A referenced attachment is missing. Restore it before replacing the backup.")
            guard let a = attachment(id) else { throw missing }
            // A backup is not authorization to open the same path on another computer.
            archived.append(ArchiveAttachment(attachment: a, originalPath: nil))
            if a.storage == .linked { manifest.externalFiles.append(a.filename); continue }
            guard let sha = a.sha256, ArchiveTool.isDigest(sha), let source = resolve(a).url,
                  let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) == a.byteSize else { throw missing }
            let dir = work.appendingPathComponent("media/\(sha)", isDirectory: true)
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                // Original bytes, stored under the checksum; APFS clones make this instant where available.
                try fm.copyItem(at: source, to: dir.appendingPathComponent("data"))
            }
            progress?(0.4 + 0.4 * Double(index + 1) / Double(max(ordered.count, 1)))
        }
        guard try revision() == startRevision else {
            throw StorageError("archive_changed", "The workspace changed during backup. Wait for edits and indexing to finish, then try again. The previous backup is unchanged.")
        }
        try write(archived, "records/attachments.json")

        manifest.notebookCount = allNotebooks.count
        manifest.noteCount = summaries.filter { $0.kind == .note }.count
        manifest.boardCount = summaries.filter { $0.kind == .board }.count
        manifest.attachmentCount = archived.count
        manifest.files = try ArchiveTool.inventory(in: work)
        try write(manifest, "manifest.json")
        progress?(0.9)
        try ArchiveTool.zip(directory: work, to: destination)
        progress?(1)
        return manifest
    }

    /// Reads and fully verifies an archive without importing it.
    public static func verifyArchive(at url: URL, staging: URL) throws -> (manifest: ArchiveManifest, directory: URL) {
        let fm = FileManager.default
        let work = staging.appendingPathComponent("import-" + UUID().uuidString, isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { throw StorageError("file_missing", "That backup file could not be found.") }
        do {
            if isDir.boolValue {
                try fm.copyItem(at: url, to: work)
                try ArchiveTool.rejectUnsafeEntries(in: work)
            } else {
                try ArchiveTool.unzipValidated(url, to: work)
            }
            // ditto -c -k on a directory stores its contents at the top level; accept one wrapping folder too.
            var root = work
            if !fm.fileExists(atPath: root.appendingPathComponent("manifest.json").path),
               let only = try fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil).first(where: { fm.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }) {
                root = only
            }
            guard let data = try? Data(contentsOf: root.appendingPathComponent("manifest.json")),
                  let manifest = try? JSON.decoder.decode(ArchiveManifest.self, from: data), manifest.format == "shadownotes-archive" else {
                throw StorageError("archive_invalid", "That file is not a ShadowNotes backup (no valid manifest).")
            }
            guard manifest.version == 1, manifest.schemaVersion <= shadowNotesSchemaVersion else {
                throw StorageError("archive_too_new", "That backup was made by a newer version of ShadowNotes. Update the app to restore it.")
            }
            let inventory = try ArchiveTool.inventory(in: root)
            let names = Set(inventory.map(\.path))
            guard inventory == manifest.files.sorted(by: { $0.path < $1.path }),
                  names.isSuperset(of: ["records/notebooks.json", "records/items.json", "records/attachments.json"]) else {
                throw StorageError("archive_corrupt", "Backup records, sizes or checksums do not match the manifest. Nothing was imported.")
            }
            return (manifest, root)
        } catch {
            try? fm.removeItem(at: work)
            throw error
        }
    }

    /// Restores an archive into this workspace. Verification happens before anything is written; the import itself is one transaction.
    @discardableResult
    public func importArchive(from url: URL, collisions: CollisionPolicy = .skip, progress: ((Double) -> Void)? = nil) throws -> ImportSummary {
        let fm = FileManager.default
        let (manifest, root) = try Self.verifyArchive(at: url, staging: paths.staging)
        defer {
            // The verified copy lives directly under staging, possibly one level above `root`.
            var top = root
            while top.deletingLastPathComponent().path != paths.staging.path, top.pathComponents.count > 2 { top = top.deletingLastPathComponent() }
            try? fm.removeItem(at: top)
        }
        func read<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
            do { return try JSON.decoder.decode(type, from: Data(contentsOf: root.appendingPathComponent(path))) }
            catch { throw StorageError("archive_corrupt", "The backup record “\(path)” could not be read. Nothing was imported.") }
        }
        let archivedNotebooks = try read([Notebook].self, "records/notebooks.json")
        let summaries = try read([ItemSummary].self, "records/items.json")
        let archivedAttachments = try read([ArchiveAttachment].self, "records/attachments.json")
        let collections = (try? read([SmartCollection].self, "records/smart_collections.json")) ?? []
        let archivedIDs = Set(archivedAttachments.map { $0.attachment.id })
        let invalid = StorageError("archive_corrupt", "The backup contains inconsistent records. Nothing was imported.")
        guard archivedIDs.count == archivedAttachments.count, archivedIDs.count == manifest.attachmentCount,
              Set(summaries.map(\.id)).count == summaries.count,
              summaries.filter({ $0.kind == .note }).count == manifest.noteCount,
              summaries.filter({ $0.kind == .board }).count == manifest.boardCount,
              Set(archivedNotebooks.map(\.id)).count == archivedNotebooks.count,
              archivedNotebooks.count == manifest.notebookCount else { throw invalid }
        var summary = ImportSummary()

        // Media first: objects are content-addressed, so re-importing identical bytes is harmless and nothing is duplicated.
        for (index, entry) in archivedAttachments.enumerated() {
            let a = entry.attachment
            if a.storage == .copied {
                guard let sha = a.sha256, ArchiveTool.isDigest(sha) else { throw invalid }
                let source = root.appendingPathComponent("media/\(sha)/data")
                guard let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) == a.byteSize else { throw invalid }
                guard try ArchiveTool.sha256(of: source) == sha else { throw StorageError("archive_corrupt", "Media for “\(a.filename)” does not match its checksum. Nothing was imported.") }
                let dest = objectURL(sha: sha)
                if fm.fileExists(atPath: dest.path) {
                    guard try ArchiveTool.sha256(of: dest) == sha else { throw StorageError("archive_corrupt", "An existing media file is damaged. Restore the backup into a new workspace.") }
                } else {
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: source, to: dest)
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
                }
            }
            progress?(0.6 * Double(index + 1) / Double(max(archivedAttachments.count, 1)))
        }

        try sync {
            try db.transaction {
                for entry in archivedAttachments where attachment(entry.attachment.id) == nil {
                    var a = entry.attachment
                    a.filename = Validation.sanitizeFilename(a.filename)
                    if a.storage == .linked { summary.missingMedia.append(a.filename) }
                    try insertAttachment(a, bookmark: nil, originalPath: nil)
                    summary.attachments += 1
                }
                // Parents before children.
                var pending = archivedNotebooks, guardCount = 0
                while !pending.isEmpty, guardCount < 64 {
                    guardCount += 1
                    var next: [Notebook] = []
                    for nb in pending {
                        if notebook(nb.id) != nil { continue }
                        if let parent = nb.parentID, notebook(parent) == nil, archivedNotebooks.contains(where: { $0.id == parent }) { next.append(nb); continue }
                        let parent = nb.parentID.flatMap { notebook($0) }?.id
                        try db.run("INSERT INTO notebooks(id, name, parent_id, sort_index, created_at, modified_at, is_sample) VALUES(?,?,?,?,?,?,?)",
                                   [nb.id, String(Validation.cleanTitle(nb.name).prefix(Limits.maxNotebookNameLength)), parent, nb.sortIndex, nb.createdAt, nb.modifiedAt, nb.isSample])
                        summary.notebooks += 1
                    }
                    pending = next
                }
                guard pending.isEmpty else { throw invalid }
                for original in summaries {
                    var item = original
                    let path = "records/\(item.kind == .note ? "notes" : "boards")/\(item.id.uuidString).json"
                    let record = try read(ArchiveItem.self, path)
                    guard record.summary == original else { throw invalid }
                    switch original.kind {
                    case .note:
                        guard let blocks = record.blocks, record.board == nil,
                              archivedIDs.isSuperset(of: blocks.compactMap(\.attachmentID)) else { throw invalid }
                    case .board:
                        guard let board = record.board, record.blocks == nil,
                              archivedIDs.isSuperset(of: board.nodes.compactMap(\.attachmentID)) else { throw invalid }
                    }
                    if let nb = item.notebookID, notebook(nb) == nil { item.notebookID = nil }
                    var remapNodes = false
                    if let existing = self.item(item.id) {
                        switch collisions {
                        case .skip: summary.skipped += 1; continue
                        case .keepBoth:
                            item.id = UUID(); item.title = Validation.cleanTitle(item.title + " (restored)"); remapNodes = true
                            summary.duplicated += 1
                        case .replace:
                            if existing.kind == .note { try snapshot(existing, reason: "Before restoring from a backup") }
                            for table in ["blocks", "nodes", "edges"] { try db.run("DELETE FROM \(table) WHERE item_id = ?", [existing.id]) }
                            try db.run("DELETE FROM attachment_refs WHERE item_id = ?", [existing.id])
                            try db.run("DELETE FROM links WHERE source_item_id = ?", [existing.id])
                            try db.run("DELETE FROM item_tags WHERE item_id = ?", [existing.id])
                            try db.run("DELETE FROM items WHERE id = ?", [existing.id])
                            item.revision = existing.revision + 1
                            summary.replaced += 1
                        }
                    }
                    item.title = Validation.cleanTitle(item.title)
                    try insertItem(item)
                    switch item.kind {
                    case .note:
                        let blocks = try Validation.sanitizeBlocks(record.blocks ?? [], regenerateIDs: remapNodes || blockIDsInUse(record.blocks ?? []))
                        try writeBlocks(blocks, itemID: item.id)
                        try refreshDerived(noteID: item.id, blocks: blocks)
                        summary.notes += 1
                    case .board:
                        var doc = record.board ?? BoardDocument()
                        if remapNodes || nodeIDsInUse(doc.nodes) {
                            var map: [UUID: UUID] = [:]
                            for i in doc.nodes.indices { let n = UUID(); map[doc.nodes[i].id] = n; doc.nodes[i].id = n }
                            doc.edges = doc.edges.compactMap { e in
                                guard let f = map[e.from], let t = map[e.to] else { return nil }
                                return BoardEdge(from: f, to: t, label: e.label, directed: e.directed)
                            }
                        }
                        let ids = Set(doc.nodes.map(\.id))
                        doc.edges = doc.edges.filter { ids.contains($0.from) && ids.contains($0.to) && $0.from != $0.to }
                        try db.run("UPDATE items SET viewport = ? WHERE id = ?", [try JSON.string(doc.viewport), item.id])
                        try writeBoardChange(BoardChange(upsertNodes: doc.nodes, upsertEdges: doc.edges), boardID: item.id)
                        try refreshDerived(boardID: item.id)
                        summary.boards += 1
                    }
                    if !item.tags.isEmpty { try setTags(item.tags, for: item.id) }
                    try reindex(item.id)
                }
                for c in collections where !smartCollections().contains(where: { $0.id == c.id }) { try saveSmartCollection(c) }
            }
        }
        progress?(1)
        notify([.items, .notebooks, .tags, .content, .attachments, .collections])
        return summary
    }

    private func blockIDsInUse(_ blocks: [ContentBlock]) -> Bool {
        guard let first = blocks.first else { return false }
        return ((try? db.scalarInt("SELECT COUNT(*) FROM blocks WHERE id = ?", [first.id])) ?? 0) > 0
    }

    private func nodeIDsInUse(_ nodes: [BoardNode]) -> Bool {
        guard let first = nodes.first else { return false }
        return ((try? db.scalarInt("SELECT COUNT(*) FROM nodes WHERE id = ?", [first.id])) ?? 0) > 0
    }

    // MARK: - Export selected items

    public enum TextExportFormat: String, CaseIterable, Sendable { case markdown, plainText }

    /// Exports notes as Markdown (with an `attachments` folder holding the original files) or plain text.
    /// Markdown cannot represent underline exactly, table cell formatting, image sizes or board layout; plain text drops all formatting.
    @discardableResult
    public func exportNotes(_ ids: [UUID], to directory: URL, format: TextExportFormat) throws -> [URL] {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var written: [URL] = [], used = Set<String>()
        for id in ids {
            guard let item = item(id) else { continue }
            var base = Validation.sanitizeFilename(item.displayTitle), n = 2
            let ext = format == .markdown ? "md" : "txt"
            while fm.fileExists(atPath: directory.appendingPathComponent(base + "." + ext).path) || !used.insert(base.lowercased()).inserted { base = Validation.sanitizeFilename(item.displayTitle) + " \(n)"; n += 1 }
            let dest = directory.appendingPathComponent(base + "." + ext)
            let text: String
            switch item.kind {
            case .board:
                let doc = try board(id).document
                text = BoardOutline.markdown(title: item.title, doc: doc, itemTitle: { self.item($0)?.displayTitle })
            case .note:
                let blocks = try note(id).blocks
                if format == .plainText { text = Markdown.plainText(title: item.title, blocks: blocks) } else {
                    let mediaDir = directory.appendingPathComponent("attachments", isDirectory: true)
                    var names: [UUID: String] = [:]
                    for a in attachments(of: id) {
                        guard let source = resolve(a).url else { continue }
                        try fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)
                        var name = a.filename, k = 2
                        while fm.fileExists(atPath: mediaDir.appendingPathComponent(name).path) {
                            if let sha = a.sha256, (try? ArchiveTool.sha256(of: mediaDir.appendingPathComponent(name))) == sha { break }
                            name = ((a.filename as NSString).deletingPathExtension) + " \(k)." + (a.filename as NSString).pathExtension; k += 1
                        }
                        if !fm.fileExists(atPath: mediaDir.appendingPathComponent(name).path) { try fm.copyItem(at: source, to: mediaDir.appendingPathComponent(name)) }
                        names[a.id] = "attachments/" + name
                    }
                    text = Markdown.export(title: item.title, blocks: blocks, attachmentPath: { names[$0] }, itemTitle: { self.item($0)?.displayTitle })
                }
            }
            try Data(text.utf8).write(to: dest, options: .withoutOverwriting)
            written.append(dest)
        }
        return written
    }

    /// Structured JSON for a board (nodes, edges, viewport) in the same shape the archive uses.
    public func exportBoardJSON(_ id: UUID) throws -> Data {
        let content = try board(id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(ArchiveItem(summary: content.item, board: content.document))
    }
}
