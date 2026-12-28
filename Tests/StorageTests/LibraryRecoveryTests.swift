import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class LibraryRecoveryTests: StoreTestCase {
    func testRecoveryReopensCopiedMediaWithoutChangingFailedLibraryOrArchive() throws {
        let image = try store.importData(Self.pngData, filename: "one.png")
        let note = try store.createNote(in: nil, title: "Original", blocks: [ContentBlock(kind: .image, attachmentID: image.id)])
        let zip = root.appendingPathComponent("good.zip")
        try store.exportArchive(to: zip)
        let archive = try Data(contentsOf: zip)
        let failed = WorkspacePaths(root: root.appendingPathComponent("failed"))
        try FileManager.default.createDirectory(at: failed.root, withIntermediateDirectories: false)
        let damaged = Data(repeating: 0x41, count: 4096)
        try damaged.write(to: failed.database)
        XCTAssertThrowsError(try Store(paths: failed)) {
            XCTAssertFalse($0.localizedDescription.contains("Settings"))
        }
        let result = try Store.recoverLibrary(from: zip, in: root, outside: failed, imageTextEnabled: false)
        XCTAssertEqual(result.summary.notes, 1)
        XCTAssertEqual(result.summary.attachments, 1)
        let reopened = try Store(paths: result.paths)
        defer { reopened.close() }
        XCTAssertNil(reopened.integrityProblem())
        XCTAssertFalse(reopened.imageTextEnabled)
        XCTAssertEqual(try reopened.note(note.id).blocks.first?.attachmentID, image.id)
        let media = try XCTUnwrap(reopened.attachment(image.id))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(reopened.resolve(media).url)), Self.pngData)
        XCTAssertEqual(try Data(contentsOf: failed.database), damaged)
        XCTAssertEqual(try Data(contentsOf: zip), archive)
    }

    func testRecoveryRejectsOriginalCachesAndAliasesAndPublishesNothingOnFailure() throws {
        let fm = FileManager.default
        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: store.paths.objects)
        let zip = try tempFile("bad.zip", Data("damaged backup".utf8))
        for destination in [store.paths.root, store.paths.caches, alias] {
            XCTAssertThrowsError(try Store.recoverLibrary(from: zip, in: destination, outside: store.paths, imageTextEnabled: true)) {
                XCTAssertEqual(($0 as? StorageError)?.code, "workspace_destination")
            }
        }
        let before = try fm.contentsOfDirectory(atPath: root.path).sorted()
        XCTAssertThrowsError(try Store.recoverLibrary(from: zip, in: root, outside: store.paths, imageTextEnabled: true))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).sorted(), before)
    }

    func testInterruptedSearchRebuildRetainsCommittedUpgradeAndRetries() throws {
        let note = try store.createNote(in: nil, title: "Before upgrade")
        let paths = store.paths
        try store.db.exec("""
            PRAGMA user_version = 3;
            CREATE TRIGGER interrupt_rebuild BEFORE DELETE ON meta WHEN old.key='needs_search_rowid_rebuild'
            BEGIN SELECT raise(ABORT, 'rebuild interrupted'); END;
            """)
        store.close()
        XCTAssertThrowsError(try Store(paths: paths))
        let db = try Database(path: paths.database.path)
        XCTAssertEqual(try db.scalarInt("PRAGMA user_version"), Schema.migrations.count)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM meta WHERE key='needs_search_rowid_rebuild'"), 1)
        try db.exec("DROP TRIGGER interrupt_rebuild")
        db.close()
        try reopen()
        XCTAssertNil(store.meta("needs_search_rowid_rebuild"))
        XCTAssertEqual(try store.note(note.id).item.title, "Before upgrade")
        XCTAssertNil(store.integrityProblem())
    }
}
