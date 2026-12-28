import AppKit
import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testResponderChainUndoAndRedoUseThisEditorAndRespectTrash() throws {
        let note = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "One")])
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let view = editor.textView
        let window = hosted(view)
        defer { window.close() }
        let undo = NSMenuItem(title: "Undo", action: #selector(NoteTextView.undo(_:)), keyEquivalent: "z")
        let redo = NSMenuItem(title: "Redo", action: #selector(NoteTextView.redo(_:)), keyEquivalent: "Z")
        view.setSelectedRange(NSRange(location: 0, length: 3))
        view.toggleInline(.snBold, actionName: "Bold")
        XCTAssertTrue(view.currentBlocks()[0].runs.first?.bold == true)
        XCTAssertTrue(view.validateMenuItem(undo))
        XCTAssertTrue(view.tryToPerform(try XCTUnwrap(undo.action), with: undo))
        XCTAssertFalse(view.currentBlocks()[0].runs.first?.bold == true)
        editor.flush()
        XCTAssertFalse(try store.note(note.id).blocks[0].runs[0].bold)
        XCTAssertTrue(view.validateMenuItem(redo))
        XCTAssertTrue(view.tryToPerform(try XCTUnwrap(redo.action), with: redo))
        XCTAssertTrue(view.currentBlocks()[0].runs.first?.bold == true)
        editor.flush()
        XCTAssertTrue(try store.note(note.id).blocks[0].runs[0].bold)
        view.isEditable = false
        XCTAssertFalse(view.validateMenuItem(undo))
        _ = view.tryToPerform(try XCTUnwrap(undo.action), with: undo)
        XCTAssertTrue(view.currentBlocks()[0].runs.first?.bold == true)
    }

    func testConsecutiveTypedMarkersDoNotDuplicateListGlyphs() throws {
        let note = try store.createNote(in: nil)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let tv = editor.textView
        let window = hosted(tv)
        defer { window.close() }
        func type(_ text: String) {
            for c in text { tv.insertText(String(c), replacementRange: tv.selectedRange()) }
        }
        type("- Sketch the cove")
        tv.insertNewline(nil)
        type("- Check the tide tables")
        tv.insertNewline(nil)
        tv.changeIndent(by: 1)
        type("[] Pack lunch")
        tv.insertNewline(nil)
        type("[] Check list")
        editor.flush()
        let blocks = try store.note(note.id).blocks
        XCTAssertEqual(blocks.map(\.kind), [.bullet, .bullet, .task, .task])
        XCTAssertEqual(blocks.map(\.plainText), ["Sketch the cove", "Check the tide tables", "Pack lunch", "Check list"])
        XCTAssertEqual(blocks.map(\.indent), [0, 0, 1, 1])
    }

    func testUntitledListHeadingAndPreviewKeepSavedTitleOptional() throws {
        let note = try store.createNote(in: nil, blocks: [ContentBlock(.heading1, "My field journal"),
                                                        ContentBlock(.paragraph, "A second line")])
        let summary = try XCTUnwrap(store.item(note.id))
        XCTAssertEqual(summary.listHeading, "My field journal")
        XCTAssertEqual(summary.listPreview, "A second line")
        XCTAssertTrue(summary.title.isEmpty)
        let long = String(repeating: "👩🏾‍🔬", count: 80)
        let other = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, long)])
        let displayed = try XCTUnwrap(store.item(other.id))
        XCTAssertEqual(displayed.listHeading, String(long.prefix(72)) + "…")
        XCTAssertEqual(displayed.listPreview, String(long.suffix(8)))
    }

    private func hosted(_ text: NoteTextView) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 440), styleMask: [.titled],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: w.contentView!.bounds)
        w.contentView = scroll
        scroll.documentView = text
        XCTAssertTrue(w.makeFirstResponder(text))
        return w
    }

    func testTypingWhileImportIsPendingKeepsTargetParagraphAndLiveCaret() async throws {
        let source = root.appendingPathComponent("Map.txt")
        try Data("Sail".utf8).write(to: source)
        let note = try store.createNote(in: nil, blocks: ["First", "Target", "Last"].map { ContentBlock(.paragraph, $0) })
        let model = NoteEditorModel(noteID: note.id, services: services)
        let text = model.textView
        let window = hosted(text)
        defer { window.close() }
        text.setSelectedRange(NSRange(location: 10, length: 0))
        text.insertFiles([source], at: nil)
        text.setSelectedRange(.init(location: 0, length: 0))
        text.insertText("A long introduction 🌊 ", replacementRange: text.selectedRange())
        let live = text.selectedRange()
        let cutoff = ContinuousClock.now + .seconds(6)
        while text.currentBlocks().count == 3, ContinuousClock.now < cutoff {
            try await Task.sleep(for: .milliseconds(15))
        }
        let blocks = text.currentBlocks()
        XCTAssertEqual(blocks.count, 4)
        XCTAssertEqual(blocks.map(\.kind), [.paragraph, .paragraph, .file, .paragraph])
        XCTAssertEqual(text.selectedRange(), live)
        XCTAssertEqual(blocks.first?.plainText, "A long introduction 🌊 First")
        XCTAssertEqual(blocks.last?.plainText, "Last")
        model.flush()
        XCTAssertEqual(try store.note(note.id).blocks.compactMap(\.attachmentID), blocks.compactMap(\.attachmentID))
    }

    func testDocumentUndoCannotMutateAnotherNoteOrEraseItsHistory() throws {
        let a = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "First")])
        let b = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "Second")])
        let first = NoteEditorModel(noteID: a.id, services: services)
        let second = NoteEditorModel(noteID: b.id, services: services)
        let w = hosted(first.textView)
        defer { w.close() }
        let scroll = try XCTUnwrap(w.contentView as? NSScrollView)
        first.textView.setKind(.heading1)
        let firstUndo = try XCTUnwrap(first.textView.undoManager)
        first.textView.breakUndoCoalescing()
        first.flush()
        scroll.documentView = second.textView
        XCTAssertTrue(w.makeFirstResponder(second.textView))
        let secondUndo = try XCTUnwrap(second.textView.undoManager)
        XCTAssertFalse(firstUndo === secondUndo)
        XCTAssertFalse(secondUndo.canUndo)
        second.textView.setSelectedRange(NSRange(location: 0, length: 6))
        second.textView.toggleInline(.snBold, actionName: "Bold")
        secondUndo.undo()
        XCTAssertEqual(first.textView.currentBlocks().first?.kind, .heading1)
        XCTAssertEqual(second.textView.currentBlocks().first?.runs.first?.bold, false)
        secondUndo.redo()
        XCTAssertEqual(second.textView.currentBlocks().first?.runs.first?.bold, true)
        second.flush()
        scroll.documentView = first.textView
        XCTAssertTrue(w.makeFirstResponder(first.textView))
        XCTAssertTrue(firstUndo.canUndo)
        firstUndo.undo()
        first.flush()
        XCTAssertEqual(try store.note(a.id).blocks.first?.kind, .paragraph)
        XCTAssertEqual(try store.note(b.id).blocks.first?.runs.first?.bold, true)
    }

    func testMarkedJapaneseDoesNotEnterAutosaveBeforeCommit() throws {
        let note = try store.createNote(in: nil, title: "Draft")
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let tv = editor.textView
        let w = hosted(tv)
        defer { w.close() }
        tv.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: tv.selectedRange())
        XCTAssertTrue(tv.hasMarkedText())
        editor.save()
        // Span both the checkpoint and the debounced autosave; neither may capture pre-edit text.
        let time = expectation(description: "checkpoint and save windows elapsed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.95) { time.fulfill() }
        wait(for: [time], timeout: 3)
        XCTAssertTrue(tv.hasMarkedText())
        XCTAssertTrue(try store.note(note.id).blocks.isEmpty)
        XCTAssertEqual(try store.db.scalarInt("SELECT COUNT(*) FROM meta WHERE key GLOB 'draft:*'"), 0)
        XCTAssertFalse(services.flushForTransition())
        tv.insertText("日本語", replacementRange: tv.markedRange())
        XCTAssertFalse(tv.hasMarkedText())
        tv.insertNewline(nil)
        tv.insertText("مرحبا 👩🏽‍💻 e\u{301}", replacementRange: tv.selectedRange())
        editor.flush()
        XCTAssertEqual(try store.note(note.id).blocks.map(\.plainText), ["日本語", "مرحبا 👩🏽‍💻 e\u{301}"])
        XCTAssertEqual(editor.saveState, .saved)
    }

    func testPositionIsWorkspaceLocalAndReopensWholeComposedSelections() throws {
        let phrase = "A 👩🏽‍💻 e\u{301} Z"
        let note = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, phrase)])
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let selection = (phrase as NSString).range(of: "👩🏽‍💻")
        editor.textView.setSelectedRange(selection)
        editor.rememberPosition()
        let reopenedStore = try Store(paths: store.paths)
        defer { reopenedStore.close() }
        let reopened = NoteEditorModel(noteID: note.id, services: AppServices(store: reopenedStore))
        XCTAssertEqual(reopened.textView.selectedRange(), selection)
        let otherStore = try Store(root: root.appendingPathComponent("unrelated"))
        defer { otherStore.close() }
        _ = try otherStore.createNote(in: nil, blocks: [ContentBlock(.paragraph, phrase)], id: note.id)
        let unrelated = NoteEditorModel(noteID: note.id, services: AppServices(store: otherStore))
        XCTAssertEqual(unrelated.textView.selectedRange(), NSRange(location: 0, length: 0))
    }

    func testRichPlainPasteAndNestedListRoundTripKeepAttachmentIdentity() throws {
        let file = try store.importData(Data([1, 3, 5, 7]), filename: "evidence.bin")
        let note = try store.createNote(in: nil)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let tv = editor.textView
        let w = hosted(tv)
        defer { w.close() }
        let pb = NSPasteboard(name: .init("ShadowNotesTests-" + UUID().uuidString))
        defer { pb.releaseGlobally() }
        let rich = NSAttributedString(string: "Rich", attributes: [.font: NSFont.boldSystemFont(ofSize: 14)])
        let data = try rich.data(from: .init(location: 0, length: rich.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        pb.clearContents()
        XCTAssertTrue(pb.setData(data, forType: .rtf))
        XCTAssertTrue(pb.setString("Plain", forType: .string))
        tv.pasteContents(of: pb, plainOnly: false)
        tv.insertNewline(nil)
        tv.pasteContents(of: pb, plainOnly: true)
        let pasted = tv.currentBlocks()
        XCTAssertEqual(pasted.map(\.plainText), ["Rich", "Plain"])
        XCTAssertEqual(pasted.first?.runs.first?.bold, true)
        XCTAssertEqual(pasted.last?.runs.first?.bold, false)
        let link = "https://example.org/field"
        let media = ContentBlock(kind: .file, attachmentID: file.id)
        tv.insertBlocks([ContentBlock(.bullet, "Parent"), ContentBlock(kind: .task,
                         runs: [InlineRun("Child 🍐", italic: true, link: link)], checked: true, indent: 2), media])
        editor.flush()
        let restored = NoteEditorModel(noteID: note.id, services: services).textView.currentBlocks()
        XCTAssertEqual(restored.prefix(4).map(\.plainText), ["Rich", "Plain", "Parent", "Child 🍐"])
        let child = try XCTUnwrap(restored.first(where: { $0.kind == .task }))
        XCTAssertEqual(child.indent, 2)
        XCTAssertTrue(child.checked)
        XCTAssertEqual(child.runs.first?.link, link)
        XCTAssertEqual(child.runs.first?.italic, true)
        XCTAssertEqual(restored.compactMap(\.attachmentID), [file.id])
        XCTAssertEqual(restored.filter { $0.kind == .file }.count, 1)
    }
}
