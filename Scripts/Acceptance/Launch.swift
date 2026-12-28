// QA-only entry point linked to the same optimized SwiftPM library objects
// as the latency probe. No benchmark code is part of the shipped executable.
import AppKit
import Darwin
import Foundation
import ShadowNotesStorage
import ShadowNotesUI

@main @MainActor
struct LaunchProbe {
    static let entered = DispatchTime.now().uptimeNanoseconds
    static var firstWindow: Double?
    static var firstEditor: Double?
    static var firstCaret: Double?
    static var firstActive: Double?
    static var firstResponder = ""
    static var workspace = ""
    static var began: UInt64 = 0
    static var initialLength = 0
    static var lostFocus = false
    static var statSamples = [[String: Any]]()
    static var startIdle: (time: Double, cpu: Double)?

    static var elapsed: Double {
        Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000
    }

    static func findEditor(in view: NSView) -> NoteTextView? {
        if let editor = view as? NoteTextView, editor.isEditable, !editor.isHiddenOrHasHiddenAncestor,
           editor.visibleRect.width > 0 && editor.visibleRect.height > 0 { return editor }
        for child in view.subviews {
            if let editor = findEditor(in: child) { return editor }
        }
        return nil
    }

    static func resources() -> (Double, Int64, UInt64, UInt64) {
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        var vm = task_vm_info_data_t()
        let count = MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.size
        var n = mach_msg_type_number_t(count)
        let code = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: count) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n)
            }
        }
        precondition(code == KERN_SUCCESS)
        return (seconds(usage.ru_utime) + seconds(usage.ru_stime), Int64(usage.ru_maxrss),
                UInt64(vm.resident_size), UInt64(vm.phys_footprint))
    }

    static func sample(_ label: String) {
        let (cpu, peak, rss, footprint) = resources()
        statSamples.append(["label": label, "elapsedMs": elapsed, "cpuSeconds": cpu, "peakRssBytes": peak,
                            "rssBytes": rss, "footprintBytes": footprint, "active": NSApp.isActive])
    }

    static func inspect() {
        let t = elapsed
        if NSApp.isActive, firstActive == nil { firstActive = t }
        if let window = NSApp.windows.first(where: { $0.isVisible && $0.level == .normal && $0.frame.width > 600 }),
           let content = window.contentView {
            if firstWindow == nil { firstWindow = elapsed; sample("window") }
            if let editor = findEditor(in: content) {
                if firstEditor == nil {
                    firstEditor = elapsed
                    firstResponder = String(describing: type(of: window.firstResponder as AnyObject))
                    initialLength = editor.string.utf16.count
                    sample("editor")
                }
                if NSApp.isActive && window.isKeyWindow && window.firstResponder === editor,
                   editor.selectedRange().length == 0, editor.selectedRange().location != NSNotFound {
                    firstCaret = elapsed
                    sample("caret")
                }
            }
        }
        if firstCaret != nil || (firstEditor.map { elapsed - $0 >= 5_000 } ?? false) || t > 30_000 {
            // Delay until normal startup checks (including delayed garbage collection)
            // are complete, then measure a ten-second idle interval without polling.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(max(0, 25_000 - Int(elapsed)))) {
                sample("settling")
                startIdle = (elapsed, resources().0)
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(10)) { finish() }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8)) { inspect() }
        }
    }

    static func finish() {
        sample("settled")
        let (cpu, peak, rss, footprint) = resources()
        let idle = startIdle!
        let output: [String: Any] = [
            "processEntryMs": Double(entered - began) / 1_000_000, "windowMs": firstWindow as Any,
            "activeMs": firstActive as Any, "editorMs": firstEditor as Any, "caretMs": firstCaret as Any,
            "initialResponder": firstResponder, "editorUTF16Units": initialLength, "lostFocus": lostFocus,
            "idlePercentOfOneCore": 100 * (cpu - idle.cpu) / ((elapsed - idle.time) / 1_000),
            "idleIntervalMs": elapsed - idle.time, "peakRssBytes": peak, "settledRssBytes": rss,
            "settledFootprintBytes": footprint, "samples": statSamples,
            "resolvedWorkspace": WorkspacePaths.default().root.standardizedFileURL.path,
            "bundle": Bundle.main.bundleIdentifier as Any
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: workspace).appendingPathComponent("launch-result.json"), options: .withoutOverwriting)
        } catch { fatalError("Fixture output failure \(error)") }
        NSApp.terminate(nil)
    }

    static func main() {
        _ = entered
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SHADOWNOTES_WORKSPACE"], let start = env["SN_BENCH_START"].flatMap(UInt64.init),
              start <= entered, entered - start < 60_000_000_000,
              Bundle.main.bundleIdentifier?.hasPrefix("studio.shadowfetch.ShadowNotes.QAMeasure") == true,
              FileManager.default.fileExists(atPath: path + "/launch-fixture"),
              WorkspacePaths.default().root.standardizedFileURL.path == path,
              env["SHADOWNOTES_DISABLE_PET"] == "1", env["SHADOWNOTES_TOKEN"]?.isEmpty != false,
              env["SHADOWNOTES_SOCKET"] == path + "/agent.sock",
              URL(fileURLWithPath: path).lastPathComponent == "library",
              env["CFFIXED_USER_HOME"] == env["HOME"],
              env["HOME"] == URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("profile").path else {
            fatalError("Use the synthetic launch harness")
        }
        workspace = path
        began = start
        _ = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                   object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { if firstActive != nil { lostFocus = true } }
        }
        DispatchQueue.main.async { inspect() }
        ShadowNotesApp.main()
    }
}
