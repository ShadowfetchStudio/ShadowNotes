import XCTest
import Darwin
@testable import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesAgentProtocol
@testable import ShadowNotesAgentService

final class CrucibleAgentTests: XCTestCase {
    private var root: URL!
    private var store: Store!
    private var service: AgentService!
    private var sharedNB: Notebook!
    private var privateNB: Notebook!

    private var helper: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/shadownotes-agent")
    }

    override func setUpWithError() throws {
        // Keep socket path under UnixSocket.maxPathBytes (103 bytes).
        root = URL(fileURLWithPath: "/tmp/snc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try Store(paths: WorkspacePaths(root: root))
        service = AgentService(store: store, appVersion: "test")
        sharedNB = try store.createNotebook(name: "Shared")
        privateNB = try store.createNotebook(name: "Private")
    }

    override func tearDownWithError() throws {
        store?.close()
        store = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func makeClient(_ perm: AgentPermission = .propose) throws -> (AgentClient, String) {
        try store.createAgentClient(AgentClient(name: "Crucible", preset: .test, permission: perm, notebookIDs: [sharedNB.id]))
    }

    func testGetBoardRedactsPrivateNoteRefTitleAndSearchDoesNotLeakPrivateUUID() throws {
        let secret = try store.createNote(in: privateNB.id, title: "TOP SECRET TAX PLAN", blocks: [ContentBlock(.paragraph, "classified")])
        let refNode = BoardNode(kind: .noteRef, x: 0, y: 0, text: secret.title, targetItemID: secret.id)
        let board = try store.createBoard(in: sharedNB.id, title: "Shared Board", document: BoardDocument(nodes: [refNode]))
        _ = try store.createNote(in: sharedNB.id, title: "Shared Linker", blocks: [ContentBlock(kind: .link, url: ItemLink.url(for: secret.id), linkTitle: "See doc")])
        store.flushIndex()

        let (_, token) = try makeClient(.readOnly)
        let res = service.handle(AgentRequest(token: token, tool: AgentContract.Tool.getBoard.rawValue, arguments: ["id": .string(board.id.uuidString)]), transport: "test")
        XCTAssertTrue(res.ok)
        let json = res.result?.jsonString ?? ""
        XCTAssertFalse(json.contains("TOP SECRET TAX PLAN"), "private noteRef cached text must be redacted in getBoard")
        XCTAssertFalse(json.contains(secret.id.uuidString), "private note UUID must not appear in getBoard")
        XCTAssertEqual(res.result?["nodes"]?[0]?["text"]?.stringValue, "Private note")

        let uuidPrefix = String(secret.id.uuidString.prefix(8))
        let search = service.handle(AgentRequest(token: token, tool: AgentContract.Tool.search.rawValue, arguments: ["query": .string(uuidPrefix)]), transport: "test")
        XCTAssertTrue(search.ok)
        XCTAssertEqual(search.result?["results"]?.arrayValue?.count, 0, "private item UUID must not be searchable via FTS5")
    }

    func testIdempotentRetrySucceedsAtPendingProposalQuotaLimit() throws {
        service.maxPendingProposals = 2
        let (_, token) = try makeClient(.propose)
        let r1 = service.handle(AgentRequest(token: token, tool: AgentContract.Tool.proposeNote.rawValue,
                                             arguments: ["title": "One", "markdown": "a", "notebookId": .string(sharedNB.id.uuidString)],
                                             idempotencyKey: "k-1"), transport: "test")
        let r2 = service.handle(AgentRequest(token: token, tool: AgentContract.Tool.proposeNote.rawValue,
                                             arguments: ["title": "Two", "markdown": "b", "notebookId": .string(sharedNB.id.uuidString)],
                                             idempotencyKey: "k-2"), transport: "test")
        XCTAssertTrue(r1.ok); XCTAssertTrue(r2.ok)

        // At quota: a new proposal is rate-limited, but retrying k-1 succeeds idempotently!
        let blocked = service.handle(AgentRequest(token: token, tool: AgentContract.Tool.proposeNote.rawValue,
                                                  arguments: ["title": "Three", "markdown": "c", "notebookId": .string(sharedNB.id.uuidString)],
                                                  idempotencyKey: "k-3"), transport: "test")
        XCTAssertEqual(blocked.error?.code, "rate_limited")

        let retry = service.handle(AgentRequest(token: token, tool: AgentContract.Tool.proposeNote.rawValue,
                                                arguments: ["title": "One", "markdown": "a", "notebookId": .string(sharedNB.id.uuidString)],
                                                idempotencyKey: "k-1"), transport: "test")
        XCTAssertTrue(retry.ok, "idempotent retry must succeed even when client is at pending proposal quota")
        XCTAssertEqual(retry.result?["proposalId"], r1.result?["proposalId"])
    }

    func testAttachmentProposalForTrashedNoteConflictsWithoutInboxFallback() throws {
        let note = try store.createNote(in: sharedNB.id, title: "Target", blocks: [ContentBlock(.paragraph, "hi")])
        let (_, token) = try makeClient(.writeWithApproval)
        let b64 = Data("payload".utf8).base64EncodedString()
        let resp = service.handle(AgentRequest(token: token, tool: AgentContract.Tool.importAttachment.rawValue,
                                               arguments: ["filename": "f.txt", "dataBase64": .string(b64), "noteId": .string(note.id.uuidString)]), transport: "test")
        XCTAssertTrue(resp.ok)
        let propID = try XCTUnwrap(resp.result?["proposalId"]?.stringValue.flatMap(UUID.init(uuidString:)))
        let inboxBefore = store.items(in: .inbox).count
        store.trashItems([note.id])
        XCTAssertThrowsError(try store.acceptProposal(propID))
        XCTAssertEqual(store.proposal(propID)?.status, .conflict)
        XCTAssertEqual(store.items(in: .inbox).count, inboxBefore, "accepting attachment for trashed note must not silently create an Inbox note")
    }

    func testProposeEditEnforcesCumulativeSizeAndSequentialMutations() throws {
        let block = ContentBlock(.paragraph, "initial")
        let note = try store.createNote(in: sharedNB.id, title: "EditTarget", blocks: [block])
        let (_, token) = try makeClient(.writeWithApproval)

        // Duplicate delete of the same blockID must be rejected at submit time.
        let dupDelete = service.handle(AgentRequest(token: token, tool: AgentContract.Tool.proposeEdit.rawValue, arguments: [
            "noteId": .string(note.id.uuidString),
            "expectedRevision": .number(Double(note.revision)),
            "operations": [
                ["op": "delete", "blockId": .string(block.id.uuidString)],
                ["op": "delete", "blockId": .string(block.id.uuidString)],
            ],
        ]), transport: "test")
        XCTAssertEqual(dupDelete.error?.code, "invalid_argument")

        // Cumulative multi-op payload > 1 MB must be rejected with too_large.
        let chunk = String(repeating: "x", count: 600_000)
        let tooBig = service.handle(AgentRequest(token: token, tool: AgentContract.Tool.proposeEdit.rawValue, arguments: [
            "noteId": .string(note.id.uuidString),
            "expectedRevision": .number(Double(note.revision)),
            "operations": [
                ["op": "append", "markdown": .string(chunk)],
                ["op": "append", "markdown": .string(chunk)],
            ],
        ]), transport: "test")
        XCTAssertEqual(tooBig.error?.code, "too_large")
    }

    func testPausedAndRateLimitedFloodDoesNotWipeAuditLog() throws {
        var (client, token) = try makeClient(.readOnly)
        let ok = service.handle(AgentRequest(token: token, tool: AgentContract.Tool.status.rawValue), transport: "test")
        XCTAssertTrue(ok.ok)
        client.isPaused = true
        try store.updateAgentClient(client)
        for _ in 0..<150 {
            let r = service.handle(AgentRequest(token: token, tool: AgentContract.Tool.status.rawValue), transport: "test")
            XCTAssertFalse(r.ok)
        }
        let entries = store.agentActivity(clientID: client.id, limit: 200)
        XCTAssertLessThanOrEqual(entries.count, 5, "repeated paused/rate_limited rejections must be audit-throttled")
        XCTAssertTrue(entries.contains { $0.succeeded }, "prior legitimate audit entry must remain intact")
    }

    func testHTTPParserRejectsSmugglingHeadersAndReturns413OnOversizedBody() {
        let base = "POST /v1/tools/shadownotes_status HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        // Duplicate Content-Length
        if case .invalid(let status, _, _) = AgentBridge.parseHTTPResult(Data((base + "Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}").utf8), headerEnd: nil) {
            XCTAssertEqual(status, 400)
        } else { XCTFail("duplicate Content-Length must fail with 400") }

        // Duplicate Host
        if case .invalid(let status, _, _) = AgentBridge.parseHTTPResult(Data((base + "Host: evil.com\r\n\r\n").utf8), headerEnd: nil) {
            XCTAssertEqual(status, 400)
        } else { XCTFail("duplicate Host must fail with 400") }

        // Transfer-Encoding
        if case .invalid(let status, _, _) = AgentBridge.parseHTTPResult(Data((base + "Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n").utf8), headerEnd: nil) {
            XCTAssertEqual(status, 400)
        } else { XCTFail("Transfer-Encoding must fail with 400") }

        // Non-numeric Content-Length
        if case .invalid(let status, _, _) = AgentBridge.parseHTTPResult(Data((base + "Content-Length: +5\r\n\r\nhello").utf8), headerEnd: nil) {
            XCTAssertEqual(status, 400)
        } else { XCTFail("non-digit Content-Length must fail with 400") }

        // Oversized Content-Length -> 413
        if case .invalid(let status, let code, _) = AgentBridge.parseHTTPResult(Data((base + "Content-Length: 99999999\r\n\r\n").utf8), headerEnd: nil) {
            XCTAssertEqual(status, 413)
            XCTAssertEqual(code, .tooLarge)
        } else { XCTFail("oversized Content-Length must fail with 413") }

        // Oversized headers -> 413
        let hugeHeader = base + "X-Pad: " + String(repeating: "a", count: AgentBridge.maxHTTPHeaderBytes + 64) + "\r\n\r\n"
        if case .invalid(let status, _, _) = AgentBridge.parseHTTPResult(Data(hugeHeader.utf8), headerEnd: nil) {
            XCTAssertEqual(status, 413)
        } else { XCTFail("oversized headers must fail with 413") }
    }

    func testUnixSocketReadLineEnforcesStrictMaxBytesAndLineTimeout() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }

        // Oversized single line received in one read() must return .tooLong.
        let big = Data(repeating: 0x61, count: 500) + Data([0x0A])
        XCTAssertTrue(UnixSocket.writeAll(fds[1], big))
        var carry = Data()
        switch UnixSocket.readLine(fds[0], carry: &carry, maxBytes: 100) {
        case .tooLong: break
        default: XCTFail("500-byte line with maxBytes=100 must return .tooLong")
        }

        // Partial line without newline must time out within lineTimeoutSeconds.
        XCTAssertTrue(UnixSocket.writeAll(fds[1], Data("partial".utf8)))
        var carry2 = Data()
        let start = ProcessInfo.processInfo.systemUptime
        switch UnixSocket.readLine(fds[0], carry: &carry2, maxBytes: 100, lineTimeoutSeconds: 0.25) {
        case .timeout: break
        default: XCTFail("incomplete stalled line must time out")
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1.5)
    }

    func testBridgeRapidStartStopStress() throws {
        let bridge = AgentBridge(store: store, appVersion: "test")
        let (_, token) = try makeClient(.readOnly)
        for _ in 0..<12 {
            try bridge.start()
            let r = try SocketClient.send(AgentRequest(token: token, tool: AgentContract.Tool.status.rawValue), socketPath: bridge.socketPath, timeout: 5)
            XCTAssertTrue(r.ok)
            bridge.stop()
        }
        XCTAssertFalse(bridge.isRunning)
    }

    func testTokenFileRejectsSymlinkToWorldReadableFile() throws {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw XCTSkip("shadownotes-agent debug binary not built")
        }
        let target = root.appendingPathComponent("world.tok")
        try Data("sn1_dummy_token_value\n".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        let link = root.appendingPathComponent("link.tok")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let p = Process()
        p.executableURL = helper
        p.arguments = ["--token-file", link.path, "--socket", root.appendingPathComponent("none.sock").path, "status"]
        p.standardOutput = Pipe(); p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 4, "symlink token file must be rejected with auth error (exit 4)")
    }

    func testAgentSetupRefusesWorldWritableBinaryAndBoundsChattyOutput() throws {
        let dir = root.appendingPathComponent("bins", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // World-writable binary must never be executed.
        let unsafe = dir.appendingPathComponent("unsafe-bin")
        let marker = dir.appendingPathComponent("ran.marker")
        try Data("#!/bin/sh\ntouch '\(marker.path)'\necho 1.2.3\n".utf8).write(to: unsafe)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: unsafe.path)
        XCTAssertEqual(AgentSetup.executableVersion(unsafe), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "world-writable executable must not be run")

        // Chatty binary emitting >128 KB must not deadlock pipe buffer.
        let chatty = dir.appendingPathComponent("chatty-bin")
        try Data("#!/bin/sh\necho 'tool 2.3.4'\ndd if=/dev/zero bs=1024 count=200 2>/dev/null | tr '\\0' 'A'\n".utf8).write(to: chatty)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: chatty.path)
        XCTAssertEqual(AgentSetup.executableVersion(chatty), "2.3.4")
    }
}
