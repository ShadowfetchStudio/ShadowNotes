import Foundation
import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class CacheCleanupReportingTests: StoreTestCase {
    func testFullRetentionAfterLastNoteAndBoardReferenceSurvivesReopen() throws {
        let day: TimeInterval = 86_400
        store.now = { Date(timeIntervalSince1970: day) }
        let bytes = Data("keep a full week".utf8)
        let file = try store.importData(bytes, filename: "keep.txt")
        let card = BoardNode(kind: .file, x: 0, y: 0, attachmentID: file.id)
        let board = try store.createBoard(in: nil, document: BoardDocument(nodes: [card]))
        store.now = { Date(timeIntervalSince1970: 9 * day) }
        let note = try store.createNote(in: nil, blocks: [ContentBlock(kind: .file, attachmentID: file.id)])
        _ = try store.saveNote(note.id, blocks: [ContentBlock(.paragraph, "removed")])
        XCTAssertTrue(store.revisions(of: note.id).isEmpty)
        store.now = { Date(timeIntervalSince1970: 18 * day) }
        XCTAssertEqual(store.collectGarbage(), 0)
        try store.applyBoardChange(BoardChange(deleteNodeIDs: [card.id]), to: board.id)
        try reopen()
        store.now = { Date(timeIntervalSince1970: 25 * day - 1) }
        XCTAssertEqual(store.collectGarbageReportingFailures().freedBytes, 0)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.resolve(file).url)), bytes)
        store.now = { Date(timeIntervalSince1970: 25 * day + 1) }
        XCTAssertEqual(store.collectGarbage(), Int64(bytes.count))
        XCTAssertNil(store.attachment(file.id))
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM meta WHERE key GLOB 'attachmentDetached:v1:*'"), 0)
    }

    func testNoteDetachmentClockRollsBackWithFailedEditAndAllowsExplicitImmediateCleanup() throws {
        let bytes = Data("only note".utf8)
        store.now = { Date(timeIntervalSince1970: 10) }
        let file = try store.importData(bytes, filename: "note.txt")
        store.now = { Date(timeIntervalSince1970: 1_000_000) }
        let note = try store.createNote(in: nil, blocks: [ContentBlock(kind: .file, attachmentID: file.id)])
        try store.db.exec("""
            CREATE TRIGGER refuse_detachment BEFORE INSERT ON meta WHEN new.key GLOB 'attachmentDetached:v1:*'
            BEGIN SELECT RAISE(ABORT, 'write denied'); END
            """)
        let replacement = [ContentBlock(.paragraph, "removed")]
        XCTAssertThrowsError(try store.saveNote(note.id, blocks: replacement))
        XCTAssertEqual(store.itemIDs(referencing: file.id), [note.id])
        XCTAssertEqual(try store.note(note.id).blocks.first?.attachmentID, file.id)
        try store.db.exec("DROP TRIGGER refuse_detachment")
        _ = try store.saveNote(note.id, blocks: replacement)
        XCTAssertEqual(store.collectGarbage(), 0)
        XCTAssertEqual(store.collectGarbage(retention: 0), Int64(bytes.count))
    }

    private func denyUnusedObjectRemoval(_ data: Data) throws -> URL {
        store.now = { Date(timeIntervalSince1970: 100) }
        let attachment = try store.importData(data, filename: "unused.txt")
        store.now = { Date() }
        let file = try XCTUnwrap(store.resolve(attachment).url)
        var attempts = 0
        let result = store.collectGarbage(retention: 7 * 24 * 3600) { url in
            attempts += 1
            XCTAssertEqual(url.path, file.path)
            throw CocoaError(.fileWriteNoPermission)
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(result.failed)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertNil(store.attachment(attachment.id))
        XCTAssertEqual(try Data(contentsOf: file), data)
        return file
    }

    func testDeniedUnusedObjectRetriesAfterReopenAndCountsBytesOnlyOnce() throws {
        let data = Data("pending removal".utf8)
        let file = try denyUnusedObjectRemoval(data)
        try reopen()
        let retry = store.collectGarbageReportingFailures()
        XCTAssertFalse(retry.failed)
        XCTAssertEqual(retry.freedBytes, Int64(data.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let changes = store.db.totalChanges
        XCTAssertEqual(store.collectGarbage(), 0)
        XCTAssertEqual(store.db.totalChanges, changes)
    }

    func testSecondWriterReadoptsPendingObjectBeforeRetry() throws {
        let data = Data("new owner".utf8)
        let file = try denyUnusedObjectRemoval(data)
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        let adopted = try peer.importData(data, filename: "new.txt")
        XCTAssertEqual(peer.resolve(adopted).url?.path, file.path)
        let result = store.collectGarbageReportingFailures()
        XCTAssertFalse(result.failed)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(peer.resolve(adopted).url)), data)
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM meta WHERE key GLOB 'unusedObject:v1:*'"), 0)
    }

    func testUnusedObjectRetryPreservesSameBytesWithDifferentIdentity() throws {
        let data = Data("same bytes".utf8)
        let file = try denyUnusedObjectRemoval(data)
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("original"))
        try data.write(to: file)
        try reopen()
        let result = store.collectGarbageReportingFailures()
        XCTAssertTrue(result.failed)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testUnusedObjectJournalFailureRollsBackAttachmentDeletion() throws {
        let data = Data("keep until durable".utf8)
        let attachment = try store.importData(data, filename: "durable.txt")
        store.now = { Date().addingTimeInterval(60) }
        try store.db.exec("""
            CREATE TRIGGER deny_cleanup BEFORE INSERT ON meta WHEN new.key GLOB 'unusedObject:v1:*'
            BEGIN SELECT RAISE(ABORT, 'denied'); END
            """)
        let result = store.collectGarbageReportingFailures(retention: 0)
        XCTAssertTrue(result.failed)
        XCTAssertEqual(result.freedBytes, 0)
        XCTAssertNotNil(store.attachment(attachment.id))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.resolve(attachment).url)), data)
    }

    func testUnverifiedObjectIsPreservedWhileVerifiedSiblingIsReclaimed() throws {
        let original = try store.importData(Data("abc".utf8), filename: "changed.txt")
        let file = try XCTUnwrap(store.resolve(original).url)
        let changed = Data("xyz".utf8)
        try changed.write(to: file)
        let sibling = Data("eligible".utf8)
        _ = try store.importData(sibling, filename: "unused.txt")
        store.now = { Date().addingTimeInterval(60) }
        let result = store.collectGarbageReportingFailures(retention: 0)
        XCTAssertTrue(result.failed)
        XCTAssertEqual(result.freedBytes, Int64(sibling.count))
        XCTAssertEqual(try Data(contentsOf: file), changed)
    }

    func testPartialCacheRemovalReportsDenialAndAllowsRetry() throws {
        let fm = FileManager.default
        let denied = store.paths.thumbnails.appendingPathComponent("retained.jpg")
        let preview = store.paths.caches.appendingPathComponent("Open/copy.txt")
        try fm.createDirectory(at: preview.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: denied)
        try Data("preview".utf8).write(to: preview)
        XCTAssertThrowsError(try store.purgeCaches(removing: { url in
            if url.lastPathComponent == denied.lastPathComponent { throw CocoaError(.fileWriteNoPermission) }
            try fm.removeItem(at: url)
        })) { error in
            XCTAssertEqual((error as? StorageError)?.code, "cache_cleanup")
        }
        XCTAssertEqual(try Data(contentsOf: denied), Data("keep".utf8))
        XCTAssertFalse(fm.fileExists(atPath: preview.path))
        try store.purgeCachesReportingFailures()
        XCTAssertFalse(fm.fileExists(atPath: denied.path))
    }

    func testAbsentPreviewCacheIsEmptyButReplacedDirectoryIsAnError() throws {
        try store.purgeCachesReportingFailures()
        let preview = store.paths.caches.appendingPathComponent("Open")
        try Data("unexpected".utf8).write(to: preview)
        XCTAssertThrowsError(try store.purgeCachesReportingFailures())
        XCTAssertEqual(try Data(contentsOf: preview), Data("unexpected".utf8))
    }
}
