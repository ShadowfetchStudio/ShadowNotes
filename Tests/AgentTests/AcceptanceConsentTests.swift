import XCTest
@testable import ShadowNotesStorage
import ShadowNotesCore
import ShadowNotesAgentService
import ShadowNotesAgentProtocol

final class AcceptanceConsentTests: AgentTestCase {
    func testAnotherConnectionMovingAnItemInvalidatesAnInFlightRead() throws {
        let grant = try makeClient()
        let reader = store.agentReadRevision
        let other = try Store(paths: store.paths)
        defer { other.close() }
        try other.moveItems([sharedNote.id], toNotebook: secret.id)
        var disclosed = false
        XCTAssertThrowsError(try store.withCurrentAgentAccess(token: grant.token, client: grant.client, readRevision: reader) { disclosed = true })
        XCTAssertFalse(disclosed)
    }

    /// Run a concurrent decision deterministically at the clock read between loading
    /// the credential and returning its snapshot. No sleeps or external clients.
    private func interleaveDecision(_ decision: @escaping () -> Void) {
        let date = Date()
        store.now = { [unowned store] in
            store?.now = { date }
            decision()
            return date
        }
    }

    func testRevocationDuringRequestCannotReturnNote() throws {
        let grant = try makeClient()
        interleaveDecision { [unowned self] in self.store.revokeAgentClient(grant.client.id) }
        let response = call(grant.token, .getNote, ["id": .string(sharedNote.id.uuidString)])
        XCTAssertEqual(response.error?.code, "revoked")
        XCTAssertNil(response.result)
        XCTAssertFalse(store.agentActivity().contains { $0.succeeded })
    }

    func testRevocationDuringRequestCannotEnqueueSuggestion() throws {
        let grant = try makeClient(.propose)
        interleaveDecision { [unowned self] in self.store.revokeAgentClient(grant.client.id) }
        let response = call(grant.token, .proposeNote, ["notebookId": .string(shared.id.uuidString), "title": "Unapproved"])
        XCTAssertEqual(response.error?.code, "revoked")
        XCTAssertTrue(store.proposals().isEmpty)
        XCTAssertEqual(store.pendingProposalCount, 0)
    }

    func testOldSettingsWindowCannotReactivateRevokedToken() throws {
        let grant = try makeClient(.propose)
        store.revokeAgentClient(grant.client.id)
        XCTAssertThrowsError(try store.rotateAgentToken(grant.client.id))
        XCTAssertEqual(store.authenticate(token: grant.token), .revoked)
    }

    func testSuggestionHistoryNeverRevealsMovedPrivateTitleOrIdentifier() throws {
        let grant = try makeClient(.writeWithApproval)
        let id = try XCTUnwrap(ok(grant.token, .proposeEdit, [
            "noteId": .string(sharedNote.id.uuidString), "expectedRevision": .number(Double(sharedNote.revision)),
            "operations": [["op": "append", "markdown": "Draft"]]
        ])["proposalId"]?.stringValue.flatMap(UUID.init(uuidString:)))
        try store.moveItems([sharedNote.id], toNotebook: secret.id)
        try store.renameItem(sharedNote.id, to: "Unpublished personal title")
        XCTAssertThrowsError(try store.acceptProposal(id))
        let status = ok(grant.token, .getProposalStatus, ["proposalId": .string(id.uuidString)])
        XCTAssertEqual(status["status"]?.stringValue, "conflict")
        XCTAssertFalse(status.jsonString.contains("Unpublished personal title"))
        let args: JSONValue = ["notebookId": .string(shared.id.uuidString), "title": "New note"]
        let other = try XCTUnwrap(ok(grant.token, .proposeNote, args, key: "move")["proposalId"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let newID = try XCTUnwrap(store.acceptProposal(other).result?.createdItemID)
        try store.moveItems([newID], toNotebook: secret.id)
        XCTAssertFalse(ok(grant.token, .getProposalStatus, ["proposalId": .string(other.uuidString)]).jsonString.contains(newID.uuidString))
        XCTAssertFalse(ok(grant.token, .proposeNote, args, key: "move").jsonString.contains(newID.uuidString))
    }

    func testMovesNeverExtendNotebookConsentAcrossRestart() throws {
        let child = try store.createNotebook(name: "Child", parentID: shared.id)
        let sibling = try store.createNotebook(name: "Sibling", parentID: shared.id)
        let target = try store.createNote(in: child.id, title: "Unshared child")
        let other = try store.createNote(in: sibling.id, title: "Unshared sibling")
        let parentGrant = try makeClient()
        let childGrant = try makeClient(notebooks: [child.id])
        func check() {
            for id in [target.id, other.id] {
                XCTAssertEqual(code(parentGrant.token, .getNote, ["id": .string(id.uuidString)]), "not_found")
            }
            XCTAssertEqual(code(childGrant.token, .getNote, ["id": .string(other.id.uuidString)]), "not_found")
            XCTAssertEqual(ok(childGrant.token, .getNote, ["id": .string(target.id.uuidString)])["title"]?.stringValue, "Unshared child")
            XCTAssertFalse(ok(parentGrant.token, .search, ["query": "Unshared"]).jsonString.contains("Unshared child"))
        }
        check()
        try store.moveNotebook(child.id, toParent: secret.id)
        try store.moveNotebook(secret.id, toParent: shared.id)
        check()
        store.close()
        store = try Store(root: workspace)
        service = AgentService(store: store, appVersion: "test")
        check()
        XCTAssertEqual(code(parentGrant.token, .getNote, ["id": .string(secretNote.id.uuidString)]), "not_found")
    }

    func testRejectedReplayAfterRestartCannotBecomePending() throws {
        let grant = try makeClient(.propose)
        let args: JSONValue = ["notebookId": .string(shared.id.uuidString), "title": "T17 sample"]
        let id = try XCTUnwrap(ok(grant.token, .proposeNote, args, key: "declined")["proposalId"]?.stringValue.flatMap(UUID.init(uuidString:)))
        try store.rejectProposal(id)
        store.close()
        store = try Store(root: workspace)
        service = AgentService(store: store, appVersion: "test")
        XCTAssertEqual(ok(grant.token, .proposeNote, args, key: "declined")["status"]?.stringValue, "rejected")
        XCTAssertEqual(store.pendingProposalCount, 0)
        XCTAssertThrowsError(try store.acceptProposal(id))
        XCTAssertFalse(store.agentActivity().description.contains("T17 sample"))
        XCTAssertFalse(store.agentActivity().description.contains(grant.token))
    }
}
