// Run via transitions.py. Timings include model and database work, excluding display.
import AppKit
import Foundation
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesUI

@main @MainActor
struct Transitions {
    static func main() throws {
        let env = ProcessInfo.processInfo.environment
        let paths = WorkspacePaths.default()
        let args = CommandLine.arguments
        let marker = paths.root.appendingPathComponent(".synthetic-transition-run")
        guard args.count == 2, let run = env["SN_TRANSITION_RUN"], UUID(uuidString: run) != nil,
              env["SHADOWNOTES_WORKSPACE"] == paths.root.path,
              env["SHADOWNOTES_DISABLE_PET"] == "1", env["SHADOWNOTES_TOKEN"] == nil,
              let home = env["HOME"], home == env["CFFIXED_USER_HOME"],
              paths.root.deletingLastPathComponent().appendingPathComponent("home").path == home,
              paths.root.lastPathComponent == "library" else { exit(2) }
        if args[1] == "seed" {
            guard try FileManager.default.contentsOfDirectory(atPath: paths.root.path).isEmpty else { exit(3) }
        } else {
            guard try String(contentsOf: marker, encoding: .utf8) == run else { exit(4) }
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard app.activationPolicy() == .prohibited else { exit(9) }
        let store = try Store(paths: paths)
        defer { store.close() }
        let output = args[1]
        if output == "seed" {
            precondition(store.items(in: .allNotes).isEmpty)
            let a = try store.createNotebook(name: "Coast")
            let b = try store.createNotebook(name: "Garden")
            for i in 0..<10_000 {
                try autoreleasepool {
                    _ = try store.createNote(in: i < 5_000 ? a.id : b.id, title: "Journal \(i)",
                        blocks: [ContentBlock(.paragraph, "Walk group\(i % 100) by the river.")])
                }
            }
            _ = try store.createBoard(in: nil, title: "Map", document: BoardTemplate.mindMap.document())
            precondition(store.indexedItemCount == 10_001)
            try Data(run.utf8).write(to: marker, options: .withoutOverwriting)
            return
        }
        var samples = [String: [Double]]()
        func measure(_ name: String, _ job: () -> Void) {
            let start = DispatchTime.now().uptimeNanoseconds
            job()
            samples[name, default: []].append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        let services = AppServices(store: store)
        let model = AppModel(services: services)
        precondition(model.items.count == 10_000)
        let book = model.notebooks.first { $0.name == "Coast" }!
        let id = model.items.last!.id
        for i in 0..<20 {
            measure("notebook") { model.sidebar = .scope(.notebook(book.id)) }
            precondition(model.items.count == 5_000 && model.items.allSatisfy { $0.notebookID == book.id })
            measure("boards") { model.sidebar = .scope(.boards) }
            precondition(model.items.count == 1 && model.openKind == .board)
            measure("allNotes") { model.sidebar = .scope(.allNotes) }
            precondition(model.items.count == 10_000 && model.openKind == .note)
            measure("openNote") { model.open(id) }
            precondition(model.openID == id)
            measure("search") {
                model.searchText = "group\(10 + i)"
                let end = Date().addingTimeInterval(5)
                while model.hits == nil, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.001)) }
            }
            precondition(model.hits?.count == 100)
            measure("clearSearch") { model.searchText = "" }
            precondition(model.hits == nil && model.items.count == 10_000 && model.openID == id)
        }
        for i in 1...10 {
            measure("newNote") { model.newNote() }
            precondition(model.items.count == 10_000 + i && model.openID != nil && model.openKind == .note)
        }
        precondition(!app.windows.contains { $0.isVisible } && store.integrityProblem() == nil)
        try JSONEncoder().encode(samples).write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
    }
}
