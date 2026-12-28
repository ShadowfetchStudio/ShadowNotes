import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

extension ProposalStoreTests {
    private func suggestion(_ client: AgentClient, key: String? = nil) -> Proposal {
        Proposal(clientID: client.id, clientName: client.name, kind: .newNote,
                 payload: ProposalPayload(title: "Only once"), idempotencyKey: key)
    }

    // Simulate two independent windows at the last clock read before a write.
    // The competing connection must never wait for the first writer in the test.
    private func interleave(_ decision: @escaping () -> Void) {
        store.now = { [weak store] in
            store?.now = { Date() }
            decision()
            return Date()
        }
    }

    func testTwoReviewersCannotCreateTwoCopiesOfOneSuggestion() throws {
        let client = try makeClient().0
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        let writers = [try XCTUnwrap(store), peer]
        var expected = Set<UUID>()
        for _ in 0..<24 {
            let id = try store.submitProposal(suggestion(client)).id
            DispatchQueue.concurrentPerform(iterations: 2) { i in
                do { try writers[i].acceptProposal(id) }
                catch { XCTAssertEqual((error as? StorageError)?.code, "invalid_state") }
            }
            expected.insert(try XCTUnwrap(store.proposal(id)?.result?.createdItemID))
        }
        XCTAssertEqual(Set(store.items(in: .inbox).map(\.id)), expected)
        XCTAssertNil(store.integrityProblem())
    }

    func testRejectionCannotReplaceAnAcceptanceFromAnotherConnection() throws {
        let p = try store.submitProposal(suggestion(makeClient().0))
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        try peer.db.exec("PRAGMA busy_timeout = 0")
        var attempted = false
        interleave {
            attempted = true
            _ = try? peer.acceptProposal(p.id)
        }
        try store.rejectProposal(p.id)
        XCTAssertTrue(attempted)
        XCTAssertEqual(store.proposal(p.id)?.status, .rejected)
        XCTAssertNil(store.proposal(p.id)?.result)
        XCTAssertTrue(store.items(in: .inbox).isEmpty)
    }

    func testRetryKeyAndLastPendingSlotAreAtomicAcrossConnections() throws {
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        try peer.db.exec("PRAGMA busy_timeout = 0")
        for sameKey in [false, true] {
            let client = try makeClient().0
            let first = suggestion(client, key: "retry")
            let second = suggestion(client, key: sameKey ? "retry" : "other")
            var attempted = false
            interleave {
                attempted = true
                _ = try? peer.submitProposal(second, maxPending: 1)
            }
            let accepted = try store.submitProposal(first, maxPending: 1)
            XCTAssertTrue(attempted)
            XCTAssertEqual(store.proposals(status: .pending, clientID: client.id).map(\.id), [accepted.id])
            XCTAssertEqual(try peer.submitProposal(first, maxPending: 1).id, accepted.id)
            XCTAssertThrowsError(try peer.submitProposal(suggestion(client), maxPending: 1))
        }
    }

    func testEmptyOrStalePatchSelectionDoesNotResolveASuggestion() throws {
        let note = try store.createNote(in: nil, title: "Keep")
        let client = try makeClient().0
        let op = NotePatchOp(op: .append, blocks: [ContentBlock(.paragraph, "Review me")])
        for indices: Set<Int> in [[], [99], [-1, 0]] {
            let p = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .editNote,
                targetItemID: note.id, baseRevision: note.revision, payload: ProposalPayload(patch: [op])))
            XCTAssertThrowsError(try store.acceptProposal(p.id, selection: ProposalSelection(patchIndices: indices)))
            XCTAssertEqual(store.proposal(p.id)?.status, .pending)
        }
        XCTAssertEqual(store.item(note.id)?.revision, note.revision)
        XCTAssertTrue(store.revisions(of: note.id).isEmpty)
    }

    func testUnavailableEdgeDoesNotAcceptAnEmptyBoardChange() throws {
        let board = try store.createBoard(in: nil, title: "Keep")
        let client = try makeClient().0
        let a = BoardNode(x: 0, y: 0, text: "A"), b = BoardNode(x: 250, y: 0, text: "B")
        let edge = BoardEdge(from: a.id, to: b.id)
        let p = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .boardChanges,
            targetItemID: board.id, payload: ProposalPayload(nodes: [a,b], edges: [edge])))
        XCTAssertThrowsError(try store.acceptProposal(p.id, selection: ProposalSelection(nodeIDs: [], edgeIDs: [edge.id])))
        XCTAssertEqual(store.proposal(p.id)?.status, .pending)
        XCTAssertEqual(store.item(board.id)?.revision, board.revision)
        XCTAssertTrue(try store.board(board.id).document.nodes.isEmpty)
    }

    func testProposalCannotOverwriteAnExistingConnectionOrDeleteItOnUndo() throws {
        let a = BoardNode(x: 0, y: 0, text: "A"), b = BoardNode(x: 250, y: 0, text: "B")
        let edge = BoardEdge(from: a.id, to: b.id, label: "Keep")
        let board = try store.createBoard(in: nil, document: BoardDocument(nodes: [a,b], edges: [edge]))
        let client = try makeClient().0
        var changed = edge
        changed.label = "Unexpected"
        let p = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .boardChanges,
            targetItemID: board.id, payload: ProposalPayload(edges: [changed])))
        XCTAssertThrowsError(try store.acceptProposal(p.id))
        XCTAssertEqual(try store.board(board.id).document.edges, [edge])
        XCTAssertThrowsError(try store.undoProposal(p.id))
        XCTAssertEqual(try store.board(board.id).document.edges, [edge])
    }
}

extension ProposalStoreTests {
    func testFailingDecisionCommitRollsBackNoteAndCanRetryOnce() throws {
        let p = try store.submitProposal(suggestion(makeClient().0))
        try store.db.exec("CREATE TEMP TRIGGER fail_finish BEFORE UPDATE ON proposals BEGIN SELECT RAISE(ABORT,'test'); END")
        XCTAssertThrowsError(try store.acceptProposal(p.id))
        XCTAssertEqual(store.proposal(p.id)?.status, .pending)
        XCTAssertTrue(store.items(in: .inbox).isEmpty)
        try store.db.exec("DROP TRIGGER fail_finish")
        _ = try store.acceptProposal(p.id)
        XCTAssertThrowsError(try store.acceptProposal(p.id))
        XCTAssertEqual(store.items(in: .inbox).count, 1)
    }

    func testReviewQueuePrioritizesOlderDecisionsAndPagesTiedHistory() throws {
        let c = try makeClient().0
        let oldest = try store.submitProposal(suggestion(c))
        let stale = try store.submitProposal(Proposal(clientID: c.id, clientName: c.name, kind: .editNote,
            targetItemID: UUID(), payload: ProposalPayload(patch: [])))
        XCTAssertThrowsError(try store.acceptProposal(stale.id))
        let date = Date().addingTimeInterval(1)
        store.now = { date }
        try store.db.transaction {
            for _ in 0..<501 {
                try store.rejectProposal(store.submitProposal(suggestion(c)).id)
            }
        }
        let first = try store.proposalsForReview(limit: 500)
        XCTAssertEqual(Set(first.prefix(2).map(\.id)), [oldest.id, stale.id])
        XCTAssertEqual(store.reviewProposalCount, 2)
        let expanded = try store.proposalsForReview(limit: 600)
        XCTAssertEqual(Set(expanded.map(\.id)).count, 503)
        XCTAssertEqual(first.map(\.id), Array(expanded.prefix(500)).map(\.id))
    }
}
