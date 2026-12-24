import Foundation
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesAgentService

// shadownotes-devhost — runs the agent bridge against a workspace folder without the GUI.
// For development, cross-process tests and verifying real agent clients. Not shipped inside the app.
//
//   shadownotes-devhost <workspace-dir> [--seed] [--permission readOnly|propose|writeWithApproval] [--http <port>] [--new-client <name>]
//
// Prints one JSON line describing the socket (and, when a client was created, its token), then serves until killed.

var arguments = Array(CommandLine.arguments.dropFirst())
guard let workspace = arguments.first, !workspace.hasPrefix("--") else {
    FileHandle.standardError.write(Data("usage: shadownotes-devhost <workspace-dir> [--seed] [--permission <p>] [--http <port>] [--new-client <name>]\n".utf8))
    exit(2)
}
arguments.removeFirst()

var seed = false
var permission = AgentPermission.writeWithApproval
var httpPort: UInt16?
var newClient: String?
var index = 0
while index < arguments.count {
    switch arguments[index] {
    case "--seed": seed = true
    case "--permission": index += 1; permission = AgentPermission(rawValue: arguments[index]) ?? .readOnly
    case "--http": index += 1; httpPort = UInt16(arguments[index])
    case "--new-client": index += 1; newClient = arguments[index]
    default: break
    }
    index += 1
}

do {
    let store = try Store(root: URL(fileURLWithPath: workspace, isDirectory: true))
    var info: [String: Any] = [:]
    if seed {
        // Clearly synthetic fixture data.
        let shared = try store.createNotebook(name: "Shared Research (fixture)")
        let privateNotebook = try store.createNotebook(name: "Private (fixture)")
        let note = try store.createNote(in: shared.id, title: "Fixture: Tide pools", blocks: [
            ContentBlock(.heading2, "Observations"),
            ContentBlock(.paragraph, "Synthetic test note. Anemones close when the tide goes out."),
            ContentBlock(.task, "Photograph the limpets"),
        ])
        let secret = try store.createNote(in: privateNotebook.id, title: "Fixture: Private anemone diary", blocks: [ContentBlock(.paragraph, "Synthetic private note that is never shared.")])
        let board = try store.createBoard(in: shared.id, title: "Fixture: Field trip board", document: BoardDocument(nodes: [BoardNode(x: 0, y: 0, text: "Field trip")]))
        info["sharedNotebookId"] = shared.id.uuidString
        info["privateNotebookId"] = privateNotebook.id.uuidString
        info["noteId"] = note.id.uuidString
        info["privateNoteId"] = secret.id.uuidString
        info["boardId"] = board.id.uuidString
        newClient = newClient ?? "Devhost Client"
        let created = try store.createAgentClient(AgentClient(name: newClient!, preset: .test, permission: permission, notebookIDs: [shared.id]))
        info["token"] = created.token
        info["clientId"] = created.client.id.uuidString
    } else if let name = newClient {
        let created = try store.createAgentClient(AgentClient(name: name, preset: .test, permission: permission, includesInbox: true, notebookIDs: store.notebooks().map(\.id)))
        info["token"] = created.token
        info["clientId"] = created.client.id.uuidString
    }
    let bridge = AgentBridge(store: store, appVersion: "devhost")
    try bridge.start()
    info["socket"] = bridge.socketPath
    if let httpPort {
        try bridge.startHTTP(port: httpPort)
        info["httpPort"] = Int(bridge.httpPort ?? 0)
    }
    let line = try JSONSerialization.data(withJSONObject: info, options: [.sortedKeys])
    FileHandle.standardOutput.write(line + Data("\n".utf8))

    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { bridge.stop(); bridge.stopHTTP(); store.close(); exit(0) }
        source.resume()
        withExtendedLifetime(source) { _ = Unmanaged.passRetained(source) }
    }
    dispatchMain()
} catch {
    FileHandle.standardError.write(Data("shadownotes-devhost: \(error.localizedDescription)\n".utf8))
    exit(1)
}
