import AppKit
import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testMovingWaitsForAnAcknowledgedSaveAndLeavesDraftInPlaceOnFailure() throws {
        let note = try store.createNote(in: nil)
        let book = try store.createNotebook(name: "Destination")
        let model = AppModel(services: services)
        model.selection = [note.id]
        let editor = NoteEditorModel(noteID: note.id, services: services)
        editor.title = "Unwritten"
        try store.db.exec("CREATE TRIGGER reject_checkpoint BEFORE INSERT ON meta WHEN new.key GLOB 'draft:*' BEGIN SELECT RAISE(ABORT,'denied'); END")
        model.move([note.id], to: book.id)
        XCTAssertNil(store.item(note.id)?.notebookID)
        XCTAssertEqual(model.openID, note.id)
        XCTAssertEqual(services.banner?.isError, true)
        try store.db.exec("DROP TRIGGER reject_checkpoint")
        model.move([note.id], to: book.id)
        XCTAssertEqual(store.item(note.id)?.notebookID, book.id)
        XCTAssertEqual(store.item(note.id)?.title, "Unwritten")
        XCTAssertEqual(editor.saveState, .saved)
    }

    func testDeniedTrashKeepsSelectionAndReportsErrorUntilRetry() throws {
        let note = try store.createNote(in: nil, title: "Keep selected")
        let model = AppModel(services: services)
        model.selection = [note.id]
        try store.db.exec("PRAGMA query_only = ON")
        model.trash([note.id])
        XCTAssertEqual(model.openID, note.id)
        XCTAssertEqual(model.selection, [note.id])
        XCTAssertNil(store.item(note.id)?.trashedAt)
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertNil(services.banner?.actionTitle)
        try store.db.exec("PRAGMA query_only = OFF")
        model.trash([note.id])
        XCTAssertNotNil(store.item(note.id)?.trashedAt)
        XCTAssertEqual(services.banner?.actionTitle, "Undo")
        services.bannerAction?()
        XCTAssertNil(store.item(note.id)?.trashedAt)
        XCTAssertEqual(model.openID, note.id)
    }

    func testWriteDenialStopsSwitchUntilDraftCanBeSaved() throws {
        let a = try store.createNote(in: nil, title: "Before")
        let b = try store.createNote(in: nil, title: "Other")
        let model = AppModel(services: services)
        model.selection = [a.id]
        let editor = NoteEditorModel(noteID: a.id, services: services)
        editor.title = "New title"
        try store.db.exec("PRAGMA query_only = ON")
        model.selection = [b.id]
        XCTAssertEqual(model.openID, a.id)
        XCTAssertEqual(model.selection, [a.id])
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(store.item(a.id)?.title, "Before")
        try store.db.exec("PRAGMA query_only = OFF")
        model.selection = [b.id]
        XCTAssertEqual(model.openID, b.id)
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertEqual(store.item(a.id)?.title, "New title")
    }

    func testNotebookDeletionUpdatesOpenEditorAndRestoringReenablesIt() async throws {
        let book = try store.createNotebook(name: "Temporary")
        let note = try store.createNote(in: book.id)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(10))
        try store.deleteNotebook(book.id)
        let deadline = Date().addingTimeInterval(1)
        while editor.item?.trashedAt == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(editor.item?.trashedAt)
        XCTAssertFalse(editor.textView.isEditable)
        try store.changeItems([note.id], action: .restore)
        let end = Date().addingTimeInterval(1)
        while editor.item?.trashedAt != nil && Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(editor.item?.trashedAt)
        XCTAssertTrue(editor.textView.isEditable)
    }
}
