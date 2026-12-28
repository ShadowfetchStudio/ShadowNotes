import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class EmptyTrashTests: StoreTestCase {
    func testSelectedDeletionRejectsEntireBatchAfterPeerEditsAndRetrashesAtSameTime() throws {
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        store.now = { Date(timeIntervalSince1970: 1_700_000_000) }
        peer.now = store.now
        let board = try store.createBoard(in: nil, title: "Keep this board")
        let note = try store.createNote(in: nil, title: "Original")
        try store.changeItems([board.id, note.id], action: .trash)
        let rows = try [board.id, note.id].map { try XCTUnwrap(store.item($0)) }
        let confirmed = try XCTUnwrap(Store.TrashSnapshot.selection(rows))

        try peer.changeItems([note.id], action: .restore)
        try peer.saveNote(note.id, blocks: [ContentBlock(.paragraph, "Peer edit")])
        try peer.changeItems([note.id], action: .trash)
        XCTAssertEqual(store.item(note.id)?.trashedAt, rows[1].trashedAt)
        XCTAssertThrowsError(try store.deletePermanently(ifUnchanged: confirmed)) {
            XCTAssertEqual(($0 as? StorageError)?.code, "trash_changed")
        }
        XCTAssertEqual(try store.board(board.id).item.title, "Keep this board")
        XCTAssertEqual(try store.note(note.id).blocks.first?.plainText, "Peer edit")
        XCTAssertEqual(try store.trashSnapshot().count, 2)
    }

    func testSelectedDeletionChecksTrashTimeAndIgnoresUnrelatedAdditions() throws {
        let target = try store.createNote(in: nil, title: "Selected")
        let other = try store.createNote(in: nil, title: "Unrelated")
        try store.changeItems([target.id], action: .trash)
        let initial = try XCTUnwrap(Store.TrashSnapshot.selection(store.items(in: .trash)))
        try store.db.run("UPDATE items SET trashed_at = trashed_at + 1 WHERE id = ?", [target.id])
        XCTAssertThrowsError(try store.deletePermanently(ifUnchanged: initial)) {
            XCTAssertEqual(($0 as? StorageError)?.code, "trash_changed")
        }
        let retry = try XCTUnwrap(Store.TrashSnapshot.selection(store.items(in: .trash)))
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        try peer.changeItems([other.id], action: .trash)
        try store.deletePermanently(ifUnchanged: retry)
        XCTAssertNil(store.item(target.id))
        XCTAssertEqual(store.items(in: .trash).map(\.id), [other.id])
    }

    func testConfirmationRejectsAnotherWritersAdditionAndEqualCountSwap() throws {
        let first = try store.createNote(in: nil, title: "First")
        let second = try store.createBoard(in: nil, title: "Second")
        try store.changeItems([first.id], action: .trash)
        let confirmed = try store.trashSnapshot()
        XCTAssertEqual(confirmed.count, 1)
        let writer = try Store(paths: store.paths)
        defer { writer.close() }
        try writer.changeItems([second.id], action: .trash)
        XCTAssertThrowsError(try store.emptyTrash(ifUnchanged: confirmed)) {
            XCTAssertEqual(($0 as? StorageError)?.code, "trash_changed")
        }
        XCTAssertEqual(try store.trashSnapshot().count, 2)
        try writer.changeItems([first.id], action: .restore)
        let swapped = try store.trashSnapshot()
        XCTAssertEqual(swapped.count, confirmed.count)
        XCTAssertThrowsError(try store.emptyTrash(ifUnchanged: confirmed)) {
            XCTAssertEqual(($0 as? StorageError)?.code, "trash_changed")
        }
        XCTAssertEqual(try store.board(second.id).item.title, "Second")
        try store.emptyTrash(ifUnchanged: swapped)
        XCTAssertNil(store.item(second.id))
        XCTAssertEqual(try store.note(first.id).item.title, "First")
    }

    func testConfirmationRejectsRestoredAndRetrashedRevisionEvenAtSameTime() throws {
        store.now = { Date(timeIntervalSince1970: 1_700_000_000) }
        let note = try store.createNote(in: nil, title: "First")
        try store.changeItems([note.id], action: .trash)
        let confirmed = try store.trashSnapshot()
        try store.changeItems([note.id], action: .restore)
        try store.saveNote(note.id, blocks: [ContentBlock(.paragraph, "New writing")])
        try store.changeItems([note.id], action: .trash)
        XCTAssertThrowsError(try store.emptyTrash(ifUnchanged: confirmed)) {
            XCTAssertEqual(($0 as? StorageError)?.code, "trash_changed")
        }
        try reopen()
        XCTAssertEqual(try store.note(note.id).blocks.first?.plainText, "New writing")
        let retry = try store.trashSnapshot()
        try store.emptyTrash(ifUnchanged: retry)
        XCTAssertNil(store.item(note.id))
    }

    func testEmptyTrashIncludesItemsBeyondTheListLimitAndPreservesLiveNotes() throws {
        let keep = try store.createNote(in: nil, title: "Keep this note")
        // Seed already-trashed rows without indexing 20,001 temporary notes.
        try store.db.exec("""
            WITH RECURSIVE numbers(n) AS (
                VALUES(1) UNION ALL SELECT n + 1 FROM numbers WHERE n < 20001
            )
            INSERT INTO items(id, kind, created_at, modified_at, trashed_at)
            SELECT printf('00000000-0000-4000-8000-%012d', n), 'note', n, n, n FROM numbers
            """)
        XCTAssertEqual(store.counts().trash, 20_001)
        _ = store.items(in: .trash) // Warm the same list the user sees before emptying it.

        let snapshot = try store.trashSnapshot()
        XCTAssertEqual(snapshot.count, 20_001)
        try store.emptyTrash(ifUnchanged: snapshot)
        try reopen()
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM items WHERE trashed_at IS NOT NULL"), 0)
        XCTAssertEqual(store.items(in: .allNotes).map(\.id), [keep.id])
    }

    func testEmptyTrashReportsAnUnreadableItemTable() throws {
        let snapshot = try store.trashSnapshot()
        try store.db.exec("ALTER TABLE items RENAME TO unavailable_items")
        XCTAssertThrowsError(try store.trashSnapshot())
        XCTAssertThrowsError(try store.emptyTrash(ifUnchanged: snapshot))
        XCTAssertThrowsError(try store.emptyTrash())
    }

    func testEmptyTrashRollsBackAllDeletesOnFailureAndCanRetry() throws {
        let first = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "One")])
        let second = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "Two")])
        try store.changeItems([first.id, second.id], action: .trash)
        try store.db.exec("""
            CREATE TEMP TRIGGER stop_last_delete BEFORE DELETE ON items
            WHEN (SELECT COUNT(*) FROM items WHERE trashed_at IS NOT NULL) = 1
            BEGIN SELECT RAISE(ABORT, 'interrupted deletion'); END
            """)
        XCTAssertThrowsError(try store.emptyTrash())
        XCTAssertEqual(Set(store.items(in: .trash).map(\.id)), [first.id, second.id])
        XCTAssertEqual(try store.note(first.id).blocks.first?.plainText, "One")
        XCTAssertEqual(try store.note(second.id).blocks.first?.plainText, "Two")

        try store.db.exec("DROP TRIGGER stop_last_delete")
        try store.emptyTrash()
        XCTAssertEqual(store.counts().trash, 0)
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM blocks"), 0)
    }
}
