// Run via Scripts/recovery.sh in a fresh disposable workspace only.
import Foundation
import ShadowNotesCore
@testable import ShadowNotesStorage
import Darwin

let args = CommandLine.arguments
precondition(args.count >= 3)
let url = URL(fileURLWithPath: args[2], isDirectory: true)
let fixture = ProcessInfo.processInfo.environment["SHADOWNOTES_TEST_RUN"] ?? ""
precondition(!fixture.isEmpty && url.standardizedFileURL.path.hasPrefix(fixture + "/"))
precondition(WorkspacePaths.default().root.standardizedFileURL.path == url.standardizedFileURL.path)
print("Isolated", args[1], url.path)
fflush(stdout)

func interrupt(_ checkpoint: String) -> Never {
    print("Interrupting at", checkpoint)
    fflush(stdout)
    kill(getpid(), SIGKILL)
    fatalError("Failed to interrupt disposable process")
}

if args[1] == "upgrade" {
    let connection = try Database(path: WorkspacePaths.default().database.path)
    let original = try connection.scalarInt("PRAGMA user_version")
    precondition(original == 1)
    // Pin the instant before COMMIT without adding production test branches.
    try connection.transaction {
        try Schema.migrate(connection)
        let version = try connection.scalarInt("PRAGMA user_version")
        precondition(version == 4)
        interrupt("schema applied, transaction uncommitted")
    }
}
let db = try Store(paths: .default())
defer { db.close() }
switch args[1] {
case "reopen":
    precondition(db.integrityProblem() == nil)
    precondition(db.search(SearchQuery(text: "terminus")).count == 1)
    precondition(db.indexedItemCount == 6)
case "before":
    let original = try db.createNote(in: nil, title: "Acknowledged")
    try db.db.transaction {
        try db.checkpointDraft(UUID(), noteID: original.id, title: "Not acknowledged", blocks: [])
        interrupt("before draft checkpoint commit")
    }
case "after":
    let original = try db.createNote(in: nil, title: "Base")
    let saved = try db.commitDraft(UUID(), noteID: original.id, title: "Acknowledged",
                                   blocks: [ContentBlock(.paragraph, "Saved after checkpoint")],
                                   expectedRevision: original.revision, source: "fixture")
    precondition(saved.revision == 2)
    interrupt("after save acknowledgement")
case "check-before", "check-after":
    let recovered = try db.recoverInterruptedDrafts()
    let notes = db.items(in: .allNotes)
    precondition(notes.count == 1 && notes[0].title == "Acknowledged")
    let body = try db.note(notes[0].id).blocks.map(\.plainText).joined()
    precondition(body == (args[1] == "check-after" ? "Saved after checkpoint" : ""))
    precondition(recovered.failed == 0 && recovered.recovered.isEmpty && db.integrityProblem() == nil)
    print("Acknowledged text preserved exactly once")
case "board":
    let card = BoardNode(x: -15, y: 42, text: "West")
    let board = try db.createBoard(in: nil, title: "Fieldwork", document: BoardDocument(nodes: [card]))
    var east = card
    east.text = "East"
    try db.applyBoardChange(BoardChange(upsertNodes: [east]), to: board.id)
    interrupt("after board commit before index flush")
case "check-board":
    precondition(db.search(SearchQuery(text: "East")).count == 1)
    precondition(db.search(SearchQuery(text: "West")).isEmpty)
    precondition(db.items(in: .boards).count == 1 && db.integrityProblem() == nil)
    print("Board recovered with a current search result")
case "checkpoint":
    let note = try db.createNote(in: nil, title: "Committed base")
    try db.checkpointDraft(UUID(), noteID: note.id, title: "Interrupted", blocks: [ContentBlock(.paragraph, "Unfinished sentence")])
    interrupt("after draft checkpoint commit")
case "recover":
    let result = try db.recoverInterruptedDrafts()
    precondition(result.failed == 0 && result.recovered.count == 1)
    let note = try db.note(result.recovered[0])
    precondition(note.blocks.first?.plainText == "Unfinished sentence")
    let repeatCheck = try db.recoverInterruptedDrafts()
    precondition(repeatCheck.recovered.isEmpty && db.items(in: .inbox).count == 1 && db.integrityProblem() == nil)
    print("Recovered exactly one draft. Original and database intact.")
case "short-write":
    // Restrict this disposable child process only. A partial write must leave
    // neither a staged object nor a visible attachment, and retry must work.
    let id = try db.createNote(in: nil, title: "Keep me").id
    let bytes = Data(repeating: 0x33, count: 1 << 20)
    func interruptPaste() throws {
        var original = rlimit()
        precondition(getrlimit(RLIMIT_FSIZE, &original) == 0)
        var reduced = original
        reduced.rlim_cur = 65536
        let previous = signal(SIGXFSZ, SIG_IGN)
        precondition(setrlimit(RLIMIT_FSIZE, &reduced) == 0)
        defer {
            precondition(setrlimit(RLIMIT_FSIZE, &original) == 0)
            signal(SIGXFSZ, previous)
        }
        _ = try db.importData(bytes, filename: "partial.bin")
    }
    do { try interruptPaste(); fatalError("Oversize paste succeeded") }
    catch { print("Interrupted paste", (error as NSError).domain, (error as NSError).code) }
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: db.paths.staging.path)
    let original = try db.note(id)
    precondition(leftovers.isEmpty && db.storageUsage().attachmentCount == 0 && original.item.title == "Keep me")
    let retried = try db.importData(bytes, filename: "partial.bin")
    let stored = try Data(contentsOf: db.resolve(retried).url!)
    precondition(stored == bytes && db.storageUsage().attachmentCount == 1 && db.integrityProblem() == nil)
    print("Partial paste removed, 1 MiB retry verified")
case "small":
    let id = try db.createNote(in: nil, title: "Keep me").id
    do { _ = try db.importFile(at: URL(fileURLWithPath:args[3])); fatalError("Oversize copy succeeded") }
    catch let failure as StorageError {
        print("Small volume:", failure.code)
        precondition(["disk_full","copy_failed","write_failed"].contains(failure.code))
    }
    let old = try db.note(id)
    precondition(old.item.title == "Keep me" && db.integrityProblem() == nil)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath:db.paths.staging.path)
    precondition(leftovers.isEmpty)
case "repeat":
    let note = try db.createNote(in:nil,title:"Cycle")
    let session = UUID()
    var version = note.revision
    let cycles = Int(args[3])!
    for i in 1...cycles {
        try autoreleasepool {
            let body = [ContentBlock(.paragraph, "Orchard cycle \(i)")]
            let saved = try db.commitDraft(session,noteID:note.id,title:"Cycle",blocks:body,expectedRevision:version,source:"fixture")
            version = saved.revision
            let read = try db.note(note.id)
            precondition(read.blocks == body && db.search(SearchQuery(text:"Orchard")).first?.item.id == note.id)
        }
        if i % 500 == 0 {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            print(i, "peak RSS bytes",usage.ru_maxrss)
            fflush(stdout)
        }
    }
    precondition(db.integrityProblem() == nil)
default: fatalError("Unknown probe")
}
