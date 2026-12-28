import AppKit
import PDFKit
import XCTest
import ShadowNotesCore
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testPacketCopyKeepsPreviewOnFailureAndDismissesOnlyAfterSuccessfulRetry() throws {
        var dismissals = 0
        var attempts: [String] = []
        var announcements: [String] = []
        services.announce = { message, _ in announcements.append(message) }
        let packet = "Please summarize\nEdited preview — 桜"
        let failure = SendToAgentSheet.copyPacket(packet, services: services, write: {
            attempts.append($0)
            return false
        }, dismiss: { dismissals += 1 })
        let error = try XCTUnwrap(failure)
        XCTAssertTrue(error.contains("Retry"))
        XCTAssertEqual(announcements, [error])
        XCTAssertNil(services.banner)
        XCTAssertEqual(dismissals, 0)

        let retry = SendToAgentSheet.copyPacket(packet, services: services, write: {
            attempts.append($0)
            return true
        }, dismiss: { dismissals += 1 })
        XCTAssertNil(retry)
        XCTAssertEqual(attempts, [packet, packet])
        XCTAssertEqual(dismissals, 1)
        let banner = try XCTUnwrap(services.banner)
        XCTAssertFalse(banner.isError)
        XCTAssertTrue(banner.message.contains("Copied"))
    }

    func testPDFExportReportsProtectedDestinationAndAllowsRetry() throws {
        let note = try store.createNote(in: nil, title: "Export test")
        let model = NoteEditorModel(noteID: note.id, services: services)
        services.notice("Earlier export", actionTitle: "Show in Finder") { XCTFail("Stale export action") }
        for folder in [store.paths.root, store.paths.caches] {
            let target = folder.appendingPathComponent("refused.pdf")
            XCTAssertFalse(NoteExporter.writePDF(model, to: target))
            let failure = try XCTUnwrap(services.banner)
            XCTAssertTrue(failure.isError)
            XCTAssertTrue(failure.message.contains("PDF"))
            XCTAssertTrue(failure.message.contains("outside the ShadowNotes data and cache folders"))
            XCTAssertNil(failure.actionTitle)
            XCTAssertNil(services.bannerAction)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
        let retry = root.appendingPathComponent("retry.pdf")
        XCTAssertTrue(NoteExporter.writePDF(model, to: retry))
        XCTAssertNotNil(PDFDocument(url: retry))
        let success = try XCTUnwrap(services.banner)
        XCTAssertFalse(success.isError)
        XCTAssertEqual(success.actionTitle, "Show in Finder")
        XCTAssertNotNil(services.bannerAction)
    }

    func testPrintNumbersFollowVisibleIndentLevelsAndMissingAttachmentsStayVisible() {
        var nest = ContentBlock(.numbered, "Nested")
        nest.indent = 1
        let text = NotePrintRenderer.attributedString(title: "Lists", blocks: [
            ContentBlock(.numbered, "First"), nest, ContentBlock(.numbered, "Last"),
            ContentBlock(kind: .image, attachmentID: UUID(), caption: "Photo caption"),
            ContentBlock(.paragraph, "שלום\u{2028}日本語")
        ], store: store).string
        XCTAssertTrue(text.contains("1.\tFirst\n1.\tNested\n2.\tLast"))
        XCTAssertTrue(text.contains("Image unavailable"))
        XCTAssertTrue(text.contains("Photo caption"))
        XCTAssertTrue(text.contains("שלום\u{2028}日本語"))
    }

    func testMultiplePagePDFPreservesFinalPageAndUsesRealText() throws {
        let blocks = (0..<140).map { ContentBlock(.paragraph, "Paragraph \($0) — تجربة — 桜 — e\u{301}") }
            + [ContentBlock(.paragraph, "End of manuscript")]
        let note = try store.createNote(in: nil, title: "Contact sheet", blocks: blocks)
        let model = NoteEditorModel(noteID: note.id, services: services)
        let url = root.appendingPathComponent("many.pdf")
        XCTAssertTrue(NoteExporter.writePDF(model, to: url))
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertGreaterThan(pdf.pageCount, 1)
        let content = try XCTUnwrap(pdf.string)
        XCTAssertTrue(content.contains("Contact sheet"))
        XCTAssertTrue(content.contains("Paragraph 0"), String(content.prefix(150)).debugDescription)
        XCTAssertTrue(content.contains("Paragraph 139"), String(content.suffix(150)).debugDescription)
        XCTAssertTrue(content.contains("桜"))
        XCTAssertTrue(pdf.page(at: pdf.pageCount - 1)?.string?.contains("End of manuscript") == true)
    }
}
