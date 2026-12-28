import XCTest
import ShadowNotesCore

final class AcceptanceExportTests: XCTestCase {
    func testMixedNestedListsHaveIndependentCounters() {
        var inner = ContentBlock(.numbered, "Nest")
        inner.indent = 1
        var child = ContentBlock(.task, "Check", checked: true)
        child.indent = 2
        let blocks = [ContentBlock(.numbered, "Top"), inner, child, inner, ContentBlock(.numbered, "Outer"),
                      ContentBlock(.paragraph, "Break"), ContentBlock(.numbered, "Restart")]
        let md = Markdown.export(title: "", blocks: blocks)
        XCTAssertTrue(md.contains("1. Top\n    1. Nest\n        - [x] Check\n    2. Nest\n2. Outer"))
        XCTAssertTrue(md.hasSuffix("1. Restart\n"))
        let plain = Markdown.plainText(title: "", blocks: blocks)
        XCTAssertTrue(plain.contains("1. Top\n  1. Nest\n    [x] Check\n  2. Nest\n2. Outer"))
        XCTAssertTrue(plain.hasSuffix("1. Restart\n"))
    }

    func testCodeContentSurvivesExportAndImportWithoutQuotationSubstitution() throws {
        let raw = "echo `date`\n````\nprint(42)"
        let lines = Markdown.export(title: "", blocks: [
            ContentBlock(runs: [InlineRun("a`b", code: true)]),
            ContentBlock(kind: .code, language: "sh", code: raw)
        ])
        XCTAssertTrue(lines.contains("``a`b``"))
        let parsed = Markdown.parse(lines)
        XCTAssertEqual(parsed.blocks.first?.runs.first?.text, "a`b")
        XCTAssertTrue(parsed.blocks.first?.runs.first?.code == true)
        XCTAssertEqual(parsed.blocks.last?.code, raw)
        XCTAssertEqual(parsed.blocks.count, 2)
    }

    func testFilePathsAndLinkCardsRemainValidForMarkdown() {
        let id = UUID()
        let text = Markdown.export(title: "", blocks: [
            ContentBlock(kind: .image, attachmentID: id, caption: "Ridge [2026]"),
            ContentBlock(kind: .link, url: "https://example.com/wiki/Moon_(Earth)", linkTitle: "Moon")
        ], attachmentPath: { _ in "attachments/Sky (1) #a.png" })
        XCTAssertTrue(text.contains("attachments/Sky%20%281%29%20%23a.png"))
        XCTAssertTrue(text.contains("(https://example.com/wiki/Moon_%28Earth%29)"))
    }

    func testRightToLeftSoftBreaksAndComposedTextArePreserved() {
        let text = "مرحبا\u{2028}e\u{301} きょう 👩🏾‍🎨"
        let md = Markdown.export(title: "", blocks: [ContentBlock(.paragraph, text)])
        XCTAssertEqual(md, "مرحبا  \ne\u{301} きょう 👩🏾‍🎨\n")
        XCTAssertEqual(Markdown.parse(md).blocks.first?.plainText, text)
        XCTAssertEqual(Markdown.plainText(title: "", blocks: [ContentBlock(.paragraph, text)]), "مرحبا\ne\u{301} きょう 👩🏾‍🎨\n")
    }
}
