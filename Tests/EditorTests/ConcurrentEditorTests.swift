import AppKit
import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testFlushAfterPermanentDeletionRecoversOnePrivateCopy() throws {
        try checkDeletedDraft(queued: false)
    }

    func testQueuedAutosaveAfterPermanentDeletionRecoversOnePrivateCopy() throws {
        try checkDeletedDraft(queued: true)
    }

    private func checkDeletedDraft(queued: Bool) throws {
        let shared = try store.createNotebook(name: "Shared")
        let client = try store.createAgentClient(AgentClient(name: "Reader", preset: .test,
            includesInbox: true, notebookIDs: [shared.id])).client
        let original = try store.createNote(in: shared.id, title: "Original")
        let editor = NoteEditorModel(noteID: original.id, services: services)
        editor.title = "Local changes"
        let text = "UnpublishedDraft with café and 木"
        editor.textView.insertText(text, replacementRange: editor.textView.selectedRange())

        // A second writer cannot flush this window or deliver its local notifications.
        let other = try Store(paths: store.paths)
        defer { other.close() }
        try other.changeItems([original.id], action: .trash)
        try other.deletePermanently([original.id])
        if queued {
            editor.save()
            let deadline = Date().addingTimeInterval(5)
            while editor.saveState == .saving && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
        } else {
            editor.flush()
        }

        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertTrue(services.flushForTransition())
        editor.flush()
        XCTAssertNil(other.item(original.id))
        let notes = other.items(in: .allNotes)
        XCTAssertEqual(notes.count, 1)
        let copy = try XCTUnwrap(notes.first)
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertTrue(copy.title.contains("Local changes"))
        XCTAssertEqual(try other.note(copy.id).blocks.plainText, text)
        XCTAssertNotNil(copy.notebookID)
        let access = other.accessScope(for: client)
        XCTAssertFalse(access.allows(copy))
        XCTAssertTrue(other.search(SearchQuery(text: "UnpublishedDraft"), access: access).isEmpty)
        XCTAssertEqual(try other.db.scalarInt("SELECT COUNT(*) FROM meta WHERE key GLOB 'draft:*'"), 0)
        XCTAssertTrue(try other.recoverDrafts { _ in false }.recovered.isEmpty)
        XCTAssertEqual(other.items(in: .allNotes).map(\.id), [copy.id])
    }

    func testConcurrentTagAdditionsFromStaleEditorsKeepBothTags() throws {
        let note = try store.createNote(in: nil, tags: ["base"])
        let first = NoteEditorModel(noteID: note.id, services: services)
        let second = NoteEditorModel(noteID: note.id, services: services)
        // Both edits occur before the coalesced store notification.
        first.setTags(["base", "first"])
        second.setTags(["base", "second"])
        let expected = ["base", "first", "second"]
        XCTAssertEqual(store.item(note.id)?.tags, expected)
        XCTAssertEqual(second.item?.tags, expected)
        XCTAssertEqual(store.items(in: .tag("first")).map(\.id), [note.id])
        XCTAssertEqual(store.items(in: .tag("second")).map(\.id), [note.id])
    }

    func testTagChipRemovalAfterRefreshPreservesNewTags() throws {
        let note = try store.createNote(in: nil, tags: ["base"])
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let renderedTag = try XCTUnwrap(editor.item?.tags.first)
        editor.setTags(["base", "new"])
        editor.removeTag(renderedTag)
        editor.removeTag(renderedTag)
        XCTAssertEqual(store.item(note.id)?.tags, ["new"])
        XCTAssertEqual(editor.item?.tags, ["new"])
    }

    func testStaleTagEditPreservesNewTagsAndDoesNotRestoreRemovedOnes() throws {
        let note = try store.createNote(in: nil, tags: ["base", "red", "blue"])
        let first = NoteEditorModel(noteID: note.id, services: services)
        let second = NoteEditorModel(noteID: note.id, services: services)
        first.setTags(["base", "blue", "green"]) // Removed red, added green.
        second.setTags(["base", "red"]) // Removed blue from the original set.
        XCTAssertEqual(store.item(note.id)?.tags, ["base", "green"])
        XCTAssertEqual(second.item?.tags, ["base", "green"])
        XCTAssertEqual(store.tags().map(\.name), ["base", "green"])
    }

    func testStaleTagEditCannotChangeATrashedItemOrLeaveOrphansAfterDeletion() throws {
        let note = try store.createNote(in: nil, tags: ["base"])
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let stale = NoteEditorModel(noteID: note.id, services: services)
        let other = try Store(paths: store.paths)
        defer { other.close() }
        try other.changeItems([note.id], action: .trash)
        editor.setTags(["late"])
        XCTAssertEqual(other.item(note.id)?.tags, ["base"])
        try other.deletePermanently([note.id])
        stale.setTags(["orphan"])
        XCTAssertNil(other.item(note.id))
        XCTAssertEqual(try other.db.scalarInt("SELECT COUNT(*) FROM item_tags"), 0)
        XCTAssertEqual(try other.db.scalarInt("SELECT COUNT(*) FROM tags"), 0)
    }
}
