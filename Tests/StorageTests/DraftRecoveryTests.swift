import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class DraftRecoveryTests: StoreTestCase {
    func testInterruptedEditReopensOnceOutsideAgentScope() throws {
        let note = try store.createNote(in: nil, title: "Original")
        let session = UUID()
        try store.checkpointDraft(session, noteID: note.id, title: "Early", blocks: [])
        try store.checkpointDraft(session, noteID: note.id, title: "Latest", blocks: [ContentBlock(.heading1, "Draft")])
        XCTAssertTrue(try store.recoverInterruptedDrafts().recovered.isEmpty)
        _ = try store.saveNote(note.id, title: "Changed independently")
        try reopen()
        let result = try store.recoverDrafts { _ in false }
        XCTAssertEqual(result.recovered.count, 1)
        let recovered = try store.note(XCTUnwrap(result.recovered.first))
        XCTAssertEqual(recovered.item.title, "Latest")
        XCTAssertEqual(recovered.blocks.first?.plainText, "Draft")
        XCTAssertEqual(recovered.blocks.first?.kind, .heading1)
        XCTAssertFalse(AccessScope(includesInbox: true).allows(recovered.item))
        XCTAssertEqual(try store.note(note.id).item.title, "Changed independently")
        XCTAssertTrue(try store.recoverDrafts { _ in false }.recovered.isEmpty)
    }

    func testSuccessfulCommitAndConflictCopyRemoveCheckpoints() throws {
        let note = try store.createNote(in: nil)
        let session = UUID()
        _ = try store.commitDraft(session, noteID: note.id, title: "First", blocks: [], expectedRevision: note.revision, source: "window")
        XCTAssertNil(store.meta("draft:" + session.uuidString))
        XCTAssertThrowsError(try store.commitDraft(session, noteID: note.id, title: "Second", blocks: [], expectedRevision: note.revision, source: "window"))
        XCTAssertNotNil(store.meta("draft:" + session.uuidString))
        _ = try store.preserveConflictingDraft(session, noteID: note.id, title: "Second", blocks: [])
        try reopen()
        XCTAssertTrue(try store.recoverDrafts { _ in false }.recovered.isEmpty)
        XCTAssertEqual(store.items(in: .allNotes).count, 2)
    }

    func testCheckpointRetainsUncommittedAttachment() throws {
        let note = try store.createNote(in: nil)
        let image = try store.importFile(at: tempFile("draft.png", Self.pngData))
        try store.checkpointDraft(UUID(), noteID: note.id, title: "Picture",
                                  blocks: [ContentBlock(kind: .image, attachmentID: image.id)])
        XCTAssertEqual(store.collectGarbage(retention: 0), 0)
        XCTAssertNotNil(store.attachment(image.id))
    }

    func testUnreadableDraftIsRetained() throws {
        let key = "draft:" + UUID().uuidString
        store.setMeta(key, "damaged")
        XCTAssertEqual(try store.recoverDrafts { _ in false }.failed, 1)
        XCTAssertEqual(store.meta(key), "damaged")
    }
}
