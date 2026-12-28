import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class TagConsistencyTests: StoreTestCase {
    func testEquivalentUnicodeTagsMatchAcrossListsSearchAndReopen() throws {
        let nfc = "café", nfd = "cafe\u{301}"
        let a = try store.createNote(in: nil, title: "Espresso", tags: [nfc])
        let b = try store.createNote(in: nil, title: "Latte", tags: [nfd])
        let expected: Set<UUID> = [a.id, b.id]
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM tags"), 1)

        // Mimic separate spellings in a preexisting library, including one
        // record with both IDs. Keep the original data intact on reopen.
        let legacy = UUID()
        try store.db.run("INSERT OR IGNORE INTO tags(id,name) VALUES(?,?)", [legacy, nfd])
        try store.db.run("INSERT OR IGNORE INTO item_tags(item_id,tag_id) SELECT ?,id FROM tags WHERE name = ?", [a.id, nfd])
        try store.db.run("DELETE FROM item_tags WHERE item_id = ? AND tag_id IN (SELECT id FROM tags WHERE name = ?)", [b.id, nfc])
        try store.db.run("INSERT OR IGNORE INTO item_tags(item_id,tag_id) SELECT ?,id FROM tags WHERE name = ?", [b.id, nfd])
        for order in [[nfc, nfd], [nfd, nfc]] {
            try reopen()
            XCTAssertEqual(store.tags().map(\.count), [2])
            XCTAssertEqual(store.item(a.id)?.tags, [nfc])
            for tag in order {
                XCTAssertEqual(Set(store.items(in: .tag(tag)).map(\.id)), expected)
                XCTAssertEqual(Set(store.items(in: .tag(tag), limit: 19_999).map(\.id)), expected)
                XCTAssertEqual(Set(store.search(SearchQuery(text: "", tag: tag)).map(\.id)), expected)
            }
        }
        XCTAssertTrue(store.items(in: .tag("cafe")).isEmpty)
    }

    func testFailedBoardTagCopyDoesNotLeaveAnUntaggedDuplicate() throws {
        let board = try store.createBoard(in: nil, title: "Plan", document: BoardDocument())
        try store.setTags(["ideas"], for: board.id)
        try store.db.exec("CREATE TRIGGER fail_tag BEFORE INSERT ON item_tags BEGIN SELECT RAISE(ABORT, 'test failure'); END")
        XCTAssertThrowsError(try store.duplicateItem(board.id))
        XCTAssertEqual(store.items(in: .boards).map(\.id), [board.id])
        try store.db.exec("DROP TRIGGER fail_tag")
        let copy = try store.duplicateItem(board.id)
        XCTAssertEqual(copy.tags, ["ideas"])
        XCTAssertEqual(store.items(in: .boards).count, 2)
    }
}
