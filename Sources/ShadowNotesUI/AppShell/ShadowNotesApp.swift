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
            if let problem = store.quickIntegrityProblem() {
                services = nil
                failure = "The notebook database reports a problem: \(problem)"
                return
            }
            let includeSample = ProcessInfo.processInfo.environment["SHADOWNOTES_NO_SAMPLE"] == nil
            AppLaunch.firstNoteID = try store.bootstrapIfNeeded(includeSample: includeSample)
            let services = AppServices(store: store)
            self.services = services
            AppDelegate.activeServices = services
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
    @MainActor static weak var activeServices: AppServices?
    private var accessibilityObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        SettingsView.applyAppearance()
        NSWindow.allowsAutomaticWindowTabbing = false
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { SettingsView.applyAppearance() }
        }
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] == nil && env["SHADOWNOTES_DISABLE_PET"] == nil {
            MainActor.assumeIsolated { DesktopPetController.shared.reloadFromPreferences() }
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        MainActor.assumeIsolated {
            DesktopPetController.shared.stop()
            if let services = AppDelegate.activeServices {
                services.indexer.cancel()
                services.bridge.stopHTTP()
                services.bridge.stop()
                services.store.flushIndex()
                services.store.close()
            }
        }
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
    @FocusedValue(\.appServices) private var focusedServices
    @FocusedValue(\.activeItemID) private var focusedItemID
    @FocusedValue(\.activeItemKind) private var focusedItemKind
    @FocusedValue(\.activeItemIsTrashed) private var focusedItemIsTrashed

    private var activeKind: ItemKind? { model?.openKind ?? focusedItemKind }
    private var activeID: UUID? { model?.openID ?? focusedItemID }
    private var hasActiveSelection: Bool { (model.map { !$0.selection.isEmpty } ?? false) || focusedItemID != nil }
    private var isActiveTrashed: Bool {
        if let model { return model.isTrash && !model.isSearching }
        return focusedItemIsTrashed ?? false
    }
    private var isEditableNote: Bool { activeKind == .note && !isActiveTrashed }
    private var isActiveBoard: Bool { activeKind == .board }
    private var isEditableBoard: Bool { activeKind == .board && !isActiveTrashed }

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

    private func actOnFocusedItem(_ command: AppCommand) {
        if model != nil {
            command.post()
            return
        }
        guard let id = focusedItemID, let services = focusedServices, let item = services.store.item(id) else {
            send(command)
            return
        }
        switch command {
        case .toggleFavorite: services.store.setFavorite([id], !item.isFavorite)
        case .togglePinned: services.store.setPinned([id], !item.isPinned)
        case .duplicate:
            NotificationCenter.default.post(name: .flushEditors, object: nil)
            if let copy = try? services.store.duplicateItem(id) { openWindow(value: copy.id) }
        case .moveToTrash:
            guard item.trashedAt == nil else { return }
            NotificationCenter.default.post(name: .flushEditors, object: nil)
            services.store.trashItems([id])
            services.notice("Moved to Trash.", actionTitle: "Undo") { services.store.restoreItems([id]) }
        default: send(command)
        }
    }

    private func inline(_ title: String, _ selector: Selector, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command) -> some View {
        Button(title) { NSApp.sendAction(selector, to: nil, from: nil) }
            .keyboardShortcut(key, modifiers: modifiers)
            .disabled(!isEditableNote)
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Note") { send(.newNote) }.keyboardShortcut("n")
            Button("New Board…") { send(.newBoard) }.keyboardShortcut("n", modifiers: [.command, .option])
            Button("New Notebook") { send(.newNotebook) }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Quick Capture") { openWindow(id: "quick-capture") }.keyboardShortcut("n", modifiers: [.command, .control])
            Divider()
            Button("New Window") { openWindow(id: "main") }
            Button("Open in New Window") {
                if let id = activeID { openWindow(value: id) } else { send(.openInNewWindow) }
            }.keyboardShortcut("o", modifiers: [.command, .shift]).disabled(activeID == nil)
        }
        CommandGroup(replacing: .importExport) {
            Button("Add Files to This Note…") { EditorCommand.attach.post() }.keyboardShortcut("k", modifiers: [.command, .shift]).disabled(!isEditableNote)
            Button("Add Files as New Note…") { send(.importFiles) }
            Divider()
            Menu("Export Note") {
                Button("PDF…") { EditorCommand.exportPDF.post() }
                Button("Markdown…") { EditorCommand.exportMarkdown.post() }
                Button("Plain Text…") { EditorCommand.exportText.post() }
            }.disabled(activeKind != .note)
            Menu("Export Board") {
                Button("Image…") { BoardCommand.exportPNG.post() }
                Button("PDF…") { BoardCommand.exportPDF.post() }
                Button("JSON…") { BoardCommand.exportJSON.post() }
                Button("Outline as Markdown…") { BoardCommand.exportMarkdown.post() }
            }.disabled(!isActiveBoard)
            Button("Back Up Everything…") { SettingsView.select(.storage); NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) }
        }
        CommandGroup(replacing: .printItem) {
            Button("Print…") { EditorCommand.print.post() }.keyboardShortcut("p").disabled(activeKind != .note)
        }
        CommandGroup(after: .pasteboard) {
            Button("Paste Markdown as Formatted Text") { NSApp.sendAction(#selector(NoteTextView.snPasteMarkdown(_:)), to: nil, from: nil) }
                .keyboardShortcut("v", modifiers: [.command, .option, .shift])
                .disabled(!isEditableNote)
            Divider()
            Button("Find in Note…") { EditorCommand.find.post() }.keyboardShortcut("f").disabled(activeKind != .note)
            Button("Search All Notes") { send(.searchAll) }.keyboardShortcut("f", modifiers: [.command, .option])
        }
        CommandGroup(after: .sidebar) {
            Button("Expand / Collapse Note") { send(.toggleExpandNote) }.keyboardShortcut("e", modifiers: [.command, .control])
            Divider()
            Button("as List") { send(.listView) }
            Button("as Grid") { send(.gridView) }
            Divider()
            Button("Agent Suggestions") { openWindow(id: "agent-inbox") }.keyboardShortcut("a", modifiers: [.command, .shift])
        }
        SidebarCommands()
        CommandMenu("Item") {
            Button("Favorite") { actOnFocusedItem(.toggleFavorite) }.keyboardShortcut("d", modifiers: [.command, .shift]).disabled(!hasActiveSelection || isActiveTrashed)
            Button("Pin to Top") { actOnFocusedItem(.togglePinned) }.disabled(!hasActiveSelection || isActiveTrashed)
            Button("Duplicate") { actOnFocusedItem(.duplicate) }.disabled(activeID == nil || isActiveTrashed)
            Button("Edit Title") {
                if isActiveBoard { BoardCommand.focusTitle.post() } else { EditorCommand.focusTitle.post() }
            }.keyboardShortcut("t", modifiers: [.command, .shift]).disabled(activeID == nil || isActiveTrashed)
            Divider()
            Button("Move to Trash") {
                // While text is being edited, ⌘⌫ keeps its standard meaning: delete to the start of the line.
                let usedKeyboard = NSApp.currentEvent?.type == .keyDown
                if usedKeyboard, let text = NSApp.keyWindow?.firstResponder as? NSTextView, text.isEditable {
                    text.deleteToBeginningOfLine(nil)
                } else { actOnFocusedItem(.moveToTrash) }
            }.keyboardShortcut(.delete, modifiers: .command).disabled(!hasActiveSelection || isActiveTrashed)
        }
        CommandMenu("Format") {
            inline("Bold", #selector(NoteTextView.snToggleBold(_:)), "b")
            inline("Italic", #selector(NoteTextView.snToggleItalic(_:)), "i")
            inline("Underline", #selector(NoteTextView.snToggleUnderline(_:)), "u")
            inline("Strikethrough", #selector(NoteTextView.snToggleStrike(_:)), "x", [.command, .shift])
            inline("Highlight", #selector(NoteTextView.snToggleHighlight(_:)), "h", [.command, .shift])
            inline("Inline Code", #selector(NoteTextView.snToggleCode(_:)), "e")
            Button("Add Link…") { EditorCommand.link.post() }.keyboardShortcut("k").disabled(!isEditableNote)
            Divider()
            Button("Text") { EditorCommand.setKind(.paragraph) }.keyboardShortcut("0", modifiers: [.command, .option]).disabled(!isEditableNote)
            Button("Heading 1") { EditorCommand.setKind(.heading1) }.keyboardShortcut("1", modifiers: [.command, .option]).disabled(!isEditableNote)
            Button("Heading 2") { EditorCommand.setKind(.heading2) }.keyboardShortcut("2", modifiers: [.command, .option]).disabled(!isEditableNote)
            Button("Heading 3") { EditorCommand.setKind(.heading3) }.keyboardShortcut("3", modifiers: [.command, .option]).disabled(!isEditableNote)
            Button("Bulleted List") { EditorCommand.setKind(.bullet) }.keyboardShortcut("8", modifiers: [.command, .shift]).disabled(!isEditableNote)
            Button("Numbered List") { EditorCommand.setKind(.numbered) }.keyboardShortcut("7", modifiers: [.command, .shift]).disabled(!isEditableNote)
            Button("Checklist") { EditorCommand.setKind(.task) }.keyboardShortcut("l", modifiers: [.command, .shift]).disabled(!isEditableNote)
            Button("Toggle Checklist Item") { NSApp.sendAction(#selector(NoteTextView.snToggleChecked(_:)), to: nil, from: nil) }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(!isEditableNote)
            Button("Quote") { EditorCommand.setKind(.quote) }.disabled(!isEditableNote)
            Divider()
            Button("Insert Table") { EditorCommand.table.post() }.disabled(!isEditableNote)
            Button("Insert Code Block") { EditorCommand.code.post() }.disabled(!isEditableNote)
            Button("Insert Divider") { EditorCommand.divider.post() }.disabled(!isEditableNote)
        }
        CommandMenu("Board") {
            ForEach([BoardCommand.addCard, .addSticky, .addChecklist, .addSection, .addLink], id: \.self) { c in
                Button(c.title) { c.post() }.disabled(!isEditableBoard)
            }
            Divider()
            Button(BoardCommand.connectSelected.title) { BoardCommand.connectSelected.post() }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(!isEditableBoard)
            ForEach([BoardCommand.toggleEdgeDirection, .noteFromSelection, .tasksFromSelection], id: \.self) { c in
                Button(c.title) { c.post() }.disabled(!isEditableBoard)
            }
            Divider()
            Menu("Align") {
                ForEach([BoardCommand.alignLeft, .alignCenterX, .alignRight, .alignTop, .alignCenterY, .alignBottom, .distributeH, .distributeV], id: \.self) { c in Button(c.title) { c.post() } }
            }.disabled(!isEditableBoard)
            Menu("Arrange") {
                ForEach([BoardCommand.layoutRadial, .layoutGrid, .layoutFlow, .bringToFront, .sendToBack], id: \.self) { c in Button(c.title) { c.post() } }
            }.disabled(!isEditableBoard)
            Divider()
            Button(BoardCommand.zoomIn.title) { BoardCommand.zoomIn.post() }.keyboardShortcut("=", modifiers: .command).disabled(!isActiveBoard)
            Button(BoardCommand.zoomOut.title) { BoardCommand.zoomOut.post() }.keyboardShortcut("-", modifiers: .command).disabled(!isActiveBoard)
            Button(BoardCommand.zoomToFit.title) { BoardCommand.zoomToFit.post() }.keyboardShortcut("1", modifiers: .command).disabled(!isActiveBoard)
            Button(BoardCommand.resetZoom.title) { BoardCommand.resetZoom.post() }.keyboardShortcut("0", modifiers: .command).disabled(!isActiveBoard)
            Divider()
            ForEach([BoardCommand.toggleOutline, .toggleMinimap, .toggleGrid, .toggleSnap], id: \.self) { c in
                Button(c.title) { c.post() }.disabled(!isActiveBoard)
            }
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { send(.showShortcuts) }.keyboardShortcut("/")
            Button("Show Welcome") { send(.showWelcome) }
        }
    }
}
