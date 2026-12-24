// Run via Scripts/recovery.sh in a fresh disposable workspace only.
import Foundation
import ShadowNotesCore
import ShadowNotesStorage
import Darwin

let args = CommandLine.arguments
let url = URL(fileURLWithPath: args[2], isDirectory: true)
let db = try Store(root: url)
defer { db.close() }
switch args[1] {
case "checkpoint":
    let note = try db.createNote(in: nil, title: "Committed base")
    try db.checkpointDraft(UUID(), noteID: note.id, title: "Interrupted", blocks: [ContentBlock(.paragraph, "Unfinished sentence")])
    kill(getpid(), SIGKILL)
case "recover":
    let result = try db.recoverInterruptedDrafts()
    precondition(result.failed == 0 && result.recovered.count == 1)
    let note = try db.note(result.recovered[0])
    precondition(note.blocks.first?.plainText == "Unfinished sentence")
    let repeatCheck = try db.recoverInterruptedDrafts()
    precondition(repeatCheck.recovered.isEmpty && db.items(in: .inbox).count == 1 && db.integrityProblem() == nil)
    print("Recovered exactly one draft. Original and database intact.")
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
