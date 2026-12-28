import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testRestoreEarlierVersionWaitsForUnsavedChangesInAnotherWindow() throws {
        let note = try store.createNote(in: nil, title: "First chapter")
        try store.saveNote(note.id, title: "Current chapter", snapshotReason: "Before revising")
        let version = try XCTUnwrap(store.revisions(of: note.id).first)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let other = NoteEditorModel(noteID: note.id, services: services)

        // Only the pending edit fails. The restore itself would still succeed.
        try store.db.exec("""
            CREATE TRIGGER deny_pending_edit BEFORE UPDATE OF title ON items
            WHEN new.title = 'Pending chapter'
            BEGIN SELECT RAISE(ABORT, 'pending edit denied'); END
            """)
        other.title = "Pending chapter"
        XCTAssertFalse(editor.restoreEarlierVersion(version))
        XCTAssertEqual(other.title, "Pending chapter")
        XCTAssertEqual(store.item(note.id)?.title, "Current chapter")
        XCTAssertEqual(store.revisions(of: note.id).count, 1)
        XCTAssertTrue(services.banner?.isError == true)

        try store.db.exec("DROP TRIGGER deny_pending_edit")
        XCTAssertTrue(editor.restoreEarlierVersion(version))
        XCTAssertEqual(store.item(note.id)?.title, "First chapter")
        XCTAssertTrue(store.revisions(of: note.id).contains { $0.title == "Pending chapter" })
    }
}
