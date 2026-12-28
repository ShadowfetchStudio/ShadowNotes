import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class EditorFieldRecoveryTests: StoreTestCase {
    func testInterruptedOversizedFieldsKeepTheirFullTextInPrivateRecovery() throws {
        let note = try store.createNote(in: nil, title: "Original")
        let image = try store.importFile(at: tempFile("draft.png", Self.pngData))
        let title = String(repeating: "A", count: Limits.maxTitleLength) + "Z"
        let caption = String(repeating: "B", count: Limits.maxMediaTextLength) + "📷"
        let alt = String(repeating: "C", count: Limits.maxMediaTextLength) + "木"
        let language = String(repeating: "D", count: Limits.maxCodeLanguageLength) + "é"
        let blocks = [ContentBlock(kind: .image, attachmentID: image.id, caption: caption, altText: alt),
                      ContentBlock(kind: .code, language: language, code: "body")]
        let session = UUID()
        XCTAssertThrowsError(try store.commitDraft(session, noteID: note.id, title: title, blocks: blocks,
                                                    expectedRevision: note.revision, source: "test"))
        try reopen()
        XCTAssertEqual(store.item(note.id)?.title, "Original")
        let result = try store.recoverDrafts { _ in false }
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.recovered.count, 1)
        let copy = try store.note(XCTUnwrap(result.recovered.first))
        XCTAssertFalse(AccessScope(includesInbox: true).allows(copy.item))
        for value in [title, caption, alt, language, "body"] {
            XCTAssertTrue(copy.blocks.contains { $0.plainText == value })
        }
        XCTAssertTrue(copy.blocks.contains { $0.attachmentID == image.id })
        XCTAssertTrue(try store.recoverDrafts { _ in false }.recovered.isEmpty)
    }

    func testMetadataLimitsRejectOnlyExcessAndRetainTheFailedCheckpoint() throws {
        let note = try store.createNote(in: nil)
        let image = try store.importFile(at: tempFile("boundary.png", Self.pngData))
        let exact = String(repeating: "🌊", count: Limits.maxMediaTextLength)
        let language = String(repeating: "a", count: Limits.maxCodeLanguageLength)
        let media = ContentBlock(kind: .image, attachmentID: image.id, caption: exact, altText: exact)
        let code = ContentBlock(kind: .code, language: language, code: "1")
        let session = UUID()
        for (block, field) in [(media, \ContentBlock.caption), (media, \ContentBlock.altText), (code, \ContentBlock.language)] {
            var oversized = block
            oversized[keyPath: field] += "!"
            XCTAssertThrowsError(try store.commitDraft(session, noteID: note.id, title: "", blocks: [oversized],
                                                        expectedRevision: note.revision, source: "test")) { error in
                XCTAssertEqual((error as? ValidationError)?.code, "too_large")
            }
            XCTAssertNotNil(store.meta("draft:" + session.uuidString))
            XCTAssertTrue(try store.note(note.id).blocks.isEmpty)
        }
        _ = try store.commitDraft(session, noteID: note.id, title: "", blocks: [media, code],
                                  expectedRevision: note.revision, source: "test")
        try reopen()
        XCTAssertNil(store.meta("draft:" + session.uuidString))
        XCTAssertEqual(try store.note(note.id).blocks, [media, code])
    }
}

extension EditorFieldRecoveryTests {
    func testBoardRestoreAndDuplicationKeepLastTitleCharacter() throws {
        let board = try store.createBoard(in: nil, title: "Before")
        let archive = root.appendingPathComponent("board.zip")
        try store.exportArchive(to: archive)
        let title = String(repeating: "A", count: Limits.maxTitleLength - 1) + "👩‍💻"
        try store.renameItem(board.id, to: title)
        XCTAssertThrowsError(try store.renameItem(board.id, to: title + "!"))
        XCTAssertEqual(try store.duplicateItem(board.id).title, title)
        XCTAssertEqual(try store.importArchive(from: archive, collisions: .replace).preservedBoards, 1)
        try reopen()
        XCTAssertEqual(store.items(in: .boards).filter { $0.title == title }.count, 2)
        XCTAssertEqual(store.item(board.id)?.title, "Before")
    }
}
