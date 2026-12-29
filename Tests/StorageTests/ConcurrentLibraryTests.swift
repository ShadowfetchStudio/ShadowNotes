import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class ConcurrentLibraryTests: StoreTestCase {
    func testOpposingMovesCannotCreateACycleAcrossConnections() throws {
        let a = try store.createNotebook(name: "North")
        let b = try store.createNotebook(name: "South")
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        try peer.db.exec("PRAGMA busy_timeout = 0")
        var attempted = false
        // Use the injected clock as a barrier between validation and the SQL write.
        store.now = {
            if !attempted {
                attempted = true
                try? peer.moveNotebook(b.id, toParent: a.id)
            }
            return Date()
        }
        try? store.moveNotebook(a.id, toParent: b.id)
        XCTAssertTrue(attempted)
        let left = try XCTUnwrap(store.notebook(a.id))
        let right = try XCTUnwrap(store.notebook(b.id))
        XCTAssertNotEqual(left.parentID == b.id, right.parentID == a.id,
                          "Exactly one move should commit. Do not walk the hierarchy if it is cyclic.")
    }

    func testDeletingDestinationDuringCreationCannotOrphanANoteOrBoard() throws {
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        try peer.db.exec("PRAGMA busy_timeout = 0")
        for kind in [ItemKind.note, .board] {
            let book = try peer.createNotebook(name: "Trips")
            var attempted = false
            store.now = {
                if !attempted {
                    attempted = true
                    try? peer.deleteNotebook(book.id)
                }
                return Date()
            }
            defer { store.now = { Date() } }
            do {
                let item = try kind == .note ? store.createNote(in: book.id) : store.createBoard(in: book.id)
                XCTAssertNotNil(store.notebook(try XCTUnwrap(item.notebookID)))
            } catch let failure as StorageError {
                XCTAssertEqual(failure.code, "not_found")
                XCTAssertNil(store.notebook(book.id))
            }
            XCTAssertTrue(attempted)
            XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM items WHERE notebook_id NOT IN (SELECT id FROM notebooks)"), 0)
        }
    }

    func testBoardMediaChangesSurviveTrashIndexFlushAndRestore() throws {
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        let image = try store.importData(Self.pngData, filename: "cloud.png")
        var label = BoardNode(x: 0, y: 0, text: "West")
        let card = BoardNode(kind: .image, x: 300, y: 0, attachmentID: image.id)
        let board = try store.createBoard(in: nil, title: "Trip", document: BoardDocument(nodes: [label]))
        for added in [true, false] {
            label.text = added ? "East" : "North"
            let change = added ? BoardChange(upsertNodes: [label, card]) : BoardChange(upsertNodes: [label], deleteNodeIDs: [card.id])
            try peer.applyBoardChange(change, to: board.id)
            try store.changeItems([board.id], action: .trash)
            XCTAssertTrue(store.search(SearchQuery(text: label.text)).isEmpty)
            try peer.changeItems([board.id], action: .restore)
            try reopen()
            let restored = try XCTUnwrap(store.item(board.id))
            XCTAssertTrue(restored.excerpt.contains(label.text))
            XCTAssertEqual(restored.thumbnailAttachmentID, added ? image.id : nil)
            XCTAssertEqual(store.search(SearchQuery(text: label.text, hasMedia: added)).map(\.id), [board.id])
        }
    }

    func testStaleTagWriteDoesNotCreateAnOrphan() throws {
        let note = try store.createNote(in: nil)
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        try peer.changeItems([note.id], action: .trash)
        try peer.deletePermanently([note.id])
        XCTAssertThrowsError(try store.setTags(["late"], for: note.id))
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM item_tags"), 0)
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM tags"), 0)
    }
}

extension ConcurrentLibraryTests {
    func testDamagedNotebookCycleStopsWithoutDeletingItsNotes() throws {
        let a = try store.createNotebook(name: "A")
        let b = try store.createNotebook(name: "B", parentID: a.id)
        let note = try store.createNote(in: b.id, title: "Keep this")
        try store.db.run("UPDATE notebooks SET parent_id = ? WHERE id = ?", [b.id, a.id])
        XCTAssertEqual(store.descendantNotebookIDs(of: a.id), [a.id])
        XCTAssertThrowsError(try store.moveNotebook(a.id, toParent: nil))
        XCTAssertThrowsError(try store.deleteNotebook(a.id))
        XCTAssertNil(try XCTUnwrap(store.item(note.id)).trashedAt)
        XCTAssertEqual(store.notebooks().count, 2)
    }

    func testConcurrentTagLimitDoesNotDropTheOtherEditorsChanges() throws {
        let tags = (1..<Limits.maxTagsPerItem).map { "tag-\($0)" }
        let note = try store.createNote(in: nil, tags: tags)
        try store.setTags(tags + ["added"], for: note.id, replacing: tags)
        XCTAssertThrowsError(try store.setTags(tags + ["extra"], for: note.id, replacing: tags))
        XCTAssertEqual(Set(try XCTUnwrap(store.item(note.id)).tags), Set(tags + ["added"]))
    }

    func testRestoredBoardIsCurrentEvenBeforeTheNextSearch() throws {
        let board = try store.createBoard(in: nil)
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        try peer.applyBoardChange(BoardChange(upsertNodes: [BoardNode(x: 10, y: 20, text: "High tide")]), to: board.id)
        try store.changeItems([board.id], action: .trash)
        try store.changeItems([board.id], action: .restore)
        XCTAssertTrue(try XCTUnwrap(store.item(board.id)).excerpt.contains("High tide"))
    }
}

extension ConcurrentLibraryTests {
    func testMaintenanceReadsCommittedSnapshotWhileWriterIsBusy() throws {
        let library = try XCTUnwrap(store)
        _ = try library.createNote(in: nil, title: "Committed")
        let finished = DispatchSemaphore(value: 0)
        try library.sync {
            try library.db.transaction {
                try library.db.run("DELETE FROM search")
                DispatchQueue.global().async {
                    defer { finished.signal() }
                    XCTAssertNil(library.integrityProblem())
                    XCTAssertEqual(try? library.searchIndexIsAligned(), true)
                }
                XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
            }
        }
        XCTAssertFalse(try library.searchIndexIsAligned())
        try library.rebuildSearchIndex()
        XCTAssertTrue(try library.searchIndexIsAligned())
    }

    func testMaintenanceDoesNotReportSuccessAfterClose() {
        store.close()
        XCTAssertNotNil(store.integrityProblem())
        XCTAssertThrowsError(try store.searchIndexIsAligned())
    }
}

extension ConcurrentLibraryTests {
    func testIntegrityScanRefreshesAfterBulkCommit() throws {
        XCTAssertNil(store.integrityProblem())
        try store.db.transaction {
            for i in 0..<500 {
                _ = try store.createNote(in: nil, title: "Fixture \(i)")
            }
        }
        XCTAssertEqual(store.indexedItemCount, 500)
        XCTAssertNil(store.integrityProblem())
        XCTAssertTrue(try store.searchIndexIsAligned())
        XCTAssertEqual(store.search(SearchQuery(text: "Fixture", limit: 500)).count, 500)
    }
}
