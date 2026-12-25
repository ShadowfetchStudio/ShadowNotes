import XCTest
@testable import ShadowNotesCore

final class ValidationTests: XCTestCase {
    func testFilenameSanitizingBlocksTraversal() {
        XCTAssertEqual(Validation.sanitizeFilename("../../etc/passwd"), "passwd")
        XCTAssertEqual(Validation.sanitizeFilename("..\\..\\boot.ini"), "boot.ini")
        XCTAssertEqual(Validation.sanitizeFilename(".."), "Untitled")
        XCTAssertEqual(Validation.sanitizeFilename(""), "Untitled")
        XCTAssertEqual(Validation.sanitizeFilename(".hidden"), "hidden")
        XCTAssertEqual(Validation.sanitizeFilename("a\u{0}b\n.txt"), "ab.txt")
        XCTAssertFalse(Validation.sanitizeFilename("/absolute/path/file.png").contains("/"))
        let long = String(repeating: "x", count: 500) + ".jpeg"
        let cleaned = Validation.sanitizeFilename(long)
        XCTAssertLessThanOrEqual(cleaned.count, Limits.maxFilenameLength)
        XCTAssertTrue(cleaned.hasSuffix(".jpeg"))
    }

    func testTagsNormalizeAndDeduplicate() {
        XCTAssertEqual(Validation.normalizeTags(["#Work", "work", " Deep Work ", "", "a,b"]), ["work", "deep-work", "a-b"])
    }

    func testOnlySafeLinkSchemesSurvive() {
        XCTAssertNil(Validation.safeLink("javascript:alert(1)"))
        XCTAssertNil(Validation.safeLink("file:///etc/passwd"))
        XCTAssertNil(Validation.safeLink("data:text/html,<script>"))
        XCTAssertEqual(Validation.safeLink("https://example.com/a?b=1"), "https://example.com/a?b=1")
        XCTAssertNotNil(Validation.safeLink(ItemLink.url(for: UUID())))
    }

    func testSanitizeBlocksStripsUnsafeLinksAndEnforcesLimits() throws {
        let dup = UUID()
        let blocks = [
            ContentBlock(id: dup, kind: .paragraph, runs: [InlineRun("click", link: "javascript:evil()"), InlineRun("")]),
            ContentBlock(id: dup, kind: .paragraph, runs: [InlineRun("line1\nline2")], indent: 99),
            ContentBlock(kind: .table, table: [["a"], ["b", "c"]]),
            ContentBlock(kind: .image, runs: [InlineRun("should vanish")]),
        ]
        let clean = try Validation.sanitizeBlocks(blocks)
        XCTAssertNil(clean[0].runs[0].link)
        XCTAssertEqual(clean[0].runs.count, 1)
        XCTAssertNotEqual(clean[0].id, clean[1].id, "duplicate block IDs must be made unique")
        XCTAssertEqual(clean[1].indent, 6)
        XCTAssertFalse(clean[1].runs[0].text.contains("\n"))
        XCTAssertEqual(clean[2].table, [["a", ""], ["b", "c"]])
        XCTAssertTrue(clean[3].runs.isEmpty)
        let huge = ContentBlock(.paragraph, String(repeating: "x", count: Limits.maxBlockTextLength + 1))
        XCTAssertThrowsError(try Validation.sanitizeBlocks([huge]))
    }

    func testNodeSanitizingRejectsNonFiniteGeometry() {
        XCTAssertThrowsError(try Validation.sanitizeNode(BoardNode(x: .infinity, y: 0)))
        XCTAssertThrowsError(try Validation.sanitizeNode(BoardNode(x: .nan, y: 0)))
        let n = try! Validation.sanitizeNode(BoardNode(x: 0, y: 0, width: 1, height: 99_999, color: "bogus", url: "file:///x"))
        XCTAssertEqual(n.width, 40); XCTAssertEqual(n.height, 4000); XCTAssertEqual(n.color, "paper"); XCTAssertEqual(n.url, "")
    }
}

final class SerializationTests: XCTestCase {
    func testBlockJSONIsCompactAndRoundTrips() throws {
        let block = ContentBlock(kind: .task, runs: [InlineRun("Buy "), InlineRun("milk", bold: true, link: "https://example.com")], checked: true, indent: 2)
        let data = try JSONEncoder().encode(block)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("caption"), "empty fields are omitted")
        XCTAssertEqual(try JSONDecoder().decode(ContentBlock.self, from: data), block)
    }

    func testDecodingToleratesMissingFields() throws {
        let block = try JSONDecoder().decode(ContentBlock.self, from: Data(#"{"kind":"paragraph","runs":[{"t":"hi"}]}"#.utf8))
        XCTAssertEqual(block.plainText, "hi")
        let node = try JSONDecoder().decode(BoardNode.self, from: Data(#"{"text":"idea","x":10,"y":20}"#.utf8))
        XCTAssertEqual(node.kind, .text); XCTAssertEqual(node.width, 200)
    }

    func testLinkedItemIDs() {
        let target = UUID()
        let block = ContentBlock(kind: .paragraph, runs: [InlineRun("see", link: ItemLink.url(for: target)), InlineRun("web", link: "https://x.y")])
        XCTAssertEqual(block.linkedItemIDs, [target])
    }
}

final class MarkdownTests: XCTestCase {
    func testRoundTripOfCommonStructures() {
        let blocks: [ContentBlock] = [
            ContentBlock(.heading2, "Plan"),
            ContentBlock(kind: .paragraph, runs: [InlineRun("Some "), InlineRun("bold", bold: true), InlineRun(" and "), InlineRun("italic", italic: true),
                                                  InlineRun(" and "), InlineRun("code", code: true), InlineRun(" and "), InlineRun("marked", highlight: true),
                                                  InlineRun(" and "), InlineRun("a link", link: "https://example.com"), InlineRun(".")]),
            ContentBlock(.bullet, "one"),
            ContentBlock(kind: .bullet, runs: [InlineRun("nested")], indent: 1),
            ContentBlock(.numbered, "first"), ContentBlock(.numbered, "second"),
            ContentBlock(.task, "todo"), ContentBlock(.task, "done", checked: true),
            ContentBlock(.quote, "quoted"),
            ContentBlock(kind: .divider),
            ContentBlock(kind: .code, language: "swift", code: "let x = 1\nprint(x)"),
            ContentBlock(kind: .table, table: [["A", "B"], ["1", "2"]]),
        ]
        let md = Markdown.export(title: "My Note", blocks: blocks)
        let parsed = Markdown.parse(md)
        XCTAssertEqual(parsed.title, "My Note")
        XCTAssertEqual(parsed.blocks.map(\.kind), blocks.map(\.kind))
        XCTAssertEqual(parsed.blocks.map(\.plainText), blocks.map(\.plainText))
        XCTAssertEqual(parsed.blocks[1].runs, blocks[1].runs)
        XCTAssertEqual(parsed.blocks[3].indent, 1)
        XCTAssertTrue(parsed.blocks[7].checked)
        XCTAssertEqual(parsed.blocks[10].language, "swift")
    }

    func testParserDropsUnsafeLinksAndHandlesOddInput() {
        let runs = Markdown.parseInline("[x](javascript:alert(1)) snake_case_name 2 * 3 * 4 **unclosed")
        XCTAssertNil(runs.first?.link)
        XCTAssertTrue(runs.map(\.text).joined().contains("snake_case_name"))
        XCTAssertFalse(runs.contains { $0.bold })
        XCTAssertEqual(Markdown.parse("").blocks, [])
        XCTAssertEqual(Markdown.parse("```\nunterminated").blocks.first?.kind, .code)
    }

    func testEscapingSurvivesRoundTrip() {
        let tricky = "Stars * and _underscores_ and [brackets] and `ticks`"
        let md = Markdown.export(title: "", blocks: [ContentBlock(.paragraph, tricky)])
        XCTAssertEqual(Markdown.parse(md).blocks.first?.plainText, tricky)
    }

    func testPlainTextExport() {
        let text = Markdown.plainText(title: "T", blocks: [ContentBlock(.bullet, "a"), ContentBlock(.task, "b", checked: true), ContentBlock(.numbered, "c")])
        XCTAssertEqual(text, "T\n\n• a\n[x] b\n1. c\n")
    }
}

final class BoardTests: XCTestCase {
    func makeCycle() -> BoardDocument {
        let a = BoardNode(x: 0, y: 0, text: "A"), b = BoardNode(x: 10, y: 0, text: "B"), c = BoardNode(x: 20, y: 0, text: "C"), lone = BoardNode(x: 500, y: 500, text: "Lone")
        return BoardDocument(nodes: [a, b, c, lone], edges: [BoardEdge(from: a.id, to: b.id), BoardEdge(from: b.id, to: c.id), BoardEdge(from: c.id, to: a.id, label: "loops")])
    }

    func testOutlineKeepsEveryNodeAndEdgeInCyclicGraph() {
        let doc = makeCycle()
        let rows = BoardOutline.rows(for: doc)
        XCTAssertEqual(Set(rows.map(\.nodeID)), Set(doc.nodes.map(\.id)), "no node is dropped")
        XCTAssertEqual(rows.filter { !$0.isReference }.count, doc.nodes.count, "each node has exactly one primary row")
        XCTAssertEqual(rows.filter(\.isReference).count, 1, "the cycle-closing edge appears as a reference")
        XCTAssertTrue(rows.contains { $0.edgeLabel == "loops" })
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "row ids are unique")
        let md = BoardOutline.markdown(title: "Cycle", doc: doc)
        for t in ["A", "B", "C", "Lone", "loops"] { XCTAssertTrue(md.contains(t)) }
    }

    func testLayoutsPreserveNodesAndSeparateThem() {
        let doc = makeCycle()
        for kind in BoardLayoutKind.allCases {
            let arranged = BoardLayout.arrange(kind, nodes: doc.nodes, edges: doc.edges)
            XCTAssertEqual(Set(arranged.map(\.id)), Set(doc.nodes.map(\.id)), "\(kind) keeps all nodes")
            for i in arranged.indices { for j in arranged.indices where j > i {
                let p = arranged[i], q = arranged[j]
                let overlap = p.x < q.x + q.width && q.x < p.x + p.width && p.y < q.y + q.height && q.y < p.y + p.height
                XCTAssertFalse(overlap, "\(kind) layout overlaps \(p.text) and \(q.text)")
            } }
            XCTAssertTrue(arranged.allSatisfy { $0.x.isFinite && $0.y.isFinite })
        }
    }

    func testLayoutHandlesLargeBoardsQuickly() {
        var nodes: [BoardNode] = [], edges: [BoardEdge] = []
        for i in 0..<2000 {
            nodes.append(BoardNode(x: Double(i), y: 0, text: "n\(i)"))
            if i > 0 { edges.append(BoardEdge(from: nodes[(i - 1) / 3].id, to: nodes[i].id)) }
        }
        let start = Date()
        for kind in BoardLayoutKind.allCases { XCTAssertEqual(BoardLayout.arrange(kind, nodes: nodes, edges: edges).count, 2000) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testBoardChangeInverseRestoresDocument() {
        var doc = makeCycle()
        let original = doc
        var moved = doc.nodes[0]; moved.x = 999
        let change = BoardChange(upsertNodes: [moved, BoardNode(x: 1, y: 1, text: "New")], deleteNodeIDs: [doc.nodes[1].id], deleteEdgeIDs: [])
        let inverse = change.inverse(in: doc)
        change.apply(to: &doc)
        XCTAssertEqual(doc.nodes.count, 4)
        XCTAssertEqual(doc.edges.count, 1, "edges of a deleted node go with it")
        inverse.apply(to: &doc)
        XCTAssertEqual(Set(doc.nodes), Set(original.nodes))
        XCTAssertEqual(Set(doc.edges), Set(original.edges))
    }

    func testAlignAndDistribute() {
        let nodes = [BoardNode(x: 0, y: 5, width: 50, height: 50), BoardNode(x: 300, y: 90, width: 50, height: 50), BoardNode(x: 100, y: 40, width: 50, height: 50)]
        XCTAssertEqual(Set(BoardLayout.align(nodes, .top).map(\.y)), [5])
        let d = BoardLayout.distribute(nodes, .horizontal).sorted { $0.x < $1.x }
        XCTAssertEqual(d.map(\.x), [0, 150, 300])
    }

    func testTemplatesAreValid() throws {
        for template in BoardTemplate.allCases {
            let doc = template.document()
            let ids = Set(doc.nodes.map(\.id))
            XCTAssertEqual(ids.count, doc.nodes.count)
            XCTAssertTrue(doc.edges.allSatisfy { ids.contains($0.from) && ids.contains($0.to) })
            for n in doc.nodes { _ = try Validation.sanitizeNode(n) }
            if template != .blank { XCTAssertFalse(doc.nodes.isEmpty) }
        }
    }
}

final class NotePatchTests: XCTestCase {
    func testPatchOperations() throws {
        let a = ContentBlock(.paragraph, "A"), b = ContentBlock(.paragraph, "B")
        let ops = [
            NotePatchOp(op: .replace, blockID: a.id, blocks: [ContentBlock(.paragraph, "A2")]),
            NotePatchOp(op: .insertAfter, blockID: a.id, blocks: [ContentBlock(.paragraph, "A.5")]),
            NotePatchOp(op: .append, blocks: [ContentBlock(.paragraph, "Z")]),
            NotePatchOp(op: .delete, blockID: b.id),
            NotePatchOp(op: .setTitle, title: "New title"),
        ]
        let out = try NotePatch.apply(ops, title: "Old", blocks: [a, b])
        XCTAssertEqual(out.blocks.map(\.plainText), ["A2", "A.5", "Z"])
        XCTAssertEqual(out.blocks[0].id, a.id, "replace keeps the block identity")
        XCTAssertEqual(out.title, "New title")
        let partial = try NotePatch.apply(ops, selected: [2], title: "Old", blocks: [a, b])
        XCTAssertEqual(partial.blocks.map(\.plainText), ["A", "B", "Z"])
        XCTAssertEqual(partial.title, "Old")
    }

    func testPatchAgainstMissingBlockFails() {
        XCTAssertThrowsError(try NotePatch.apply([NotePatchOp(op: .delete, blockID: UUID())], title: "", blocks: []))
    }
}

final class AgentModelTests: XCTestCase {
    func testConnectionStateIsDerivedFromRealEvents() {
        let now = Date()
        var c = AgentClient(name: "T", preset: .test)
        XCTAssertEqual(c.connectionState(now: now), .setupNeeded, "a token alone is not a connection")
        c.lastHandshakeAt = now; c.lastSeenAt = now; c.queryVerified = true
        XCTAssertEqual(c.connectionState(now: now), .connected)
        XCTAssertEqual(c.connectionState(now: now.addingTimeInterval(3600)), .offline)
        c.isPaused = true
        XCTAssertEqual(c.connectionState(now: now), .restricted)
        c.isPaused = false; c.revokedAt = now
        XCTAssertEqual(c.connectionState(now: now), .notConnected)
        c.revokedAt = nil; c.expiresAt = now.addingTimeInterval(-1)
        XCTAssertEqual(c.connectionState(now: now), .notConnected)
    }
}
