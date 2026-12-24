import AppKit
guard CommandLine.arguments.count == 3 else { fatalError("Supply a ShadowNotes.app path and a fresh output directory") }
let app = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
precondition(Bundle(url: app)?.bundleIdentifier == "studio.shadowfetch.ShadowNotes")
let out = URL(fileURLWithPath:CommandLine.arguments[2]).standardizedFileURL
try FileManager.default.createDirectory(at:out,withIntermediateDirectories:false)
for mode in ["light","dark","sample"] {
    if mode == "sample" {
        // This script owns a fresh fixture folder. Deliberately open the tall example on the third run.
        let fixture = Process()
        fixture.executableURL = URL(fileURLWithPath:"/usr/bin/sqlite3")
        fixture.arguments = [out.appendingPathComponent("workspace/ShadowNotes.sqlite").path,
                             "UPDATE items SET opened_at = 3000000000 WHERE title LIKE 'Lemon Pasta%'"]
        try fixture.run()
        fixture.waitUntilExit()
        precondition(fixture.terminationStatus == 0)
    }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    config.createsNewApplicationInstance = true
    config.environment = ["SHADOWNOTES_WORKSPACE":out.appendingPathComponent("workspace").path]
    config.arguments = ["-welcomeDismissed",mode != "light" ? "YES" : "NO","-appearance",mode == "sample" ? "dark" : mode,"-showMenuBarIcon","NO","-agentsEnabled","NO","-ApplePersistenceIgnoreState","YES"]
    let start = Date()
    let child = Process()
    child.executableURL = Bundle(url:app)!.executableURL
    child.environment = config.environment
    child.arguments = config.arguments
    try child.run()
    let pid = child.processIdentifier
    defer { if child.isRunning { child.terminate() } }
    for _ in 0..<150 {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] ?? []
        if let window = windows.first(where:{ ($0["kCGWindowOwnerPID"] as? Int32) == pid && ($0["kCGWindowLayer"] as? Int) == 0 && (($0["kCGWindowBounds"] as? [String:Any])?["Width"] as? Double ?? 0) > 500 }), let id = window["kCGWindowNumber"] as? Int {
            print(mode,Date().timeIntervalSince(start),id)
            try await Task.sleep(for:.seconds(2))
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath:"/usr/sbin/screencapture")
            capture.arguments = ["-x","-o","-l",String(id),out.appendingPathComponent(mode+".png").path]
            try capture.run()
            capture.waitUntilExit()
            print("capture",capture.terminationStatus)
            break
        }
        try await Task.sleep(for:.milliseconds(100))
    }
    guard FileManager.default.fileExists(atPath:out.appendingPathComponent(mode+".png").path) else {
        child.terminate()
        fatalError("Window capture was unavailable")
    }
    child.terminate()
    for _ in 0..<100 where child.isRunning { try await Task.sleep(for:.milliseconds(100)) }
    precondition(!child.isRunning)
}
