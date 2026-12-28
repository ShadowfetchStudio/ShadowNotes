import AppKit

// An independent previous app for Quick Capture and a file-drag source.
// The only accepted drag URLs are the QA runner's own generated fixtures.
guard Bundle.main.bundleIdentifier?.hasPrefix("studio.shadowfetch.ShadowNotesCompanion.QA") == true else {
    exit(2)
}
let app = NSApplication.shared
app.setActivationPolicy(.regular)

final class FileSource: NSView, NSDraggingSource {
    let files: [URL]
    init(files: [URL]) {
        self.files = files
        super.init(frame: .init(x: 0, y: 0, width: 176, height: 96))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Drag fixtures")
    }
    required init?(coder: NSCoder) { return nil }
    override func draw(_ rect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        bounds.fill()
        let text = NSAttributedString(string: "Drag \(files.count) files", attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor.labelColor
        ])
        text.draw(at: NSPoint(x: bounds.midX - text.size().width / 2, y: bounds.midY - text.size().height / 2))
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {
        let items = files.enumerated().map { index, file in
            let item = NSDraggingItem(pasteboardWriter: file as NSURL)
            let icon = NSWorkspace.shared.icon(forFile: file.path)
            item.setDraggingFrame(NSRect(x: 30 + 6 * index, y: 30, width: 36, height: 36), contents: icon)
            return item
        }
        beginDraggingSession(with: items, event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        window?.orderOut(nil)
    }
}

let env = ProcessInfo.processInfo.environment
if env["SHADOWNOTES_DRAG"] == "1" {
    guard let workspace = env["SHADOWNOTES_WORKSPACE"],
          let x = env["SHADOWNOTES_LEFT"].flatMap(Double.init), let y = env["SHADOWNOTES_TOP"].flatMap(Double.init)
    else { exit(3) }
    let parent = URL(fileURLWithPath: workspace).deletingLastPathComponent()
    guard parent.lastPathComponent.hasPrefix("ShadowNotesUITest-") else { exit(4) }
    let directory = parent.appendingPathComponent("Fixtures")
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                                                            options: [.skipsHiddenFiles]).sorted { $0.lastPathComponent < $1.lastPathComponent }
    guard !files.isEmpty, files.count <= 8, files.allSatisfy({
        let values = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink != true
    }) else { exit(5) }
    let source = FileSource(files: files)
    let palette = NSWindow(contentRect: source.frame, styleMask: [.titled], backing: .buffered, defer: false)
    palette.title = "Media fixtures"
    palette.isReleasedWhenClosed = false
    palette.contentView = source
    palette.setFrameTopLeftPoint(NSPoint(x: x + 32, y: (NSScreen.screens.first?.frame.maxY ?? 1080) - y - 124))
    palette.makeKeyAndOrderFront(nil)
    app.activate()
    app.run()
    exit(0)
}
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 230),
                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
window.title = "Companion scratchpad"
window.isReleasedWhenClosed = false
window.center()
let draft = NSTextView(frame: window.contentView!.bounds)
draft.setAccessibilityLabel("Companion draft")
draft.textContainerInset = NSSize(width: 16, height: 16)
draft.isRichText = false
draft.isAutomaticSpellingCorrectionEnabled = false
window.contentView = draft
window.initialFirstResponder = draft
window.makeKeyAndOrderFront(nil)
window.makeFirstResponder(draft)
app.activate()
app.run()
