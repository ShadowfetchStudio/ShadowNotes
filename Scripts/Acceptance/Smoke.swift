// Launch only the freshly extracted, locally signed product. Never select a user app by name.
import AppKit
import Foundation

@main @MainActor
struct Smoke {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ reason: String) { description = reason }
    }

    static func isCurrent(_ app: NSRunningApplication, _ bundle: URL) -> Bool {
        app.bundleIdentifier == "studio.shadowfetch.ShadowNotes" &&
        app.bundleURL?.resolvingSymlinksInPath().path == bundle.path &&
        app.executableURL?.resolvingSymlinksInPath().path == bundle.appendingPathComponent("Contents/MacOS/ShadowNotes").path
    }

    static func hasWindow(_ app: NSRunningApplication) -> (Int, [String: Any])? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        for window in windows as? [[String: Any]] ?? [] {
            guard window["kCGWindowOwnerPID"] as? Int32 == app.processIdentifier,
                  window["kCGWindowLayer"] as? Int == 0,
                  let bounds = window["kCGWindowBounds"] as? [String: Any],
                  let width = bounds["Width"] as? CGFloat, width >= 700,
                  let height = bounds["Height"] as? CGFloat, height >= 420,
                  let id = window["kCGWindowNumber"] as? Int else { continue }
            return (id, bounds)
        }
        return nil
    }

    static func capture(_ window: Int, output: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", String(window), output.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0, let rep = NSBitmapImageRep(data: try Data(contentsOf: output)),
              rep.pixelsWide >= 700 else { throw Failure("No verifiable window capture") }
    }

    static func checkFiles(_ app: NSRunningApplication, workspace: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        let pipe = Pipe()
        p.standardOutput = pipe
        p.arguments = ["-n", "-P", "-a", "-p", String(app.processIdentifier), "-F", "n"]
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let open = String(decoding: data, as: UTF8.self).split(separator: "\n")
        let files = Set(open.filter { $0.hasSuffix("/ShadowNotes.sqlite") }.map { String($0.dropFirst()) })
        guard p.terminationStatus == 0, files == [workspace.appendingPathComponent("ShadowNotes.sqlite").path],
              FileManager.default.fileExists(atPath: workspace.appendingPathComponent("Caches/Thumbnails").path),
              !FileManager.default.fileExists(atPath: workspace.appendingPathComponent("agent.sock").path)
        else { throw Failure("Expected the isolated database, its own cache and no agent socket") }
    }

    static func main() async {
        do { try await run() }
        catch {
            print("Smoke test failed", error)
            exit(1)
        }
    }

    static func run() async throws {
        guard CommandLine.arguments.count == 4 else { throw Failure("Provide extracted app, fresh profile and evidence directory") }
        let paths = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
        let bundle = paths[0], root = paths[1], out = paths[2]
        let fm = FileManager.default
        guard bundle.lastPathComponent == "ShadowNotes.app",
              bundle.deletingLastPathComponent().lastPathComponent == "Extracted",
              root.lastPathComponent.hasPrefix("smoke."),
              try fm.contentsOfDirectory(atPath: root.path).isEmpty,
              try fm.contentsOfDirectory(atPath: out.path).isEmpty,
              NSRunningApplication.runningApplications(withBundleIdentifier: "studio.shadowfetch.ShadowNotes").isEmpty
        else { throw Failure("Requires a fresh extraction, empty profile, empty evidence and no running production instance") }
        let home = root.appendingPathComponent("home")
        let tmp = root.appendingPathComponent("tmp")
        let workspace = root.appendingPathComponent("library")
        for url in [home.appendingPathComponent("Library/Caches"), tmp, workspace] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = true
        config.addsToRecentItems = false
        config.environment = [
            "HOME": home.path, "CFFIXED_USER_HOME": home.path, "TMPDIR": tmp.path + "/",
            "SHADOWNOTES_WORKSPACE": workspace.path, "SHADOWNOTES_DISABLE_PET": "1", "SHADOWNOTES_TOKEN": "",
            "SHADOWNOTES_SOCKET": workspace.appendingPathComponent("agent.sock").path
        ]
        config.arguments = ["-agentsEnabled", "NO", "-agentHTTPEnabled", "NO", "-showMenuBarIcon", "NO",
                            "-captureShortcutEnabled", "NO", "-petEnabled", "NO", "-ApplePersistenceIgnoreState", "YES",
                            "-recognizeTextInImages", "NO", "-appearance", "light"]
        for lap in 1...2 {
            let app = try await NSWorkspace.shared.openApplication(at: bundle, configuration: config)
            guard isCurrent(app, bundle) else { throw Failure("Refused an unexpected application instance") }
            defer { if !app.isTerminated && isCurrent(app, bundle) { app.terminate() } }
            let limit = ContinuousClock.now + .seconds(40)
            while !app.isTerminated && (!app.isFinishedLaunching || !app.isActive || hasWindow(app) == nil) && .now < limit {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard app.isActive, app.isFinishedLaunching, isCurrent(app, bundle),
                  let (id, _) = hasWindow(app) else { throw Failure("The extracted app did not present an active main window") }
            try checkFiles(app, workspace: workspace)
            guard let (current, bounds) = hasWindow(app), current == id, app.isActive else {
                throw Failure("Window replaced or deactivated before capture")
            }
            try capture(id, output: out.appendingPathComponent("launch-\(lap).png"))
            guard isCurrent(app, bundle), app.terminate() else { throw Failure("Quit request refused") }
            let deadline = ContinuousClock.now + .seconds(25)
            while !app.isTerminated && .now < deadline { try await Task.sleep(for: .milliseconds(100)) }
            guard app.isTerminated else { throw Failure("Timed out waiting for clean termination") }
            let result: [String: Any] = ["lap": lap, "app": bundle.path, "pid": app.processIdentifier,
                                         "window": id, "bounds": bounds, "workspace": workspace.path, "quit": true]
            try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
                .write(to: out.appendingPathComponent("launch-\(lap).json"), options: .withoutOverwriting)
            print("Verified launch and quit \(lap) of \(bundle.path) with \(workspace.path)")
        }
    }
}
