import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testChecklistTargetsIdentityAndRetainsWritingSelection() throws {
        let first = ContentBlock(.task, "Same")
        let second = ContentBlock(.task, "Same")
        let note = try store.createNote(in: nil, blocks: [first, second])
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let view = editor.textView
        let selection = NSRange(location: 1, length: 2)
        view.setSelectedRange(selection)
        view.setTaskChecked(true, id: second.id)
        XCTAssertEqual(view.selectedRange(), selection)
        editor.flush()
        XCTAssertEqual(try store.note(note.id).blocks.map(\.checked), [false, true])
        view.isEditable = false
        view.setTaskChecked(false, id: second.id)
        XCTAssertEqual(view.currentBlocks().map(\.checked), [false, true])
        view.isEditable = true
        view.setBlocks([first])
        view.setTaskChecked(true, id: second.id)
        XCTAssertEqual(view.currentBlocks(), [first])
    }

    func testOversizeTitleCanBeCorrectedAndExactLimitSurvivesQueuedConflict() throws {
        let exact = String(repeating: "A", count: Limits.maxTitleLength - 1) + "👩‍💻"
        let note = try store.createNote(in: nil, title: "Original")
        let editor = NoteEditorModel(noteID: note.id, services: services)
        editor.title = exact + "Z"
        editor.flush()
        if case .failed = editor.saveState {} else { XCTFail("Oversized title was acknowledged") }
        XCTAssertEqual(editor.title, exact + "Z")
        XCTAssertEqual(store.item(note.id)?.title, "Original")
        editor.title = exact
        editor.flush()
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertEqual(store.item(note.id)?.title, exact)
        let local = String(repeating: "B", count: Limits.maxTitleLength - 1) + "Z"
        editor.title = local
        try store.saveNote(note.id, title: "Peer edit")
        editor.save()
        editor.flush()
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertEqual(store.item(note.id)?.title, "Peer edit")
        let copy = try XCTUnwrap(store.items(in: .allNotes).first { $0.id != note.id })
        XCTAssertEqual(copy.title, local)
        XCTAssertNotNil(copy.notebookID)
        XCTAssertTrue(try store.recoverDrafts { _ in false }.recovered.isEmpty)
    }

    func testTrashedEmbedsRejectDelayedUpdatesAndRemovalWithoutBlockingQuit() throws {
        let block = ContentBlock(kind: .link, url: "https://example.com")
        let note = try store.createNote(in: nil, blocks: [block])
        try store.changeItems([note.id], action: .trash)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let embed = EmbedModel(block: block, textView: editor.textView, services: services)
        embed.update("Get Title") { $0.linkTitle = "Late result" }
        XCTAssertEqual(embed.block, block)
        var updated = block
        updated.linkTitle = "Another update"
        editor.textView.updateEmbed(updated, actionName: "Update")
        embed.remove()
        XCTAssertEqual(editor.textView.currentBlocks(), [block])
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertTrue(services.flushForTransition())
        XCTAssertTrue(try store.recoverDrafts { _ in false }.recovered.isEmpty)
        try store.changeItems([note.id], action: .restore)
        let restored = NoteEditorModel(noteID: note.id, services: services)
        restored.textView.updateEmbed(updated, actionName: "Update")
        restored.flush()
        XCTAssertEqual(try store.note(note.id).blocks, [updated])
    }

    func testFailedTagCommitPreservesEntryUntilCorrected() throws {
        let tags = (0..<Limits.maxTagsPerItem).map { "tag-\($0)" }
        let note = try store.createNote(in: nil, tags: tags)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        var input = "  backup  "
        XCTAssertFalse(editor.commitTagEntry(&input))
        XCTAssertEqual(input, "  backup  ")
        XCTAssertEqual(Set(try XCTUnwrap(store.item(note.id)).tags), Set(tags))
        editor.removeTag(tags[0])
        XCTAssertTrue(editor.commitTagEntry(&input))
        XCTAssertTrue(input.isEmpty)
        XCTAssertTrue(try XCTUnwrap(store.item(note.id)).tags.contains("backup"))
    }

    func testEditorRejectsSharedTagPrefixBeforeNormalizationMergesNames() throws {
        let note = try store.createNote(in: nil, tags: ["keep"])
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let prefix = String(repeating: "木", count: Limits.maxTagLength)
        let names = ["#" + prefix + "a", prefix + "b"]
        XCTAssertEqual(Validation.normalizeTags(names), [prefix], "Keep the import contract")
        editor.setTags(names)
        XCTAssertEqual(store.item(note.id)?.tags, ["keep"])
        let raw = names.joined(separator: ", ")
        var input = raw
        XCTAssertFalse(editor.commitTagEntry(&input))
        XCTAssertEqual(input, raw)
        XCTAssertEqual(store.item(note.id)?.tags, ["keep"])
        input = "#" + prefix
        XCTAssertTrue(editor.commitTagEntry(&input))
        XCTAssertEqual(Set(try XCTUnwrap(store.item(note.id)).tags), ["keep", prefix])
    }

    func testTagSubmitAndBlurPerformOneFailedAttemptAndOneExplicitRetry() throws {
        let tags = (0..<Limits.maxTagsPerItem).map { "tag-\($0)" }
        let note = try store.createNote(in: nil, tags: tags)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        var draft = NoteTagDraft()
        draft.isPresented = true
        draft.text = "  backup  "
        var attempts = 0
        let save: (inout String) -> Bool = { input in
            attempts += 1
            return editor.commitTagEntry(&input)
        }
        XCTAssertFalse(draft.commit(onBlur: false, save: save))
        editor.removeTag(tags[0])
        XCTAssertFalse(draft.commit(onBlur: true, save: save))
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(draft.isPresented)
        XCTAssertEqual(draft.text, "  backup  ")
        XCTAssertFalse(try XCTUnwrap(store.item(note.id)).tags.contains("backup"))
        XCTAssertTrue(draft.commit(onBlur: false, save: save))
        XCTAssertFalse(draft.commit(onBlur: true, save: save))
        XCTAssertEqual(attempts, 2)
        XCTAssertFalse(draft.isPresented)
        XCTAssertTrue(draft.text.isEmpty)
        XCTAssertTrue(try XCTUnwrap(store.item(note.id)).tags.contains("backup"))
    }

    func testBlurAcceptsCorrectedTagAfterRejection() throws {
        let note = try store.createNote(in: nil)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        var draft = NoteTagDraft()
        draft.isPresented = true
        draft.text = String(repeating: "x", count: Limits.maxTagLength + 1)
        XCTAssertFalse(draft.commit(onBlur: false, save: editor.commitTagEntry))
        draft.text = "Work"
        XCTAssertTrue(draft.commit(onBlur: true, save: editor.commitTagEntry))
        XCTAssertEqual(store.item(note.id)?.tags, ["work"])
        XCTAssertFalse(draft.isPresented)
    }
}
