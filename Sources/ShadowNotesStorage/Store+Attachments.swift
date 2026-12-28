import Foundation
import CryptoKit
import UniformTypeIdentifiers
import ShadowNotesCore

public enum ImportMode: String, Sendable, CaseIterable {
    /// Copy the file into the notebook (portable; the default).
    case copy
    /// Keep a reference to the original (saves space; the file may later become unavailable).
    case link
}

public struct ResolvedAttachment: Sendable {
    public var url: URL?
    public var isMissing: Bool
    public var originalPath: String?
}

public struct StorageUsage: Equatable, Sendable {
    public var attachmentCount = 0
    public var objectBytes: Int64 = 0
    public var databaseBytes: Int64 = 0
    public var cacheBytes: Int64 = 0
}

/// Decides what a file is by looking at its bytes. Extensions are only a hint for types without a signature.
public enum ContentSniffer {
    public static func sniff(header: Data, filename: String) -> (type: UTType, category: MediaCategory) {
        let ext = (filename as NSString).pathExtension.lowercased()
        let byExtension = ext.isEmpty ? nil : UTType(filenameExtension: ext)
        func bytes(_ offset: Int, _ expected: [UInt8]) -> Bool {
            guard header.count >= offset + expected.count else { return false }
            return Array(header[header.startIndex + offset..<header.startIndex + offset + expected.count]) == expected
        }
        func ascii(_ offset: Int, _ s: String) -> Bool { bytes(offset, Array(s.utf8)) }

        if bytes(0, [0x89, 0x50, 0x4E, 0x47]) { return (.png, .image) }
        if bytes(0, [0xFF, 0xD8, 0xFF]) { return (.jpeg, .image) }
        if ascii(0, "GIF8") { return (.gif, .image) }
        if ascii(0, "BM"), ext == "bmp" { return (.bmp, .image) }
        if bytes(0, [0x49, 0x49, 0x2A, 0x00]) || bytes(0, [0x4D, 0x4D, 0x00, 0x2A]) {
            if let t = byExtension, t.conforms(to: .rawImage) { return (t, .image) }
            return (.tiff, .image)
        }
        if ascii(0, "8BPS") { return (UTType("com.adobe.photoshop-image") ?? .image, .image) }
        if bytes(0, [0xFF, 0x0A]) || (bytes(0, [0x00, 0x00, 0x00, 0x0C, 0x4A, 0x58, 0x4C, 0x20])) { return (UTType("public.jpeg-xl") ?? .image, .image) }
        if bytes(0, [0x00, 0x00, 0x00, 0x0C, 0x6A, 0x50, 0x20, 0x20]) || bytes(0, [0xFF, 0x4F, 0xFF, 0x51]) {
            return (UTType("public.jpeg-2000") ?? .image, .image)
        }
        if bytes(0, [0x76, 0x2F, 0x31, 0x01]) { return (UTType("com.ilm.openexr-image") ?? .image, .image) }
        if ascii(0, "icns") { return (.icns, .image) }
        if ascii(0, "FUJIFILMCCD-RAW") { return (UTType("com.fuji.raw-image") ?? .rawImage, .image) }
        if ascii(0, "IIRO") || ascii(0, "IIRS") { return (UTType("com.olympus.raw-image") ?? .rawImage, .image) }
        if bytes(0, [0x49, 0x49, 0x55, 0x00]) { return (UTType("com.panasonic.raw-image") ?? .rawImage, .image) }
        if ascii(0, "#?RADIANCE") || ascii(0, "#?RGBE") { return (UTType("public.radiance") ?? .image, .image) }
        if bytes(0, [0x00, 0x00, 0x01, 0x00]), ext == "ico" { return (.ico, .image) }
        if ["ppm", "pgm", "pbm", "pnm"].contains(ext), header.count >= 3,
           header[header.startIndex] == 0x50, (0x31...0x36).contains(header[header.startIndex + 1]),
           [0x09, 0x0A, 0x0D, 0x20].contains(header[header.startIndex + 2]) {
            return (byExtension ?? .image, .image)
        }
        if ext == "tga", header.count >= 18, [1, 2, 3, 9, 10, 11].contains(header[header.startIndex + 2]) {
            return (UTType("com.truevision.tga-image") ?? .image, .image)
        }
        if ascii(0, "%PDF") { return (.pdf, .pdf) }
        if ascii(0, "RIFF") {
            if ascii(8, "WEBP") { return (.webP, .image) }
            if ascii(8, "WAVE") { return (.wav, .audio) }
            if ascii(8, "AVI ") { return (.avi, .video) }
        }
        if ascii(4, "ftyp") {
            let brand = header.count >= 12 ? String(decoding: header[header.startIndex + 8..<header.startIndex + 12], as: UTF8.self).lowercased() : ""
            if brand == "crx " { return (UTType("com.canon.cr3-raw-image") ?? .rawImage, .image) }
            let isVideoExt = ["mp4", "mov", "m4v", "3gp", "3g2"].contains(ext)
            if !isVideoExt, ["heic", "heix", "hevc", "mif1", "msf1", "heim", "heis"].contains(brand) { return (.heic, .image) }
            if brand.hasPrefix("avif") { return (UTType("public.avif") ?? .image, .image) }
            if brand.hasPrefix("jxl") { return (UTType("public.jpeg-xl") ?? .image, .image) }
            if brand.hasPrefix("m4a") || brand.hasPrefix("m4b") { return (.mpeg4Audio, .audio) }
            if brand.hasPrefix("qt") { return (.quickTimeMovie, .video) }
            if let t = byExtension, t.conforms(to: .audio) { return (t, .audio) }
            return (byExtension.flatMap { $0.conforms(to: .movie) ? $0 : nil } ?? .mpeg4Movie, .video)
        }
        if bytes(0, [0x1A, 0x45, 0xDF, 0xA3]) { return (byExtension ?? UTType("org.matroska.mkv") ?? .movie, .video) }
        if ascii(0, "ID3") || bytes(0, [0xFF, 0xFB]) || bytes(0, [0xFF, 0xF3]) || bytes(0, [0xFF, 0xF2]) { return (.mp3, .audio) }
        if ascii(0, "fLaC") { return (UTType("org.xiph.flac") ?? .audio, .audio) }
        if ascii(0, "OggS") { return (UTType("org.xiph.ogg-audio") ?? .audio, .audio) }
        if ascii(0, "FORM"), ascii(8, "AIF") { return (.aiff, .audio) }
        if ascii(0, "caff") { return (UTType("com.apple.coreaudio-format") ?? .audio, .audio) }
        // Executables and archives are stored as inert files and never run or unpacked.
        if bytes(0, [0xCF, 0xFA, 0xED, 0xFE]) || bytes(0, [0xCA, 0xFE, 0xBA, 0xBE]) || ascii(0, "#!") { return (byExtension ?? .data, .other) }
        if ascii(0, "PK") { return (byExtension ?? .zip, .other) }

        // No recognizable signature: text if it decodes as UTF-8 without NULs, otherwise an opaque file.
        let sample = header.prefix(4096)
        let looksLikeText = !sample.isEmpty && !sample.contains(0) && (String(data: sample, encoding: .utf8) != nil || String(data: sample.dropLast(3), encoding: .utf8) != nil)
        if looksLikeText {
            if ext == "svg", let text = String(data: sample, encoding: .utf8),
               text.range(of: "<svg", options: .caseInsensitive) != nil {
                return (.svg, .image)
            }
            if ext == "eps", ascii(0, "%!PS-Adobe") {
                return (UTType("com.adobe.encapsulated-postscript") ?? .image, .image)
            }
            if let t = byExtension, t.conforms(to: .text) || t.conforms(to: .sourceCode) || t.conforms(to: .json) || t.conforms(to: .xml) { return (t, .text) }
            return (ext == "md" || ext == "markdown" ? (UTType("net.daringfireball.markdown") ?? .plainText) : .plainText, .text)
        }
        // SVG and similar are text; an extension that claims media but has no media signature is not trusted.
        if let t = byExtension, !(t.conforms(to: .image) || t.conforms(to: .audiovisualContent) || t.conforms(to: .pdf)) { return (t, .other) }
        return (.data, .other)
    }
}

extension Store {
    /// Hard ceiling for a single imported file. Large files are streamed, never loaded whole.
    public static let maxImportBytes: Int64 = 64 * 1024 * 1024 * 1024

    static func attachment(_ r: Row) -> Attachment {
        Attachment(id: r.uuid("id"), sha256: r.optString("sha256"), filename: r.string("filename"), contentType: r.string("content_type"),
                   category: MediaCategory(rawValue: r.string("category")) ?? .other, byteSize: r.int64("byte_size"),
                   storage: AttachmentStorage(rawValue: r.string("storage")) ?? .copied, pixelWidth: r.optInt("pixel_width"),
                   pixelHeight: r.optInt("pixel_height"), duration: r.optDouble("duration"), createdAt: r.date("created_at"),
                   extractedText: r.optString("extracted_text"), textStatus: TextExtractionStatus(rawValue: r.string("text_status")) ?? .none)
    }

    public func attachment(_ id: UUID) -> Attachment? {
        sync { try? db.first("SELECT * FROM attachments WHERE id = ?", [id]) { Self.attachment($0) } }
    }

    public func attachments(of itemID: UUID) -> [Attachment] {
        sync {
            (try? db.query("SELECT * FROM attachments WHERE id IN (SELECT attachment_id FROM attachment_refs WHERE item_id = ?) ORDER BY created_at", [itemID]) { Self.attachment($0) }) ?? []
        }
    }

    public func itemIDs(referencing attachmentID: UUID) -> [UUID] {
        sync { (try? db.query("SELECT DISTINCT item_id FROM attachment_refs WHERE attachment_id = ?", [attachmentID]) { $0.uuid("item_id") }) ?? [] }
    }

    func objectURL(sha: String) -> URL {
        paths.objects.appendingPathComponent(String(sha.prefix(2)), isDirectory: true).appendingPathComponent(sha)
    }

    func cleanStaging() {
        // Interrupted imports leave only staging files behind; committed objects are never touched here.
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: paths.staging, includingPropertiesForKeys: nil)) ?? [] { try? fm.removeItem(at: url) }
        // Only the first opener holds the exclusive staging lock. No live board
        // can still undo these changes after a crash or an interrupted shutdown.
        try? db.run("DELETE FROM meta WHERE key GLOB 'boardUndoMedia:v1:*'")
    }

    /// Imports a file. In copy mode the bytes are streamed into a staging file while hashing, then committed atomically.
    public func importFile(at source: URL, mode: ImportMode = .copy, filename: String? = nil,
                           progress: ((Double) -> Void)? = nil, isCancelled: () -> Bool = { false }) throws -> Attachment {
        let fm = FileManager.default
        let resolved = source.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            throw StorageError("file_missing", "“\(source.lastPathComponent)” could not be found.")
        }
        guard !isDir.boolValue else { throw StorageError("is_directory", "“\(source.lastPathComponent)” is a folder. Use Import Folder to add its files.") }
        let fd = Darwin.open(resolved.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == EACCES || errno == EPERM {
                throw StorageError("access_denied", "ShadowNotes does not have permission to read “\(source.lastPathComponent)”.")
            }
            throw StorageError("access_denied", "ShadowNotes could not open “\(source.lastPathComponent)”.")
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            Darwin.close(fd)
            throw StorageError("access_denied", "ShadowNotes could not read “\(source.lastPathComponent)”.")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw StorageError("unsupported_file", "“\(source.lastPathComponent)” is not a regular file and cannot be attached.")
        }
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        let size = Int64(st.st_size)
        guard size <= Self.maxImportBytes else {
            Darwin.close(fd)
            throw StorageError("too_large", "“\(source.lastPathComponent)” is larger than the 64 GB limit.")
        }
        let name = Validation.sanitizeFilename(filename ?? source.lastPathComponent)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 4096) ?? Data()
        let sniffed = ContentSniffer.sniff(header: header, filename: name)
        let cancelled = StorageError("cancelled", "Import cancelled.")
        guard !isCancelled() else { throw cancelled }

        if mode == .link {
            let bookmark = try? resolved.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            let a = Attachment(filename: name, contentType: sniffed.type.identifier, category: sniffed.category, byteSize: size, storage: .linked, createdAt: now())
            try sync {
                guard !isCancelled() else { throw cancelled }
                try insertAttachment(a, bookmark: bookmark, originalPath: resolved.path)
            }
            progress?(1)
            notify([.attachments])
            return a
        }

        // Check free space up front so a huge import fails fast with a clear message.
        if let free = try? paths.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free < size + 64 * 1024 * 1024 {
            throw StorageError.diskFull
        }
        let staged = paths.staging.appendingPathComponent(UUID().uuidString + ".part")
        let out = try openStagingFile(staged)
        defer { try? fm.removeItem(at: staged) }
        var hasher = SHA256()
        var copied: Int64 = 0
        do {
            try handle.seek(toOffset: 0)
            while true {
                if isCancelled() { throw StorageError("cancelled", "Import cancelled.") }
                let chunk = try autoreleasepool { try handle.read(upToCount: 1 << 20) } ?? Data()
                if chunk.isEmpty { break }
                copied += Int64(chunk.count)
                guard copied <= Self.maxImportBytes else {
                    throw StorageError("too_large", "“\(name)” grew past the 64 GB limit while copying.")
                }
                hasher.update(data: chunk)
                try out.write(contentsOf: chunk)
                if size > 0 { progress?(min(0.99, Double(copied) / Double(size))) }
            }
            var end = stat()
            guard copied == size, fstat(fd, &end) == 0, end.st_size == st.st_size,
                  end.st_mtimespec.tv_sec == st.st_mtimespec.tv_sec, end.st_mtimespec.tv_nsec == st.st_mtimespec.tv_nsec else {
                throw StorageError("source_changed", "“\(name)” changed while it was being copied. Wait for it to finish saving, then try again.")
            }
            try out.synchronize()
            try out.close()
        } catch {
            try? out.close()
            if let e = error as? StorageError { throw e }
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) || ns.code == NSFileWriteOutOfSpaceError { throw StorageError.diskFull }
            throw StorageError("copy_failed", "“\(name)” could not be copied (\(ns.localizedDescription)). The original is untouched.")
        }
        let sha = ArchiveTool.hex(hasher.finalize())
        let a = Attachment(sha256: sha, filename: name, contentType: sniffed.type.identifier, category: sniffed.category, byteSize: copied, storage: .copied, createdAt: now())
        try commitCopy(a, sha: sha, isCancelled: isCancelled) { staged }
        progress?(1)
        notify([.attachments])
        return a
    }

    /// Claim the file before registering cleanup. Never remove an existing file
    /// on a failed open, and never leave a partial write behind on a failed paste.
    private func openStagingFile(_ url: URL) throws -> FileHandle {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            if errno == ENOSPC { throw StorageError.diskFull }
            throw StorageError("write_failed", "ShadowNotes could not write to its storage folder.")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Imports in-memory data (pasted images, agent uploads). Bounded by `maxBytes`.
    public func importData(_ data: Data, filename: String, maxBytes: Int = 256 * 1024 * 1024) throws -> Attachment {
        guard data.count <= maxBytes else { throw StorageError("too_large", "That file is larger than the \(maxBytes / (1024 * 1024)) MB limit for this kind of import.") }
        let name = Validation.sanitizeFilename(filename)
        let sniffed = ContentSniffer.sniff(header: data.prefix(4096), filename: name)
        let sha = ArchiveTool.hex(SHA256.hash(data: data))
        let a = Attachment(sha256: sha, filename: name, contentType: sniffed.type.identifier, category: sniffed.category, byteSize: Int64(data.count), storage: .copied, createdAt: now())
        var temporary: URL?
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        do {
            try commitCopy(a, sha: sha) {
                let url = paths.staging.appendingPathComponent(UUID().uuidString + ".part")
                let file = try openStagingFile(url)
                temporary = url
                try file.write(contentsOf: data)
                try file.close()
                return url
            }
        } catch {
            let ns = error as NSError
            if (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC)) || ns.code == NSFileWriteOutOfSpaceError { throw StorageError.diskFull }
            throw error
        }
        notify([.attachments])
        return a
    }

    /// Verify any incumbent object before claiming a successful import. Hash
    /// large duplicates outside the writer lock. A concurrent writer either
    /// installs the same immutable object or triggers a fresh verification.
    private func commitCopy(_ attachment: Attachment, sha: String, isCancelled: () -> Bool = { false },
                            prepareCopy: () throws -> URL) throws {
        var staged: URL?
        let fm = FileManager.default
        let dest = objectURL(sha: sha)
        let cancelled = StorageError("cancelled", "Import cancelled.")
        for _ in 0..<3 {
            guard !isCancelled() else { throw cancelled }
            var verified: stat?
            var info = stat()
            if lstat(dest.path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size == attachment.byteSize,
                      try ArchiveTool.sha256(of: dest, isCancelled: isCancelled) == sha else {
                    throw StorageError("object_damaged", "A previously stored copy of “\(attachment.filename)” is damaged. Keep the original and restore a verified backup.")
                }
                verified = info
            } else if staged == nil {
                // Prepare bytes only if needed, and always outside the writer lock.
                staged = try prepareCopy()
            }
            var installedHere = false
            let committed: Bool
            do {
                committed = try sync {
                    try db.transaction { () -> Bool in
                        guard !isCancelled() else { throw cancelled }
                        var current = stat()
                        let installed = lstat(dest.path, &current) == 0
                        if installed {
                            guard let verified, current.st_ino == verified.st_ino, current.st_size == verified.st_size,
                                  current.st_mtimespec.tv_sec == verified.st_mtimespec.tv_sec,
                                  current.st_mtimespec.tv_nsec == verified.st_mtimespec.tv_nsec else { return false }
                        } else {
                            // A verified duplicate may have been removed since the first check.
                            guard let staged else { return false }
                            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
                            try fm.moveItem(at: staged, to: dest)
                            installedHere = true
                        }
                        try insertAttachment(attachment, bookmark: nil, originalPath: nil)
                        return true
                    }
                }
            } catch {
                // A deferred constraint or a full disk can fail COMMIT after
                // INSERT succeeded. Reacquire the writer lock before cleanup.
                // A concurrent importer may already own the same bytes.
                if installedHere { _ = try? sync { try removeUnclaimedObject(sha) } }
                throw error
            }
            if committed { return }
        }
        throw StorageError("object_changed", "The stored file changed during import. Try again.")
    }

    func insertAttachment(_ a: Attachment, bookmark: Data?, originalPath: String?) throws {
        var a = a
        if a.category == .image && !imageTextEnabled {
            a.extractedText = nil
            a.textStatus = .none
        }
        try db.run("""
            INSERT INTO attachments(id, sha256, filename, content_type, category, byte_size, storage, bookmark, original_path, pixel_width, pixel_height, duration, created_at, extracted_text, text_status)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, [a.id, a.sha256, a.filename, a.contentType, a.category.rawValue, a.byteSize, a.storage.rawValue, bookmark, originalPath,
                  a.pixelWidth, a.pixelHeight, a.duration, a.createdAt, a.extractedText, a.textStatus.rawValue])
    }

    /// Finds the file behind an attachment. Linked files are resolved through their bookmark, which follows moves and renames.
    public func resolve(_ a: Attachment) -> ResolvedAttachment {
        let fm = FileManager.default
        switch a.storage {
        case .copied:
            guard let sha = a.sha256, ArchiveTool.isDigest(sha) else { return ResolvedAttachment(url: nil, isMissing: true, originalPath: nil) }
            let url = objectURL(sha: sha)
            return ResolvedAttachment(url: fm.fileExists(atPath: url.path) ? url : nil, isMissing: !fm.fileExists(atPath: url.path), originalPath: nil)
        case .linked:
            let row = sync { try? db.first("SELECT bookmark, original_path FROM attachments WHERE id = ?", [a.id]) { ($0.data("bookmark"), $0.optString("original_path")) } }
            let original = row?.1
            if let bookmark = row?.0 {
                var stale = false
                if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale),
                   fm.fileExists(atPath: url.path) {
                    if stale || url.path != original, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                        sync { try? db.run("UPDATE attachments SET bookmark = ?, original_path = ? WHERE id = ?", [fresh, url.path, a.id]) }
                    }
                    return ResolvedAttachment(url: url, isMissing: false, originalPath: url.path)
                }
            }
            if let original, fm.fileExists(atPath: original) { return ResolvedAttachment(url: URL(fileURLWithPath: original), isMissing: false, originalPath: original) }
            return ResolvedAttachment(url: nil, isMissing: true, originalPath: original)
        }
    }

    /// Points a linked attachment at a new file after the original went missing.
    public func relink(_ id: UUID, to url: URL) throws {
        let resolved = url.resolvingSymlinksInPath()
        let fd = Darwin.open(resolved.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw StorageError("file_missing", "Choose a readable file to relink to.") }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw StorageError("unsupported_file", "Choose a regular file to relink to.")
        }
        let size = Int64(st.st_size)
        guard size <= Self.maxImportBytes else {
            Darwin.close(fd)
            throw StorageError("too_large", "That file is larger than the 64 GB limit.")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let header = (try? handle.read(upToCount: 4096)) ?? Data()
        try? handle.close()
        let bookmark = try? resolved.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        try sync {
            guard let existing = attachment(id), existing.storage == .linked else { throw StorageError("invalid_state", "Only linked files can be relinked.") }
            let sniffed = ContentSniffer.sniff(header: header, filename: resolved.lastPathComponent)
            guard sniffed.category.blockKind == existing.category.blockKind else {
                throw StorageError("wrong_media_kind", "Choose the same kind of file to relink. To use a different kind, insert it separately.")
            }
            try db.transaction {
                try db.run("""
                    UPDATE attachments SET bookmark = ?, original_path = ?, byte_size = ?, content_type = ?, category = ?,
                        pixel_width = NULL, pixel_height = NULL, duration = NULL, extracted_text = NULL, text_status = 'none'
                    WHERE id = ? AND storage = 'linked'
                    """, [bookmark, resolved.path, size, sniffed.type.identifier, sniffed.category.rawValue, id])
                guard db.changes == 1 else { throw StorageError.notFound("That linked file") }
                try refreshAttachmentIndex(id)
            }
        }
        notify([.attachments, .content], items: itemIDs(referencing: id))
    }

    /// Turns a linked attachment into a copied one so the notebook becomes self-contained.
    public func convertLinkedToCopied(_ id: UUID, progress: ((Double) -> Void)? = nil,
                                      isCancelled: () -> Bool = { false }) throws {
        guard let a = attachment(id), a.storage == .linked, let url = resolve(a).url else { throw StorageError("file_missing", "The original file is not available to copy.") }
        let changed = StorageError("link_changed", "The linked file changed during copying. The current link has been kept.")
        var initial = stat()
        guard lstat(url.path, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG else { throw changed }
        let copy = try importFile(at: url, mode: .copy, filename: a.filename, progress: progress, isCancelled: isCancelled)
        do {
            try sync {
                try db.transaction {
                    guard !isCancelled() else { throw StorageError("cancelled", "Copy cancelled.") }
                    var current = stat()
                    guard let active = attachment(id), active.storage == .linked,
                          active.category.blockKind == copy.category.blockKind,
                          let live = resolve(active).url, live.standardizedFileURL == url.standardizedFileURL,
                          lstat(live.path, &current) == 0, current.st_dev == initial.st_dev, current.st_ino == initial.st_ino,
                          current.st_ctimespec.tv_sec == initial.st_ctimespec.tv_sec,
                          current.st_ctimespec.tv_nsec == initial.st_ctimespec.tv_nsec else { throw changed }
                    // The temporary copy is not referenced by the note yet.
                    // A maintenance pass on another connection may have retired
                    // it between the import and this transaction.
                    var object = stat()
                    guard let digest = copy.sha256, ArchiveTool.isDigest(digest),
                          try db.scalarInt("SELECT EXISTS(SELECT 1 FROM attachments WHERE id = ? AND storage = 'copied' AND sha256 = ?)",
                                           [copy.id, digest]) == 1,
                          lstat(objectURL(sha: digest).path, &object) == 0,
                          object.st_mode & S_IFMT == S_IFREG, object.st_size == copy.byteSize else {
                        throw StorageError("object_changed", "The copy is no longer available. The original link was kept. Try again.")
                    }
                    try db.run("""
                        UPDATE attachments SET sha256 = ?, storage = 'copied', byte_size = ?, content_type = ?, category = ?,
                            bookmark = NULL, original_path = NULL, extracted_text = NULL, text_status = 'none'
                        WHERE id = ? AND storage = 'linked'
                        """, [copy.sha256, copy.byteSize, copy.contentType, copy.category.rawValue, id])
                    guard db.changes == 1 else { throw StorageError.notFound("That linked file") }
                    try db.run("DELETE FROM attachments WHERE id = ?", [copy.id])
                    try refreshAttachmentIndex(id)
                }
            }
        } catch {
            try abandonImports([copy])
            throw error
        }
        notify([.attachments, .content], items: itemIDs(referencing: id))
    }

    public func updateAttachmentMetadata(_ id: UUID, pixelWidth: Int?, pixelHeight: Int?, duration: Double?) {
        sync { try? db.run("UPDATE attachments SET pixel_width = ?, pixel_height = ?, duration = ? WHERE id = ?", [pixelWidth, pixelHeight, duration, id]) }
    }

    private func refreshAttachmentIndex(_ id: UUID) throws {
        let items = try db.query("SELECT DISTINCT item_id FROM attachment_refs WHERE attachment_id = ?", [id]) { $0.uuid("item_id") }
        for item in items { try reindex(item) }
    }

    public var imageTextEnabled: Bool { meta("imageTextDisabled") != "1" }

    /// Remove derived image text from the live library on opt-out. PDFs and
    /// plain-text files are independent. A failed purge leaves the setting unchanged.
    public func setImageTextEnabled(_ enabled: Bool) throws {
        try sync {
            guard imageTextEnabled != enabled else { return }
            try db.transaction {
                if enabled {
                    try db.run("DELETE FROM meta WHERE key = 'imageTextDisabled'")
                    try db.run("UPDATE attachments SET text_status='none' WHERE category='image'")
                } else {
                    let affected = try db.query("""
                        SELECT DISTINCT item_id FROM attachment_refs WHERE attachment_id IN
                        (SELECT id FROM attachments WHERE category='image' AND extracted_text IS NOT NULL)
                        """) { $0.uuid("item_id") }
                    try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES('imageTextDisabled','1')")
                    try db.run("UPDATE attachments SET extracted_text=NULL, text_status='none' WHERE category='image'")
                    for item in affected { try reindex(item) }
                }
            }
            notify([.attachments, .items, .content])
        }
    }

    /// Check identity again when work completes. A relink during extraction
    /// must never put the old file's text in the replacement's search results.
    @discardableResult
    public func setExtractedText(_ text: String?, status: TextExtractionStatus, for id: UUID, source: URL? = nil) -> Bool {
        let success = sync {
            guard db.isOpen else { return false }
            return (try? db.transaction {
                guard let file = attachment(id) else { return }
                guard file.category != .image || imageTextEnabled else { return }
                if let source {
                    guard resolve(file).url?.standardizedFileURL == source.standardizedFileURL,
                          try db.scalarInt("""
                             SELECT EXISTS(SELECT 1 FROM attachment_refs r JOIN items i ON i.id=r.item_id
                             WHERE r.attachment_id=? AND i.trashed_at IS NULL)
                             """, [id]) != 0 else { return }
                }
                try db.run("UPDATE attachments SET extracted_text = ?, text_status = ? WHERE id = ?", [text.map { String($0.prefix(2_000_000)) }, status.rawValue, id])
                try refreshAttachmentIndex(id)
            }) != nil
        }
        if success { notify([.attachments], items: itemIDs(referencing: id)) }
        return success
    }

    /// Files whose text has not been read yet. Text files and PDFs come before images: they take milliseconds, while the
    /// system can need minutes to prepare its text recognizer the first time an app uses it.
    public func attachmentsNeedingText(limit: Int = 50) -> [Attachment] {
        sync {
            (try? db.query("""
                SELECT * FROM attachments WHERE text_status = 'none' AND category IN ('image', 'pdf', 'text')
                AND (category != 'image' OR NOT EXISTS(SELECT 1 FROM meta WHERE key='imageTextDisabled'))
                AND id IN (SELECT r.attachment_id FROM attachment_refs r JOIN items i ON i.id=r.item_id WHERE i.trashed_at IS NULL)
                ORDER BY category = 'image', created_at LIMIT \(limit)
                """) { Self.attachment($0) }) ?? []
        }
    }

    public func attachmentsNeedingTextCount() -> Int {
        sync {
            (try? db.scalarInt("""
                SELECT COUNT(*) FROM attachments WHERE text_status = 'none' AND category IN ('image', 'pdf', 'text')
                AND (category != 'image' OR NOT EXISTS(SELECT 1 FROM meta WHERE key='imageTextDisabled'))
                AND id IN (SELECT r.attachment_id FROM attachment_refs r JOIN items i ON i.id=r.item_id WHERE i.trashed_at IS NULL)
                """)) ?? 0
        }
    }

    public func resetTextExtraction() {
        sync { try? db.run("UPDATE attachments SET text_status = 'none' WHERE text_status IN ('failed', 'unsupported', 'pending')") }
    }

    /// Ref rebuilds and their deletion clocks share the caller's transaction.
    /// A shared attachment stays protected by its other refs. The final removal
    /// resets the clock even if an earlier removal was months ago.
    func removeAttachmentReferences(itemID: UUID, ownerID: UUID? = nil, keeping: Set<UUID> = []) throws {
        let ids: [UUID]
        if let ownerID {
            ids = try db.query("DELETE FROM attachment_refs WHERE item_id = ? AND owner_id = ? RETURNING attachment_id",
                               [itemID, ownerID]) { $0.uuid("attachment_id") }
        } else {
            ids = try db.query("DELETE FROM attachment_refs WHERE item_id = ? RETURNING attachment_id",
                               [itemID]) { $0.uuid("attachment_id") }
        }
        guard !ids.isEmpty else { return }
        let removedAt = String(now().timeIntervalSince1970)
        for id in Set(ids).subtracting(keeping) {
            try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)", [Self.detachPrefix + id.uuidString, removedAt])
        }
    }

    /// Trash, proposals, drafts, board undo and revisions all count as references.
    /// Allow a full retention window after the last note or board releases a file.
    @discardableResult
    public func collectGarbage(retention: TimeInterval = 7 * 24 * 3600) -> Int64 {
        collectGarbageReportingFailures(retention: retention).freedBytes
    }

    public func collectGarbageReportingFailures(retention: TimeInterval = 7 * 24 * 3600) -> (freedBytes: Int64, failed: Bool) {
        collectGarbage(retention: retention, removing: Self.unlinkUnusedObject)
    }

    private static let cleanupPrefix = "unusedObject:v1:"
    private static let detachPrefix = "attachmentDetached:v1:"
    private static let cleanupFailure = StorageError("object_cleanup", "An unused file couldn’t be verified or removed.")
    private typealias CleanupRecord = (key: String, value: String)

    private static func unlinkUnusedObject(_ file: URL) throws {
        guard unlink(file.path) == 0 else { throw cleanupFailure }
    }

    func collectGarbage(retention: TimeInterval, removing remove: (URL) throws -> Void) -> (freedBytes: Int64, failed: Bool) {
        let cutoff = now().addingTimeInterval(-retention)
        // One indexed prefix lookup alongside the normal candidate query. Never scan Objects.
        guard let candidates = try? sync({ () throws -> [CleanupRecord] in
            guard db.isOpen, !db.isInTransaction else { throw Self.cleanupFailure }
            return try db.query("""
                SELECT key, value FROM meta WHERE key GLOB '\(Self.cleanupPrefix)*'
                UNION ALL
                SELECT id, '' FROM attachments WHERE created_at < ? AND id NOT IN (SELECT attachment_id FROM attachment_refs)
                """, [cutoff]) { ($0.string("key"), $0.string("value")) }
        }) else { return (0, true) }
        var freed: Int64 = 0
        var failed = false
        for candidate in candidates {
            do {
                let pending: CleanupRecord?
                if let id = UUID(uuidString: candidate.key) {
                    pending = try stageUnusedObject(id, detachedBefore: retention > 0 ? cutoff : nil)
                }
                else { pending = candidate }
                if let pending { freed += try finishUnusedObject(pending, removing: remove) }
            } catch { failed = true }
        }
        return (freed, failed)
    }

    /// Only release records returned to this import. A matching digest can
    /// belong to other imports, another window, Trash or historical revisions.
    public func abandonImports(_ batch: [Attachment]) throws {
        guard !batch.isEmpty else { return }
        for attachment in batch {
            guard let pending = try stageUnusedObject(attachment.id) else { continue }
            _ = try finishUnusedObject(pending, removing: Self.unlinkUnusedObject)
        }
        notify([.attachments])
    }

    private func stageUnusedObject(_ id: UUID, detachedBefore cutoff: Date? = nil) throws -> CleanupRecord? {
        let key = id.uuidString
        // Recheck under the cross-connection writer lock. A reference can
        // have been added since collecting the initial list of candidates.
        return try sync {
            guard db.isOpen, !db.isInTransaction else { throw Self.cleanupFailure }
            return try db.transaction {
                guard let current = try db.first("SELECT * FROM attachments WHERE id = ?", [id], Self.attachment) else { return nil }
                let detached = Self.detachPrefix + key
                if let cutoff {
                    guard current.createdAt < cutoff else { return nil }
                    if let stamp = try db.first("SELECT value FROM meta WHERE key = ?", [detached], { $0.string("value") }) {
                        guard let time = Double(stamp), time.isFinite else { throw Self.cleanupFailure }
                        guard time < cutoff.timeIntervalSince1970 else { return nil }
                    }
                }
                let retained = try db.scalarInt("""
                    SELECT EXISTS(SELECT 1 FROM attachment_refs WHERE attachment_id = ?)
                        OR EXISTS(SELECT 1 FROM proposals WHERE status IN ('pending', 'conflict') AND instr(payload, ?) > 0)
                        OR EXISTS(SELECT 1 FROM meta WHERE key GLOB 'draft:*' AND instr(value, ?) > 0)
                        OR EXISTS(SELECT 1 FROM meta WHERE key GLOB 'boardUndoMedia:v1:*' AND instr(value, ?) > 0)
                        OR EXISTS(SELECT 1 FROM revisions WHERE instr(snapshot, ?) > 0)
                    """, [id, key, key, key, key])
                if retained != 0 { return nil }
                try db.run("DELETE FROM meta WHERE key = ?", [detached])
                try db.run("DELETE FROM attachments WHERE id = ?", [id])
                guard current.storage == .copied else { return nil }
                guard let digest = current.sha256, ArchiveTool.isDigest(digest) else { throw Self.cleanupFailure }
                guard try db.scalarInt("SELECT EXISTS(SELECT 1 FROM attachments WHERE sha256 = ?)", [digest]) == 0,
                      let identity = try cleanupIdentity(objectURL(sha: digest)) else { return nil }
                guard identity.size == current.byteSize else { throw Self.cleanupFailure }
                // Rollback restores both the attachment and the previous cleanup record.
                let pending = (key: Self.cleanupPrefix + digest, value: try JSON.string(identity))
                try db.run("INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)", [pending.key, pending.value])
                guard db.changes == 1 else { throw Self.cleanupFailure }
                return pending
            }
        }
    }

    private func cleanupIdentity(_ file: URL) throws -> ArchiveInstallJournal.Identity? {
        var info = stat()
        for dir in [paths.objects, file.deletingLastPathComponent()] {
            guard lstat(dir.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw Self.cleanupFailure
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw Self.cleanupFailure }
        }
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw Self.cleanupFailure
        }
        guard let identity = ArchiveInstallJournal.Identity(file) else { throw Self.cleanupFailure }
        return identity
    }

    private func finishUnusedObject(_ record: CleanupRecord, removing remove: (URL) throws -> Void) throws -> Int64 {
        let digest = String(record.key.dropFirst(Self.cleanupPrefix.count))
        guard record.key.hasPrefix(Self.cleanupPrefix), ArchiveTool.isDigest(digest) else { throw Self.cleanupFailure }
        let identity = try JSON.decode(ArchiveInstallJournal.Identity.self, record.value)
        let file = objectURL(sha: digest)
        // Hash outside both locks. The final writer transaction checks for adoption,
        // replacement and another collector already claiming this exact record.
        let verified = try cleanupIdentity(file) == identity && ArchiveTool.sha256(of: file) == digest
        return try sync {
            guard db.isOpen, !db.isInTransaction else { throw Self.cleanupFailure }
            return try db.transaction {
                try db.run("DELETE FROM meta WHERE key = ? AND value = ?", [record.key, record.value])
                guard db.changes == 1,
                      try db.scalarInt("SELECT EXISTS(SELECT 1 FROM attachments WHERE sha256 = ?)", [digest]) == 0,
                      let current = try cleanupIdentity(file) else { return 0 }
                guard verified, current == identity else { throw Self.cleanupFailure }
                try remove(file)
                return identity.size
            }
        }
    }

    private func removeUnclaimedObject(_ digest: String) throws -> Bool {
        try db.transaction {
            guard try db.scalarInt("SELECT COUNT(*) FROM attachments WHERE sha256 = ?", [digest]) == 0 else { return false }
            let file = objectURL(sha: digest)
            var info = stat()
            guard lstat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
            try FileManager.default.removeItem(at: file)
            return true
        }
    }

    public func storageUsage() -> StorageUsage {
        var usage = StorageUsage()
        sync {
            usage.attachmentCount = (try? db.scalarInt("SELECT COUNT(*) FROM attachments")) ?? 0
            usage.objectBytes = Int64((try? db.scalarInt("SELECT COALESCE(SUM(byte_size), 0) FROM (SELECT MAX(byte_size) AS byte_size FROM attachments WHERE storage = 'copied' GROUP BY sha256)")) ?? 0)
        }
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            usage.databaseBytes += ((try? fm.attributesOfItem(atPath: paths.database.path + suffix))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        if let e = fm.enumerator(at: paths.caches, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let url as URL in e { usage.cacheBytes += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
        return usage
    }

    /// Deletes rebuildable caches (thumbnails and materialized preview copies). Authoritative data is never stored there.
    public func purgeCaches() {
        try? purgeCachesReportingFailures()
    }

    /// Finish independent removals before reporting a partial cleanup to the user.
    public func purgeCachesReportingFailures() throws {
        try purgeCaches(removing: FileManager.default.removeItem(at:))
    }

    func purgeCaches(removing remove: (URL) throws -> Void) throws {
        var failed = false
        for dir in [paths.thumbnails, paths.caches.appendingPathComponent("Open", isDirectory: true)] {
            var info = stat()
            guard lstat(dir.path, &info) == 0 else {
                // The preview directory is created only when first needed.
                if errno != ENOENT { failed = true }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { failed = true; continue }
            do {
                for url in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                    do { try remove(url) } catch { failed = true }
                }
            } catch { failed = true }
        }
        if failed {
            throw StorageError("cache_cleanup", "Some caches couldn’t be cleared. Check folder permissions and try again.")
        }
    }
}
