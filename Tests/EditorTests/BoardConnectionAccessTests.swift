import AppKit
import XCTest
import ShadowNotesCore
import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testBoardCutKeepsCardsAndConnectionsWhenEncodingOrWritingFails() throws {
        let a = BoardNode(x: 10, y: 10, text: "Heading\nBody")
        let b = BoardNode(x: 250, y: 10, text: "Next")
        let edge = BoardEdge(from: a.id, to: b.id, label: "then")
        let document = BoardDocument(nodes: [a, b], edges: [edge])
        let board = try store.createBoard(in: nil, document: document)
        let model = BoardModel(boardID: board.id, services: services)
        let canvas = BoardCanvasNSView(model: model)
        model.canvas = canvas
        var writes = 0, speech = [String]()
        services.announce = { message, _ in speech.append(message) }
        model.writeBoardClip = { _, _ in writes += 1; return false }
        model.select([a.id, b.id], edges: [edge.id])

        // A nonfinite preview cannot be encoded by the real JSON encoder.
        var invalid = a
        invalid.x = .infinity
        model.previewNodes([invalid])
        canvas.cut(nil)
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(model.selection, [a.id, b.id])
        XCTAssertEqual(model.selectedEdges, [edge.id])
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertTrue(speech.last?.contains("prepare") == true)

        model.previewNodes([a])
        canvas.cut(nil)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertTrue(speech.last?.contains("clipboard") == true)
        XCTAssertEqual(model.selection, [a.id, b.id])
        XCTAssertEqual(model.selectedEdges, [edge.id])
        XCTAssertEqual(model.document.nodes, [a, b])
        XCTAssertEqual(model.document.edges, [edge])
        XCTAssertFalse(model.undoManager.canUndo)
        let saved = try store.board(board.id)
        XCTAssertEqual(saved.item.revision, board.revision)
        XCTAssertEqual(saved.document.nodes, [a, b])
        XCTAssertEqual(saved.document.edges, [edge])
    }

    func testBoardCutRequiresStructuredCopyAndUndoesOnlyCopiedCards() throws {
        let a = BoardNode(x: 0, y: 0, text: "Heading\nFull body")
        let b = BoardNode(kind: .checklist, x: 250, y: 0, text: "Tasks", checklist: [ChecklistEntry(text: "Pack", done: true)])
        let c = BoardNode(x: 0, y: 250, text: "Keep"), d = BoardNode(x: 250, y: 250, text: "Also keep")
        let copied = BoardEdge(from: a.id, to: b.id, label: "then"), other = BoardEdge(from: c.id, to: d.id)
        let document = BoardDocument(nodes: [a, b, c, d], edges: [copied, other])
        let board = try store.createBoard(in: nil, document: document)
        let model = BoardModel(boardID: board.id, services: services)
        let canvas = BoardCanvasNSView(model: model)
        model.canvas = canvas
        var payload: Data?
        model.writeBoardClip = { data, titles in
            XCTAssertEqual(titles, "Heading\nTasks")
            payload = data
            return true
        }
        model.select([], edges: [other.id])
        canvas.cut(nil)
        XCTAssertNil(payload)
        XCTAssertEqual(model.document.edges, [copied, other])
        model.select([a.id, b.id], edges: [other.id])
        canvas.cut(nil)
        let clip = try JSONDecoder().decode(BoardClip.self, from: XCTUnwrap(payload))
        XCTAssertEqual(clip.nodes, [a, b])
        XCTAssertEqual(clip.edges, [copied])
        let saved = try store.board(board.id)
        XCTAssertEqual(saved.document.nodes, [c, d])
        XCTAssertEqual(saved.document.edges, [other])
        model.undoManager.undo()
        let restored = try store.board(board.id)
        XCTAssertEqual(Set(restored.document.nodes), Set(document.nodes))
        XCTAssertEqual(Set(restored.document.edges), Set(document.edges))
        XCTAssertEqual(model.selection, [a.id, b.id])
        XCTAssertFalse(model.undoManager.canUndo)
    }

    func testBoardCutAbortsOnSelectionChangeAndSkipsReadOnlyWrites() throws {
        let a = BoardNode(x: 0, y: 0, text: "A"), b = BoardNode(x: 250, y: 0, text: "B")
        let board = try store.createBoard(in: nil, document: BoardDocument(nodes: [a, b]))
        let model = BoardModel(boardID: board.id, services: services)
        let canvas = BoardCanvasNSView(model: model)
        model.canvas = canvas
        model.select([a.id])
        var writes = 0
        model.writeBoardClip = { [weak model] _, _ in
            writes += 1
            model?.select([b.id])
            return true
        }
        canvas.cut(nil)
        XCTAssertEqual(model.selection, [b.id])
        XCTAssertEqual(try store.board(board.id).document.nodes, [a, b])
        XCTAssertTrue(store.trashItems([board.id]))
        model.reloadFromStore()
        canvas.cut(nil)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(try store.board(board.id).document.nodes, [a, b])
    }

    func testBoardTaskConversionConflictingLinkRetriesOnlyReference() throws {
        let selected = BoardNode(kind: .checklist, x: 0, y: 0, text: "Travel",
                                 checklist: [ChecklistEntry(text: "Pack", done: true), ChecklistEntry(text: "Depart")])
        var other = BoardNode(x: 600, y: 0, text: "Unselected")
        let board = try store.createBoard(in: nil, title: "Plan", document: BoardDocument(nodes: [selected, other]))
        let model = BoardModel(boardID: board.id, services: services)
        model.select([selected.id])
        var announcements = [String]()
        services.announce = { message, _ in announcements.append(message) }

        // Force a stale board revision before the queued store notification arrives.
        other.text = "Changed elsewhere"
        try store.applyBoardChange(BoardChange(upsertNodes: [other]), to: board.id, source: "other")
        model.run(.tasksFromSelection)
        let note = try XCTUnwrap(store.items(in: .allNotes).first)
        let blocks = try store.note(note.id).blocks
        XCTAssertEqual(blocks.map(\.plainText), ["Travel", "Pack", "Depart"])
        XCTAssertEqual(blocks.map(\.kind), [.task, .task, .task])
        XCTAssertEqual(blocks.map(\.checked), [false, true, false])
        XCTAssertEqual(blocks.map(\.indent), [0, 1, 1])
        XCTAssertEqual(try store.board(board.id).document.nodes, [selected, other])
        let failure = try XCTUnwrap(services.banner)
        XCTAssertTrue(failure.isError)
        XCTAssertTrue(failure.message.contains("Note saved without a board link"))
        XCTAssertTrue(failure.message.contains("board changed elsewhere"))
        XCTAssertTrue(failure.message.contains(note.displayTitle))
        XCTAssertEqual(failure.actionTitle, "Retry Link")
        XCTAssertEqual(announcements, ["Problem. \(failure.message) Retry Link"])

        model.select([other.id])
        let retry = try XCTUnwrap(services.bannerAction)
        retry()
        retry()
        XCTAssertEqual(store.items(in: .allNotes).map(\.id), [note.id])
        XCTAssertEqual(try store.note(note.id).blocks, blocks)
        let saved = try store.board(board.id).document.nodes
        XCTAssertEqual(saved.filter { $0.kind != .noteRef }, [selected, other])
        XCTAssertEqual(saved.filter { $0.kind == .noteRef }.map(\.targetItemID), [note.id])
        XCTAssertEqual(services.banner?.isError, false)
        XCTAssertEqual(services.banner?.actionTitle, "Open Note")
    }

    private func withConnectionCanvas(_ document: BoardDocument, _ check: (BoardCanvasNSView, NSWindow) throws -> Void) throws {
        let board = try store.createBoard(in: nil, title: "Connections", document: document)
        let model = BoardModel(boardID: board.id, services: services)
        let canvas = BoardCanvasNSView(model: model)
        model.canvas = canvas
        let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = canvas
        window.makeFirstResponder(canvas)
        try check(canvas, window)
    }

    func testSelectedCardsBeyondAccessibilityLimitFollowKeyboardTraversal() throws {
        let cards = (0..<302).map { index in
            BoardNode(x: Double(index % 20) * 240, y: Double(index / 20) * 130, text: "Card \(index + 1)")
        }
        try withConnectionCanvas(BoardDocument(nodes: cards)) { canvas, window in
            let model = canvas.model
            model.zoomToFit()
            XCTAssertTrue(model.camera.visibleRect(viewSize: canvas.bounds.size).contains(BoardGeometry.bounds(of: cards)))
            @MainActor func tab(_ flags: NSEvent.ModifierFlags = []) throws {
                canvas.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\t",
                    charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)))
            }
            model.select([cards[299].id])
            let before = try XCTUnwrap(canvas.accessibilitySelectedChildren()?.first as? NSAccessibilityElement)
            try tab()
            let selected = try XCTUnwrap(canvas.accessibilitySelectedChildren()?.first as? NSAccessibilityElement)
            XCTAssertEqual(selected.accessibilityIdentifier(), "board.node.\(cards[300].id.uuidString)")
            XCTAssertTrue(selected === (canvas.accessibilitySelectedChildren()?.first as? NSAccessibilityElement))
            XCTAssertFalse(before.isAccessibilitySelected())
            try tab(.option)
            XCTAssertEqual(canvas.accessibilitySelectedChildren()?.count, 2)
            XCTAssertTrue(selected.isAccessibilitySelected())
            try tab(.shift)
            XCTAssertTrue(selected === (canvas.accessibilitySelectedChildren()?.first as? NSAccessibilityElement))
            try tab(.shift)
            XCTAssertTrue(before === (canvas.accessibilitySelectedChildren()?.first as? NSAccessibilityElement))
            XCTAssertFalse(selected.isAccessibilitySelected())
            XCTAssertEqual(canvas.accessibilityChildren()?.count, 300)
        }
    }

    func testReadOnlyCardDetailsExposeChecklistStateAndMultilineTextThroughRestore() throws {
        let tasks = BoardNode(kind: .checklist, x: 100, y: 100, text: "Travel",
                              checklist: [ChecklistEntry(text: "Pack", done: true), ChecklistEntry(text: "Depart")])
        let note = BoardNode(x: 400, y: 100, text: "Route\nTake the ferry")
        try withConnectionCanvas(BoardDocument(nodes: [tasks, note])) { canvas, window in
            let model = canvas.model
            store.trashItems([model.boardID])
            model.reloadFromStore()
            XCTAssertTrue(model.isReadOnly)
            let saved = try store.board(model.boardID)
            let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            for (node, expected) in [(tasks, "Travel\nChecked: Pack\nUnchecked: Depart"), (note, note.text)] {
                model.select([node.id])
                let child = try XCTUnwrap(canvas.accessibilitySelectedChildren()?.first as? NSAccessibilityElement)
                XCTAssertEqual(child.accessibilityValue() as? String, expected)
                XCTAssertTrue(child.accessibilityCustomActions()?.contains { $0.name == "Read card" } == true)
                canvas.keyDown(with: enter)
                let reader = try XCTUnwrap(window.firstResponder as? NSTextView)
                XCTAssertEqual(reader.string, expected)
                XCTAssertTrue(reader.isSelectable)
                XCTAssertFalse(reader.isEditable)
                XCTAssertNil(canvas.editingNodeID)
                XCTAssertFalse(model.isInteracting)
                let close = try XCTUnwrap(canvas.accessibilityChildren()?.compactMap { $0 as? NSButton }.first)
                XCTAssertEqual(close.title, "Close Details")
                if node.id == tasks.id { reader.keyDown(with: escape) }
                else { close.performClick(nil) }
                XCTAssertTrue(window.firstResponder === canvas)
                XCTAssertEqual(model.selection, [node.id])
            }
            XCTAssertEqual(try store.board(model.boardID).document.nodes, saved.document.nodes)
            XCTAssertEqual(try store.board(model.boardID).item.revision, saved.item.revision)
            let point = canvas.convert(model.camera.toView(CGPoint(x: tasks.x + 60, y: tasks.y + 16)), to: nil)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: 1,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
                if kind == .leftMouseDown { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
            }
            XCTAssertTrue(window.firstResponder is NSTextView)
            XCTAssertFalse(model.isInteracting)
            store.restoreItems([model.boardID])
            let end = Date().addingTimeInterval(2)
            while model.isReadOnly && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertFalse(model.isReadOnly)
            XCTAssertTrue(window.firstResponder === canvas)
            let restored = try XCTUnwrap(canvas.accessibilitySelectedChildren()?.first as? NSAccessibilityElement)
            XCTAssertNil(restored.accessibilityValue())
            XCTAssertTrue(restored.accessibilityCustomActions()?.contains { $0.name == "Open or edit" } == true)
            canvas.keyDown(with: enter)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertTrue(editor.isEditable)
            XCTAssertEqual(editor.string, "Travel\n[x] Pack\n[ ] Depart")
            canvas.endEditing()
        }
    }

    func testRetainedConnectionSelectionAndArrowSemanticsThroughUndo() throws {
        let a = BoardNode(x: 100, y: 100, text: "Alpha"), b = BoardNode(x: 500, y: 100, text: "Beta")
        let edge = BoardEdge(from: a.id, to: b.id, label: "follows")
        var speech = [String]()
        services.announce = { message, _ in speech.append(message) }
        try withConnectionCanvas(BoardDocument(nodes: [a, b], edges: [edge])) { canvas, _ in
            let children = try XCTUnwrap(canvas.accessibilityChildren() as? [NSAccessibilityElement])
            let connection = try XCTUnwrap(children.first { $0.accessibilityIdentifier() == "board.edge.\(edge.id.uuidString)" })
            let model = canvas.model
            XCTAssertFalse(connection.isAccessibilitySelected())
            XCTAssertTrue(connection.accessibilityPerformPress())
            XCTAssertTrue(connection.isAccessibilitySelected())
            XCTAssertEqual(connection.accessibilityLabel(), "Connection from Alpha to Beta, labeled follows, arrow")
            model.run(.toggleEdgeDirection)
            XCTAssertEqual(connection.accessibilityLabel(), "Connection between Alpha and Beta, labeled follows, no arrow")
            XCTAssertEqual(speech.last, "Arrow removed.")
            model.undoManager.undo()
            XCTAssertEqual(connection.accessibilityLabel(), "Connection from Alpha to Beta, labeled follows, arrow")
            model.select([a.id])
            XCTAssertFalse(connection.isAccessibilitySelected())
            model.select([], edges: [edge.id])
            XCTAssertTrue(connection.isAccessibilitySelected())
            model.select([])
            XCTAssertFalse(connection.isAccessibilitySelected())
        }
    }

    func testKeyboardConnectionTraversalEditAndDeleteLeaveCardsIntact() throws {
        let a = BoardNode(x: 100, y: 100, text: "A"), b = BoardNode(x: 500, y: 100, text: "B")
        let c = BoardNode(x: 5500, y: 800, text: "C")
        let edges = [BoardEdge(from: a.id, to: b.id), BoardEdge(from: b.id, to: c.id, directed: false)]
        var speech = [String]()
        services.announce = { message, _ in speech.append(message) }
        try withConnectionCanvas(BoardDocument(nodes: [a, b, c], edges: edges)) { canvas, window in
            let model = canvas.model
            @MainActor func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
                canvas.keyDown(with: event)
            }
            let first = try XCTUnwrap(model.document.edges.first)
            let last = try XCTUnwrap(model.document.edges.last)
            model.select([a.id])
            try key(8, "c")
            XCTAssertEqual(model.selectedEdges, [first.id])
            XCTAssertTrue(model.selection.isEmpty)
            XCTAssertTrue(speech.last?.contains("1 of 2") == true)
            try key(8, "C", .shift)
            XCTAssertEqual(model.selectedEdges, [last.id])
            XCTAssertEqual(canvas.accessibilitySelectedChildren()?.count, 1)
            XCTAssertGreaterThanOrEqual(model.camera.zoom, 1)
            try key(8, "c")
            XCTAssertEqual(model.selectedEdges, [first.id])
            try key(36, "\r")
            XCTAssertEqual(canvas.editingEdgeID, first.id)
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.insertText("Reviewed", replacementRange: editor.selectedRange())
            canvas.endEditing()
            XCTAssertTrue(window.firstResponder === canvas)
            XCTAssertEqual(model.edge(first.id)?.label, "Reviewed")
            try key(51, "\u{7f}")
            XCTAssertEqual(model.document.edges.map(\.id), [last.id])
            XCTAssertEqual(model.document.nodes.count, 3)
            model.undoManager.undo()
            XCTAssertEqual(model.edge(first.id)?.label, "Reviewed")
            XCTAssertEqual(model.selectedEdges, [first.id])
            try key(48, "\t")
            XCTAssertEqual(model.selection, [a.id])
            XCTAssertTrue(model.selectedEdges.isEmpty)
        }
    }

    func testNarrowMindMapStartsReadableAndRespectsExplicitFitOnReopen() throws {
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        for outline in [false, true] {
            defaults.setVolatileDomain(previous.merging(["boardShowOutline": outline]) { _, new in new },
                                       forName: UserDefaults.argumentDomain)
            for width in [CGFloat(354), 380] {
                let doc = BoardTemplate.mindMap.document()
                let board = try store.createBoard(in: nil, title: "Map", document: doc)
                let model = BoardModel(boardID: board.id, services: services)
                let size = CGSize(width: outline ? width - floor(width * 0.375) - 1 : width, height: 350)
                model.setViewSize(size)
                let root = try XCTUnwrap(doc.nodes.first)
                XCTAssertTrue(model.camera.visibleRect(viewSize: size).contains(root.rect))
                XCTAssertGreaterThanOrEqual(model.camera.zoom * 13, 11)
                model.run(.zoomToFit)
                XCTAssertTrue(model.camera.visibleRect(viewSize: size).contains(BoardGeometry.bounds(of: doc.nodes)))
                model.flushViewport()
                let reopened = BoardModel(boardID: board.id, services: services)
                reopened.setViewSize(size)
                XCTAssertEqual(reopened.camera, model.camera)
            }
        }
    }
}
