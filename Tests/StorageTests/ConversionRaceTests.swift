import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class ConversionRaceTests: StoreTestCase {
    func testCollectionBetweenCopyAndConversionPreservesLinkAndCanRetry() throws {
        let bytes = Data("A linked field journal".utf8)
        let source = try tempFile("journal.txt", bytes)
        let link = try store.importFile(at: source, mode: .link)
        let note = try store.createNote(in: nil, blocks: [ContentBlock(kind: .file, attachmentID: link.id)])
        let collector = try Store(paths: store.paths)
        defer { collector.close() }
        collector.now = { Date().addingTimeInterval(60) }
        var collected: Int64?
        XCTAssertThrowsError(try store.convertLinkedToCopied(link.id, progress: { progress in
            // importFile publishes completion after committing the temporary
            // attachment but before the conversion adopts its bytes.
            if progress == 1, collected == nil {
                collected = collector.collectGarbage(retention: 0)
            }
        })) { error in
            XCTAssertEqual((error as? StorageError)?.code, "object_changed")
        }
        XCTAssertEqual(collected, Int64(bytes.count))
        try reopen()
        let original = try XCTUnwrap(store.attachment(link.id))
        XCTAssertEqual(original.storage, .linked)
        XCTAssertNil(original.sha256)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.resolve(original).url)), bytes)
        XCTAssertEqual(try store.note(note.id).blocks.first?.attachmentID, link.id)
        XCTAssertEqual(store.storageUsage().attachmentCount, 1)

        try store.convertLinkedToCopied(link.id)
        try reopen()
        let converted = try XCTUnwrap(store.attachment(link.id))
        XCTAssertEqual(converted.storage, .copied)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.resolve(converted).url)), bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try store.note(note.id).blocks.first?.attachmentID, link.id)
        XCTAssertEqual(store.storageUsage().attachmentCount, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.staging.path).isEmpty)
        XCTAssertNil(store.integrityProblem())
    }
}
