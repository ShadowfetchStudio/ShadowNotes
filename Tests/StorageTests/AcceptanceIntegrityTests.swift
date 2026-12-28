import XCTest
@testable import ShadowNotesCore
@testable import ShadowNotesStorage

/// Deliberate failures use a fresh SQLite file. Never change host permissions or global free space.
final class AcceptanceIntegrityTests: StoreTestCase {
    func testRealSQLiteFullDuringCheckpointRetainsLastAcknowledgedTextAndCanRetry() throws {
        let original = try store.createNote(in: nil, title: "Kept", blocks: [ContentBlock(.paragraph, "Acknowledged")])
        let limit = try store.db.scalarInt("PRAGMA page_count")
        XCTAssertEqual(try store.db.scalarInt("PRAGMA max_page_count = \(limit)"), limit)
        let body = (0..<12).map { _ in ContentBlock(.paragraph, String(repeating: "z", count: 100_000)) }
        let session = UUID()
        XCTAssertThrowsError(try store.commitDraft(session, noteID: original.id, title: "Retry", blocks: body,
                                                   expectedRevision: original.revision, source: "disk fixture")) {
            XCTAssertEqual(($0 as? StorageError)?.code, "disk_full")
        }
        XCTAssertNil(store.integrityProblem())
        XCTAssertEqual(try store.note(original.id).blocks.first?.plainText, "Acknowledged")
        _ = try store.db.scalarInt("PRAGMA max_page_count = 100000")
        let saved = try store.commitDraft(session, noteID: original.id, title: "Retry", blocks: body,
                                          expectedRevision: original.revision, source: "disk fixture")
        XCTAssertEqual(saved.revision, original.revision + 1)
        try reopen()
        XCTAssertEqual(try store.note(original.id).blocks, body)
        XCTAssertTrue(try store.recoverDrafts { _ in false }.recovered.isEmpty)
    }

    func testDraftCannotFollowConcurrentMoveIntoSharedNotebook() throws {
        let privateBook = try store.createNotebook(name: "Private")
        let shared = try store.createNotebook(name: "Shared")
        let client = try store.createAgentClient(AgentClient(name: "Fixture", preset: .test, includesInbox: true, notebookIDs: [shared.id])).client
        let note = try store.createNote(in: privateBook.id, title: "Previously private")
        let editor = try Store(paths: store.paths)
        defer { editor.close() }
        try store.moveItems([note.id], toNotebook: shared.id)
        let session = UUID()
        let body = [ContentBlock(.paragraph, "IndependentDraft")]
        XCTAssertThrowsError(try editor.commitDraft(session, noteID: note.id, title: "My version", blocks: body,
                                                     expectedRevision: note.revision, source: "other window")) {
            XCTAssertEqual(($0 as? StorageError)?.code, "revision_conflict")
        }
        let copy = try editor.preserveConflictingDraft(session, noteID: note.id, title: "My version", blocks: body)
        let scope = store.accessScope(for: client)
        XCTAssertFalse(scope.allows(copy))
        XCTAssertEqual(try store.note(copy.id).blocks.first?.plainText, "IndependentDraft")
        XCTAssertTrue(store.search(SearchQuery(text: "IndependentDraft"), access: scope).isEmpty)
        XCTAssertEqual(store.item(note.id)?.title, "Previously private")
    }

    func testTrashedItemsRejectStaleWritesAndMoves() throws {
        let note = try store.createNote(in: nil, title: "Preserve")
        let board = try store.createBoard(in: nil, title: "Canvas")
        try store.changeItems([note.id, board.id], action: .trash)
        XCTAssertThrowsError(try store.saveNote(note.id, title: "Discarded"))
        XCTAssertThrowsError(try store.applyBoardChange(BoardChange(upsertNodes: [BoardNode(x: 12, y: 15)]), to: board.id))
        XCTAssertThrowsError(try store.moveItems([note.id], toNotebook: nil))
        XCTAssertThrowsError(try store.renameItem(board.id, to: "Discarded"))
        try store.changeItems([note.id, board.id], action: .restore)
        XCTAssertEqual(store.item(note.id)?.title, "Preserve")
        XCTAssertEqual(store.item(board.id)?.title, "Canvas")
        XCTAssertTrue(try store.board(board.id).document.nodes.isEmpty)
    }

    func testMissingMemberRollsBackBatchMove() throws {
        let book = try store.createNotebook(name: "New")
        let note = try store.createNote(in: nil)
        XCTAssertThrowsError(try store.moveItems([note.id, UUID()], toNotebook: book.id))
        XCTAssertNil(store.item(note.id)?.notebookID)
    }

    func testRecoveryNeverInheritsGrantFromSameNamedNotebook() throws {
        let shared = try store.createNotebook(name: "Recovered Drafts")
        let client = try store.createAgentClient(AgentClient(name: "Fixture", preset: .test, notebookIDs: [shared.id])).client
        let note = try store.createNote(in: nil)
        try store.checkpointDraft(UUID(), noteID: note.id, title: "Private", blocks: [ContentBlock(.paragraph, "Orchard")])
        let id = try XCTUnwrap(store.recoverDrafts { _ in false }.recovered.first)
        let item = try XCTUnwrap(store.item(id))
        XCTAssertNotNil(item.notebookID)
        XCTAssertNotEqual(item.notebookID, shared.id)
        XCTAssertFalse(store.accessScope(for: client).allows(item))
        XCTAssertTrue(store.search(SearchQuery(text: "Orchard"), access: store.accessScope(for: client)).isEmpty)
        try reopen()
        XCTAssertTrue(try store.recoverDrafts { _ in false }.recovered.isEmpty)
        XCTAssertEqual(try store.note(id).blocks.first?.plainText, "Orchard")
    }

    func testInterruptedBootstrapRollsBackAndCanRetry() throws {
        try store.db.exec("CREATE TRIGGER deny_note BEFORE INSERT ON items BEGIN SELECT RAISE(ABORT, 'denied'); END")
        XCTAssertThrowsError(try store.bootstrapIfNeeded())
        XCTAssertTrue(store.notebooks().isEmpty)
        XCTAssertNil(store.meta("bootstrapped"))
        try store.db.exec("DROP TRIGGER deny_note")
        try reopen()
        XCTAssertNotNil(try store.bootstrapIfNeeded())
        XCTAssertNil(try store.bootstrapIfNeeded())
        XCTAssertEqual(store.notebooks().filter { !$0.isSample }.count, 1)
        XCTAssertEqual(store.items(in: .allNotes).filter { $0.provenance == .human }.count, 1)
    }

    func testUndoSuggestionRefusesToReplaceLaterHumanWriting() throws {
        let client = try store.createAgentClient(AgentClient(name: "Fixture", preset: .test, permission: .writeWithApproval, includesInbox: true)).client
        let note = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "Original")])
        let patch = [NotePatchOp(op: .append, blocks: [ContentBlock(.paragraph, "Suggestion")])]
        let proposal = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .editNote,
            targetItemID: note.id, baseRevision: note.revision, payload: ProposalPayload(patch: patch)))
        try store.acceptProposal(proposal.id)
        try store.saveNote(note.id, blocks: [ContentBlock(.paragraph, "Later human text")])
        try reopen()
        XCTAssertThrowsError(try store.undoProposal(proposal.id))
        XCTAssertEqual(try store.note(note.id).blocks.plainText, "Later human text")
        XCTAssertEqual(store.proposal(proposal.id)?.status, .accepted)
    }

    func testFailedUndoDoesNotClaimTheNewNoteWasTrashed() throws {
        let client = try store.createAgentClient(AgentClient(name: "Fixture", preset: .test, permission: .propose, includesInbox: true)).client
        let p = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .newNote,
                                                 payload: ProposalPayload(title: "Orchard")))
        let id = try XCTUnwrap(store.acceptProposal(p.id).result?.createdItemID)
        try store.db.exec("CREATE TRIGGER deny_trash BEFORE UPDATE OF trashed_at ON items BEGIN SELECT RAISE(ABORT, 'denied'); END")
        XCTAssertThrowsError(try store.undoProposal(p.id))
        XCTAssertNil(store.item(id)?.trashedAt)
        XCTAssertEqual(store.proposal(p.id)?.status, .accepted)
        try store.db.exec("DROP TRIGGER deny_trash")
        try store.undoProposal(p.id)
        XCTAssertNotNil(store.item(id)?.trashedAt)
        XCTAssertEqual(store.proposal(p.id)?.status, .undone)
    }

    func testRemovedDestinationNeverSilentlySharesThroughInbox() throws {
        let nb = try store.createNotebook(name: "Research")
        let client = try store.createAgentClient(AgentClient(name: "Fixture", preset: .test, permission: .propose, notebookIDs: [nb.id])).client
        let p = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .newNote,
            targetNotebookID: nb.id, payload: ProposalPayload(title: "Private suggestion")))
        try store.deleteNotebook(nb.id)
        XCTAssertThrowsError(try store.acceptProposal(p.id))
        XCTAssertEqual(store.proposal(p.id)?.status, .conflict)
        XCTAssertTrue(store.items(in: .inbox).isEmpty)
    }

    func testFailedCheckpointLeavesOriginalAndRetryKeepsLatest() throws {
        let note = try store.createNote(in: nil, title: "Original")
        let session = UUID()
        try store.db.exec("PRAGMA query_only = ON")
        XCTAssertThrowsError(try store.commitDraft(session, noteID: note.id, title: "Unsaved", blocks: [], expectedRevision: note.revision, source: "test"))
        XCTAssertEqual(store.item(note.id)?.title, "Original")
        try store.db.exec("PRAGMA query_only = OFF")
        _ = try store.commitDraft(session, noteID: note.id, title: "Latest", blocks: [], expectedRevision: note.revision, source: "test")
        try reopen()
        XCTAssertEqual(store.item(note.id)?.title, "Latest")
        XCTAssertTrue(try store.recoverDrafts { _ in false }.recovered.isEmpty)
    }
}
