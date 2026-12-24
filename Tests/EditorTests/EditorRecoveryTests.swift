import XCTest
import AppKit
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testUnflushedTypingProducesDurableCheckpoint() async throws {
        let note = try store.createNote(in: nil, title: "Before")
        let editor = NoteEditorModel(noteID: note.id, services: services)
        editor.title = "Draft"
        let deadline = Date().addingTimeInterval(3)
        var found = false
        while Date() < deadline {
            // Keep typing faster than the autosave interval.
            editor.title += "x"
            try await Task.sleep(for: .milliseconds(75))
            let count = try store.sync { try store.db.scalarInt("SELECT count(*) FROM meta WHERE key GLOB 'draft:*'") }
            if count > 0 { found = true; break }
        }
        XCTAssertTrue(found)
        XCTAssertEqual(try store.note(note.id).item.title, "Before")
        editor.flush()
        XCTAssertEqual(try store.note(note.id).item.title, editor.title)
        XCTAssertTrue(try store.recoverDrafts { _ in false }.recovered.isEmpty)
    }

    func testConflictingFlushKeepsBothVersions() throws {
        let note = try store.createNote(in: nil, title: "Before", blocks: [ContentBlock(.paragraph, "Original")])
        let editor = NoteEditorModel(noteID: note.id, services: services)
        editor.title = "Local"
        _ = try store.saveNote(note.id, title: "Other window", blocks: [ContentBlock(.paragraph, "Other")])
        editor.flush()
        XCTAssertEqual(try store.note(note.id).item.title, "Other window")
        XCTAssertEqual(try store.note(note.id).blocks.first?.plainText, "Other")
        let copy = try XCTUnwrap(store.items(in: .allNotes, sort: .updated).first(where: { $0.id != note.id }))
        XCTAssertTrue(copy.title.contains("Local"))
        XCTAssertEqual(try store.note(copy.id).blocks.first?.plainText, "Original")
        XCTAssertEqual(editor.title, "Other window")
    }

    func testFlushDrainsInFlightSave() throws {
        let note = try store.createNote(in: nil)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        editor.title = "First"
        editor.save()
        editor.flush()
        XCTAssertEqual(editor.saveState, .saved)
        editor.title = "Second"
        editor.save()
        editor.title = "Third"
        editor.flush()
        XCTAssertEqual(try store.note(note.id).item.title, "Third")
        XCTAssertEqual(store.items(in: .allNotes, sort: .updated).count, 1)
    }

    func testConflictingAutosavePreservesTypingAfterSnapshot() throws {
        let note = try store.createNote(in: nil, title: "Before")
        let editor = NoteEditorModel(noteID: note.id, services: services)
        editor.title = "Local"
        _ = try store.saveNote(note.id, title: "Other window")
        editor.save()
        editor.title = "Local and more"
        editor.flush()
        XCTAssertEqual(try store.note(note.id).item.title, "Other window")
        let copies = store.items(in: .allNotes).filter { $0.id != note.id }
        XCTAssertEqual(copies.count, 1)
        XCTAssertTrue(copies.first?.title.contains("Local and more") == true)
        XCTAssertEqual(editor.saveState, .saved)
    }

    func testRestoredOffsetSurvivesHeaderMeasurement() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 560, height: 310))
        let text = NoteTextView.make()
        text.setBlocks((1...50).map { ContentBlock(.paragraph, "Line \($0)") })
        scroll.documentView = text
        text.frame.size.height = 3000
        text.initialScrollOffset = 430
        text.setHeaderContentHeight(106)
        XCTAssertEqual(scroll.contentView.bounds.minY, 430, accuracy: 0.5)
    }

    func testHeaderMeasurementKeepsNewNoteAtTop() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 560, height: 310))
        let text = NoteTextView.make()
        text.setBlocks((1...50).map { ContentBlock(.paragraph, "Line \($0)") })
        scroll.documentView = text
        text.frame.size.height = 3000
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 42))
        text.setHeaderContentHeight(106)
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 0.5)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 500))
        text.setHeaderContentHeight(110)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 400)
    }
}
