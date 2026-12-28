import AppKit
import XCTest
import ShadowNotesMedia
import ShadowNotesCore
@testable import ShadowNotesStorage

final class OCRTests: StoreTestCase {
    private func printedPhrase() throws -> URL {
        let image = NSImage(size: .init(width: 900, height: 200))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        ("ShadowNotes Orchard" as NSString).draw(at: .init(x: 40, y: 65),
            withAttributes: [.font: NSFont.systemFont(ofSize: 60), .foregroundColor: NSColor.black])
        image.unlockFocus()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let url = root.appendingPathComponent(UUID().uuidString)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        return url
    }

    func testExtensionlessImage() throws {
        let url = try printedPhrase()
        defer { try? FileManager.default.removeItem(at: url) }
        let result = TextExtractor.extract(url: url, category: .image)
        XCTAssertEqual(result.status, .done)
        XCTAssertTrue(result.text?.localizedCaseInsensitiveContains("Orchard") == true)
    }

    func testRecognitionReachesTheRightSourceAndOptOutRemovesOnlyImageText() async throws {
        try store.setImageTextEnabled(false)
        let image = try store.importFile(at: printedPhrase())
        let text = try store.importData(Data("Evergreen".utf8), filename: "tree.txt")
        let source = try store.createNote(in: nil, title: "Source", blocks: [
            ContentBlock(kind: .image, attachmentID: image.id), ContentBlock(kind: .file, attachmentID: text.id)])
        XCTAssertEqual(store.attachmentsNeedingText().map(\.id), [text.id])
        try store.setImageTextEnabled(true)
        let indexer = MediaIndexer(store: store)
        let finished = expectation(description: "OCR and text indexing finished")
        indexer.onProgress = { progress in if !progress.isRunning { finished.fulfill() } }
        indexer.kick()
        await fulfillment(of: [finished], timeout: 150)
        let hits = store.search(SearchQuery(text: "Orchard"))
        XCTAssertEqual(hits.map(\.id), [source.id])
        XCTAssertEqual(hits.first?.matchedField, "attachments")
        XCTAssertEqual(try store.note(XCTUnwrap(hits.first?.id)).blocks.first?.attachmentID, image.id)
        XCTAssertTrue(store.search(SearchQuery(text: "Orchard"), access: AccessScope()).isEmpty)
        let archive = root.appendingPathComponent("ocr.zip")
        try store.exportArchive(to: archive)
        try store.setImageTextEnabled(false)
        // Even the late completion of a scan started before opting out cannot repopulate results.
        store.setExtractedText("ShadowNotes Orchard", status: .done, for: image.id)
        XCTAssertTrue(store.search(SearchQuery(text: "Orchard")).isEmpty)
        XCTAssertNil(store.attachment(image.id)?.extractedText)
        XCTAssertEqual(store.search(SearchQuery(text: "Evergreen")).map(\.id), [source.id])
        try reopen()
        XCTAssertFalse(store.imageTextEnabled)
        XCTAssertTrue(store.search(SearchQuery(text: "Orchard")).isEmpty)
        try store.importArchive(from: archive, collisions: .keepBoth)
        XCTAssertTrue(store.search(SearchQuery(text: "Orchard")).isEmpty)
        XCTAssertEqual(store.attachmentsNeedingTextCount(), 0)
    }

    func testFailedPurgeDoesNotClaimRecognitionWasDisabled() throws {
        let a = try store.importData(Self.pngData, filename: "source.png")
        _ = try store.createNote(in: nil, blocks: [ContentBlock(kind: .image, attachmentID: a.id)])
        store.setExtractedText("Orchard", status: .done, for: a.id)
        try store.db.exec("CREATE TRIGGER deny_ocr BEFORE UPDATE ON attachments BEGIN SELECT RAISE(ABORT,'denied'); END")
        XCTAssertThrowsError(try store.setImageTextEnabled(false))
        XCTAssertTrue(store.imageTextEnabled)
        XCTAssertEqual(store.search(SearchQuery(text: "Orchard")).count, 1)
        try store.db.exec("DROP TRIGGER deny_ocr")
        try store.setImageTextEnabled(false)
        XCTAssertTrue(store.search(SearchQuery(text: "Orchard")).isEmpty)
    }
}
