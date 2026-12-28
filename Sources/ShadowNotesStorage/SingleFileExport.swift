import Foundation
import Darwin
import CryptoKit

/// A Save panel authorizes replacing a regular file. Keep the prior edition
/// intact until rendering, copying and verification have all finished.
public enum SingleFileExport {
    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }

        static func read(_ file: URL) throws -> Identity? {
            var info = stat()
            guard lstat(file.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw StorageError("access_denied", "The file couldn’t be checked. Choose another location.")
            }
            guard info.st_mode & S_IFMT == S_IFREG else {
                throw StorageError("invalid_file", "Choose a regular file, not a folder or symbolic link.")
            }
            return Identity(info)
        }
    }

    /// An external editor may have changed a preview without changing its name or size.
    /// Leave that file in place and find an unused or verified slot for the original.
    public static func previewDestination(_ file: URL, size: Int64, digest: String,
                                          cancelled: () -> Bool) throws -> (url: URL, verified: Bool) {
        let folder = file.deletingLastPathComponent()
        var candidate = file
        var index = 0
        while let prior = try Identity.read(candidate) {
            if cancelled() { throw CancellationError() }
            if prior.size == size,
               try ArchiveTool.sha256(of: candidate, isCancelled: cancelled) == digest,
               try Identity.read(candidate) == prior {
                return (candidate, true)
            }
            index += 1
            candidate = folder.deletingLastPathComponent()
                .appendingPathComponent("revisions/\(index)", isDirectory: true)
                .appendingPathComponent(folder.lastPathComponent, isDirectory: true)
                .appendingPathComponent(file.lastPathComponent)
        }
        return (candidate, false)
    }

    public static func checkDestination(_ file: URL, outside paths: WorkspacePaths) throws {
        let parent = file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        for protected in [paths.root, paths.caches] {
            let root = protected.resolvingSymlinksInPath().standardizedFileURL
            if parent.path == root.path || parent.path.hasPrefix(root.path + "/") {
                throw StorageError("workspace_destination", "Choose a folder outside the ShadowNotes data and cache folders.")
            }
        }
    }

    @discardableResult
    public static func write<Result>(to destination: URL, producing: (URL) throws -> Result) throws -> Result {
        let original = try Identity.read(destination)
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let area = parent.appendingPathComponent(".ShadowNotes-\(UUID().uuidString).partial", isDirectory: true)
        try fm.createDirectory(at: area, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: area) }
        let staged = area.appendingPathComponent(destination.lastPathComponent)
        let result = try producing(staged)
        guard try Identity.read(staged) != nil, try Identity.read(destination) == original else {
            throw StorageError("destination_changed", "The destination changed while saving. Choose another name and try again.")
        }
        let flags = original == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, destination.path, flags) == 0 else {
            throw StorageError("write_failed", "The new file couldn’t be moved into place. Choose another location.")
        }
        return result
    }

    public static func copy(_ source: URL, to destination: URL, checksum: String?, cancelled: () -> Bool) throws {
        func check() throws {
            if cancelled() { throw StorageError("cancelled", "Export cancelled.") }
        }
        try check()
        guard let identity = try Identity.read(source) else { throw StorageError("file_missing", "The original file is no longer available.") }
        if let other = try Identity.read(destination), other.inode == identity.inode && other.device == identity.device {
            throw StorageError("same_file", "This is the original file. Choose a different name or folder for the copy.")
        }
        try write(to: destination) { staged in
            let fd = Darwin.open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw StorageError("access_denied", "The original file couldn’t be opened.") }
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? input.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, Identity(info) == identity else {
                throw StorageError("source_changed", "The original file changed. Try saving the copy again.")
            }
            try Data().write(to: staged, options: .withoutOverwriting)
            let output = try FileHandle(forWritingTo: staged)
            defer { try? output.close() }
            var hash = SHA256()
            var count: Int64 = 0
            while count < identity.size {
                try check()
                let bytes = try autoreleasepool { try input.read(upToCount: 1 << 20) } ?? Data()
                guard !bytes.isEmpty else { break }
                hash.update(data: bytes)
                try output.write(contentsOf: bytes)
                count += Int64(bytes.count)
            }
            try output.synchronize()
            let measured = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard count == identity.size, checksum == nil || checksum == measured,
                  try ArchiveTool.sha256(of: staged, isCancelled: cancelled) == measured,
                  try Identity.read(source) == identity else {
                throw StorageError("source_changed", "The file changed or its contents couldn’t be verified. Nothing was replaced.")
            }
            try check()
        }
    }
}
