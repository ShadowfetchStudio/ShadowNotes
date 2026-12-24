import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class ContentIntegrityTests: StoreTestCase {
    func testDeferredCommitFailureRollsBackAndAllowsNextTransaction() throws {
        let db = store.db
        try db.exec("CREATE TABLE parent_test(id INTEGER PRIMARY KEY)")
        try db.exec("CREATE TABLE child_test(parent INTEGER REFERENCES parent_test(id) DEFERRABLE INITIALLY DEFERRED)")
        XCTAssertThrowsError(try db.transaction {
            try db.run("INSERT INTO child_test VALUES(1)")
        })
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM child_test"), 0)
        try db.transaction {
            try db.run("INSERT INTO parent_test VALUES(1)")
            try db.transaction { try db.run("INSERT INTO child_test VALUES(1)") }
        }
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM child_test"), 1)
    }

    func testDamagedBlockStopsReadAndBackup() throws {
        let note = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "preserve")])
        try store.db.run("UPDATE blocks SET payload = 'unreadable' WHERE item_id = ?", [note.id])
        XCTAssertThrowsError(try store.note(note.id))
        XCTAssertThrowsError(try store.exportArchive(to: root.appendingPathComponent("notes.zip")))
    }

    func testDamagedNodeStopsReadAndBackup() throws {
        let node = BoardNode(kind: .noteRef, x: 0, y: 0)
        let board = try store.createBoard(in: nil, document: BoardDocument(nodes: [node]))
        try store.db.run("UPDATE nodes SET payload = 'unreadable' WHERE item_id = ?", [board.id])
        XCTAssertThrowsError(try store.board(board.id))
        XCTAssertThrowsError(try store.exportArchive(to: root.appendingPathComponent("board.zip")))
    }

    func testCrossBoardEdgeCollisionRollsBack() throws {
        let a = BoardNode(kind: .noteRef, x: 0, y: 0), b = BoardNode(kind: .noteRef, x: 150, y: 0)
        let edge = BoardEdge(from: a.id, to: b.id)
        let doc = BoardDocument(nodes: [a, b], edges: [edge])
        let first = try store.createBoard(in: nil, document: doc)
        let second = try store.createBoard(in: nil)
        let c = BoardNode(kind: .noteRef, x: 0, y: 0), d = BoardNode(kind: .noteRef, x: 150, y: 0)
        let reused = BoardEdge(id: edge.id, from: c.id, to: d.id)
        XCTAssertThrowsError(try store.applyBoardChange(BoardChange(upsertNodes: [c,d], upsertEdges: [reused]), to: second.id))
        XCTAssertEqual(try store.board(first.id).document, doc)
        XCTAssertTrue(try store.board(second.id).document.nodes.isEmpty)
    }
}
