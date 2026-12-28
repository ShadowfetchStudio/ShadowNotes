import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class ArchiveInstallBoundaryTests: StoreTestCase {
    func testStagedZipChecksActualByteAndEntryCountsBeforeReplacement() throws {
        let note = try store.createNote(in: nil, title: "Keep me")
        let target = root.appendingPathComponent("existing.zip")
        let manifest = try store.exportArchive(to: target)
        let verified = try Store.verifyArchive(at: target, staging: root)
        let metadata = try Data(contentsOf: verified.directory.appendingPathComponent("manifest.json"))
        let bytes = manifest.files.reduce(UInt64(metadata.count)) { $0 + UInt64($1.size) }
        try store.exportArchive(to: target, limits: .init(bytes: bytes))
        let saved = try Data(contentsOf: target)
        for limits in [ArchiveTool.ReadLimits(bytes: bytes - 1),
                       ArchiveTool.ReadLimits(entries: UInt64(manifest.files.count))] {
            var completed = false
            XCTAssertThrowsError(try store.exportArchive(to: target, limits: limits) { if $0 == 1 { completed = true } }) {
                XCTAssertEqual(($0 as? StorageError)?.code, "archive_failed")
            }
            XCTAssertFalse(completed)
            XCTAssertEqual(try Data(contentsOf: target), saved)
            XCTAssertThrowsError(try ArchiveTool.unzipValidated(target, to: root.appendingPathComponent("rejected"), limits: limits))
        }
        let fresh = try Store(root: root.appendingPathComponent("restore"))
        defer { fresh.close() }
        try fresh.importArchive(from: target)
        XCTAssertEqual(fresh.item(note.id)?.title, "Keep me")
    }

    func testExpansionRefusalPreservesGoodBackup() throws {
        let target = root.appendingPathComponent("existing.zip")
        try store.exportArchive(to: target)
        let saved = try Data(contentsOf: target)
        let file = try store.importData(Data(repeating: 65, count: 4 << 20), filename: "repeat.txt")
        _ = try store.createNote(in: nil, blocks: [ContentBlock(kind: .file, attachmentID: file.id)])
        XCTAssertThrowsError(try store.exportArchive(to: target, limits: .init(bytes: 3 << 20))) {
            XCTAssertEqual(($0 as? StorageError)?.code, "archive_failed")
        }
        XCTAssertEqual(try Data(contentsOf: target), saved)
        XCTAssertThrowsError(try store.exportArchive(to: target, limits: .init(ratioThreshold: 1024))) {
            XCTAssertEqual(($0 as? StorageError)?.code, "archive_failed")
        }
        XCTAssertEqual(try Data(contentsOf: target), saved)
    }

    func testStreamingPrefixRejectedEvenWhenOverallRatioPasses() throws {
        // The first 64 KiB of compressed input expands beyond 200x. A less
        // compressible suffix keeps the declared overall ratio below 200x.
        var payload = Data(repeating: 65, count: 16 << 20)
        var seed: UInt32 = 1
        for _ in 0..<(256 << 10) {
            seed = seed &* 1664525 &+ 1013904223
            payload.append(UInt8(seed >> 24))
        }
        let source = try tempFile("mixed.txt", payload)
        let zip = root.appendingPathComponent("mixed.zip")
        try ArchiveTool.zip(directory: source.deletingLastPathComponent(), to: zip)
        let limits = ArchiveTool.ReadLimits(ratioThreshold: 1024)
        let output = root.appendingPathComponent("extract")
        XCTAssertThrowsError(try ArchiveTool.unzipValidated(zip, to: output, limits: limits))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("mixed.txt").path))
        XCTAssertThrowsError(try ArchiveTool.unzipValidated(zip, to: nil, limits: limits)) {
            XCTAssertEqual(($0 as? StorageError)?.code, "archive_unsafe")
        }
    }

    func testImportRollbackReclaimsNewObjectAndRetryCommits() throws {
        let source = try Store(root: root.appendingPathComponent("source"))
        defer { source.close() }
        let image = try source.importData(Self.pngData, filename: "restore.png")
        let note = try source.createNote(in: nil, blocks: [ContentBlock(kind: .image, attachmentID: image.id)])
        let archive = root.appendingPathComponent("restore.zip")
        try source.exportArchive(to: archive)
        let dest = store.objectURL(sha: try XCTUnwrap(image.sha256))
        try store.db.exec("""
            CREATE TEMP TRIGGER fail_install AFTER INSERT ON attachments BEGIN
                SELECT raise(ABORT, 'interrupt installation');
            END;
            """)
        XCTAssertThrowsError(try store.importArchive(from: archive))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertNil(store.item(note.id))
        try store.db.exec("DROP TRIGGER fail_install")
        try store.importArchive(from: archive)
        try reopen()
        XCTAssertEqual(try Data(contentsOf: dest), Self.pngData)
        XCTAssertEqual(store.attachments(of: note.id).map(\.id), [image.id])
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM meta WHERE key GLOB 'restoreInstall:v1:*'"), 0)
    }

    // Recreate the persisted state after a rolled-back transaction without
    // executing the importer's catch block or killing the test process.
    private func interruptInstall(_ bytes: Data) throws -> URL {
        let source = store.paths.staging.appendingPathComponent(UUID().uuidString)
        try bytes.write(to: source)
        let digest = try ArchiveTool.sha256(of: source)
        let destination = store.objectURL(sha: digest)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var journal = ArchiveInstallJournal()
        journal.staged[digest] = try XCTUnwrap(ArchiveInstallJournal.Identity(source))
        try journal.prepare(store.db)
        do {
            try store.db.transaction {
                try journal.claim(store.db)
                try FileManager.default.moveItem(at: source, to: destination)
                throw StorageError("interrupt", "Simulated interruption")
            }
        } catch let error as StorageError where error.code == "interrupt" {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
        return destination
    }

    func testInterruptedInstallCleanupBeforeRetryPreservesAdoptionsAndReplacements() throws {
        let orphan = try interruptInstall(Data("orphan".utf8))
        let adopted = try interruptInstall(Self.pngData)
        let bytes = Data("same content, different owner".utf8)
        let replaced = try interruptInstall(bytes)
        try bytes.write(to: replaced, options: .atomic)
        let peer = try Store(paths: store.paths)
        let image = try peer.importData(Self.pngData, filename: "adopted.png")
        peer.close()
        try reopen()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path), "Reopen must reclaim the interrupted install")
        // Cleanup must precede even the first attempt to allocate extraction space.
        XCTAssertThrowsError(try store.importArchive(from: root.appendingPathComponent("missing.zip")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(try Data(contentsOf: adopted), Self.pngData)
        XCTAssertNotNil(store.attachment(image.id))
        XCTAssertEqual(try Data(contentsOf: replaced), bytes)
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM meta WHERE key GLOB 'restoreInstall:v1:*'"), 0)
    }

    func testCompetingReconciliationCannotLeaveAnUnjournaledInstaller() throws {
        let source = try tempFile("staged", Self.pngData)
        var journal = ArchiveInstallJournal()
        let digest = try ArchiveTool.sha256(of: source)
        journal.staged[digest] = try XCTUnwrap(ArchiveInstallJournal.Identity(source))
        try journal.prepare(store.db)
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        try peer.recoverInterruptedArchiveImports()
        XCTAssertThrowsError(try store.db.transaction { try journal.claim(store.db) }) {
            XCTAssertEqual(($0 as? StorageError)?.code, "archive_changed")
        }
        XCTAssertEqual(try Data(contentsOf: source), Self.pngData)
    }
}
