import XCTest
@testable import ShadowNotesCore
@testable import ShadowNotesStorage

final class QualificationTests: StoreTestCase {
    func testExistingClientRequiresExplicitFileConsentAfterMigration() throws {
        let c = try store.createAgentClient(AgentClient(name: "Synthetic", preset: .test, permission: .propose, allowsBinary: true))
        store.close()
        let db = try Database(path: root.appendingPathComponent("ws/ShadowNotes.sqlite").path)
        try db.exec("ALTER TABLE agent_clients DROP COLUMN allows_binary; ALTER TABLE agent_clients DROP COLUMN query_verified; PRAGMA user_version=1")
        db.close()
        store = try Store(root: root.appendingPathComponent("ws"))
        var loaded = try XCTUnwrap(store.agentClient(c.client.id))
        XCTAssertFalse(loaded.allowsBinary)
        XCTAssertFalse(loaded.queryVerified)
        loaded.allowsBinary = true
        try store.updateAgentClient(loaded)
        try reopen()
        XCTAssertTrue(try XCTUnwrap(store.agentClient(loaded.id)).allowsBinary)
        loaded.permission = .readOnly
        try store.updateAgentClient(loaded)
        XCTAssertFalse(try XCTUnwrap(store.agentClient(loaded.id)).allowsBinary)
    }

    func testV2HandshakeNeedsFreshQueryAndRotationInvalidatesProof() throws {
        let grant = try store.createAgentClient(AgentClient(name: "Local", preset: .test))
        let id = grant.client.id
        store.recordAgentSeen(id, handshake: true, clientInfo: nil)
        store.close()
        let db = try Database(path: root.appendingPathComponent("ws/ShadowNotes.sqlite").path)
        try db.exec("ALTER TABLE agent_clients DROP COLUMN query_verified; PRAGMA user_version=2")
        db.close()
        store = try Store(root: root.appendingPathComponent("ws"))
        XCTAssertEqual(store.agentClient(id)?.connectionState(), .setupNeeded)
        store.recordAgentSeen(id, handshake: false, query: true, clientInfo: nil)
        try reopen()
        XCTAssertEqual(store.agentClient(id)?.connectionState(), .connected)
        _ = try store.rotateAgentToken(id)
        store.recordAgentSeen(id, handshake: false, query: true, clientInfo: nil)
        store.recordAgentSeen(id, handshake: true, clientInfo: nil)
        XCTAssertEqual(store.agentClient(id)?.connectionState(), .setupNeeded)
    }

    func testFiveWorkflowsOnFirstAndReturningUse() throws {
        for pass in ["fresh", "returning"] {
            if pass == "returning" { try reopen() }
            var start = DispatchTime.now().uptimeNanoseconds
            func record(_ label: String) {
                let now = DispatchTime.now().uptimeNanoseconds
                print("JOB \(pass) \(label) \(Double(now-start)/1e6) ms")
                start = now
            }
            let note = try store.createNote(in: nil, title: pass, blocks: [ContentBlock(.paragraph, "shoreline")])
            XCTAssertEqual(try store.note(note.id).blocks.first?.plainText, "shoreline")
            record("capture")
            let media = try store.importData(Self.pngData, filename: "coast.png")
            try store.saveNote(note.id, blocks: [ContentBlock(.paragraph, "shoreline"), ContentBlock(kind: .image, attachmentID: media.id)])
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.resolve(media).url)), Self.pngData)
            record("attach")
            try store.setTags(["journal"], for: note.id)
            XCTAssertTrue(store.search(SearchQuery(text: "shoreline", tag: "journal")).contains { $0.item.id == note.id })
            record("tag-search")
            let doc = BoardTemplate.mindMap.document()
            let board = try store.createBoard(in: nil, title: pass, document: doc)
            XCTAssertEqual(try store.board(board.id).document.edges.count, doc.edges.count)
            XCTAssertFalse(try store.exportBoardJSON(board.id).isEmpty)
            record("board-export")
            let file = root.appendingPathComponent(pass + ".zip")
            _ = try store.exportArchive(to: file)
            let fresh = try Store(root: root.appendingPathComponent(pass))
            defer { fresh.close() }
            _ = try fresh.importArchive(from: file)
            XCTAssertEqual(try fresh.note(note.id).blocks, try store.note(note.id).blocks)
            XCTAssertEqual(try fresh.board(board.id).document.edges.count, doc.edges.count)
            record("backup-restore")
        }
    }
}

extension QualificationTests {
    func testChangedWorkspaceCannotReplaceArchiveWithMixedRevisions() throws {
        let a = try store.createNote(in: nil, title: "First")
        let b = try store.createNote(in: nil, title: "Second")
        let target = try tempFile("existing.zip", Data("previous".utf8))
        var changed = false
        XCTAssertThrowsError(try store.exportArchive(to: target) { progress in
            if !changed && progress > 0 {
                changed = true
                do {
                    for id in [a.id,b.id] {
                        try self.store.saveNote(id, title: "New", blocks: [ContentBlock(.paragraph,"Edited")])
                    }
                } catch { XCTFail(String(describing: error)) }
            }
        })
        XCTAssertTrue(changed)
        XCTAssertEqual(try Data(contentsOf: target), Data("previous".utf8))
    }
    func testReadableBoardAndNoteNameCollision() throws {
        _ = try store.createBoard(in: nil, title: "Coast")
        _ = try store.createNote(in: nil, title: "Coast (board)")
        let manifest = try store.exportArchive(to: root.appendingPathComponent("titles.zip"))
        XCTAssertEqual(manifest.files.filter { $0.path.hasPrefix("readable/") }.count, 2)
    }
}
