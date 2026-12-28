import AppKit
import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testFullDatabaseDuringNoteSwitchKeepsCheckpointAndRetriesOnlyOnce() throws {
        let note = try store.createNote(in: nil, title: "Before")
        let other = try store.createNote(in: nil, title: "Other")
        let model = AppModel(services: services)
        model.selection = [note.id]
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let original = try store.note(note.id)

        // Leave room for the draft checkpoint. Exhaust this writer's page budget
        // when the edited title and body have been written, before commit.
        let db = store.db
        try db.exec("""
            CREATE TABLE pressure(payload BLOB);
            CREATE TRIGGER fill_after_revision AFTER UPDATE OF revision ON items BEGIN
                INSERT INTO pressure VALUES(zeroblob(2097152));
            END;
            """)
        let previous = try db.scalarInt("PRAGMA max_page_count")
        let limit = try db.scalarInt("PRAGMA page_count") + 8
        XCTAssertEqual(try db.scalarInt("PRAGMA max_page_count = \(limit)"), limit)
        editor.title = "After"
        editor.textView.insertText("Still here", replacementRange: editor.textView.selectedRange())
        model.selection = [other.id]

        XCTAssertEqual(model.selection, [note.id])
        XCTAssertEqual(model.openID, note.id)
        XCTAssertEqual(editor.saveState, .failed(StorageError.diskFull.message))
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(editor.title, "After")
        XCTAssertEqual(editor.textView.currentBlocks().plainText, "Still here")
        let unchanged = try store.note(note.id)
        XCTAssertEqual(unchanged.item.title, original.item.title)
        XCTAssertEqual(unchanged.item.revision, original.item.revision)
        XCTAssertEqual(unchanged.blocks, original.blocks)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM meta WHERE key GLOB 'draft:*'"), 1)

        XCTAssertEqual(try db.scalarInt("PRAGMA max_page_count = \(previous)"), previous)
        model.selection = [other.id]
        XCTAssertEqual(model.openID, other.id)
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM pressure"), 1)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM meta WHERE key GLOB 'draft:*'"), 0)
        let saved = try store.note(note.id)
        XCTAssertEqual(saved.item.revision, original.item.revision + 1)
        XCTAssertEqual(saved.item.title, "After")
        XCTAssertEqual(saved.blocks.plainText, "Still here")
        XCTAssertEqual(store.item(other.id)?.revision, other.revision)
        XCTAssertNil(store.integrityProblem())
    }
}
