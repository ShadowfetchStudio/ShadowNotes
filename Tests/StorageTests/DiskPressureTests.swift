import XCTest
@testable import ShadowNotesStorage

final class DiskPressureTests: StoreTestCase {
    func testFullDatabaseRollsBackNewAttachmentButPreservesSharedObjectAndAllowsRetry() throws {
        let existing = try store.importData(Self.pngData, filename: "original.png")
        let originalURL = try XCTUnwrap(store.resolve(existing).url)
        let bytes = Data(repeating: 0x35, count: 65_536)
        let source = try tempFile("new.bin", bytes)
        let destination = store.objectURL(sha: try ArchiveTool.sha256(of: source))

        // Force SQLite to allocate pages only after the object has been installed or verified.
        let db = store.db
        try db.exec("""
            CREATE TABLE pressure(payload BLOB);
            CREATE TRIGGER fill_after_attachment AFTER INSERT ON attachments BEGIN
                INSERT INTO pressure VALUES(zeroblob(2097152));
            END;
            """)
        let previous = try db.scalarInt("PRAGMA max_page_count")
        let limit = try db.scalarInt("PRAGMA page_count") + 8
        XCTAssertEqual(try db.scalarInt("PRAGMA max_page_count = \(limit)"), limit)
        XCTAssertThrowsError(try store.importFile(at: source)) {
            XCTAssertEqual($0 as? StorageError, .diskFull)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertThrowsError(try store.importData(Self.pngData, filename: "duplicate.png")) {
            XCTAssertEqual($0 as? StorageError, .diskFull)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.staging.path).isEmpty)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM attachments"), 1)
        XCTAssertNotNil(store.attachment(existing.id))
        XCTAssertEqual(try Data(contentsOf: originalURL), Self.pngData)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertNil(store.integrityProblem())

        XCTAssertEqual(try db.scalarInt("PRAGMA max_page_count = \(previous)"), previous)
        let imported = try store.importFile(at: source)
        let duplicate = try store.importData(Self.pngData, filename: "duplicate.png")
        XCTAssertNotEqual(duplicate.id, existing.id)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM pressure"), 2)
        try reopen()
        XCTAssertEqual(store.storageUsage().attachmentCount, 3)
        XCTAssertEqual(store.resolve(try XCTUnwrap(store.attachment(imported.id))).url, destination)
        XCTAssertEqual(store.resolve(try XCTUnwrap(store.attachment(duplicate.id))).url, originalURL)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        XCTAssertEqual(try Data(contentsOf: originalURL), Self.pngData)
        XCTAssertNil(store.integrityProblem())
    }
}

extension DiskPressureTests {
    func testFailedAttachmentCommitRemovesOnlyNewlyInstalledBytes() throws {
        let existing = try store.importData(Self.pngData, filename: "original.png")
        let originalURL = try XCTUnwrap(store.resolve(existing).url)
        let bytes = Data("Commit failure".utf8)
        let source = try tempFile("fixture.bin", bytes)
        let destination = store.objectURL(sha: try ArchiveTool.sha256(of: source))
        try store.db.exec("""
            CREATE TABLE rejected(parent TEXT REFERENCES items(id) DEFERRABLE INITIALLY DEFERRED);
            CREATE TRIGGER fail_commit AFTER INSERT ON attachments BEGIN
                INSERT INTO rejected VALUES('missing');
            END;
            """)
        XCTAssertThrowsError(try store.importData(bytes, filename: "fixture.bin"))
        XCTAssertThrowsError(try store.importData(Self.pngData, filename: "duplicate.png"))
        XCTAssertEqual(store.storageUsage().attachmentCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try Data(contentsOf: originalURL), Self.pngData)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.staging.path).isEmpty)
        try store.db.exec("DROP TRIGGER fail_commit")
        _ = try store.importData(bytes, filename: "fixture.bin")
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }
}
