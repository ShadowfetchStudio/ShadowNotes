import XCTest
import AppKit
@testable import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

@MainActor
final class CrucibleUITests: XCTestCase {
    private var root: URL!
    private var store: Store!
    private var services: AppServices!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sn-crucible-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try Store(paths: WorkspacePaths(root: root))
        services = AppServices(store: store)
    }

    override func tearDownWithError() throws {
        services?.indexer.cancel()
        store?.close()
        services = nil
        store = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - WCAG 2.1 AA contrast verification

    private func contrastRatio(_ fg: NSColor, on bg: NSColor, appearance: NSAppearance) -> Double {
        var fgRGB: NSColor!
        var bgRGB: NSColor!
        appearance.performAsCurrentDrawingAppearance {
            fgRGB = fg.usingColorSpace(.sRGB)
            bgRGB = bg.usingColorSpace(.sRGB)
        }
        func luminance(_ c: NSColor) -> Double {
            func ch(_ v: CGFloat) -> Double {
                let x = Double(v)
                return x <= 0.03928 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * ch(c.redComponent) + 0.7152 * ch(c.greenComponent) + 0.0722 * ch(c.blueComponent)
        }
        let l1 = max(luminance(fgRGB), luminance(bgRGB))
        let l2 = min(luminance(fgRGB), luminance(bgRGB))
        return (l1 + 0.05) / (l2 + 0.05)
    }

    func testWCAGContrastComplianceAcrossLightAndDarkSurfacesAndBoardCards() throws {
        let appearances = [try XCTUnwrap(NSAppearance(named: .aqua)), try XCTUnwrap(NSAppearance(named: .darkAqua))]
        let surfaces: [(String, NSColor)] = [
            ("paper", Theme.NS.paper), ("sidebar", Theme.NS.sidebar), ("list", Theme.NS.list),
            ("card", Theme.NS.card), ("selection", Theme.NS.selection), ("codeBackground", Theme.NS.codeBackground),
        ]
        let textTokens: [(String, NSColor)] = [
            ("ink", Theme.NS.ink), ("secondaryInk", Theme.NS.secondaryInk), ("tertiaryInk", Theme.NS.tertiaryInk),
            ("accent", Theme.NS.accent), ("danger", Theme.NS.danger), ("success", Theme.NS.success),
        ]
        for app in appearances {
            for (sName, bg) in surfaces {
                for (tName, fg) in textTokens {
                    let ratio = contrastRatio(fg, on: bg, appearance: app)
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(app.name.rawValue): \(tName) on \(sName) contrast \(String(format: "%.2f", ratio)) < 4.5:1")
                }
                let goldRatio = contrastRatio(Theme.NS.gold, on: bg, appearance: app)
                XCTAssertGreaterThanOrEqual(goldRatio, 3.0, "\(app.name.rawValue): gold icon on \(sName) contrast \(String(format: "%.2f", goldRatio)) < 3.0:1")
            }
            for key in BoardPalette.keys {
                let style = Theme.cardStyle(key)
                XCTAssertGreaterThanOrEqual(contrastRatio(style.text, on: style.fill, appearance: app), 4.5, "\(app.name.rawValue): board \(key) text")
                XCTAssertGreaterThanOrEqual(contrastRatio(style.secondaryText, on: style.fill, appearance: app), 4.5, "\(app.name.rawValue): board \(key) secondaryText")
                XCTAssertGreaterThanOrEqual(contrastRatio(style.accent, on: style.fill, appearance: app), 4.5, "\(app.name.rawValue): board \(key) accent")
            }
        }
    }

    func testAttachmentRevisionIsTargetedAndOCRDoesNotResetEmbeds() throws {
        let a1 = try store.importData(Data("one".utf8), filename: "one.txt")
        let a2 = try store.importData(Data("two".utf8), filename: "two.txt")
        let genBefore = services.attachmentGeneration
        store.setExtractedText("recognized text", status: .done, for: a1.id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(services.attachmentGeneration, genBefore, "OCR completion must not reset all active embeds")
        XCTAssertEqual(services.attachmentRevision(for: a1.id), 0)

        services.notifyAttachmentFileChanged(a1.id)
        XCTAssertEqual(services.attachmentRevision(for: a1.id), 1)
        XCTAssertEqual(services.attachmentRevision(for: a2.id), 0)
    }

    func testAppModelClearSearchIsSynchronousAndIgnoresAttachmentOnlyStoreNoise() throws {
        _ = try store.createNote(in: nil, title: "Visible", blocks: [ContentBlock(.paragraph, "alpha")])
        let att = try store.importData(Data("img".utf8), filename: "img.txt")
        let model = AppModel(services: services)
        XCTAssertEqual(model.items.count, 1)

        model.searchText = "nonexistent"
        model.runSearch()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(model.hits?.count, 0)
        model.clearSearch()
        XCTAssertNil(model.hits, "clearSearch must synchronously drop stale hits")
        XCTAssertEqual(model.displayedItems.count, 1)

        // Background OCR notification (.attachments only) should not disturb AppModel state.
        store.setExtractedText("hello", status: .done, for: att.id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(model.items.count, 1)
    }

    func testBoardModelRenameFlushAndTrashedReadOnlyLock() throws {
        let board = try store.createBoard(in: nil, title: "Draft Board", document: BoardDocument(nodes: [BoardNode(x: 10, y: 10, text: "Card A")]))
        let model = BoardModel(boardID: board.id, services: services)
        model.setViewSize(CGSize(width: 900, height: 600))
        XCTAssertFalse(model.isReadOnly)
        XCTAssertEqual(model.outlineRows.count, 1)

        model.rename(to: "Renamed Board")
        XCTAssertEqual(store.item(board.id)?.title, "Renamed Board")

        // Trashing locks the board against mutations.
        store.trashItems([board.id])
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(model.isReadOnly)
        XCTAssertNil(model.addNode(.text, edit: false))
        XCTAssertFalse(model.isEnabled(.addCard))
        XCTAssertFalse(model.isEnabled(.delete))
        XCTAssertTrue(model.isEnabled(.zoomToFit))

        // Restoring re-enables editing and flushing makes edits searchable.
        store.restoreItems([board.id])
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(model.isReadOnly)
        XCTAssertNotNil(model.addNode(.text, edit: false) { $0.text = "flushed_board_token" })
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        XCTAssertEqual(store.search(SearchQuery(text: "flushed_board_token", kind: .board)).count, 1)
    }

    func testBoardCanvasAccessibilityExposesEdgesAndTabExitsAtBounds() throws {
        let a = BoardNode(x: 100, y: 100, text: "Alpha")
        let b = BoardNode(x: 400, y: 100, text: "Beta")
        let e = BoardEdge(from: a.id, to: b.id, label: "leads to")
        let board = try store.createBoard(in: nil, title: "Graph", document: BoardDocument(nodes: [a, b], edges: [e]))
        let model = BoardModel(boardID: board.id, services: services)
        let canvas = BoardCanvasNSView(model: model)
        canvas.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        model.canvas = canvas
        model.setViewSize(canvas.bounds.size)
        let win = NSWindow(contentRect: canvas.frame, styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = canvas
        defer { win.close() }

        let children = try XCTUnwrap(canvas.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertTrue(children.contains { ($0.accessibilityLabel() ?? "").contains("Connection from Alpha to Beta, labeled leads to") },
                      "board connections must be exposed to accessibility")

        // Tab through cards and verify Tab past the last card exits selection rather than looping forever.
        let tab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        canvas.keyDown(with: tab)
        XCTAssertEqual(model.selection, [a.id])
        canvas.keyDown(with: tab)
        XCTAssertEqual(model.selection, [b.id])
        canvas.keyDown(with: tab)
        XCTAssertTrue(model.selection.isEmpty, "Tab past the last card must exit canvas selection instead of trapping keyboard focus")
    }

    func testNoteTextViewTrashedBlocksMutationsAndMidParagraphPasteUndoesInOneStep() {
        let tv = NoteTextView.make()
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = tv
        defer { win.close() }
        tv.setBlocks([ContentBlock(.paragraph, "HelloWorld")])

        // Trashed / read-only guard.
        tv.isEditable = false
        tv.setSelectedRange(NSRange(location: 0, length: 5))
        tv.toggleInline(.snBold, actionName: "Bold")
        tv.setKind(.heading1)
        XCTAssertEqual(tv.currentBlocks()[0].kind, .paragraph)
        XCTAssertFalse(tv.currentBlocks()[0].runs[0].bold)

        // Multi-block mid-paragraph paste splits cleanly and undoes in one step.
        tv.isEditable = true
        tv.setSelectedRange(NSRange(location: 5, length: 0))
        tv.insertInline([ContentBlock(.paragraph, "First"), ContentBlock(.paragraph, "Second")])
        let texts = tv.currentBlocks().map(\.plainText)
        XCTAssertEqual(texts, ["Hello", "First", "Second", "World"])
        tv.undoManager?.undo()
        XCTAssertEqual(tv.currentBlocks().map(\.plainText), ["HelloWorld"])
    }
}
