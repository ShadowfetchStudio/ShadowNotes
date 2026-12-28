import AppKit
import SwiftUI
import XCTest
import ShadowNotesCore
import ShadowNotesStorage
@testable import ShadowNotesUI

extension HostedJourneyTests {
    func testBoardOutlineLeavesCanvasRoomAcrossSplitViewResizes() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        let flags = ["boardShowOutline": true, "boardShowMinimap": true]
        defaults.setVolatileDomain(previous.merging(flags) { _, new in new }, forName: UserDefaults.argumentDomain)

        let board = try store.createBoard(in: nil, title: "Workshop planning and logistics",
                                          document: BoardTemplate.mindMap.document())
        let host = try render(BoardWorkspaceView(boardID: board.id).environmentObject(AppServices(store: store)),
                              size: NSSize(width: 354, height: 390), name: "board-minimum-width")
        let window = try XCTUnwrap(host.window)
        defer { window.contentView = nil }
        func findCanvas(_ view: NSView) -> BoardCanvasNSView? {
            if let canvas = view as? BoardCanvasNSView { return canvas }
            for child in view.subviews {
                if let canvas = findCanvas(child) { return canvas }
            }
            return nil
        }
        let canvas = try XCTUnwrap(findCanvas(host))
        XCTAssertTrue(canvas.model.showOutline && canvas.model.showMinimap)
        let first = try XCTUnwrap(canvas.model.document.nodes.first)
        canvas.model.select([first.id])
        for width in [CGFloat(354), 560, 1_100, 380] {
            window.setContentSize(NSSize(width: width, height: 390))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(window.isKeyWindow)
            XCTAssertEqual(host.bounds.width, width, accuracy: 1)
            XCTAssertTrue(findCanvas(host) === canvas, "Resizing must keep the live canvas and its selection")
            XCTAssertEqual(canvas.model.selection, [first.id])
            XCTAssertGreaterThanOrEqual(canvas.bounds.width, width * 0.60)
            XCTAssertGreaterThanOrEqual(canvas.convert(canvas.bounds, to: host).minX, 120, "Keep the outline visible")
            XCTAssertLessThanOrEqual(canvas.convert(canvas.bounds, to: host).maxX, width + 1)
        }
    }
}
