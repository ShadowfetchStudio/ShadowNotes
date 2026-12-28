import notify
import AppKit

// Receives a single request from the local XCUITest harness. A stale pid,
// another bundle, a moved window or a reused ID must never yield an image.
let arguments = CommandLine.arguments
guard arguments.count == 8, arguments[1].hasPrefix(".QA"),
      arguments[2].hasPrefix("studio.shadowfetch.ShadowNotes.QA.capture."),
      let pid = Int32(arguments[3]), let id = Int(arguments[4]), id > 0,
      let owner = NSRunningApplication(processIdentifier: pid),
      owner.bundleIdentifier == "studio.shadowfetch.ShadowNotes" + arguments[1],
      owner.bundleURL?.resolvingSymlinksInPath().path == URL(fileURLWithPath: arguments[5]).resolvingSymlinksInPath().path,
      let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
      let window = windows.first(where: { $0["kCGWindowNumber"] as? Int == id }),
      window["kCGWindowOwnerPID"] as? Int32 == pid,
      let level = window["kCGWindowLayer"] as? Int, [0, NSWindow.Level.floating.rawValue].contains(level),
      let bounds = window["kCGWindowBounds"] as? [String: Any],
      let width = bounds["Width"] as? CGFloat, width >= 80,
      let height = bounds["Height"] as? CGFloat, height >= 40 else {
    print("Refusing to capture an unverified test window")
    exit(2)
}
let output = URL(fileURLWithPath: arguments[6])
guard !FileManager.default.fileExists(atPath: output.path) else { exit(3) }
let capture = Process()
capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
capture.arguments = ["-x", "-o", "-l", String(id), output.path]
try capture.run()
capture.waitUntilExit()
guard capture.terminationStatus == 0, let image = NSBitmapImageRep(data: try Data(contentsOf: output)),
      image.pixelsWide >= Int(width), image.pixelsHigh >= Int(height) else { exit(4) }
let record: [String: Any] = ["pid": pid, "window": id, "bounds": bounds, "file": output.lastPathComponent,
                            "pixels": [image.pixelsWide, image.pixelsHigh], "active": owner.isActive]
try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
    .write(to: URL(fileURLWithPath: arguments[7]), options: .withoutOverwriting)
guard notify_post(arguments[2]) == NOTIFY_STATUS_OK else { exit(5) }
