import AppKit
import XCTest
import ShadowNotesCore
import ShadowNotesStorage
@testable import ShadowNotesUI

@MainActor
final class ReleaseWorkflowTests: XCTestCase {
    func testClearedSearchCannotBeRepopulated() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        _ = try store.createNote(in: nil, title: "Orchard")
        let model = AppModel(services: AppServices(store: store))
        model.searchText = "Orchard"
        model.runSearch()
        model.clearSearch()
        model.runSearch()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertNil(model.hits)
        XCTAssertEqual(model.items.count, 1)
    }
}

extension ReleaseWorkflowTests {
    func testExternalOpenRequiresMatchingRegularFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("plain.txt")
        try Data("hello".utf8).write(to: file)
        XCTAssertTrue(AppServices.mayOpenExternally(file, category: .text))
        XCTAssertFalse(AppServices.mayOpenExternally(file, category: .image))
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertFalse(AppServices.mayOpenExternally(link, category: .text))
        let script = root.appendingPathComponent("plain.command")
        try Data("ordinary text".utf8).write(to: script)
        XCTAssertFalse(AppServices.mayOpenExternally(script, category: .text))
    }
}

extension ReleaseWorkflowTests {
    func testBoardNeighborhoodRefreshesAfterMoveAndPan() throws {
        let renderer = BoardRenderer()
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 300, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        var state = BoardRenderState()
        state.nodes = [BoardNode(x: 10, y: 10, text: "one"), BoardNode(x: 2000, y: 40, text: "two")]
        state.edges = [BoardEdge(from: state.nodes[0].id, to: state.nodes[1].id)]
        for x in [0.0, 10, 500, 1900, 0] {
            state.visibleRect = CGRect(x: x, y: 0, width: 400, height: 300)
            renderer.draw(state, resources: BoardRenderResources(), in: context.cgContext)
            XCTAssertEqual(renderer.lastDrawnNodeCount, BoardGeometry.visibleNodes(state.nodes, in: state.visibleRect).count)
        }
        state.nodes[1].x = 100
        renderer.draw(state, resources: BoardRenderResources(), in: context.cgContext)
        XCTAssertEqual(renderer.lastDrawnNodeCount, 2)
    }
}
