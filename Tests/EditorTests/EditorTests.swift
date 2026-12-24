import XCTest
import AppKit
import ShadowNotesCore
import ShadowNotesStorage
@testable import ShadowNotesUI

@MainActor
final class BlockTextConverterTests: XCTestCase {
    private func sample() -> [ContentBlock] {
        var styled = ContentBlock(.paragraph, "")
        styled.runs = [InlineRun("plain "), InlineRun("bold", bold: true), InlineRun(" and "), InlineRun("link", link: "https://example.com"),
                       InlineRun(" code", code: true), InlineRun(" hi", highlight: true), InlineRun(" it", italic: true, underline: true, strike: true)]
        var nested = ContentBlock(.bullet, "nested"); nested.indent = 1
        var table = ContentBlock(kind: .table); table.table = [["A", "B"], ["1", "2"]]
        var code = ContentBlock(kind: .code); code.code = "let x = 1\nprint(x)"; code.language = "swift"
        var image = ContentBlock(kind: .image, attachmentID: UUID()); image.caption = "A caption"; image.altText = "Alt"; image.widthFraction = 0.6
        var link = ContentBlock(kind: .link); link.url = "https://example.com"; link.linkTitle = "Example"
        return [ContentBlock(.heading1, "Title"), styled, ContentBlock(.bullet, "one"), nested, ContentBlock(.numbered, "first"),
                ContentBlock(.task, "done", checked: true), ContentBlock(.task, "todo"), ContentBlock(.quote, "quoted"),
                ContentBlock(kind: .divider), table, code, image, link, ContentBlock(.heading2, "H2"), ContentBlock(.heading3, "H3"), ContentBlock(.paragraph, "")]
    }

    private var windows: [NSWindow] = []
    /// A text view inside a window, so it has an undo manager and behaves as it does in the app.
    private func hostedView() -> NoteTextView {
        let view = NoteTextView.make()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: true)
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        scroll.documentView = view
        window.contentView = scroll
        window.makeFirstResponder(view)
        windows.append(window)
        return view
    }
    private func type(_ text: String, into view: NoteTextView) {
        for ch in text { view.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0)) }
    }

    func testRoundTripPreservesEveryBlock() {
        let blocks = sample()
        let text = BlockTextConverter.attributedString(from: blocks, scale: 1, aspect: { _ in nil })
        let extraction = BlockTextConverter.blocks(from: text)
        XCTAssertTrue(extraction.reassigned.isEmpty)
        XCTAssertEqual(extraction.blocks.count, blocks.count)
        for (a, b) in zip(extraction.blocks, blocks) { XCTAssertEqual(a, b, "block \(b.kind) changed in the round trip") }
    }

    func testEveryParagraphEndsWithNewline() {
        let text = BlockTextConverter.attributedString(from: sample(), scale: 1, aspect: { _ in nil })
        XCTAssertTrue(text.string.hasSuffix("\n"))
        XCTAssertEqual(text.string.components(separatedBy: "\n").count - 1, sample().count)
    }

    func testEmptyNoteStillHasOneEditableParagraph() {
        let view = hostedView()
        view.setBlocks([])
        XCTAssertEqual(view.string, "\n", "the caret needs a real paragraph to sit in")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertTrue(view.currentBlocks().isEmpty, "an untouched empty note saves no blocks")
        type("a", into: view)
        XCTAssertEqual(view.currentBlocks().map(\.plainText), ["a"])
    }

    func testTypingAndMarkdownShortcutsProduceBlocks() {
        let view = hostedView()
        view.setBlocks([])
        type("# Heading", into: view)
        view.insertNewline(nil)
        type("- item", into: view)
        view.insertNewline(nil)
        type("second", into: view)
        view.insertNewline(nil)
        view.insertNewline(nil)
        type("[ ] task", into: view)
        view.insertNewline(nil)
        view.insertNewline(nil)
        type("plain text", into: view)
        let blocks = view.currentBlocks()
        XCTAssertEqual(blocks.map(\.kind), [.heading1, .bullet, .bullet, .task, .paragraph])
        XCTAssertEqual(blocks.map(\.plainText), ["Heading", "item", "second", "task", "plain text"])
        XCTAssertEqual(Set(blocks.map(\.id)).count, 5, "split paragraphs must get distinct stable IDs")
        XCTAssertEqual(view.selectedRange().location, (view.string as NSString).length - 1, "caret stays inside the last paragraph")
    }

    func testCaretStaysPutWhileTypingAndDeleting() {
        let view = hostedView()
        view.setBlocks([ContentBlock(.paragraph, "abc"), ContentBlock(.paragraph, ""), ContentBlock(.paragraph, "xyz")])
        view.setSelectedRange(NSRange(location: 4, length: 0))   // the empty middle paragraph
        type("hi", into: view)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 6, length: 0))
        view.deleteBackward(nil)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 5, length: 0))
        view.setSelectedRange(NSRange(location: 1, length: 0))
        type("Z", into: view)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 2, length: 0))
        XCTAssertEqual(view.currentBlocks().map(\.plainText), ["aZbc", "h", "xyz"])
        // Backspace at the start of a paragraph joins it with the one before.
        view.setSelectedRange(NSRange(location: 5, length: 0))
        view.deleteBackward(nil)
        XCTAssertEqual(view.currentBlocks().map(\.plainText), ["aZbch", "xyz"])
    }

    func testReturnOnEmptyListItemEndsTheList() {
        let view = hostedView()
        view.setBlocks([ContentBlock(.bullet, "a")])
        view.setSelectedRange(NSRange(location: 1, length: 0))
        view.insertNewline(nil)
        view.insertNewline(nil)
        XCTAssertEqual(view.currentBlocks().map(\.kind), [.bullet, .paragraph])
    }

    func testUndoRestoresTextAndKind() {
        let view = hostedView()
        view.setBlocks([ContentBlock(.paragraph, "hello")])
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.setKind(.heading2)
        XCTAssertEqual(view.currentBlocks().first?.kind, .heading2)
        view.undoManager?.undo()
        XCTAssertEqual(view.currentBlocks().first?.kind, .paragraph)
        XCTAssertEqual(view.currentBlocks().first?.plainText, "hello")
    }

    func testInlineToggleAndInsertBlocks() {
        let view = hostedView()
        view.setBlocks([ContentBlock(.paragraph, "hello world")])
        view.setSelectedRange(NSRange(location: 0, length: 5))
        view.toggleInline(.snBold, actionName: "Bold")
        var blocks = view.currentBlocks()
        XCTAssertEqual(blocks[0].runs.first?.text, "hello")
        XCTAssertEqual(blocks[0].runs.first?.bold, true)
        view.setSelectedRange(NSRange(location: 11, length: 0))
        var table = ContentBlock(kind: .table); table.table = [["x"]]
        view.insertBlocks([table, ContentBlock(.paragraph, "after")], actionName: "Insert")
        blocks = view.currentBlocks()
        XCTAssertEqual(blocks.map(\.kind), [.paragraph, .table, .paragraph])
        XCTAssertEqual(blocks[1].table, [["x"]])
    }

    func testDeletingEmbedRemovesBlock() {
        let view = hostedView()
        let divider = ContentBlock(kind: .divider)
        view.setBlocks([ContentBlock(.paragraph, "a"), divider, ContentBlock(.paragraph, "b")])
        view.removeEmbed(divider.id)
        XCTAssertEqual(view.currentBlocks().map(\.kind), [.paragraph, .paragraph])
        view.undoManager?.undo()
        XCTAssertEqual(view.currentBlocks().map(\.kind), [.paragraph, .divider, .paragraph])
    }

    func testForeignRichTextKeepsBasicStyleButDropsUnsafeLinks() {
        let foreign = NSMutableAttributedString(string: "Bold text\nsecond", attributes: [.font: NSFont.boldSystemFont(ofSize: 12)])
        foreign.addAttribute(.link, value: URL(string: "javascript:alert(1)")!, range: NSRange(location: 0, length: 4))
        let blocks = BlockTextConverter.blocks(fromForeign: foreign)
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks[0].runs.first?.bold, true)
        XCTAssertTrue(blocks.flatMap(\.runs).allSatisfy { $0.link == nil })
    }

    func testLargeNoteLoadsAndExtractsQuickly() {
        let blocks = (0..<5_000).map { ContentBlock(.paragraph, "Paragraph number \($0) with a little text to lay out.") }
        let view = hostedView()
        let start = Date()
        view.setBlocks(blocks)
        let loaded = Date().timeIntervalSince(start)
        let t1 = Date()
        let out = view.currentBlocks()
        let extracted = Date().timeIntervalSince(t1)
        print(String(format: "PERF editor-5000-paragraphs: load %.3fs extract %.3fs", loaded, extracted))
        XCTAssertEqual(out.count, 5_000)
        XCTAssertLessThan(loaded, 3.0)
        XCTAssertLessThan(extracted, 1.5)
    }

    func testQuoteBarCoversEveryWrappedLine() throws {
        let view = hostedView()
        let long = String(repeating: "The lamp does not hurry, and still the whole coast is lit. ", count: 6)
        view.setBlocks([ContentBlock(.paragraph, "Before"), ContentBlock(.quote, long), ContentBlock(.paragraph, "After")])
        let layout = try XCTUnwrap(view.layoutManager as? NoteLayoutManager), container = try XCTUnwrap(view.textContainer)
        layout.ensureLayout(for: container)
        let quote = (view.string as NSString).range(of: long)
        let glyphs = layout.glyphRange(forCharacterRange: quote, actualCharacterRange: nil)
        var lines = 0
        layout.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, _, _ in lines += 1 }
        XCTAssertGreaterThan(lines, 2, "the sample should wrap")
        let font = try XCTUnwrap(view.textStorage?.attribute(.font, at: quote.location, effectiveRange: nil) as? NSFont)
        let bar = layout.quoteBarRect(forGlyphs: glyphs)
        let first = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        let last = layout.lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
        XCTAssertGreaterThanOrEqual(bar.height, CGFloat(lines) * (font.ascender - font.descender) * 0.95)
        XCTAssertGreaterThanOrEqual(bar.minY, first.minY - 1)
        XCTAssertLessThanOrEqual(bar.maxY, last.maxY + 1)
    }
}

@MainActor
final class NoteEditorModelTests: XCTestCase {
    var root: URL!
    var store: Store!
    var services: AppServices!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sn-editor-" + UUID().uuidString, isDirectory: true)
        store = try Store(paths: WorkspacePaths(root: root.appendingPathComponent("ws"), caches: root.appendingPathComponent("caches")))
        services = AppServices(store: store)
    }

    override func tearDown() async throws {
        services = nil
        store.close()
        try? FileManager.default.removeItem(at: root)
    }

    func testFlushPersistsTitleAndBody() throws {
        let note = try store.createNote(in: nil)
        let model = NoteEditorModel(noteID: note.id, services: services)
        model.title = "Hello"
        model.textView.insertText("Body text", replacementRange: model.textView.selectedRange())
        XCTAssertEqual(model.saveState, .editing)
        model.flush()
        XCTAssertEqual(model.saveState, .saved)
        let saved = try store.note(note.id)
        XCTAssertEqual(saved.item.title, "Hello")
        XCTAssertEqual(saved.blocks.first?.plainText, "Body text")
    }

    func testOutsideChangeReloadsWhenEditorIsClean() throws {
        let note = try store.createNote(in: nil, title: "T", blocks: [ContentBlock(.paragraph, "old")])
        let model = NoteEditorModel(noteID: note.id, services: services)
        _ = try store.saveNote(note.id, blocks: [ContentBlock(.paragraph, "from elsewhere")], source: "agent")
        let done = expectation(description: "reload")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { done.fulfill() }
        wait(for: [done], timeout: 3)
        XCTAssertEqual(model.textView.currentBlocks().first?.plainText, "from elsewhere")
    }

    func testPDFExportWritesAReadableFile() throws {
        let note = try store.createNote(in: nil, title: "Printable", blocks: [ContentBlock(.heading1, "Head"), ContentBlock(.bullet, "point"), ContentBlock(.task, "todo")])
        let model = NoteEditorModel(noteID: note.id, services: services)
        let url = root.appendingPathComponent("out.pdf")
        XCTAssertTrue(NoteExporter.writePDF(model, to: url))
        let data = try Data(contentsOf: url)
        XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "%PDF")
        XCTAssertGreaterThan(data.count, 1_000)
    }

    func testAppModelSearchAndTrashFlow() throws {
        let nb = try store.createNotebook(name: "Work")
        let a = try store.createNote(in: nb.id, title: "Alpha", blocks: [ContentBlock(.paragraph, "zebra crossing")])
        _ = try store.createNote(in: nb.id, title: "Beta", blocks: [ContentBlock(.paragraph, "nothing here")])
        store.flushIndex()
        let model = AppModel(services: services)
        XCTAssertEqual(model.items.count, 2)
        model.searchText = "zebra"
        model.runSearch()
        let done = expectation(description: "search")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { done.fulfill() }
        wait(for: [done], timeout: 3)
        XCTAssertEqual(model.hits?.map(\.id), [a.id])
        model.clearSearch()
        model.trash([a.id])
        XCTAssertNotNil(store.item(a.id)?.trashedAt)
        model.sidebar = .scope(.trash)
        XCTAssertEqual(model.items.map(\.id), [a.id])
        model.restore([a.id])
        XCTAssertNil(store.item(a.id)?.trashedAt)
    }

    func testSidebarSelectionRestorationRoundTrips() {
        let id = UUID()
        for s in [SidebarSelection.scope(.allNotes), .scope(.inbox), .scope(.boards), .scope(.favorites), .scope(.trash), .scope(.recent),
                  .scope(.notebook(id)), .scope(.tag("a:b")), .smart(id)] {
            XCTAssertEqual(SidebarSelection(restorationKey: s.restorationKey), s)
        }
    }
}
