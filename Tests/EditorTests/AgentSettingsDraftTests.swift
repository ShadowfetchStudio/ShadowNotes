import XCTest
import ShadowNotesCore
import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testMuseSetupUsesNoteInstructionsRegardlessOfConnectionNames() {
        let renamed = AgentClient(name: "Personal assistant", preset: .muse)
        let generic = AgentClient(name: "Muse", preset: .other)
        XCTAssertEqual(AgentSetupRoute(renamed.preset), .manualMuse)
        XCTAssertEqual(AgentSetupRoute(generic.preset), .connection(.other))
        let guide = AgentSetupRoute.museInstructions
        XCTAssertTrue(guide.contains("editable note"))
        XCTAssertTrue(guide.contains("Item → Send to an Agent"))
        XCTAssertTrue(guide.contains("Any assistant"))
        XCTAssertTrue(guide.contains("Copy Packet"))
        XCTAssertFalse(guide.localizedCaseInsensitiveContains("board"))
        XCTAssertTrue(store.agentClients(includeRevoked: true).isEmpty)
    }

    func testStaleAgentSettingsCannotSaveOrPauseUntilReloaded() throws {
        let notebook = try store.createNotebook(name: "Fixture")
        let initial = try store.createAgentClient(AgentClient(name: "Client", preset: .test, permission: .propose,
                                                              includesInbox: true, allowsBinary: true, notebookIDs: [notebook.id])).client
        var draft = AgentSettingsDraft(initial)
        draft.name = "Changed locally"
        var current = initial
        current.includesInbox = false
        current.allowsBinary = false
        current.notebookIDs = []
        try store.updateAgentClient(current)
        XCTAssertTrue(draft.conflicts(with: current))
        XCTAssertTrue(draft.hasEdits)
        XCTAssertThrowsError(try draft.save(in: store)) { error in
            XCTAssertEqual((error as? StorageError)?.code, "revision_conflict")
        }
        XCTAssertThrowsError(try draft.togglePause(in: store)) { error in
            XCTAssertEqual((error as? StorageError)?.code, "revision_conflict")
        }
        let saved = try XCTUnwrap(store.agentClient(initial.id))
        XCTAssertTrue(saved.hasSameSettings(as: current))
        draft = AgentSettingsDraft(saved)
        XCTAssertFalse(draft.hasEdits)
        XCTAssertFalse(draft.conflicts(with: saved))
        draft.name = "Reviewed"
        try draft.save(in: store)
        let reviewed = try XCTUnwrap(store.agentClient(initial.id))
        XCTAssertEqual(reviewed.name, "Reviewed")
        XCTAssertFalse(reviewed.includesInbox)
        XCTAssertFalse(reviewed.allowsBinary)
        XCTAssertTrue(reviewed.notebookIDs.isEmpty)
    }

    func testAgentPausePreservesUnsavedScopeAndIgnoresActivity() throws {
        let client = try store.createAgentClient(AgentClient(name: "Fixture", preset: .test)).client
        var draft = AgentSettingsDraft(client)
        draft.includesInbox = true
        store.recordAgentSeen(client.id, handshake: true, clientInfo: "Fixture")
        XCTAssertFalse(draft.conflicts(with: try XCTUnwrap(store.agentClient(client.id))))
        try draft.togglePause(in: store)
        let paused = try XCTUnwrap(store.agentClient(client.id))
        XCTAssertTrue(paused.isPaused)
        XCTAssertFalse(paused.includesInbox)
        XCTAssertTrue(draft.hasEdits)
        XCTAssertFalse(draft.conflicts(with: paused))
        try draft.save(in: store)
        let updated = try XCTUnwrap(store.agentClient(client.id))
        XCTAssertTrue(updated.isPaused)
        XCTAssertTrue(updated.includesInbox)
        XCTAssertEqual(updated.lastClientInfo, "Fixture")
    }
}
