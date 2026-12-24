import SwiftUI
import AppKit
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia

/// Opens the workspace once at launch. If that fails the app shows a recovery screen instead of crashing or starting empty.
@MainActor
public final class AppEnvironment: ObservableObject {
    public let services: AppServices?
    public let failure: String?
    public let paths: WorkspacePaths

    public init() {
        paths = WorkspacePaths.default()
        do {
            let store = try Store(paths: paths)
            if let problem = store.integrityProblem() {
                services = nil
                failure = "The notebook database reports a problem: \(problem)"
                return
            }
            let includeSample = ProcessInfo.processInfo.environment["SHADOWNOTES_NO_SAMPLE"] == nil
            AppLaunch.firstNoteID = try store.bootstrapIfNeeded(includeSample: includeSample)
            let services = AppServices(store: store)
            self.services = services
            failure = nil
            do {
                let recovery = try store.recoverInterruptedDrafts()
                if let first = recovery.recovered.first {
                    AppLaunch.firstNoteID = first
                    services.notice("Recovered unfinished edits in Recovered Drafts.", actionTitle: "Open") { [weak services] in
                        services?.openItem(first)
                    }
                }
                if recovery.failed > 0 {
                    services.report(StorageError("draft_recovery", "Some drafts could not be opened. They remain in this workspace for recovery."))
                }
            } catch { services.report(error) }
            services.startAgentBridgeIfEnabled()
            services.indexer.kick()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) { _ = store.collectGarbage() }
        } catch {
            services = nil
            failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        SettingsView.applyAppearance()
        NSWindow.allowsAutomaticWindowTabbing = false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.post(name: .flushEditors, object: nil)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { true }
}

public struct ShadowNotesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var environment = AppEnvironment()
    @AppStorage("showMenuBarIcon") private var showMenuBarIcon = true

    public init() {}

    public var body: some Scene {
        WindowGroup("ShadowNotes", id: "main") {
            root { MainWindowView() }
                .frame(minWidth: 760, minHeight: 440)
        }
        .defaultSize(width: 1180, height: 760)
        .commands { ShadowNotesCommands() }

        WindowGroup("Item", id: "item", for: UUID.self) { $id in
            root { DetachedItemView(itemID: id) }
        }
        .defaultSize(width: 860, height: 680)

        Window("Agent Suggestions", id: "agent-inbox") {
            root { AgentInboxView() }.frame(minWidth: 720, minHeight: 440)
        }
        .defaultSize(width: 920, height: 600)

        Window("Quick Capture", id: "quick-capture") {
            root { QuickCaptureView() }
        }
        .windowResizability(.contentSize)

        Settings { root { SettingsView() } }

        MenuBarExtra(isInserted: $showMenuBarIcon) {
            root { QuickCaptureView(inMenuBar: true) }
        } label: {
            Image("MenuBarIcon", bundle: .main).accessibilityLabel("ShadowNotes Quick Capture")
        }
        .menuBarExtraStyle(.window)
    }

    @ViewBuilder private func root<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if let services = environment.services {
            content().environmentObject(services).tint(Theme.accent)
        } else {
            RecoveryView(message: environment.failure ?? "Unknown problem.", paths: environment.paths)
        }
    }
}

/// Shown when the workspace cannot be opened. Nothing is deleted or reset automatically.
struct RecoveryView: View {
    let message: String
    let paths: WorkspacePaths
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 34, weight: .light)).foregroundStyle(Theme.danger)
            Text("ShadowNotes couldn’t open your notebooks").font(.system(size: 19, weight: .semibold, design: .serif))
            Text(message).font(.system(size: 12.5)).foregroundStyle(Theme.secondaryInk).multilineTextAlignment(.center).textSelection(.enabled)
            Text("Nothing has been changed or deleted. Your data is in the folder below. You can copy it somewhere safe, restore an earlier copy from a backup, and open ShadowNotes again.")
                .font(.system(size: 12.5)).foregroundStyle(Theme.secondaryInk).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Show Data Folder") { NSWorkspace.shared.activateFileViewerSelecting([paths.root]) }
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(30).frame(minWidth: 520, minHeight: 320)
    }
}

// MARK: - Menus

struct ShadowNotesCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.appModel) private var model

    /// Sends a command to the main window, opening one first if none exists.
    private func send(_ command: AppCommand) {
        let hasMain = NSApp.windows.contains { $0.isVisible && $0.identifier?.rawValue.hasPrefix("main") == true }
        if hasMain {
            if NSApp.keyWindow?.identifier?.rawValue.hasPrefix("main") != true {
                NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue.hasPrefix("main") == true }?.makeKeyAndOrderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { command.post() }
            } else { command.post() }
        } else {
            openWindow(id: "main")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { command.post() }
        }
    }

    private func inline(_ title: String, _ selector: Selector, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command) -> some View {
        Button(title) { NSApp.sendAction(selector, to: nil, from: nil) }.keyboardShortcut(key, modifiers: modifiers)
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Note") { send(.newNote) }.keyboardShortcut("n")
            Button("New Board…") { send(.newBoard) }.keyboardShortcut("n", modifiers: [.command, .option])
            Button("New Notebook") { send(.newNotebook) }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Quick Capture") { openWindow(id: "quick-capture") }.keyboardShortcut("n", modifiers: [.command, .control])
            Divider()
            Button("New Window") { openWindow(id: "main") }
            Button("Open in New Window") { send(.openInNewWindow) }.keyboardShortcut("o", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .importExport) {
            Button("Add Files to This Note…") { EditorCommand.attach.post() }.keyboardShortcut("k", modifiers: [.command, .shift])
            Button("Add Files as New Note…") { send(.importFiles) }
            Divider()
            Menu("Export Note") {
                Button("PDF…") { EditorCommand.exportPDF.post() }
                Button("Markdown…") { EditorCommand.exportMarkdown.post() }
                Button("Plain Text…") { EditorCommand.exportText.post() }
            }
            Menu("Export Board") {
                Button("Image…") { BoardCommand.exportPNG.post() }
                Button("PDF…") { BoardCommand.exportPDF.post() }
                Button("JSON…") { BoardCommand.exportJSON.post() }
                Button("Outline as Markdown…") { BoardCommand.exportMarkdown.post() }
            }
            Button("Back Up Everything…") { SettingsView.select(.storage); NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) }
        }
        CommandGroup(replacing: .printItem) {
            Button("Print…") { EditorCommand.print.post() }.keyboardShortcut("p")
        }
        CommandGroup(after: .pasteboard) {
            Button("Paste Markdown as Formatted Text") { NSApp.sendAction(#selector(NoteTextView.snPasteMarkdown(_:)), to: nil, from: nil) }
                .keyboardShortcut("v", modifiers: [.command, .option, .shift])
            Divider()
            Button("Find in Note…") { EditorCommand.find.post() }.keyboardShortcut("f")
            Button("Search All Notes") { send(.searchAll) }.keyboardShortcut("f", modifiers: [.command, .option])
        }
        CommandGroup(after: .sidebar) {
            Button("as List") { send(.listView) }
            Button("as Grid") { send(.gridView) }
            Divider()
            Button("Agent Suggestions") { openWindow(id: "agent-inbox") }.keyboardShortcut("a", modifiers: [.command, .shift])
        }
        SidebarCommands()
        CommandMenu("Item") {
            Button("Favorite") { send(.toggleFavorite) }.keyboardShortcut("d", modifiers: [.command, .shift])
            Button("Pin to Top") { send(.togglePinned) }
            Button("Duplicate") { send(.duplicate) }
            Button("Edit Title") { EditorCommand.focusTitle.post() }.keyboardShortcut("t", modifiers: [.command, .shift])
            Divider()
            Button("Move to Trash") {
                // While text is being edited, ⌘⌫ keeps its standard meaning: delete to the start of the line.
                let usedKeyboard = NSApp.currentEvent?.type == .keyDown
                if usedKeyboard, let text = NSApp.keyWindow?.firstResponder as? NSTextView, text.isEditable {
                    text.deleteToBeginningOfLine(nil)
                } else { send(.moveToTrash) }
            }.keyboardShortcut(.delete, modifiers: .command)
        }
        CommandMenu("Format") {
            inline("Bold", #selector(NoteTextView.snToggleBold(_:)), "b")
            inline("Italic", #selector(NoteTextView.snToggleItalic(_:)), "i")
            inline("Underline", #selector(NoteTextView.snToggleUnderline(_:)), "u")
            inline("Strikethrough", #selector(NoteTextView.snToggleStrike(_:)), "x", [.command, .shift])
            inline("Highlight", #selector(NoteTextView.snToggleHighlight(_:)), "h", [.command, .shift])
            inline("Inline Code", #selector(NoteTextView.snToggleCode(_:)), "e")
            Button("Add Link…") { EditorCommand.link.post() }.keyboardShortcut("k")
            Divider()
            Button("Text") { EditorCommand.setKind(.paragraph) }.keyboardShortcut("0", modifiers: [.command, .option])
            Button("Heading 1") { EditorCommand.setKind(.heading1) }.keyboardShortcut("1", modifiers: [.command, .option])
            Button("Heading 2") { EditorCommand.setKind(.heading2) }.keyboardShortcut("2", modifiers: [.command, .option])
            Button("Heading 3") { EditorCommand.setKind(.heading3) }.keyboardShortcut("3", modifiers: [.command, .option])
            Button("Bulleted List") { EditorCommand.setKind(.bullet) }.keyboardShortcut("8", modifiers: [.command, .shift])
            Button("Numbered List") { EditorCommand.setKind(.numbered) }.keyboardShortcut("7", modifiers: [.command, .shift])
            Button("Checklist") { EditorCommand.setKind(.task) }.keyboardShortcut("l", modifiers: [.command, .shift])
            Button("Quote") { EditorCommand.setKind(.quote) }
            Divider()
            Button("Insert Table") { EditorCommand.table.post() }
            Button("Insert Code Block") { EditorCommand.code.post() }
            Button("Insert Divider") { EditorCommand.divider.post() }
        }
        CommandMenu("Board") {
            ForEach([BoardCommand.addCard, .addSticky, .addChecklist, .addSection, .addLink], id: \.self) { c in Button(c.title) { c.post() } }
            Divider()
            ForEach([BoardCommand.connectSelected, .toggleEdgeDirection, .noteFromSelection, .tasksFromSelection], id: \.self) { c in Button(c.title) { c.post() } }
            Divider()
            Menu("Align") {
                ForEach([BoardCommand.alignLeft, .alignCenterX, .alignRight, .alignTop, .alignCenterY, .alignBottom, .distributeH, .distributeV], id: \.self) { c in Button(c.title) { c.post() } }
            }
            Menu("Arrange") {
                ForEach([BoardCommand.layoutRadial, .layoutGrid, .layoutFlow, .bringToFront, .sendToBack], id: \.self) { c in Button(c.title) { c.post() } }
            }
            Divider()
            ForEach([BoardCommand.zoomIn, .zoomOut, .zoomToFit, .resetZoom], id: \.self) { c in Button(c.title) { c.post() } }
            Divider()
            ForEach([BoardCommand.toggleOutline, .toggleMinimap, .toggleGrid, .toggleSnap], id: \.self) { c in Button(c.title) { c.post() } }
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { send(.showShortcuts) }.keyboardShortcut("/")
            Button("Show Welcome") { send(.showWelcome) }
        }
    }
}
