import XCTest
@testable import ShadowNotesStorage
import ShadowNotesCore
import ShadowNotesAgentService
import ShadowNotesAgentProtocol

extension AcceptanceConsentTests {
    func testClearActivityAfterDeletingLastClientReportsFailureAndRetriesAfterReopen() throws {
        let grant = try makeClient(.propose)
        let response = ok(grant.token, .proposeNote, [
            "notebookId": .string(shared.id.uuidString), "title": "Keep this suggestion"
        ], key: "keep")
        let suggestion = try XCTUnwrap(response["proposalId"]?.stringValue.flatMap(UUID.init(uuidString:)))
        store.recordActivity(AgentActivity(clientID: nil, clientName: "Unknown client", tool: "unknown",
                                           summary: "Request refused", succeeded: false))
        XCTAssertTrue(store.revokeAgentClient(grant.client.id))
        XCTAssertTrue(store.deleteAgentClient(grant.client.id))
        XCTAssertTrue(store.agentClients(includeRevoked: true).isEmpty)
        let retained = store.agentActivity()
        XCTAssertTrue(retained.contains { $0.clientID == grant.client.id })
        XCTAssertTrue(retained.contains { $0.clientID == nil })
        try store.db.exec("CREATE TEMP TRIGGER deny_clear BEFORE DELETE ON agent_activity BEGIN SELECT RAISE(ABORT,'test'); END")
        XCTAssertThrowsError(try store.clearAgentActivity())
        XCTAssertEqual(Set(store.agentActivity().map(\.id)), Set(retained.map(\.id)))
        store.close()
        store = try Store(root: workspace)
        XCTAssertEqual(store.agentActivity().count, retained.count)
        try store.clearAgentActivity()
        store.close()
        store = try Store(root: workspace)
        XCTAssertTrue(store.agentActivity().isEmpty)
        XCTAssertNotNil(store.proposal(suggestion))
        XCTAssertNotNil(store.item(sharedNote.id))
    }

    func testDeletingPrivateFolderDoesNotShareRestoredContentWithInbox() throws {
        let grant = try makeClient(notebooks: [], inbox: true)
        let folder = try store.createNotebook(name: "Nested", parentID: secret.id)
        let board = try store.createBoard(in: folder.id, title: "Saffron diagram")
        let note = try store.createNote(in: folder.id, title: "Saffron notes")
        let inbox = try store.createNote(in: nil, title: "Deliberately shared")
        try store.changeItems([board.id, inbox.id], action: .trash)
        try store.deleteNotebook(secret.id)
        try store.changeItems([note.id, inbox.id, board.id], action: .restore)
        store.close()
        store = try Store(root: workspace)
        service = AgentService(store: store, appVersion: "test")
        XCTAssertNotNil(store.item(board.id)?.notebookID)
        XCTAssertEqual(store.item(board.id)?.notebookID, store.item(note.id)?.notebookID)
        XCTAssertEqual(code(grant.token, .getNote, ["id": .string(note.id.uuidString)]), "not_found")
        XCTAssertEqual(code(grant.token, .getBoard, ["id": .string(board.id.uuidString)]), "not_found")
        XCTAssertFalse(ok(grant.token, .search, ["query": "Saffron"]).jsonString.contains("Saffron notes"))
        XCTAssertEqual(ok(grant.token, .getNote, ["id": .string(inbox.id.uuidString)])["title"]?.stringValue, inbox.title)
    }

    func testRemovedHistoryRetainsDecisionButNoPayloadOnRetryAfterRestart() throws {
        let grant = try makeClient(.propose)
        let args: JSONValue = ["notebookId": .string(shared.id.uuidString), "title": "Unpublished notes"]
        let id = try XCTUnwrap(ok(grant.token, .proposeNote, args, key: "declined")["proposalId"]?.stringValue.flatMap(UUID.init(uuidString:)))
        try store.rejectProposal(id)
        store.deleteProposal(id)
        XCTAssertNil(store.proposal(id))
        XCTAssertTrue(store.proposals().isEmpty)
        store.close()
        store = try Store(root: workspace)
        service = AgentService(store: store, appVersion: "test")
        let retry = ok(grant.token, .proposeNote, args, key: "declined")
        XCTAssertEqual(retry["status"]?.stringValue, "rejected")
        XCTAssertEqual(retry["proposalId"]?.stringValue, id.uuidString)
        XCTAssertEqual(store.pendingProposalCount, 0)
        XCTAssertNil(store.proposal(clientID: grant.client.id, idempotencyKey: "declined")?.payload.title)
        XCTAssertTrue(store.deleteAgentClient(grant.client.id))
        XCTAssertNil(store.proposal(clientID: grant.client.id, idempotencyKey: "declined"))
    }
}

extension AcceptanceConsentTests {
    func testArchiveReplacementCannotInheritInboxOriginWhenRestoredFromTrash() throws {
        try checkArchiveReplacement(deleteBeforeBackup: false)
    }

    func testAlreadyOrphanedReplacementDeniesInboxGrant() throws {
        try checkArchiveReplacement(deleteBeforeBackup: true)
    }

    private func checkArchiveReplacement(deleteBeforeBackup: Bool) throws {
        let grant = try makeClient(notebooks: [], inbox: true)
        let source = try Store(root: root.appendingPathComponent("source"))
        defer { source.close() }
        let folder = try source.createNotebook(name: "Research")
        let live = try source.createNote(in: folder.id, title: "Sensitive live record")
        let orphan = try source.createNote(in: folder.id, title: "Sensitive trashed record")
        try source.changeItems([orphan.id], action: .trash)
        let ids = [live.id, orphan.id]
        if deleteBeforeBackup {
            try source.deleteNotebook(folder.id)
            for id in ids {
                let item = try XCTUnwrap(source.item(id))
                XCTAssertNil(item.notebookID)
                XCTAssertNotNil(item.trashedAt)
            }
        }
        let archive = root.appendingPathComponent("private.zip")
        try source.exportArchive(to: archive)
        for id in ids { _ = try store.createNote(in: nil, title: "Original", id: id) }
        try store.changeItems(ids, action: .trash)
        try store.db.exec("CREATE TEMP TRIGGER deny_replacement BEFORE INSERT ON items BEGIN SELECT RAISE(ABORT,'test'); END")
        XCTAssertThrowsError(try store.importArchive(from: archive, collisions: .replace))
        try store.db.exec("DROP TRIGGER deny_replacement")
        try store.changeItems(ids, action: .restore)
        XCTAssertEqual(Set(store.items(in: .inbox).map(\.id)), Set(ids))
        try store.changeItems(ids, action: .trash)
        XCTAssertEqual(try store.importArchive(from: archive, collisions: .replace).replaced, 2)
        // When already orphaned, a second deletion could hide a stale origin marker.
        if !deleteBeforeBackup { try store.deleteNotebook(folder.id) }
        for id in ids {
            let item = try XCTUnwrap(store.item(id))
            XCTAssertNil(item.notebookID)
            XCTAssertNotNil(item.trashedAt)
        }
        store.close()
        store = try Store(root: workspace)
        service = AgentService(store: store, appVersion: "test")
        try store.changeItems(ids, action: .restore)
        for id in ids {
            let restored = try XCTUnwrap(store.item(id))
            XCTAssertNotNil(restored.notebookID)
            XCTAssertNil(restored.trashedAt)
            XCTAssertTrue(restored.title.hasPrefix("Sensitive"))
            XCTAssertEqual(code(grant.token, .getNote, ["id": .string(id.uuidString)]), "not_found")
        }
        // A missing search index could otherwise make permission denial pass by accident.
        let privateFolders = try Set(ids.map { try XCTUnwrap(store.item($0)?.notebookID) })
        let authorized = try makeClient(notebooks: Array(privateFolders), name: "Recovery reader")
        let query: JSONValue = ["query": "Sensitive"]
        let hits = try XCTUnwrap(ok(authorized.token, .search, query)["results"]?.arrayValue)
        XCTAssertEqual(Set(hits.compactMap { $0["id"]?.stringValue }), Set(ids.map(\.uuidString)))
        let denied = ok(grant.token, .search, query)
        XCTAssertTrue(try XCTUnwrap(denied["results"]?.arrayValue).isEmpty)
        XCTAssertFalse(denied.jsonString.contains("Sensitive"))
        for id in ids { XCTAssertFalse(denied.jsonString.contains(id.uuidString)) }
    }
}
