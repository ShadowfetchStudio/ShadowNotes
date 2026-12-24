import XCTest
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesAgentService
import ShadowNotesAgentProtocol

final class GrantBoundaryTests: AgentTestCase {
    func testIndividualGrantsHideContainerAndPrivateReferences() throws {
        let privateURL = ItemLink.url(for: secretNote.id)
        let allowedURL = ItemLink.url(for: sharedNote.id)
        try store.saveNote(sharedNote.id, blocks: [
            ContentBlock(runs: [InlineRun("Private", link: privateURL), InlineRun("Visible", link: allowedURL)]),
            ContentBlock(kind: .link, url: privateURL, linkTitle: "Private")
        ])
        let board = try store.createBoard(in: shared.id, title: "My board", document: BoardDocument(nodes: [
            BoardNode(kind: .link, x: 0, y: 0, text: "Private", url: privateURL)
        ]))
        let token = try store.createAgentClient(AgentClient(name: "Item reader", preset: .test, itemIDs: [sharedNote.id, board.id])).token
        let note = ok(token, .getNote, ["id": .string(sharedNote.id.uuidString)])
        XCTAssertTrue(note.jsonString.contains(sharedNote.id.uuidString))
        XCTAssertTrue(note["markdown"]?.stringValue?.contains(sharedNote.id.uuidString) == true)
        let doc = ok(token, .getBoard, ["id": .string(board.id.uuidString)])
        for result in [note, doc, ok(token, .listBoards), ok(token, .search, ["query": ""])] {
            XCTAssertFalse(result.jsonString.contains(shared.id.uuidString))
            XCTAssertFalse(result.jsonString.contains(secretNote.id.uuidString))
        }
    }

    func testBinaryRequiresSeparateGrantAndNeverOpensLinkedFiles() throws {
        let source = root.appendingPathComponent("field.txt")
        try Data("original".utf8).write(to: source)
        let linked = try store.importFile(at: source, mode: .link)
        let copy = try store.importFile(at: source, mode: .copy)
        try store.saveNote(sharedNote.id, blocks: [ContentBlock(kind: .file, attachmentID: linked.id),
                                                 ContentBlock(kind: .file, attachmentID: copy.id)])
        let (client, token) = try makeClient(.writeWithApproval)
        let raw: JSONValue = ["attachmentId": .string(copy.id.uuidString), "binary": true]
        XCTAssertEqual(code(token, .readAttachment, raw), "forbidden")
        var updated = client
        updated.allowsBinary = true
        try store.updateAgentClient(updated)
        XCTAssertEqual(ok(token, .status)["binaryReads"]?.boolValue, true)
        XCTAssertEqual(ok(token, .readAttachment, raw)["dataBase64"]?.stringValue, Data("original".utf8).base64EncodedString())
        try Data("replacement".utf8).write(to: source)
        XCTAssertEqual(code(token, .readAttachment, ["attachmentId": .string(linked.id.uuidString), "binary": true]), "forbidden")
        XCTAssertFalse(ok(token, .readAttachment, ["attachmentId": .string(linked.id.uuidString)]).jsonString.contains("replacement"))
        updated.allowsBinary = false
        try store.updateAgentClient(updated)
        XCTAssertEqual(code(token, .readAttachment, raw), "forbidden")
    }

    func testInvalidStatusCannotClaimSuccessfulHandshake() throws {
        let grant = try makeClient()
        XCTAssertEqual(code(grant.token, .status, ["malformed"]), "invalid_argument")
        XCTAssertNil(store.agentClient(grant.client.id)?.lastHandshakeAt)
        _ = ok(grant.token, .status)
        XCTAssertNotNil(store.agentClient(grant.client.id)?.lastHandshakeAt)
    }

    func testHandshakeDoesNotStoreSetupTokenInClientInfo() throws {
        let grant = try makeClient()
        let status = AgentRequest(token: grant.token, tool: AgentContract.Tool.status.rawValue,
                                  client: AgentClientInfo(name: grant.token))
        XCTAssertTrue(service.handle(status, transport: "test").ok)
        XCTAssertNil(store.agentClient(grant.client.id)?.lastClientInfo)
    }

    func testUnrecognizedToolNeverPersistsCallerSuppliedSecrets() throws {
        let token = try makeClient().token
        _ = service.handle(AgentRequest(token: token, tool: token), transport: "test")
        _ = service.handle(AgentRequest(token: "", tool: token), transport: "test")
        XCTAssertEqual(store.agentActivity().count, 2)
        XCTAssertTrue(store.agentActivity().allSatisfy { !$0.tool.contains(token) })
    }
}

extension GrantBoundaryTests {
    func testDisablingHTTPClosesPendingLocalConnections() throws {
        let bridge = AgentBridge(store: store, appVersion: "test")
        try bridge.startHTTP(port: 0)
        defer { bridge.stopHTTP() }
        let port = try XCTUnwrap(bridge.httpPort)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return XCTFail("Could not create a local test connection") }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(result, 0)
        var wait = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        let header = Data("GET /v1/status HTTP/1.1\r\n".utf8)
        XCTAssertEqual(header.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }, header.count)
        Thread.sleep(forTimeInterval: 0.1)
        bridge.stopHTTP()
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, 0)
        XCTAssertTrue(count == 0 || (count < 0 && errno == ECONNRESET))
    }
}
