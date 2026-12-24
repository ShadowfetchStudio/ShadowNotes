import XCTest
import AppKit
import SwiftUI
import ShadowNotesCore
import ShadowNotesStorage
@testable import ShadowNotesUI

final class BoardCanvasGeometryTests: XCTestCase {
    func testZoomKeepsPointUnderCursorFixed() {
        var camera = BoardCamera(x: 120, y: -40, zoom: 1)
        let cursor = CGPoint(x: 300, y: 220)
        let before = camera.toBoard(cursor)
        camera.zoom(by: 1.7, about: cursor)
        let after = camera.toBoard(cursor)
        XCTAssertEqual(before.x, after.x, accuracy: 1e-9)
        XCTAssertEqual(before.y, after.y, accuracy: 1e-9)
        XCTAssertEqual(camera.zoom, 1.7, accuracy: 1e-9)
    }

    func testZoomIsClamped() {
        var camera = BoardCamera()
        camera.zoom(by: 1000, about: .zero)
        XCTAssertEqual(camera.zoom, BoardCamera.maxZoom)
        camera.zoom(by: 0.000001, about: .zero)
        XCTAssertEqual(camera.zoom, BoardCamera.minZoom)
    }

    func testViewBoardRoundTripAndPan() {
        var camera = BoardCamera(x: 50, y: 70, zoom: 2)
        let p = CGPoint(x: 91, y: 33)
        let back = camera.toBoard(camera.toView(p))
        XCTAssertEqual(back.x, p.x, accuracy: 1e-9); XCTAssertEqual(back.y, p.y, accuracy: 1e-9)
        camera.pan(byView: CGSize(width: 20, height: -10))
        XCTAssertEqual(camera.x, 40); XCTAssertEqual(camera.y, 75)
    }

    func testFitContainsBoundsAndCenters() {
        let bounds = CGRect(x: -500, y: 200, width: 3000, height: 900)
        let size = CGSize(width: 1000, height: 700)
        let camera = BoardCamera.fitting(bounds, viewSize: size)
        let visible = camera.visibleRect(viewSize: size)
        XCTAssertTrue(visible.contains(bounds))
        XCTAssertEqual(visible.midX, bounds.midX, accuracy: 1e-6)
        XCTAssertEqual(visible.midY, bounds.midY, accuracy: 1e-6)
        // Small content is never magnified past 100%.
        XCTAssertEqual(BoardCamera.fitting(CGRect(x: 0, y: 0, width: 50, height: 50), viewSize: size).zoom, 1)
    }

    func testSnap() {
        XCTAssertEqual(BoardGeometry.snap(29), 20)
        XCTAssertEqual(BoardGeometry.snap(31), 40)
        XCTAssertEqual(BoardGeometry.snap(-11), -20)
    }

    func testBorderPointLiesOnBorder() {
        let rect = CGRect(x: 0, y: 0, width: 200, height: 100)
        let right = BoardGeometry.borderPoint(of: rect, toward: CGPoint(x: 1000, y: 50))
        XCTAssertEqual(right.x, 200, accuracy: 1e-6); XCTAssertEqual(right.y, 50, accuracy: 1e-6)
        let top = BoardGeometry.borderPoint(of: rect, toward: CGPoint(x: 100, y: -500))
        XCTAssertEqual(top.y, 0, accuracy: 1e-6); XCTAssertEqual(top.x, 100, accuracy: 1e-6)
        let diagonal = BoardGeometry.borderPoint(of: rect, toward: CGPoint(x: 900, y: 900))
        XCTAssertTrue(abs(diagonal.x - 200) < 1e-6 || abs(diagonal.y - 100) < 1e-6)
    }

    func testEdgeAttachesToBordersAndFollowsNodes() {
        let a = CGRect(x: 0, y: 0, width: 100, height: 60), b = CGRect(x: 400, y: 0, width: 100, height: 60)
        let path = BoardGeometry.edgePath(from: a, to: b)
        XCTAssertEqual(path.start.x, 100, accuracy: 1e-6)
        XCTAssertEqual(path.end.x, 400, accuracy: 1e-6)
        XCTAssertNil(path.control)
        let moved = BoardGeometry.edgePath(from: a, to: b.offsetBy(dx: 0, dy: 500))
        XCTAssertNotEqual(moved.end, path.end)
        XCTAssertLessThan(path.distance(to: CGPoint(x: 250, y: 32)), 3)
        XCTAssertGreaterThan(path.distance(to: CGPoint(x: 250, y: 90)), 50)
    }

    func testParallelEdgesAreOffsetApart() {
        let a = UUID(), b = UUID(), c = UUID()
        let e1 = BoardEdge(from: a, to: b), e2 = BoardEdge(from: b, to: a), e3 = BoardEdge(from: a, to: b), single = BoardEdge(from: a, to: c)
        let offsets = BoardGeometry.parallelOffsets(for: [e1, e2, e3, single])
        XCTAssertEqual(offsets[single.id] ?? 0, 0)
        let ra = CGRect(x: 0, y: 0, width: 100, height: 60), rb = CGRect(x: 400, y: 0, width: 100, height: 60)
        // Compare the label points as drawn: e2 runs the other way, so it is built with swapped rects.
        let p1 = BoardGeometry.edgePath(from: ra, to: rb, offset: offsets[e1.id] ?? 0).labelPoint
        let p2 = BoardGeometry.edgePath(from: rb, to: ra, offset: offsets[e2.id] ?? 0).labelPoint
        let p3 = BoardGeometry.edgePath(from: ra, to: rb, offset: offsets[e3.id] ?? 0).labelPoint
        XCTAssertGreaterThan(hypot(p1.x - p2.x, p1.y - p2.y), 8)
        XCTAssertGreaterThan(hypot(p1.x - p3.x, p1.y - p3.y), 8)
        XCTAssertGreaterThan(hypot(p2.x - p3.x, p2.y - p3.y), 8)
    }

    func testHitTestingPrefersTopCardAndFindsHandles() {
        let bottom = BoardNode(x: 0, y: 0, width: 200, height: 100, z: 1)
        let top = BoardNode(x: 100, y: 50, width: 200, height: 100, z: 2)
        let nodes = [top, bottom]
        XCTAssertEqual(BoardGeometry.hitTest(CGPoint(x: 150, y: 75), nodes: nodes, edges: [], selection: [], zoom: 1), .node(top.id))
        XCTAssertEqual(BoardGeometry.hitTest(CGPoint(x: 20, y: 20), nodes: nodes, edges: [], selection: [], zoom: 1), .node(bottom.id))
        XCTAssertEqual(BoardGeometry.hitTest(CGPoint(x: 900, y: 900), nodes: nodes, edges: [], selection: [], zoom: 1), BoardHit.none)
        // Handles are live only for a single selected card.
        XCTAssertEqual(BoardGeometry.hitTest(CGPoint(x: 300, y: 150), nodes: nodes, edges: [], selection: [top.id], zoom: 1), .resize(top.id, .bottomRight))
        let handle = BoardGeometry.connectHandleCenter(for: top.rect, zoom: 1)
        XCTAssertEqual(BoardGeometry.hitTest(handle, nodes: nodes, edges: [], selection: [top.id], zoom: 1), .connect(top.id))
        XCTAssertNotEqual(BoardGeometry.hitTest(handle, nodes: nodes, edges: [], selection: [top.id, bottom.id], zoom: 1), .connect(top.id))
    }

    func testHitTestingChecklistBoxesEdgesAndSections() {
        let list = BoardNode(kind: .checklist, x: 0, y: 0, width: 220, height: 140, text: "Launch",
                             checklist: [ChecklistEntry(text: "One"), ChecklistEntry(text: "Two")])
        let box = BoardGeometry.checkboxRect(for: list, index: 1)
        XCTAssertEqual(BoardGeometry.hitTest(CGPoint(x: box.midX, y: box.midY), nodes: [list], edges: [], selection: [], zoom: 1), .checkbox(list.id, 1))
        XCTAssertEqual(BoardGeometry.hitTest(CGPoint(x: 200, y: box.midY), nodes: [list], edges: [], selection: [], zoom: 1), .node(list.id))

        let a = BoardNode(x: 0, y: 300, width: 100, height: 60), b = BoardNode(x: 400, y: 300, width: 100, height: 60)
        let edge = BoardEdge(from: a.id, to: b.id)
        XCTAssertEqual(BoardGeometry.hitTest(CGPoint(x: 250, y: 332), nodes: [a, b], edges: [edge], selection: [], zoom: 1), .edge(edge.id))
        XCTAssertEqual(BoardGeometry.hitTest(CGPoint(x: 250, y: 380), nodes: [a, b], edges: [edge], selection: [], zoom: 1), BoardHit.none)

        let frame = BoardNode(kind: .frame, x: 1000, y: 0, width: 600, height: 400, text: "Ideas")
        let inside = BoardNode(x: 1100, y: 100, width: 100, height: 60)
        let outside = BoardNode(x: 2000, y: 100, width: 100, height: 60)
        XCTAssertEqual(BoardGeometry.hitTest(CGPoint(x: 1300, y: 12), nodes: [frame, inside], edges: [], selection: [], zoom: 1), .node(frame.id), "title strip grabs the section")
        XCTAssertEqual(BoardGeometry.hitTest(CGPoint(x: 1400, y: 250), nodes: [frame, inside], edges: [], selection: [], zoom: 1), BoardHit.none, "interior is free for rubber-banding")
        XCTAssertEqual(BoardGeometry.hitTest(CGPoint(x: 1150, y: 130), nodes: [frame, inside], edges: [], selection: [], zoom: 1), .node(inside.id))
        XCTAssertEqual(BoardGeometry.contents(of: frame, in: [frame, inside, outside]), [inside.id])
    }

    func testCullingAndDrawOrder() {
        var nodes: [BoardNode] = []
        for i in 0..<100 { nodes.append(BoardNode(x: Double(i) * 300, y: 0, width: 200, height: 100, z: 100 - i)) }
        let frame = BoardNode(kind: .frame, x: 0, y: 0, width: 400, height: 300, z: 999)
        nodes.append(frame)
        let visible = BoardGeometry.visibleNodes(nodes, in: CGRect(x: 0, y: 0, width: 1000, height: 600), margin: 0)
        XCTAssertEqual(visible.count, 5)   // four cards + the section
        let ordered = BoardGeometry.drawOrder(nodes)
        XCTAssertEqual(ordered.first?.id, frame.id, "sections draw beneath cards regardless of z")
        XCTAssertEqual(ordered.last?.z, 100)
    }

    func testResizeRespectsMinimumAndSnap() {
        let node = BoardNode(x: 100, y: 100, width: 200, height: 100)
        let grown = BoardGeometry.resized(node, corner: .bottomRight, to: CGPoint(x: 433, y: 287), snap: true)
        XCTAssertEqual(grown.x, 100); XCTAssertEqual(grown.y, 100)
        XCTAssertEqual(grown.width, 340); XCTAssertEqual(grown.height, 180)
        let crushed = BoardGeometry.resized(node, corner: .topLeft, to: CGPoint(x: 9000, y: 9000), snap: false)
        XCTAssertGreaterThanOrEqual(crushed.width, 40); XCTAssertGreaterThanOrEqual(crushed.height, 30)
        XCTAssertEqual(crushed.x + crushed.width, 300, accuracy: 1e-6, "the opposite corner stays put")
        XCTAssertEqual(crushed.y + crushed.height, 200, accuracy: 1e-6)
    }
}

@MainActor
final class BoardCanvasRenderTests: XCTestCase {
    static func sampleDocument() -> BoardDocument {
        let idea = BoardNode(kind: .text, x: 0, y: 0, width: 220, height: 96, text: "Launch plan\nShip the beta to ten friends before the new year.")
        let sticky = BoardNode(kind: .sticky, x: 320, y: -140, width: 180, height: 140, text: "Ask Mira about pricing", color: "gold")
        let list = BoardNode(kind: .checklist, x: 320, y: 60, width: 230, height: 130, text: "Before launch", color: "sage",
                             checklist: [ChecklistEntry(text: "Write changelog", done: true), ChecklistEntry(text: "Record demo"), ChecklistEntry(text: "Email testers")])
        let link = BoardNode(kind: .link, x: 0, y: 180, width: 240, height: 70, text: "Design reference", color: "sky", url: "https://example.com/reference")
        let ref = BoardNode(kind: .noteRef, x: 640, y: -120, width: 230, height: 96, targetItemID: UUID())
        let file = BoardNode(kind: .file, x: 640, y: 40, width: 230, height: 70, text: "budget.xlsx", color: "rose", attachmentID: UUID())
        let image = BoardNode(kind: .image, x: 640, y: 170, width: 220, height: 160, text: "Moodboard", attachmentID: UUID())
        let dark = BoardNode(kind: .text, x: 0, y: -150, width: 200, height: 80, text: "Graphite card", color: "graphite")
        let frame = BoardNode(kind: .frame, x: 290, y: -190, width: 300, height: 410, text: "This week")
        let edges = [BoardEdge(from: idea.id, to: sticky.id, label: "depends on"), BoardEdge(from: idea.id, to: list.id),
                     BoardEdge(from: list.id, to: idea.id, label: "feeds"), BoardEdge(from: idea.id, to: link.id, directed: false),
                     BoardEdge(from: sticky.id, to: ref.id), BoardEdge(from: dark.id, to: idea.id)]
        return BoardDocument(nodes: [idea, sticky, list, link, ref, file, image, dark, frame], edges: edges)
    }

    func testPNGExportHasExpectedPixelSize() throws {
        let doc = Self.sampleDocument()
        let exporter = BoardExporter(renderer: BoardRenderer())
        let rect = exporter.exportRect(for: doc)
        XCTAssertTrue(rect.contains(BoardGeometry.bounds(of: doc.nodes)))
        let rep = try XCTUnwrap(exporter.bitmap(doc, scale: 2))
        XCTAssertEqual(rep.pixelsWide, Int((rect.width * 2).rounded()))
        XCTAssertEqual(rep.pixelsHigh, Int((rect.height * 2).rounded()))
        let data = try XCTUnwrap(exporter.png(doc, scale: 2))
        XCTAssertGreaterThan(data.count, 5_000)
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

        // The export is not blank: a card's interior differs from the canvas background.
        let cardPixel = try XCTUnwrap(rep.colorAt(x: Int((10 - rect.minX) * 2), y: Int((60 - rect.minY) * 2)))
        let canvasPixel = try XCTUnwrap(rep.colorAt(x: 4, y: 4))
        XCTAssertNotEqual(cardPixel, canvasPixel)

        if let dir = ProcessInfo.processInfo.environment["BOARD_EXPORT_DIR"] {
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("board-export.png"))
            var dark = exporter; dark.appearance = NSAppearance(named: .darkAqua)!
            try dark.png(doc, scale: 2)?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("board-export-dark.png"))
        }
    }

    func testSelectionOnlyExportIsSmaller() throws {
        var doc = Self.sampleDocument()
        let exporter = BoardExporter(renderer: BoardRenderer())
        let whole = exporter.exportRect(for: doc)
        let keep = Set(doc.nodes.prefix(2).map(\.id))
        doc.nodes = doc.nodes.filter { keep.contains($0.id) }
        doc.edges = doc.edges.filter { keep.contains($0.from) && keep.contains($0.to) }
        let part = exporter.exportRect(for: doc)
        XCTAssertLessThan(part.width * part.height, whole.width * whole.height)
        let rep = try XCTUnwrap(exporter.bitmap(doc, scale: 1))
        XCTAssertEqual(rep.pixelsWide, Int(part.width.rounded()))
    }

    func testPDFExportIsOnePageOfBoardSize() throws {
        let doc = Self.sampleDocument()
        let exporter = BoardExporter(renderer: BoardRenderer())
        let data = try XCTUnwrap(exporter.pdf(doc))
        XCTAssertEqual(String(decoding: data.prefix(5), as: UTF8.self), "%PDF-")
        let pdf = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: data as CFData)!))
        XCTAssertEqual(pdf.numberOfPages, 1)
        let box = try XCTUnwrap(pdf.page(at: 1)).getBoxRect(.mediaBox)
        let rect = exporter.exportRect(for: doc)
        XCTAssertEqual(box.width, rect.width, accuracy: 1); XCTAssertEqual(box.height, rect.height, accuracy: 1)
    }

    func testEmptyAndHugeBoardsExportSafely() throws {
        let exporter = BoardExporter(renderer: BoardRenderer())
        XCTAssertNotNil(exporter.png(BoardDocument()))
        let far = BoardDocument(nodes: [BoardNode(x: 0, y: 0), BoardNode(x: 60_000, y: 20_000)])
        let rep = try XCTUnwrap(exporter.bitmap(far, scale: 2))
        XCTAssertLessThanOrEqual(Double(max(rep.pixelsWide, rep.pixelsHigh)), BoardExporter.maxPixelDimension + 1)
    }

    /// Draws a 5,000-card / 5,000-connection board into a Retina-sized offscreen bitmap, exactly as the live canvas does.
    func testDrawPerformanceWithFiveThousandCards() throws {
        var nodes: [BoardNode] = [], edges: [BoardEdge] = []
        let columns = 100
        for i in 0..<5000 {
            let kind: NodeKind = i % 11 == 0 ? .sticky : (i % 17 == 0 ? .checklist : .text)
            nodes.append(BoardNode(kind: kind, x: Double(i % columns) * 260, y: Double(i / columns) * 150, width: 200, height: 96, z: i,
                                   text: "Card \(i)\nA second line of detail for card number \(i).", color: BoardPalette.keys[i % BoardPalette.keys.count],
                                   checklist: kind == .checklist ? [ChecklistEntry(text: "One", done: true), ChecklistEntry(text: "Two")] : []))
        }
        for i in 0..<5000 { edges.append(BoardEdge(from: nodes[i].id, to: nodes[(i + (i % 3 == 0 ? columns : 1)) % 5000].id, label: i % 9 == 0 ? "leads to" : "")) }
        let viewSize = CGSize(width: 1400, height: 900), pixelScale = 2.0
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(viewSize.width * pixelScale), pixelsHigh: Int(viewSize.height * pixelScale),
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep)).cgContext
        ctx.translateBy(x: 0, y: CGFloat(rep.pixelsHigh)); ctx.scaleBy(x: pixelScale, y: -pixelScale)
        let renderer = BoardRenderer()
        let bounds = BoardGeometry.bounds(of: nodes)

        func frame(_ camera: BoardCamera, selection: Set<UUID> = []) -> (ms: Double, drawn: Int) {
            var state = BoardRenderState()
            state.nodes = nodes; state.edges = edges; state.selection = selection
            state.zoom = camera.zoom; state.visibleRect = camera.visibleRect(viewSize: viewSize)
            let previous = NSGraphicsContext.current
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            defer { NSGraphicsContext.current = previous }
            let start = CACurrentMediaTime()
            ctx.saveGState()
            ctx.setFillColor(Theme.NS.canvas.cgColor); ctx.fill(CGRect(origin: .zero, size: viewSize))
            ctx.scaleBy(x: camera.zoom, y: camera.zoom); ctx.translateBy(x: -camera.x, y: -camera.y)
            renderer.draw(state, resources: BoardRenderResources(), in: ctx)
            ctx.restoreGState()
            return ((CACurrentMediaTime() - start) * 1000, renderer.lastDrawnNodeCount)
        }
        func measure(_ name: String, _ cameras: [BoardCamera]) -> Double {
            _ = frame(cameras[0])   // warm text caches, as the second live frame would be
            var total = 0.0, worst = 0.0, drawn = 0
            var phases = (0.0, 0.0, 0.0)
            for camera in cameras {
                let f = frame(camera); total += f.ms; worst = max(worst, f.ms); drawn = max(drawn, f.drawn)
                phases.0 += renderer.lastPhaseTimes.prepare; phases.1 += renderer.lastPhaseTimes.edges; phases.2 += renderer.lastPhaseTimes.nodes
            }
            let n = Double(cameras.count), mean = total / n
            print(String(format: "BOARD-PERF %@: mean %.2f ms, worst %.2f ms, up to %d of 5000 cards drawn (grid+prep %.2f, connections %.2f, cards %.2f ms)",
                         name, mean, worst, drawn, phases.0 / n * 1000, phases.1 / n * 1000, phases.2 / n * 1000))
            return mean
        }

        let cold = frame(BoardCamera(x: 4000, y: 2000, zoom: 1))
        print(String(format: "BOARD-PERF first frame at 100%% (cold caches): %.2f ms, %d cards drawn", cold.ms, cold.drawn))
        // Panning at 100%: only what is on screen is drawn.
        let pan = measure("pan at 100%", (0..<30).map { BoardCamera(x: 4000 + Double($0) * 40, y: 2000 + Double($0) * 25, zoom: 1) })
        let half = measure("pan at 50%", (0..<30).map { BoardCamera(x: 3000 + Double($0) * 60, y: 1500 + Double($0) * 30, zoom: 0.5) })
        let quarter = measure("pan at 25%", (0..<20).map { BoardCamera(x: 2000 + Double($0) * 80, y: 1000 + Double($0) * 40, zoom: 0.25) })
        // Whole board on screen (zoom to fit): every card is visible, drawn at reduced detail.
        let fit = BoardCamera.fitting(bounds, viewSize: viewSize)
        let all = measure(String(format: "zoom to fit (%.0f%%), all cards", fit.zoom * 100), Array(repeating: fit, count: 10))
        XCTAssertLessThan(renderer.lastDrawnNodeCount, 5001)
        // Generous bounds (debug build, possibly a busy machine); the printed numbers are the real measurement.
        XCTAssertLessThan(pan, 60, "panning a 5,000-card board at 100% must stay interactive")
        XCTAssertLessThan(half, 80)
        XCTAssertLessThan(quarter, 100)
        XCTAssertLessThan(all, 300)

        // Hit-testing and culling over the whole board stay cheap too.
        let start = CACurrentMediaTime()
        for i in 0..<200 { _ = BoardGeometry.visibleNodes(nodes, in: CGRect(x: Double(i) * 50, y: 0, width: 1400, height: 900)) }
        print(String(format: "BOARD-PERF culling 5000 cards: %.3f ms per pass", (CACurrentMediaTime() - start) * 1000 / 200))
    }
}

@MainActor
final class BoardCanvasModelTests: XCTestCase {
    private var root: URL!
    private var store: Store!
    private var services: AppServices!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("BoardCanvasTests-" + UUID().uuidString)
        store = try Store(root: root)
        services = AppServices(store: store)
    }

    override func tearDown() async throws {
        services = nil; store = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func makeModel(_ doc: BoardDocument = BoardDocument()) throws -> BoardModel {
        let board = try store.createBoard(in: nil, title: "Test board", document: doc)
        let model = BoardModel(boardID: board.id, services: services)
        model.setViewSize(CGSize(width: 1000, height: 700))
        return model
    }

    func testEveryMutationPersistsAndUndoes() throws {
        let model = try makeModel()
        let a = try XCTUnwrap(model.addNode(.text, at: CGPoint(x: 100, y: 100), edit: false))
        let b = try XCTUnwrap(model.addNode(.sticky, at: CGPoint(x: 500, y: 100), edit: false))
        let edge = try XCTUnwrap(model.connect(a, b))
        XCTAssertEqual(try store.board(model.boardID).document.nodes.count, 2)
        XCTAssertEqual(try store.board(model.boardID).document.edges.map(\.id), [edge])

        model.select([a])
        model.run(.delete)
        var saved = try store.board(model.boardID).document
        XCTAssertEqual(saved.nodes.map(\.id), [b])
        XCTAssertTrue(saved.edges.isEmpty, "deleting a card removes its connections")

        model.undoManager.undo()
        saved = try store.board(model.boardID).document
        XCTAssertEqual(Set(saved.nodes.map(\.id)), [a, b])
        XCTAssertEqual(saved.edges.map(\.id), [edge], "undo restores the card and its connection")
        XCTAssertEqual(model.document.nodes.count, 2)

        model.undoManager.redo()
        XCTAssertEqual(try store.board(model.boardID).document.nodes.map(\.id), [b])
        XCTAssertTrue(model.undoManager.undoActionName.contains("Delete"))
    }

    func testDragCommitsOneUndoableChange() throws {
        let node = BoardNode(x: 0, y: 0)
        let model = try makeModel(BoardDocument(nodes: [node]))
        // A drag previews many positions in memory, then commits once.
        for step in 1...40 { var moved = node; moved.x = Double(step) * 5; model.previewNodes([moved]) }
        XCTAssertEqual(try store.board(model.boardID).document.nodes[0].x, 0, "nothing is written while dragging")
        var final = node; final.x = 200
        model.previewNodes([node])
        model.perform(BoardChange(upsertNodes: [final]), "Move Card")
        XCTAssertEqual(try store.board(model.boardID).document.nodes[0].x, 200)
        model.undoManager.undo()
        XCTAssertEqual(try store.board(model.boardID).document.nodes[0].x, 0)
        XCTAssertFalse(model.undoManager.canUndo, "the whole drag is a single undo step")
    }

    func testDuplicateLayoutChecklistAndColor() throws {
        let list = BoardNode(kind: .checklist, x: 0, y: 0, text: "List", checklist: [ChecklistEntry(text: "One")])
        let other = BoardNode(x: 0, y: 0)
        let third = BoardNode(x: 0, y: 0)
        let model = try makeModel(BoardDocument(nodes: [list, other, third], edges: [BoardEdge(from: list.id, to: other.id)]))
        model.toggleChecklist(nodeID: list.id, index: 0)
        XCTAssertTrue(try store.board(model.boardID).document.nodes.first { $0.id == list.id }!.checklist[0].done)

        model.select([other.id])
        model.setColor("sky")
        XCTAssertEqual(model.node(other.id)?.color, "sky")
        model.run(.duplicate)
        XCTAssertEqual(model.document.nodes.count, 4)
        XCTAssertEqual(model.selection.count, 1)
        XCTAssertFalse(model.selection.contains(other.id), "the copy becomes the selection")

        let before = model.document.nodes
        model.run(.layoutGrid)
        XCTAssertNotEqual(model.document.nodes.map { [$0.x, $0.y] }, before.map { [$0.x, $0.y] })
        let rects = model.document.nodes.map(\.rect)
        for i in rects.indices { for j in rects.indices where i < j { XCTAssertFalse(rects[i].intersects(rects[j]), "grid layout leaves no overlaps") } }
        model.undoManager.undo()
        XCTAssertEqual(Set(model.document.nodes.map { "\($0.x),\($0.y)" }), Set(before.map { "\($0.x),\($0.y)" }), "layout is one undo step")
    }

    func testEditingTextLinkAndChecklist() throws {
        let model = try makeModel()
        let card = try XCTUnwrap(model.addNode(.text, at: .zero, edit: false))
        model.commitEdit(nodeID: card, text: "Hello board")
        XCTAssertEqual(model.node(card)?.text, "Hello board")

        let link = try XCTUnwrap(model.addNode(.link, at: CGPoint(x: 400, y: 0), edit: false))
        model.commitEdit(nodeID: link, text: "Docs\nhttps://example.com/docs")
        XCTAssertEqual(model.node(link)?.url, "https://example.com/docs")
        XCTAssertEqual(model.node(link)?.text, "Docs")
        model.commitEdit(nodeID: link, text: "Bad\njavascript:alert(1)")
        XCTAssertEqual(model.node(link)?.url, "", "unsafe URLs are never stored")

        let list = try XCTUnwrap(model.addNode(.checklist, at: CGPoint(x: 0, y: 400), edit: false))
        model.commitEdit(nodeID: list, text: "Groceries\n[x] Milk\n[ ] Bread\nEggs")
        let saved = try XCTUnwrap(try store.board(model.boardID).document.nodes.first { $0.id == list })
        XCTAssertEqual(saved.text, "Groceries")
        XCTAssertEqual(saved.checklist.map(\.text), ["Milk", "Bread", "Eggs"])
        XCTAssertEqual(saved.checklist.map(\.done), [true, false, false])
        XCTAssertEqual(model.editableText(for: saved), "Groceries\n[x] Milk\n[ ] Bread\n[ ] Eggs")
    }

    func testPasteboardInsertsTextLinkAndNoteReference() throws {
        let model = try makeModel()
        let note = try store.createNote(in: nil, title: "Linked note")
        let pb = NSPasteboard(name: NSPasteboard.Name("BoardCanvasTests-" + UUID().uuidString))
        defer { pb.releaseGlobally() }

        pb.clearContents(); pb.setString("A pasted thought", forType: .string)
        XCTAssertTrue(model.insert(from: pb, at: CGPoint(x: 0, y: 0)))
        XCTAssertEqual(model.document.nodes.last?.kind, .text)
        XCTAssertEqual(model.document.nodes.last?.text, "A pasted thought")

        pb.clearContents(); pb.setString("https://example.com/page", forType: .string)
        XCTAssertTrue(model.insert(from: pb, at: CGPoint(x: 400, y: 0)))
        XCTAssertEqual(model.document.nodes.last?.kind, .link)
        XCTAssertEqual(model.document.nodes.last?.url, "https://example.com/page")

        pb.clearContents(); pb.setString("shadownotes://item/\(note.id.uuidString)", forType: .string)
        XCTAssertTrue(model.insert(from: pb, at: CGPoint(x: 800, y: 0)))
        XCTAssertEqual(model.document.nodes.last?.kind, .noteRef)
        XCTAssertEqual(model.document.nodes.last?.targetItemID, note.id)

        pb.clearContents(); pb.setString(note.id.uuidString, forType: BoardPasteboard.item)
        XCTAssertTrue(model.insert(from: pb, at: CGPoint(x: 1200, y: 0)))
        XCTAssertEqual(model.document.nodes.filter { $0.kind == .noteRef }.count, 2)
        XCTAssertTrue(model.accessibilityLabel(for: model.document.nodes.last!).contains("Linked note"))
    }

    func testCopyPasteKeepsConnectionsAndExternalChangesReload() throws {
        let a = BoardNode(x: 0, y: 0, text: "A"), b = BoardNode(x: 300, y: 0, text: "B")
        let model = try makeModel(BoardDocument(nodes: [a, b], edges: [BoardEdge(from: a.id, to: b.id, label: "then")]))
        model.paste(model.clip(for: [a.id, b.id]), at: CGPoint(x: 0, y: 600))
        XCTAssertEqual(model.document.nodes.count, 4)
        XCTAssertEqual(model.document.edges.count, 2)
        let copy = try XCTUnwrap(model.document.edges.first { $0.from != a.id })
        XCTAssertTrue(model.selection.contains(copy.from) && model.selection.contains(copy.to))
        XCTAssertEqual(copy.label, "then")

        // A change made elsewhere (an agent, another window) appears without losing local state.
        let outside = BoardNode(x: 900, y: 900, text: "From an agent")
        try store.applyBoardChange(BoardChange(upsertNodes: [outside]), to: model.boardID, source: "someone-else")
        let arrived = expectation(description: "external change is picked up")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { arrived.fulfill() }
        wait(for: [arrived], timeout: 3)
        XCTAssertNotNil(model.node(outside.id))
    }

    func testCreateNoteFromSelectionAddsReference() throws {
        let a = BoardNode(x: 0, y: 0, text: "First idea"), b = BoardNode(x: 300, y: 0, text: "Second idea")
        let model = try makeModel(BoardDocument(nodes: [a, b]))
        model.select([a.id, b.id])
        model.run(.tasksFromSelection)
        let ref = try XCTUnwrap(model.document.nodes.first { $0.kind == .noteRef })
        let note = try XCTUnwrap(ref.targetItemID.flatMap { store.item($0) })
        XCTAssertEqual(note.kind, .note)
        XCTAssertFalse(ref.rect.intersects(a.rect) || ref.rect.intersects(b.rect))
    }

    func testViewportIsSavedAndRestored() throws {
        let model = try makeModel(BoardDocument(nodes: [BoardNode(x: 0, y: 0)]))
        model.camera = BoardCamera(x: 321, y: -45, zoom: 1.5)
        model.flushViewport()
        let saved = try store.board(model.boardID).document.viewport
        XCTAssertEqual(saved.x, 321); XCTAssertEqual(saved.y, -45); XCTAssertEqual(saved.zoom, 1.5)
        let reopened = BoardModel(boardID: model.boardID, services: services)
        reopened.setViewSize(CGSize(width: 1000, height: 700))
        XCTAssertEqual(reopened.camera, BoardCamera(x: 321, y: -45, zoom: 1.5))
        XCTAssertFalse(reopened.undoManager.canUndo, "moving the view is not an edit")
    }

    func testMissingBoardShowsAnError() {
        let model = BoardModel(boardID: UUID(), services: services)
        XCTAssertNotNil(model.loadError)
    }
}

/// Drives the real canvas view with synthesized mouse and key events.
@MainActor
final class BoardCanvasInteractionTests: XCTestCase {
    private var root: URL!
    private var store: Store!
    private var services: AppServices!
    private var window: NSWindow!
    private var model: BoardModel!
    private var canvas: BoardCanvasNSView!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("BoardCanvasTests-" + UUID().uuidString)
        store = try Store(root: root)
        services = AppServices(store: store)
    }

    override func tearDown() async throws {
        window?.orderOut(nil)
        canvas = nil; model = nil; window = nil; services = nil; store = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func open(_ doc: BoardDocument) throws {
        let board = try store.createBoard(in: nil, title: "Interaction", document: doc)
        model = BoardModel(boardID: board.id, services: services)
        canvas = BoardCanvasNSView(model: model)
        model.canvas = canvas
        window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        canvas.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.contentView = canvas
        window.makeFirstResponder(canvas)
        model.camera = BoardCamera(x: 0, y: 0, zoom: 1)
    }

    private func mouse(_ type: NSEvent.EventType, _ boardPoint: CGPoint, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) {
        let inWindow = canvas.convert(model.camera.toView(boardPoint), to: nil)
        let event = NSEvent.mouseEvent(with: type, location: inWindow, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
        switch type {
        case .leftMouseDown: canvas.mouseDown(with: event)
        case .leftMouseDragged: canvas.mouseDragged(with: event)
        default: canvas.mouseUp(with: event)
        }
    }

    private func drag(from a: CGPoint, to b: CGPoint, flags: NSEvent.ModifierFlags = []) {
        mouse(.leftMouseDown, a, flags: flags)
        for i in 1...10 { let t = Double(i) / 10; mouse(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), flags: flags) }
        mouse(.leftMouseUp, b, flags: flags)
    }

    private func key(_ code: UInt16, _ chars: String = "", flags: NSEvent.ModifierFlags = []) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
        canvas.keyDown(with: event)
    }

    private func saved() throws -> BoardDocument { try store.board(model.boardID).document }

    func testClickDragMovesSelectionAsOneUndoStep() throws {
        let a = BoardNode(x: 100, y: 100, text: "A"), b = BoardNode(x: 500, y: 100, text: "B")
        try open(BoardDocument(nodes: [a, b]))
        mouse(.leftMouseDown, CGPoint(x: 150, y: 140)); mouse(.leftMouseUp, CGPoint(x: 150, y: 140))
        XCTAssertEqual(model.selection, [a.id])
        mouse(.leftMouseDown, CGPoint(x: 550, y: 140), flags: .shift); mouse(.leftMouseUp, CGPoint(x: 550, y: 140), flags: .shift)
        XCTAssertEqual(model.selection, [a.id, b.id], "shift-click adds to the selection")

        drag(from: CGPoint(x: 150, y: 140), to: CGPoint(x: 270, y: 200))
        let doc = try saved()
        XCTAssertEqual(doc.nodes.first { $0.id == a.id }?.x, 220); XCTAssertEqual(doc.nodes.first { $0.id == a.id }?.y, 160)
        XCTAssertEqual(doc.nodes.first { $0.id == b.id }?.x, 620, "every selected card moves together")
        XCTAssertEqual(model.undoManager.undoActionName, "Move Cards")
        model.undoManager.undo()
        XCTAssertEqual(try saved().nodes.first { $0.id == a.id }?.x, 100)
        XCTAssertFalse(model.undoManager.canUndo)
        XCTAssertFalse(model.isInteracting)
    }

    func testRubberBandResizeAndConnectHandle() throws {
        let a = BoardNode(x: 100, y: 100, text: "A"), b = BoardNode(x: 500, y: 100, text: "B"), c = BoardNode(x: 100, y: 400, text: "C")
        try open(BoardDocument(nodes: [a, b, c]))
        drag(from: CGPoint(x: 60, y: 60), to: CGPoint(x: 760, y: 240))
        XCTAssertEqual(model.selection, [a.id, b.id], "rubber band selects what it touches")

        mouse(.leftMouseDown, CGPoint(x: 150, y: 140)); mouse(.leftMouseUp, CGPoint(x: 150, y: 140))
        XCTAssertEqual(model.selection, [a.id])
        drag(from: CGPoint(x: 300, y: 196), to: CGPoint(x: 360, y: 256))
        let resized = try XCTUnwrap(try saved().nodes.first { $0.id == a.id })
        XCTAssertEqual(resized.width, 260); XCTAssertEqual(resized.height, 156)
        XCTAssertEqual(resized.x, 100)

        let handle = BoardGeometry.connectHandleCenter(for: resized.rect, zoom: 1)
        drag(from: handle, to: CGPoint(x: 600, y: 150))
        let edges = try saved().edges
        XCTAssertEqual(edges.count, 1)
        XCTAssertEqual(edges.first?.from, a.id); XCTAssertEqual(edges.first?.to, b.id)
        XCTAssertEqual(model.selectedEdges, [try XCTUnwrap(edges.first).id])
        // Dropping a connection on empty canvas creates nothing.
        mouse(.leftMouseDown, CGPoint(x: 150, y: 140)); mouse(.leftMouseUp, CGPoint(x: 150, y: 140))
        drag(from: handle, to: CGPoint(x: 800, y: 560))
        XCTAssertEqual(try saved().edges.count, 1)
    }

    func testDoubleClickCreatesCardInEditModeAndCommitsTyping() throws {
        try open(BoardDocument())
        mouse(.leftMouseDown, CGPoint(x: 400, y: 300), clicks: 2); mouse(.leftMouseUp, CGPoint(x: 400, y: 300), clicks: 2)
        XCTAssertEqual(model.document.nodes.count, 1)
        let id = try XCTUnwrap(canvas.editingNodeID, "a new card opens ready for typing")
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("First thought", replacementRange: editor.selectedRange())
        canvas.endEditing()
        XCTAssertNil(canvas.editingNodeID)
        XCTAssertEqual(try saved().nodes.first { $0.id == id }?.text, "First thought")
        XCTAssertTrue(window.firstResponder === canvas, "focus returns to the canvas")
        let node = try XCTUnwrap(model.node(id))
        XCTAssertTrue(node.rect.contains(CGPoint(x: 400, y: 300)))
    }

    func testKeyboardNudgeTabCycleReturnEditAndDelete() throws {
        let a = BoardNode(x: 100, y: 100, text: "A"), b = BoardNode(x: 500, y: 100, text: "B")
        try open(BoardDocument(nodes: [a, b], edges: [BoardEdge(from: a.id, to: b.id)]))
        model.snapToGrid = false
        key(48)                                   // Tab selects the first card
        XCTAssertEqual(model.selection, [a.id])
        key(48)
        XCTAssertEqual(model.selection, [b.id])
        key(48, flags: .shift)
        XCTAssertEqual(model.selection, [a.id])
        key(124)                                  // →
        XCTAssertEqual(try saved().nodes.first { $0.id == a.id }?.x, 110)
        key(125, flags: .shift)                   // ⇧↓ fine nudge
        XCTAssertEqual(try saved().nodes.first { $0.id == a.id }?.y, 101)
        key(36)                                   // Return edits
        XCTAssertEqual(canvas.editingNodeID, a.id)
        canvas.endEditing()
        key(2, "d", flags: .command)              // ⌘D duplicates
        XCTAssertEqual(try saved().nodes.count, 3)
        key(51)                                   // ⌫ deletes the copy
        XCTAssertEqual(try saved().nodes.count, 2)
        model.select([a.id])
        key(51)
        XCTAssertEqual(try saved().nodes.map(\.id), [b.id])
        XCTAssertTrue(try saved().edges.isEmpty)
        key(53)
        XCTAssertTrue(model.selection.isEmpty)
    }

    func testEdgeSelectLabelEditAndChecklistToggle() throws {
        let a = BoardNode(x: 100, y: 100, text: "A"), b = BoardNode(x: 500, y: 100, text: "B")
        let list = BoardNode(kind: .checklist, x: 100, y: 350, width: 220, height: 120, text: "List", checklist: [ChecklistEntry(text: "One"), ChecklistEntry(text: "Two")])
        let edge = BoardEdge(from: a.id, to: b.id)
        try open(BoardDocument(nodes: [a, b, list], edges: [edge]))
        mouse(.leftMouseDown, CGPoint(x: 400, y: 148)); mouse(.leftMouseUp, CGPoint(x: 400, y: 148))
        XCTAssertEqual(model.selectedEdges, [edge.id])
        mouse(.leftMouseDown, CGPoint(x: 400, y: 148), clicks: 2); mouse(.leftMouseUp, CGPoint(x: 400, y: 148), clicks: 2)
        XCTAssertEqual(canvas.editingEdgeID, edge.id)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("leads to", replacementRange: editor.selectedRange())
        canvas.endEditing()
        XCTAssertEqual(try saved().edges.first?.label, "leads to")
        model.run(.toggleEdgeDirection)
        XCTAssertEqual(try saved().edges.first?.directed, false)

        let box = BoardGeometry.checkboxRect(for: list, index: 1)
        mouse(.leftMouseDown, CGPoint(x: box.midX, y: box.midY)); mouse(.leftMouseUp, CGPoint(x: box.midX, y: box.midY))
        XCTAssertEqual(try saved().nodes.first { $0.id == list.id }?.checklist.map(\.done), [false, true])
    }

    func testSectionDragCarriesItsCardsAndZoomCommandsKeepCenter() throws {
        let frame = BoardNode(kind: .frame, x: 100, y: 100, width: 400, height: 300, text: "Group")
        let inside = BoardNode(x: 150, y: 180, width: 150, height: 80, text: "In")
        let outside = BoardNode(x: 600, y: 180, width: 150, height: 80, text: "Out")
        try open(BoardDocument(nodes: [frame, inside, outside]))
        drag(from: CGPoint(x: 300, y: 112), to: CGPoint(x: 340, y: 172))
        let doc = try saved()
        XCTAssertEqual(doc.nodes.first { $0.id == frame.id }?.x, 140)
        XCTAssertEqual(doc.nodes.first { $0.id == inside.id }?.x, 190, "cards inside a section travel with it")
        XCTAssertEqual(doc.nodes.first { $0.id == outside.id }?.x, 600)

        let center = model.viewCenter
        model.run(.zoomIn)
        XCTAssertGreaterThan(model.camera.zoom, 1)
        XCTAssertEqual(model.viewCenter.x, center.x, accuracy: 0.001); XCTAssertEqual(model.viewCenter.y, center.y, accuracy: 0.001)
        model.run(.zoomToFit)
        XCTAssertTrue(model.camera.visibleRect(viewSize: canvas.bounds.size).contains(BoardGeometry.bounds(of: model.document.nodes)))
    }

    func testAccessibilityExposesVisibleCards() throws {
        let a = BoardNode(x: 100, y: 100, text: "Alpha"), far = BoardNode(x: 9000, y: 9000, text: "Far away")
        try open(BoardDocument(nodes: [a, far]))
        let children = try XCTUnwrap(canvas.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertEqual(children.count, 1)
        XCTAssertTrue(children[0].accessibilityLabel()?.contains("Alpha") == true)
        XCTAssertTrue(canvas.accessibilityLabel()?.contains("2 cards") == true)
    }

    /// Renders the live canvas (grid, selection, handles) for visual inspection when BOARD_EXPORT_DIR is set.
    func testLiveCanvasRendersWithSelection() throws {
        var doc = BoardCanvasRenderTests.sampleDocument()
        for i in doc.nodes.indices { doc.nodes[i].x += 80; doc.nodes[i].y += 230 }
        try open(doc)
        model.select([doc.nodes[0].id], edges: [doc.edges[1].id])
        let rep = try XCTUnwrap(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: rep)
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(data.count, 10_000)
        XCTAssertGreaterThan(model.renderer.lastDrawnNodeCount, 5)
        if let dir = ProcessInfo.processInfo.environment["BOARD_EXPORT_DIR"] {
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("board-live.png"))
        }
    }

    /// Hosts the whole workspace (toolbar, outline, minimap, canvas) the way the app does.
    func testWorkspaceViewHostsAndRunsCommands() throws {
        let defaults = UserDefaults.standard
        let previous = (defaults.object(forKey: "boardShowOutline"), defaults.object(forKey: "boardShowMinimap"))
        defaults.set(true, forKey: "boardShowOutline"); defaults.set(true, forKey: "boardShowMinimap")
        defer { defaults.set(previous.0, forKey: "boardShowOutline"); defaults.set(previous.1, forKey: "boardShowMinimap") }

        let board = try store.createBoard(in: nil, title: "Workspace", document: BoardCanvasRenderTests.sampleDocument())
        let host = NSHostingView(rootView: BoardWorkspaceView(boardID: board.id).environmentObject(services!))
        window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        window.makeKey()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        func find(_ view: NSView) -> BoardCanvasNSView? {
            if let c = view as? BoardCanvasNSView { return c }
            for sub in view.subviews { if let c = find(sub) { return c } }
            return nil
        }
        let hosted = try XCTUnwrap(find(host), "the workspace embeds the canvas view")
        XCTAssertEqual(hosted.model.document.nodes.count, 9)
        XCTAssertGreaterThan(hosted.bounds.width, 500)
        XCTAssertLessThan(hosted.model.camera.zoom, 1.01)
        XCTAssertTrue(hosted.model.camera.visibleRect(viewSize: hosted.bounds.size).contains(BoardGeometry.bounds(of: hosted.model.document.nodes)), "a board opened for the first time is zoomed to fit")

        if window.isKeyWindow {
            let before = hosted.model.document.nodes.count
            BoardCommand.addSticky.post()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertEqual(hosted.model.document.nodes.count, before + 1, "menu commands reach the board in the key window")
            hosted.endEditing()
        }
        if let dir = ProcessInfo.processInfo.environment["BOARD_EXPORT_DIR"] {
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("board-workspace.png"))
        }
    }
}
