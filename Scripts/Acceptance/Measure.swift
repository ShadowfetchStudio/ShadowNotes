// Standalone Release probe. Compile against SwiftPM's Release objects from the tree under test.
// Excludes OS event delivery. Each input sample includes NSTextView editing, layout and display.
import AppKit
import Foundation
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesUI

@main @MainActor
struct Measure {
    static func elapsed(_ work: () throws -> Void) rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try work()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    }

    static func summary(_ input: [Double]) -> [String: Any] {
        let sorted = input.sorted()
        return ["n": sorted.count, "p50": sorted[(sorted.count - 1) / 2],
                "p95": sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1], "max": sorted.last!, "raw": input]
    }

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 3, let root = ProcessInfo.processInfo.environment["SHADOWNOTES_WORKSPACE"],
              root.hasPrefix("/"), !FileManager.default.fileExists(atPath: root + "/ShadowNotes.sqlite"),
              WorkspacePaths.default().root.standardizedFileURL.path == root else {
            throw StorageError("fixture", "Supply a fresh SHADOWNOTES_WORKSPACE, JSON destination and seed or measure.")
        }
        let store = try Store(paths: .default())
        let book = try store.createNotebook(name: "Reference library")
        let seedTime = try elapsed {
            for i in 1..<10_000 {
                try autoreleasepool {
                    _ = try store.createNote(in: book.id, title: "Entry \(i)",
                        blocks: [ContentBlock(.paragraph, "Orchard field record group\(i % 100) entry\(i). A walk along the river.")])
                }
            }
        }
        let paragraphs = (0..<500).map { i in
            ContentBlock(.paragraph, String(("Field \(i) " + String(repeating: "orchard meadow ", count: 14)).prefix(i == 499 ? 200 : 199)))
        }
        let long = try store.createNote(in: book.id, title: "Field journal", blocks: paragraphs)
        let length = paragraphs.map(\.plainText).joined(separator: "\n").count
        precondition(length == 100_000 && store.indexedItemCount == 10_000)
        store.markOpened(long.id)
        let destination = URL(fileURLWithPath: args[1])
        var report: [String: Any] = ["rows": 10_000, "characters": length, "longID": long.id.uuidString,
                                     "seedMs": seedTime, "mode": args[2]]
        if args[2] == "measure" {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let services = AppServices(store: store)
            let editor = NoteEditorModel(noteID: long.id, services: services)
            let window = NSWindow(contentRect: NSRect(x: 80, y: 100, width: 900, height: 650),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.title = "ShadowNotes · synthetic input measurement"
            window.isReleasedWhenClosed = false
            let scroll = NSScrollView(frame: window.contentView!.bounds)
            let view = editor.textView
            view.frame = NSRect(origin: .zero, size: scroll.contentSize)
            scroll.documentView = view
            window.contentView = scroll
            window.orderFront(nil)
            precondition(window.makeFirstResponder(view))
            view.setSelectedRange(NSRange(location: 100, length: 0))
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            var inputs = [Double](), queries = [Double]()
            let initialLength = view.string.utf16.count
            for _ in 0..<100 {
                autoreleasepool {
                    inputs.append(elapsed {
                        view.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
                        view.layoutManager?.ensureLayout(forCharacterRange: view.selectedRange())
                        window.displayIfNeeded()
                    })
                    RunLoop.current.run(until: Date().addingTimeInterval(0.017))
                }
            }
            editor.flush()
            precondition(view.string.utf16.count == initialLength + 100 && editor.saveState == .saved)
            precondition(tryLength(store, long.id) == length + 100)
            window.orderOut(nil)
            report["inputMs"] = summary(inputs)
            for i in 0..<105 {
                let query = SearchQuery(text: i % 5 == 0 ? "orchard" : "group\(10 + i % 90)", limit: 100)
                var count = 0
                let ms = autoreleasepool { elapsed { count = store.search(query).count } }
                precondition(count == 100)
                if i >= 5 { queries.append(ms) }
            }
            report["searchMs"] = summary(queries)
            print("input p95", summary(inputs)["p95"]!, "search p95", summary(queries)["p95"]!)
            guard inputs.sorted()[94] < 50, queries.sorted()[94] < 250 else {
                report["missedTarget"] = true
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: destination, options: .withoutOverwriting)
                store.close()
                FileHandle.standardError.write(Data("Latency target missed. See the recorded samples.\n".utf8))
                exit(1)
            }
        } else { precondition(args[2] == "seed") }
        precondition(store.integrityProblem() == nil)
        store.close()
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: destination, options: .withoutOverwriting)
    }

    static func tryLength(_ store: Store, _ id: UUID) -> Int? {
        try? store.note(id).blocks.map(\.plainText).joined(separator: "\n").count
    }
}
