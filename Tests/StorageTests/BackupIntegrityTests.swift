import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class BackupIntegrityTests: StoreTestCase {
    func testMissingMediaFailsBeforeReplacingBackup() throws {
        let image = try store.importFile(at: tempFile("original.png", Self.pngData))
        _ = try store.createNote(in: nil, blocks: [ContentBlock(kind: .image, attachmentID: image.id)])
        let backup = root.appendingPathComponent("backup.zip")
        try store.exportArchive(to: backup)
        let previous = try Data(contentsOf: backup)
        let file = try XCTUnwrap(store.resolve(image).url)
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try store.exportArchive(to: backup))
        XCTAssertEqual(try Data(contentsOf: backup), previous)
    }

    func testVerifyRequiresRecordCoverageAndByteLengths() throws {
        _ = try store.createNote(in: nil, title: "Catalog")
        let backup = root.appendingPathComponent("backup.zip")
        try store.exportArchive(to: backup)
        let verified = try Store.verifyArchive(at: backup, staging: root)
        var manifest = verified.manifest
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        func checkInvalid() throws {
            try encoder.encode(manifest).write(to: verified.directory.appendingPathComponent("manifest.json"))
            XCTAssertThrowsError(try Store.verifyArchive(at: verified.directory, staging: root))
        }
        manifest.files[0].size += 1
        try checkInvalid()
        manifest.files.removeFirst()
        try checkInvalid()
    }

    func testImportedLinksRequireUserRelink() throws {
        let file = try tempFile("linked.png", Self.pngData)
        let image = try store.importFile(at: file, mode: .link)
        _ = try store.createNote(in: nil, blocks: [ContentBlock(kind: .image, attachmentID: image.id)])
        let backup = root.appendingPathComponent("backup.zip")
        try store.exportArchive(to: backup)
        let fresh = try Store(root: root.appendingPathComponent("restored"))
        defer { fresh.close() }
        try fresh.importArchive(from: backup)
        let restored = try XCTUnwrap(fresh.attachment(image.id))
        XCTAssertNil(fresh.resolve(restored).url)
        try fresh.relink(image.id, to: file)
        XCTAssertEqual(fresh.resolve(restored).url?.resolvingSymlinksInPath(), file.resolvingSymlinksInPath())
    }

    func testMarkdownDoesNotReplaceExistingNote() throws {
        let note = try store.createNote(in: nil, title: "Catalog")
        let prior = try tempFile("Catalog.md", Data("previous".utf8))
        let result = try store.exportNotes([note.id], to: prior.deletingLastPathComponent(), format: .markdown)
        XCTAssertNotEqual(result.first, prior)
        XCTAssertEqual(try Data(contentsOf: prior), Data("previous".utf8))
    }
}
