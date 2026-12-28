import Foundation
import Compression
import CryptoKit
import Darwin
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
    /// Keep note history or a private recovery copy of a changed board before replacement.
    case replace
}

public struct ImportSummary: Equatable, Sendable {
    public var notebooks = 0, notes = 0, boards = 0, attachments = 0, skipped = 0, replaced = 0, duplicated = 0
    public var missingMedia: [String] = []
    public var preservedBoards = 0
    public var preservedNotes = 0
}

enum ArchiveTool {
    static let maxEntries = 500_000

    struct ReadLimits {
        var entries = UInt64(ArchiveTool.maxEntries)
        var bytes: UInt64 = 200 * 1024 * 1024 * 1024
        var ratioThreshold: UInt64 = 512 * 1024 * 1024

        func excessiveExpansion(_ output: UInt64, from input: UInt64) -> Bool {
            output > ratioThreshold && output / max(input, 1) > 200
        }
    }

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
        guard r.status == 0, chmod(temporary.path, 0o600) == 0, rename(temporary.path, destination.path) == 0 else {
            throw StorageError("archive_failed", "The backup file could not be written. Check that there is enough free space.")
        }
    }

    private struct ZipEntry {
        var name: String
        var isDirectory: Bool
        var method: UInt16
        var crc32: UInt32
        var compressedSize: UInt64
        var uncompressedSize: UInt64
        var localHeaderOffset: UInt64
    }

    private static let crc32Table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    private static func updateCRC32(_ crc: UInt32, bytes: UnsafeRawBufferPointer) -> UInt32 {
        var c = crc
        for b in bytes { c = crc32Table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c
    }

    private static func readU16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[d.startIndex + o]) | (UInt16(d[d.startIndex + o + 1]) << 8)
    }
    private static func readU32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(readU16(d, o)) | (UInt32(readU16(d, o + 2)) << 16)
    }
    private static func readU64(_ d: Data, _ o: Int) -> UInt64 {
        UInt64(readU32(d, o)) | (UInt64(readU32(d, o + 4)) << 32)
    }

    private static func readExact(_ handle: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: count) ?? Data()
        guard data.count == count else { throw StorageError("archive_invalid", "That backup appears truncated or damaged.") }
        return data
    }

    /// Parses and extracts a ZIP32/ZIP64 archive in-process: validates Central and Local headers together, refuses symlinks
    /// and traversal paths up front, enforces live decompression byte/ratio limits, checks CRC32, and writes files with O_NOFOLLOW.
    /// A nil destination exercises the identical decoder and limits without writing a second copy.
    static func unzipValidated(_ archive: URL, to destination: URL?, limits: ReadLimits = .init()) throws {
        let invalid = StorageError("archive_invalid", "That file is not a ShadowNotes backup (it is not a readable archive).")
        let unsafe = StorageError("archive_unsafe", "That archive contains unsafe entries and was not opened.")
        let fd = Darwin.open(archive.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { Darwin.close(fd); throw invalid }
        let fileSize = UInt64(st.st_size)
        guard fileSize >= 22 else { Darwin.close(fd); throw invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        // Locate End of Central Directory (EOCD) within the trailing 65,557 bytes.
        let tailSize = Int(min(fileSize, 65_557))
        let tailOffset = fileSize - UInt64(tailSize)
        let tail = try readExact(handle, at: tailOffset, count: tailSize)
        var eocdPos: Int?
        var scan = tail.count - 22
        while scan >= 0 {
            if readU32(tail, scan) == 0x0605_4B50 {
                let commentLen = Int(readU16(tail, scan + 20))
                if scan + 22 + commentLen == tail.count { eocdPos = scan; break }
            }
            scan -= 1
        }
        guard let eocdPos else { throw invalid }
        var entryCount = UInt64(readU16(tail, eocdPos + 10))
        var cdSize = UInt64(readU32(tail, eocdPos + 12))
        var cdOffset = UInt64(readU32(tail, eocdPos + 16))
        let eocdFileOffset = tailOffset + UInt64(eocdPos)

        // Check for ZIP64 EOCD Locator immediately preceding EOCD.
        if eocdFileOffset >= 20 {
            let loc = try readExact(handle, at: eocdFileOffset - 20, count: 20)
            if readU32(loc, 0) == 0x0706_4B50 {
                let zip64Offset = readU64(loc, 8)
                guard zip64Offset + 56 <= fileSize else { throw invalid }
                let z64 = try readExact(handle, at: zip64Offset, count: 56)
                guard readU32(z64, 0) == 0x0606_4B50 else { throw invalid }
                entryCount = readU64(z64, 32)
                cdSize = readU64(z64, 40)
                cdOffset = readU64(z64, 48)
            }
        }
        guard entryCount <= limits.entries, cdSize <= 256 * 1024 * 1024,
              let cdEnd = cdOffset.addingReportingOverflow(cdSize).overflow ? nil : cdOffset + cdSize,
              cdEnd <= fileSize else { throw invalid }

        let cd = try readExact(handle, at: cdOffset, count: Int(cdSize))
        var entries: [ZipEntry] = []
        entries.reserveCapacity(Int(entryCount))
        var seenPaths = Set<String>()
        var declaredUncompressed: UInt64 = 0
        var declaredCompressed: UInt64 = 0
        var cursor = 0
        for _ in 0..<entryCount {
            guard cursor + 46 <= cd.count, readU32(cd, cursor) == 0x0201_4B50 else { throw invalid }
            let versionMadeBy = readU16(cd, cursor + 4)
            let flags = readU16(cd, cursor + 8)
            let method = readU16(cd, cursor + 10)
            let crc = readU32(cd, cursor + 16)
            var compSize = UInt64(readU32(cd, cursor + 20))
            var uncompSize = UInt64(readU32(cd, cursor + 24))
            let nameLen = Int(readU16(cd, cursor + 28))
            let extraLen = Int(readU16(cd, cursor + 30))
            let commentLen = Int(readU16(cd, cursor + 32))
            let externalAttr = readU32(cd, cursor + 38)
            var localOffset = UInt64(readU32(cd, cursor + 42))
            let headerEnd = cursor + 46 + nameLen + extraLen + commentLen
            guard headerEnd <= cd.count else { throw invalid }
            guard (flags & 0x0001) == 0 else { throw invalid } // Encrypted archives unsupported.
            guard method == 0 || method == 8 else { throw invalid }

            let nameData = cd.subdata(in: (cursor + 46)..<(cursor + 46 + nameLen))
            guard let name = String(data: nameData, encoding: .utf8), !name.isEmpty else { throw unsafe }
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            if name.hasPrefix("/") || name.hasPrefix("~") || parts.contains("..") || name.contains("\\") || name.unicodeScalars.contains(where: { $0.value < 0x20 }) {
                throw unsafe
            }
            // Parse ZIP64 extra field (0x0001) if any 32-bit field is sentinel 0xFFFFFFFF.
            if uncompSize == 0xFFFF_FFFF || compSize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                var ePos = cursor + 46 + nameLen
                let eEnd = ePos + extraLen
                while ePos + 4 <= eEnd {
                    let tag = readU16(cd, ePos), len = Int(readU16(cd, ePos + 2))
                    guard ePos + 4 + len <= eEnd else { throw invalid }
                    if tag == 0x0001 {
                        var f = ePos + 4
                        if uncompSize == 0xFFFF_FFFF { guard f + 8 <= ePos + 4 + len else { throw invalid }; uncompSize = readU64(cd, f); f += 8 }
                        if compSize == 0xFFFF_FFFF { guard f + 8 <= ePos + 4 + len else { throw invalid }; compSize = readU64(cd, f); f += 8 }
                        if localOffset == 0xFFFF_FFFF { guard f + 8 <= ePos + 4 + len else { throw invalid }; localOffset = readU64(cd, f); f += 8 }
                        break
                    }
                    ePos += 4 + len
                }
            }
            // Reject symlinks, FIFOs, devices and sockets before creating anything on disk.
            let hostOS = versionMadeBy >> 8
            let unixMode = (externalAttr >> 16) & 0o170000
            if hostOS == 3 || unixMode != 0 {
                guard unixMode == 0 || unixMode == UInt32(S_IFREG) || unixMode == UInt32(S_IFDIR) else { throw unsafe }
            }
            let isDir = name.hasSuffix("/") || unixMode == UInt32(S_IFDIR)
            let normalized = isDir ? String(name.dropLast(name.hasSuffix("/") ? 1 : 0)) : name
            if !isDir, !seenPaths.insert(normalized.lowercased()).inserted { throw unsafe }
            let (nextUncomp, uOverflow) = declaredUncompressed.addingReportingOverflow(uncompSize)
            let (nextComp, cOverflow) = declaredCompressed.addingReportingOverflow(compSize)
            guard !uOverflow, !cOverflow else { throw unsafe }
            declaredUncompressed = nextUncomp
            declaredCompressed = nextComp
            entries.append(ZipEntry(name: name, isDirectory: isDir, method: method, crc32: crc,
                                    compressedSize: compSize, uncompressedSize: uncompSize, localHeaderOffset: localOffset))
            cursor = headerEnd
        }

        if declaredUncompressed > limits.bytes || limits.excessiveExpansion(declaredUncompressed, from: declaredCompressed) {
            throw StorageError("archive_unsafe", "That archive expands to an unreasonable size and was not opened.")
        }
        let fm = FileManager.default
        var freeBytes = UInt64.max
        if let destination {
            freeBytes = UInt64(max(0, (try? destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? Int64.max))
            if declaredUncompressed > freeBytes { throw StorageError.diskFull }
            try fm.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let basePath = destination?.resolvingSymlinksInPath().path
        var totalWritten: UInt64 = 0
        var totalRead: UInt64 = 0

        for entry in entries {
            // Verify the Local File Header matches the Central Directory to eliminate parser differentials.
            guard entry.localHeaderOffset + 30 <= fileSize else { throw invalid }
            let lh = try readExact(handle, at: entry.localHeaderOffset, count: 30)
            guard readU32(lh, 0) == 0x0403_4B50 else { throw invalid }
            let localMethod = readU16(lh, 8)
            let localNameLen = Int(readU16(lh, 26))
            let localExtraLen = Int(readU16(lh, 28))
            guard localMethod == entry.method else { throw invalid }
            let localNameOffset = entry.localHeaderOffset + 30
            guard localNameOffset + UInt64(localNameLen + localExtraLen) <= fileSize else { throw invalid }
            let localNameData = try readExact(handle, at: localNameOffset, count: localNameLen)
            guard String(data: localNameData, encoding: .utf8) == entry.name else { throw unsafe }
            let dataStart = localNameOffset + UInt64(localNameLen + localExtraLen)
            let (dataEnd, endOverflow) = dataStart.addingReportingOverflow(entry.compressedSize)
            guard !endOverflow, dataEnd <= fileSize else { throw invalid }

            let cleanName = entry.name.hasSuffix("/") ? String(entry.name.dropLast()) : entry.name
            if cleanName.isEmpty { continue }
            var outFD: Int32 = -1
            if let destination, let basePath {
                let target = destination.appendingPathComponent(cleanName)
                let parent = target.deletingLastPathComponent()
                try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let resolvedParent = parent.resolvingSymlinksInPath().path
                guard resolvedParent == basePath || resolvedParent.hasPrefix(basePath + "/") else { throw unsafe }
                if entry.isDirectory {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    continue
                }
                outFD = Darwin.open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                guard outFD >= 0 else { throw unsafe }
            } else if entry.isDirectory {
                continue
            }
            defer { if outFD >= 0 { Darwin.close(outFD) } }

            func writeBytes(_ ptr: UnsafeRawPointer, count: Int) throws {
                guard outFD >= 0 else { return }
                var off = 0
                while off < count {
                    let n = Darwin.write(outFD, ptr.advanced(by: off), count - off)
                    if n > 0 { off += n }
                    else if n < 0 && errno == EINTR { continue }
                    else if n < 0 && errno == ENOSPC { throw StorageError.diskFull }
                    else { throw StorageError("archive_invalid", "That backup could not be unpacked. It may be damaged or incomplete.") }
                }
            }

            try handle.seek(toOffset: dataStart)
            var crc: UInt32 = 0xFFFF_FFFF
            var writtenForEntry: UInt64 = 0

            func checkLiveLimits(addedOut: UInt64, addedIn: UInt64) throws {
                let (ew, eo) = writtenForEntry.addingReportingOverflow(addedOut)
                let (tw, to) = totalWritten.addingReportingOverflow(addedOut)
                let (tr, ro) = totalRead.addingReportingOverflow(addedIn)
                guard !eo, !to, !ro, ew <= entry.uncompressedSize, tw <= limits.bytes else {
                    throw StorageError("archive_unsafe", "That archive expands past its declared size and was not opened.")
                }
                if tw > freeBytes { throw StorageError.diskFull }
                if limits.excessiveExpansion(tw, from: tr) {
                    throw StorageError("archive_unsafe", "That archive expands to an unreasonable size and was not opened.")
                }
                writtenForEntry = ew; totalWritten = tw; totalRead = tr
            }

            if entry.method == 0 {
                guard entry.compressedSize == entry.uncompressedSize else { throw invalid }
                var remaining = entry.compressedSize
                while remaining > 0 {
                    let step = Int(min(remaining, 1 << 20))
                    let chunk = try autoreleasepool { try handle.read(upToCount: step) } ?? Data()
                    guard chunk.count == step else { throw invalid }
                    try checkLiveLimits(addedOut: UInt64(chunk.count), addedIn: UInt64(chunk.count))
                    try chunk.withUnsafeBytes { raw in
                        crc = updateCRC32(crc, bytes: raw)
                        if let base = raw.baseAddress { try writeBytes(base, count: raw.count) }
                    }
                    remaining -= UInt64(chunk.count)
                }
            } else {
                var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
                                                src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                    throw invalid
                }
                defer { compression_stream_destroy(&stream) }
                let outCap = 256 * 1024
                var outBuf = [UInt8](repeating: 0, count: outCap)
                var remaining = entry.compressedSize
                var finished = false
                while !finished {
                    let step = Int(min(remaining, 64 * 1024))
                    let chunk = step > 0 ? (try autoreleasepool { try handle.read(upToCount: step) } ?? Data()) : Data()
                    guard chunk.count == step else { throw invalid }
                    remaining -= UInt64(chunk.count)
                    let flags: Int32 = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                    try chunk.withUnsafeBytes { srcRaw in
                        stream.src_ptr = srcRaw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
                        stream.src_size = chunk.count
                        var inputAccounted = false
                        while true {
                            let status = outBuf.withUnsafeMutableBufferPointer { dstBuf -> compression_status in
                                stream.dst_ptr = dstBuf.baseAddress!
                                stream.dst_size = outCap
                                return compression_stream_process(&stream, flags)
                            }
                            let produced = outCap - stream.dst_size
                            let inDelta = inputAccounted ? UInt64(0) : UInt64(chunk.count)
                            inputAccounted = true
                            if produced > 0 || inDelta > 0 {
                                try checkLiveLimits(addedOut: UInt64(produced), addedIn: inDelta)
                            }
                            if produced > 0 {
                                try outBuf.withUnsafeBytes { raw in
                                    let slice = UnsafeRawBufferPointer(start: raw.baseAddress, count: produced)
                                    crc = updateCRC32(crc, bytes: slice)
                                    if let base = raw.baseAddress { try writeBytes(base, count: produced) }
                                }
                            }
                            if status == COMPRESSION_STATUS_END { finished = true; break }
                            guard status == COMPRESSION_STATUS_OK else { throw invalid }
                            if stream.src_size == 0 && produced == 0 {
                                if remaining == 0 { throw invalid }
                                break
                            }
                        }
                    }
                }
            }
            guard writtenForEntry == entry.uncompressedSize, (crc ^ 0xFFFF_FFFF) == entry.crc32 else {
                throw StorageError("archive_corrupt", "A file inside the backup failed its integrity check. Nothing was imported.")
            }
        }
        if let destination { try rejectUnsafeEntries(in: destination) }
    }

    /// After extraction: nothing but regular files and directories, and nothing that resolves outside the destination.
    static func rejectUnsafeEntries(in root: URL) throws {
        let base = root.resolvingSymlinksInPath().path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey], options: []) else { return }
        for case let url as URL in e {
            let v = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey])
            let resolved = url.resolvingSymlinksInPath().path
            if v.isSymbolicLink == true || !(v.isRegularFile == true || v.isDirectory == true) || !(resolved == base || resolved.hasPrefix(prefix)) {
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

    static func hex(_ digest: SHA256.Digest) -> String {
        let alphabet = Array("0123456789abcdef".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(alphabet[Int(byte >> 4)])
            bytes.append(alphabet[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func sha256(of url: URL, isCancelled: () -> Bool = { false }) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            if isCancelled() { throw StorageError("cancelled", "Import cancelled.") }
            let chunk = try autoreleasepool { try handle.read(upToCount: 1 << 20) } ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hex(hasher.finalize())
    }
}

extension Store {
    // MARK: - Backup

    /// Writes a portable ZIP archive: manifest, JSON records, original media bytes, checksums and a readable Markdown copy.
    /// - Parameter notebookIDs: limit to these notebooks (and their sub-notebooks); `nil` backs up everything including the Inbox and Trash.
    @discardableResult
    public func exportArchive(to destination: URL, notebookIDs: Set<UUID>? = nil, progress: ((Double) -> Void)? = nil) throws -> ArchiveManifest {
        try exportArchive(to: destination, notebookIDs: notebookIDs, limits: .init(), progress: progress)
    }

    @discardableResult
    func exportArchive(to destination: URL, notebookIDs: Set<UUID>? = nil, limits: ArchiveTool.ReadLimits,
                       progress: ((Double) -> Void)? = nil) throws -> ArchiveManifest {
        // Existing API clients also save a sibling ZIP next to the database.
        // Never allow those clients to overwrite live data or use a managed subfolder.
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        if destination.pathExtension.lowercased() != "zip" ||
            parent.path != paths.root.resolvingSymlinksInPath().standardizedFileURL.path {
            try SingleFileExport.checkDestination(destination, outside: paths)
        }
        let manifest = try SingleFileExport.write(to: destination) { staged in
            let collected = try collectArchive(to: staged, notebookIDs: notebookIDs, limits: limits, progress: progress)
            // Only the finished ZIP tells us the directory count and expansion of every streamed prefix.
            do {
                try ArchiveTool.unzipValidated(staged, to: nil, limits: limits)
            } catch {
                throw StorageError("archive_failed", "The new ZIP failed restore checks. The previous backup is unchanged. \(error.localizedDescription)")
            }
            return collected
        }
        progress?(1)
        return manifest
    }

    private func collectArchive(to destination: URL, notebookIDs: Set<UUID>?, limits: ArchiveTool.ReadLimits,
                                progress: ((Double) -> Void)?) throws -> ArchiveManifest {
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
        try write(notebookIDs == nil ? archiveCollections() : [], "records/smart_collections.json")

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
        var mediaBudget = limits.bytes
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
                // Reject oversized media libraries before hashing or compressing the staged tree.
                guard size >= 0, UInt64(size) <= mediaBudget else {
                    throw StorageError("archive_failed", "Copied media exceeds the restore size limit. The previous backup is unchanged.")
                }
                mediaBudget -= UInt64(size)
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
        try recoverInterruptedArchiveImports()
        let (manifest, root) = try Self.verifyArchive(at: url, staging: paths.staging)
        defer {
            // Verification permits exactly one enclosing folder. Never walk
            // beyond the specific temporary extraction allocated for this call.
            let parent = root.deletingLastPathComponent()
            let work = parent.path == paths.staging.path ? root : parent
            if work.deletingLastPathComponent().path == paths.staging.path, work.lastPathComponent.hasPrefix("import-") {
                try? fm.removeItem(at: work)
            }
        }
        func read<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
            do { return try JSON.decoder.decode(type, from: Data(contentsOf: root.appendingPathComponent(path))) }
            catch { throw StorageError("archive_corrupt", "The backup record “\(path)” could not be read. Nothing was imported.") }
        }
        let archivedNotebooks = try read([Notebook].self, "records/notebooks.json")
        let summaries = try read([ItemSummary].self, "records/items.json")
        let archivedAttachments = try read([ArchiveAttachment].self, "records/attachments.json")
        let collectionPath = "records/smart_collections.json"
        let collections = try manifest.files.contains(where: { $0.path == collectionPath })
            ? read([SmartCollection].self, collectionPath) : []
        let archivedIDs = Set(archivedAttachments.map { $0.attachment.id })
        let invalid = StorageError("archive_corrupt", "The backup contains inconsistent records. Nothing was imported.")
        guard archivedIDs.count == archivedAttachments.count, archivedIDs.count == manifest.attachmentCount,
              Set(summaries.map(\.id)).count == summaries.count,
              summaries.filter({ $0.kind == .note }).count == manifest.noteCount,
              summaries.filter({ $0.kind == .board }).count == manifest.boardCount,
              Set(archivedNotebooks.map(\.id)).count == archivedNotebooks.count,
              archivedNotebooks.count == manifest.notebookCount else { throw invalid }
        func checkedRecord(for item: ItemSummary) throws -> ArchiveItem {
            let path = "records/\(item.kind == .note ? "notes" : "boards")/\(item.id.uuidString).json"
            let record = try read(ArchiveItem.self, path)
            guard record.summary == item else { throw invalid }
            switch item.kind {
            case .note:
                guard let blocks = record.blocks, record.board == nil,
                      Set(blocks.map(\.id)).count == blocks.count,
                      archivedIDs.isSuperset(of: blocks.compactMap(\.attachmentID)) else { throw invalid }
            case .board:
                guard let board = record.board, record.blocks == nil,
                      archivedIDs.isSuperset(of: board.nodes.compactMap(\.attachmentID)) else { throw invalid }
                let nodes = Set(board.nodes.map(\.id))
                guard nodes.count == board.nodes.count, Set(board.edges.map(\.id)).count == board.edges.count,
                      board.edges.allSatisfy({ nodes.contains($0.from) && nodes.contains($0.to) && $0.from != $0.to })
                else { throw invalid }
            }
            return record
        }
        var summary = ImportSummary()

        // Verify before taking the writer lock. Keep bytes in the extracted
        // directory until we know which records the user elected to restore.
        var journal = ArchiveInstallJournal()
        var verified = [String: ArchiveInstallJournal.Identity]()
        let changedMedia = StorageError("archive_changed", "Media changed during restore. Please try again.")
        do {
            for (index, entry) in archivedAttachments.enumerated() {
                let a = entry.attachment
                guard a.byteSize >= 0, a.storage == .copied || a.sha256 == nil else { throw invalid }
                if a.storage == .copied {
                    guard let sha = a.sha256, ArchiveTool.isDigest(sha) else { throw invalid }
                    let source = root.appendingPathComponent("media/\(sha)/data")
                    guard let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) == a.byteSize else { throw invalid }
                    if verified[sha] != nil || journal.staged[sha] != nil {
                        progress?(0.6 * Double(index + 1) / Double(archivedAttachments.count))
                        continue
                    }
                    guard let staged = ArchiveInstallJournal.Identity(source),
                          try ArchiveTool.sha256(of: source) == sha else { throw StorageError("archive_corrupt", "Media for “\(a.filename)” does not match its checksum. Nothing was imported.") }
                    let dest = objectURL(sha: sha)
                    if fm.fileExists(atPath: dest.path) {
                        guard let identity = ArchiveInstallJournal.Identity(dest), try ArchiveTool.sha256(of: dest) == sha else { throw StorageError("archive_corrupt", "An existing media file is damaged. Restore the backup into a new workspace.") }
                        verified[sha] = identity
                    } else {
                        journal.staged[sha] = staged
                    }
                }
                progress?(0.6 * Double(index + 1) / Double(max(archivedAttachments.count, 1)))
            }

            try sync {
                try journal.prepare(db)
                try db.transaction {
                    try journal.claim(db)
                    // Plan identities before importing any record. A note may
                    // refer to a later board, itself or another restored note.
                    var remappedItems: [UUID: UUID] = [:]
                    var neededAttachments = Set<UUID>()
                    for original in summaries {
                        let record = try checkedRecord(for: original)
                        if item(original.id) != nil {
                            if collisions == .skip { continue }
                            if collisions == .keepBoth { remappedItems[original.id] = UUID() }
                        }
                        if let blocks = record.blocks { neededAttachments.formUnion(blocks.compactMap(\.attachmentID)) }
                        if let doc = record.board { neededAttachments.formUnion(doc.nodes.compactMap(\.attachmentID)) }
                    }
                    func restoredLink(_ link: String) -> String {
                        guard let id = ItemLink.itemID(from: link), let newID = remappedItems[id] else { return link }
                        return ItemLink.url(for: newID)
                    }
                    var remappedAttachments: [UUID: UUID] = [:]
                    for entry in archivedAttachments where neededAttachments.contains(entry.attachment.id) {
                        var a = entry.attachment
                        a.filename = Validation.sanitizeFilename(a.filename)
                        if let sha = a.sha256 {
                            let dest = objectURL(sha: sha)
                            if let prior = verified[sha] {
                                guard ArchiveInstallJournal.Identity(dest) == prior else { throw changedMedia }
                            } else {
                                guard !fm.fileExists(atPath: dest.path) else { throw changedMedia }
                                let source = root.appendingPathComponent("media/\(sha)/data")
                                guard let identity = journal.staged[sha], ArchiveInstallJournal.Identity(source) == identity else {
                                    throw StorageError("archive_changed", "Media changed during restore. Please try again.")
                                }
                                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
                                try fm.moveItem(at: source, to: dest)
                                guard ArchiveInstallJournal.Identity(dest) == identity else { throw changedMedia }
                                verified[sha] = identity
                            }
                        }
                        if let existing = attachment(a.id) {
                            // Two nil hashes do not identify a linked file.
                            if a.storage == .copied, existing.storage == .copied, existing.sha256 == a.sha256,
                               existing.filename == a.filename, existing.contentType == a.contentType,
                               existing.byteSize == a.byteSize, existing.category == a.category { continue }
                            let newID = UUID()
                            remappedAttachments[a.id] = newID
                            a.id = newID
                        }
                        if a.storage == .linked { summary.missingMedia.append(a.filename) }
                        try insertAttachment(a, bookmark: nil, originalPath: nil)
                        summary.attachments += 1
                    }
                    // Parents before children; enforce notebook nesting limits and non-empty names.
                    var pending = archivedNotebooks, guardCount = 0
                    while !pending.isEmpty, guardCount < Limits.maxNotebookDepth + 2 {
                        guardCount += 1
                        var next: [Notebook] = []
                        for nb in pending {
                            if notebook(nb.id) != nil { continue }
                            if let parent = nb.parentID, notebook(parent) == nil, archivedNotebooks.contains(where: { $0.id == parent }) { next.append(nb); continue }
                            var parent = nb.parentID.flatMap { notebook($0) }?.id
                            if let p = parent, depth(ofNotebook: p) >= Limits.maxNotebookDepth { parent = nil }
                            let cleanName = String(Validation.cleanTitle(nb.name).prefix(Limits.maxNotebookNameLength))
                            let finalName = cleanName.isEmpty ? "Imported Notebook" : cleanName
                            try db.run("INSERT INTO notebooks(id, name, parent_id, sort_index, created_at, modified_at, is_sample) VALUES(?,?,?,?,?,?,?)",
                                       [nb.id, finalName, parent, nb.sortIndex, nb.createdAt, nb.modifiedAt, nb.isSample])
                            summary.notebooks += 1
                        }
                        pending = next
                    }
                    guard pending.isEmpty else { throw invalid }
                    for original in summaries {
                        var item = original
                        let record = try checkedRecord(for: original)
                        if let nb = item.notebookID, notebook(nb) == nil { item.notebookID = nil }
                        var remapNodes = false
                        if let existing = self.item(item.id) {
                            switch collisions {
                            case .skip: summary.skipped += 1; continue
                            case .keepBoth:
                                guard let newID = remappedItems[item.id] else { throw invalid }
                                item.id = newID
                                if item.title.count + 11 <= Limits.maxTitleLength { item.title += " (restored)" }
                                remapNodes = true
                                summary.duplicated += 1
                            case .replace:
                                guard existing.kind == item.kind else {
                                    throw StorageError("invalid_state", "Cannot replace an existing \(existing.kind.rawValue) with an archived \(item.kind.rawValue) that shares its ID. Use Keep Both instead.")
                                }
                                let organizationChanged = Set(item.tags) != Set(existing.tags) ||
                                    item.notebookID != existing.notebookID || item.isFavorite != existing.isFavorite ||
                                    item.isPinned != existing.isPinned || (item.trashedAt == nil) != (existing.trashedAt == nil)
                                if existing.kind == .note {
                                    try snapshot(existing, reason: "Before restoring from a backup")
                                    if organizationChanged {
                                        try preserveNoteBeforeRestore(existing)
                                        summary.preservedNotes += 1
                                    }
                                } else if let incoming = record.board {
                                    // Boards have no note revision history. Preserve the whole
                                    // graph inside this same transaction, including its media
                                    // references, before replacing anything the writer changed.
                                    let current = try boardDocument(existing.id)
                                    let relinked = incoming.nodes.contains { node in
                                        node.attachmentID.map { remappedAttachments[$0] != nil } ?? false
                                    }
                                    if current != incoming || relinked || item.title != existing.title || organizationChanged {
                                        try preserveBoardBeforeRestore(existing, current)
                                        summary.preservedBoards += 1
                                    }
                                }
                                let existingRowID = try db.first("SELECT rowid FROM items WHERE id = ?", [existing.id]) { $0.int64("rowid") }
                                for table in ["blocks", "nodes", "edges"] { try db.run("DELETE FROM \(table) WHERE item_id = ?", [existing.id]) }
                                try removeAttachmentReferences(itemID: existing.id)
                                try db.run("DELETE FROM links WHERE source_item_id = ?", [existing.id])
                                try db.run("DELETE FROM item_tags WHERE item_id = ?", [existing.id])
                                try deleteSearchEntry(existing.id, rowid: existingRowID)
                                // Inbox origin belongs to the trashed version, never its replacement.
                                try db.run("DELETE FROM meta WHERE key = ?", ["inboxOrigin:" + existing.id.uuidString])
                                try db.run("DELETE FROM items WHERE id = ?", [existing.id])
                                item.revision = existing.revision + 1
                                summary.replaced += 1
                            }
                        }
                        item.title = try Validation.validatedTitle(item.title)
                        if let thumb = item.thumbnailAttachmentID, let remapped = remappedAttachments[thumb] { item.thumbnailAttachmentID = remapped }
                        try insertItem(item)
                        switch item.kind {
                        case .note:
                            var rawBlocks = record.blocks ?? []
                            for i in rawBlocks.indices {
                                if let a = rawBlocks[i].attachmentID, let r = remappedAttachments[a] { rawBlocks[i].attachmentID = r }
                                guard !remappedItems.isEmpty else { continue }
                                rawBlocks[i].url = restoredLink(rawBlocks[i].url)
                                for j in rawBlocks[i].runs.indices {
                                    guard let link = rawBlocks[i].runs[j].link else { continue }
                                    let newLink = restoredLink(link)
                                    if rawBlocks[i].runs[j].text == link { rawBlocks[i].runs[j].text = newLink }
                                    rawBlocks[i].runs[j].link = newLink
                                }
                            }
                            let blocks = try Validation.sanitizeBlocks(rawBlocks, regenerateIDs: remapNodes || blockIDsInUse(rawBlocks))
                            try writeBlocks(blocks, itemID: item.id)
                            try refreshDerived(noteID: item.id, blocks: blocks)
                            summary.notes += 1
                        case .board:
                            var doc = record.board ?? BoardDocument()
                            for i in doc.nodes.indices {
                                if let a = doc.nodes[i].attachmentID, let r = remappedAttachments[a] { doc.nodes[i].attachmentID = r }
                                if let id = doc.nodes[i].targetItemID, let copy = remappedItems[id] { doc.nodes[i].targetItemID = copy }
                                doc.nodes[i].url = restoredLink(doc.nodes[i].url)
                            }
                            if remapNodes || nodeIDsInUse(doc.nodes) || edgeIDsInUse(doc.edges) {
                                doc = try Self.independentBoard(doc)
                            }
                            try db.run("UPDATE items SET viewport = ? WHERE id = ?", [try JSON.string(doc.viewport), item.id])
                            try writeBoardChange(BoardChange(upsertNodes: doc.nodes, upsertEdges: doc.edges), boardID: item.id)
                            let savedDoc = try boardDocument(item.id)
                            try refreshDerived(boardID: item.id, preloaded: savedDoc)
                            summary.boards += 1
                        }
                        if !item.tags.isEmpty { try setTags(item.tags, for: item.id) }
                        else { try reindex(item.id) }
                    }
                    let existingCollectionIDs = Set(try db.query("SELECT id FROM smart_collections") { $0.uuid("id") })
                    for c in collections where !existingCollectionIDs.contains(c.id) { try saveSmartCollection(c) }
                }
            }
        } catch {
            // If cleanup also fails, the durable journal remains for the next attempt.
            try? recoverInterruptedArchiveImports()
            throw error
        }
        progress?(1)
        notify([.items, .notebooks, .tags, .content, .attachments, .collections], items: summaries.map(\.id), source: "archiveRestore")
        return summary
    }

    private func blockIDsInUse(_ blocks: [ContentBlock]) -> Bool {
        for block in blocks {
            if ((try? db.scalarInt("SELECT EXISTS(SELECT 1 FROM blocks WHERE id = ?) OR EXISTS(SELECT 1 FROM nodes WHERE id = ?)", [block.id, block.id])) ?? 0) != 0 {
                return true
            }
        }
        return false
    }

    private func nodeIDsInUse(_ nodes: [BoardNode]) -> Bool {
        for node in nodes {
            if ((try? db.scalarInt("SELECT EXISTS(SELECT 1 FROM nodes WHERE id = ?) OR EXISTS(SELECT 1 FROM blocks WHERE id = ?)", [node.id, node.id])) ?? 0) != 0 {
                return true
            }
        }
        return false
    }

    // Earlier Versions only stores title and blocks. Keep the previous
    // organization separately, outside any grants on the restored note.
    private func preserveNoteBeforeRestore(_ existing: ItemSummary) throws {
        var kept = existing
        kept.id = UUID()
        let location = existing.notebookID.flatMap { notebook($0)?.name } ?? "Inbox"
        kept.title = String("Before restore (\(location)) — \(existing.displayTitle)".prefix(Limits.maxTitleLength))
        kept.notebookID = try privateRecoveryNotebook()
        kept.revision = 1
        let copy = try Validation.sanitizeBlocks(blocks(of: existing.id), regenerateIDs: true)
        try insertItem(kept)
        try writeBlocks(copy, itemID: kept.id)
        try refreshDerived(noteID: kept.id, blocks: copy)
        try setTags(kept.tags, for: kept.id)
    }

    private func preserveBoardBeforeRestore(_ existing: ItemSummary, _ document: BoardDocument) throws {
        let copy = try Self.independentBoard(document)
        var kept = existing
        kept.id = UUID()
        kept.notebookID = try privateRecoveryNotebook()
        let named = "Before restore — " + (existing.title.isEmpty ? "Untitled board" : existing.title)
        if named.count <= Limits.maxTitleLength { kept.title = named }
        kept.revision = 1
        try insertItem(kept)
        try db.run("UPDATE items SET viewport = ? WHERE id = ?", [try JSON.string(copy.viewport), kept.id])
        try writeBoardChange(BoardChange(upsertNodes: copy.nodes, upsertEdges: copy.edges), boardID: kept.id)
        try refreshDerived(boardID: kept.id, preloaded: copy)
        try setTags(kept.tags, for: kept.id)
    }

    private func edgeIDsInUse(_ edges: [BoardEdge]) -> Bool {
        for edge in edges {
            if ((try? db.scalarInt("SELECT EXISTS(SELECT 1 FROM edges WHERE id = ?)", [edge.id])) ?? 0) != 0 {
                return true
            }
        }
        return false
    }

    // MARK: - Export selected items

    /// Structured JSON for a board (nodes, edges, viewport) in the same shape the archive uses.
    public func exportBoardJSON(_ id: UUID) throws -> Data {
        let content = try board(id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(ArchiveItem(summary: content.item, board: content.document))
    }
}
