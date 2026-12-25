import XCTest
@testable import ShadowNotesCore

final class CrucibleCoreTests: XCTestCase {
    func testMarkdownUnclosedDelimitersRunInLinearTime() {
        let input = String(repeating: "<u>", count: 8_000) + String(repeating: "[", count: 4_000) + String(repeating: "**", count: 4_000)
        let start = CFAbsoluteTimeGetCurrent()
        let parsed = Markdown.parse(input, extractTitle: false)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertFalse(parsed.blocks.isEmpty)
        XCTAssertLessThan(elapsed, 0.5, "unclosed inline delimiters must parse in linear time, not O(N^2)")
    }

    func testMarkdownDeeplyNestedLinksDoNotOverflowWorkerStack() {
        let depth = 8_000
        let payload = String(repeating: "[", count: depth) + "x" + String(repeating: "](https://example.com)", count: depth)
        let done = expectation(description: "worker thread completes without stack overflow")
        var blockCount = 0
        let thread = Thread {
            let parsed = Markdown.parse(payload, extractTitle: false)
            blockCount = parsed.blocks.count
            done.fulfill()
        }
        thread.stackSize = 1 << 20   // Match AgentBridge worker thread 1 MB stack.
        thread.start()
        wait(for: [done], timeout: 5)
        XCTAssertGreaterThan(blockCount, 0)
    }

    func testMarkdownTablePaddingRespectsMaxTableCells() {
        let header = "| " + (0..<100).map { "c\($0)" }.joined(separator: " | ") + " |"
        let sep = "| " + (0..<100).map { _ in "---" }.joined(separator: " | ") + " |"
        let rows = (0..<200).map { "| r\($0) |" }.joined(separator: "\n")
        let md = ([header, sep, rows]).joined(separator: "\n")
        let parsed = Markdown.parse(md, extractTitle: false)
        let table = parsed.blocks.first { $0.kind == .table }?.table ?? []
        let cells = table.reduce(0) { $0 + $1.count }
        XCTAssertLessThanOrEqual(cells, Limits.maxTableCells)
    }

    func testValidationRejectsOversizedPaddedTableAndBoundsMetadata() throws {
        var ragged: [[String]] = [Array(repeating: "h", count: 100)]
        for _ in 0..<100 { ragged.append(["a"]) }   // 200 raw cells, but 10,100 cells once rectangularized!
        let oversizedTable = ContentBlock(kind: .table, table: ragged)
        XCTAssertThrowsError(try Validation.sanitizeBlocks([oversizedTable])) { err in
            XCTAssertEqual((err as? ValidationError)?.code, "too_large")
        }

        var noisy = ContentBlock(kind: .paragraph, runs: [InlineRun("ok\u{0}text")])
        noisy.linkTitle = String(repeating: "A", count: 10_000)
        noisy.linkSummary = String(repeating: "B", count: 10_000)
        noisy.caption = "stray caption"
        noisy.altText = "stray alt"
        noisy.language = "swift"
        let clean = try Validation.sanitizeBlocks([noisy])
        XCTAssertEqual(clean[0].plainText, "oktext")
        XCTAssertTrue(clean[0].linkTitle.isEmpty, "non-link blocks must clear linkTitle")
        XCTAssertTrue(clean[0].linkSummary.isEmpty, "non-link blocks must clear linkSummary")
        XCTAssertTrue(clean[0].caption.isEmpty, "non-media blocks must clear caption")
        XCTAssertTrue(clean[0].altText.isEmpty, "non-media blocks must clear altText")
        XCTAssertTrue(clean[0].language.isEmpty, "non-code blocks must clear language")

        var link = ContentBlock(kind: .link, url: "https://example.com")
        link.linkTitle = String(repeating: "T", count: 2_000)
        link.linkSummary = String(repeating: "S", count: 5_000)
        let cleanLink = try Validation.sanitizeBlocks([link])
        XCTAssertLessThanOrEqual(cleanLink[0].linkTitle.count, 500)
        XCTAssertLessThanOrEqual(cleanLink[0].linkSummary.count, 2_000)
    }

    func testBoardLayoutAndOutlineHandleDeepChainsWithoutOverflowOrCoordBlowup() throws {
        let count = 5_000
        let nodes = (0..<count).map { BoardNode(x: Double($0), y: 0, text: "Node \($0)") }
        let edges = (0..<(count - 1)).map { BoardEdge(from: nodes[$0].id, to: nodes[$0 + 1].id) }
        let doc = BoardDocument(nodes: nodes, edges: edges)
        let done = expectation(description: "deep board layout and outline succeed on 1 MB worker stack")
        var radialMax: Double = 0
        var flowMax: Double = 0
        var outlineCount = 0
        var sanitizeFailed = false
        let thread = Thread {
            let radial = BoardLayout.arrange(.radial, nodes: nodes, edges: edges)
            let flow = BoardLayout.arrange(.flow, nodes: nodes, edges: edges)
            let rows = BoardOutline.rows(for: doc)
            radialMax = radial.map { max(abs($0.x), abs($0.y)) }.max() ?? 0
            flowMax = flow.map { max(abs($0.x), abs($0.y)) }.max() ?? 0
            outlineCount = rows.count
            for n in radial + flow {
                if (try? Validation.sanitizeNode(n)) == nil { sanitizeFailed = true; break }
            }
            done.fulfill()
        }
        thread.stackSize = 1 << 20
        thread.start()
        wait(for: [done], timeout: 10)
        XCTAssertFalse(sanitizeFailed, "all arranged nodes must remain within valid board coordinate bounds")
        XCTAssertLessThanOrEqual(radialMax, Limits.boardCoordinateLimit)
        XCTAssertLessThanOrEqual(flowMax, Limits.boardCoordinateLimit)
        XCTAssertEqual(outlineCount, count)
    }

    func testPlainTextExcludesInternalItemLinks() {
        let secretID = UUID()
        let url = ItemLink.url(for: secretID)
        let linkBlock = ContentBlock(kind: .link, url: url, linkTitle: "Reference")
        XCTAssertFalse(linkBlock.plainText.contains(secretID.uuidString))
        let node = BoardNode(kind: .link, x: 0, y: 0, text: "Card", url: url)
        XCTAssertFalse(node.plainText.contains(secretID.uuidString))
    }
}
