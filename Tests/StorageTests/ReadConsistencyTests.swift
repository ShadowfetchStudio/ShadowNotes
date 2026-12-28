import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class ReadConsistencyTests: StoreTestCase {
    func testInterruptedSampleInstallationCanRetryFromScratch() throws {
        let starter = try XCTUnwrap(store.bootstrapIfNeeded(includeSample: false))
        try store.db.exec("""
            CREATE TEMP TRIGGER deny_board BEFORE INSERT ON items
            WHEN NEW.title = 'Weekend Trip Ideas' BEGIN SELECT RAISE(ABORT,'test'); END
            """)
        XCTAssertThrowsError(try store.installSampleNotebook())
        try reopen()
        XCTAssertFalse(store.notebooks().contains(where: \.isSample))
        XCTAssertEqual(store.items(in: .allNotes).map(\.id), [starter])
        let sample = try store.installSampleNotebook()
        XCTAssertEqual(try store.installSampleNotebook(), sample)
        XCTAssertEqual(store.items(in: .notebook(sample)).count, 3)
    }

    func testNoteAndBoardReadOneRevisionDuringPeerCommits() throws {
        let reader = try XCTUnwrap(store)
        let writer = try Store(root: root.appendingPathComponent("ws"))
        defer { writer.close() }
        let note = try reader.createNote(in: nil, title: "0", blocks: [ContentBlock(.paragraph, "0")])
        let card = BoardNode(x: 0, y: 0, text: "0")
        let board = try reader.createBoard(in: nil, title: "Plan", document: BoardDocument(nodes: [card]))
        DispatchQueue.concurrentPerform(iterations: 2) { worker in
            do {
                if worker == 0 {
                    var node = card
                    for i in 1...200 {
                        node.text = String(i)
                        try writer.saveNote(note.id, title: node.text, blocks: [ContentBlock(.paragraph, node.text)])
                        try writer.applyBoardChange(BoardChange(upsertNodes: [node]), to: board.id)
                    }
                } else {
                    var mixedNotes = 0, mixedBoards = 0
                    for _ in 0..<1200 {
                        let content = try reader.note(note.id)
                        let plan = try reader.board(board.id)
                        if content.item.title != content.blocks.first?.plainText { mixedNotes += 1 }
                        if String(plan.item.revision - board.revision) != plan.document.nodes.first?.text { mixedBoards += 1 }
                    }
                    XCTAssertEqual(mixedNotes, 0)
                    XCTAssertEqual(mixedBoards, 0)
                }
            } catch { XCTFail("Concurrent edit or read failed: \(error)") }
        }
        XCTAssertEqual(try reader.note(note.id).item.title, "200")
        XCTAssertEqual(try reader.board(board.id).document.nodes.first?.text, "200")
    }
}
