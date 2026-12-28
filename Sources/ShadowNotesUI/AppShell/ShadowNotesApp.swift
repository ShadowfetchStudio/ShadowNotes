import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia

/// Opens the workspace once at launch. If that fails the app shows a recovery screen instead of crashing or starting empty.
@MainActor
public final class AppEnvironment: ObservableObject {
    @Published public private(set) var services: AppServices?
    public private(set) var failure: String?
    public private(set) var paths: WorkspacePaths
    private(set) var invalidOverride = false
    @Published private(set) var restoring = false
    @Published private(set) var restored: (paths: WorkspacePaths, summary: ImportSummary)?
    @Published private(set) var recoveryError: String?

    public convenience init() {
        self.init(paths: .default(), workspaceOverride: ProcessInfo.processInfo.environment["SHADOWNOTES_WORKSPACE"])
    }

    init(paths: WorkspacePaths, workspaceOverride: String?) {
        self.paths = paths
        do {
            try Self.checkOverride(workspaceOverride)
            let store = try Store(paths: paths)
            if let problem = store.quickIntegrityProblem() {
                store.close()
                throw StorageError("database_corrupt", "The library didn’t pass its integrity check (\(problem)).")
            }
            try store.setImageTextEnabled(Preferences.recognizeTextInImages)
            AppLaunch.firstNoteID = try store.bootstrapIfNeeded(includeSample: false)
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
            services.showPendingMemosIfNeeded()
            services.startAgentBridgeIfEnabled()
            services.indexer.kick()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 20) { _ = store.collectGarbage() }
        } catch {
            services = nil
            invalidOverride = (error as? StorageError)?.code == "empty_workspace"
            failure = Self.launchFailure(error)
        }
    }

    static func checkOverride(_ value: String?) throws {
        if let value, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw StorageError("empty_workspace", "The requested library path is empty. Quit and supply a valid folder.")
        }
    }

    static func launchFailure(_ error: Error) -> String {
        if (error as? StorageError)?.code == "database_too_new" {
            return "This library needs a newer version of ShadowNotes. Update the app before trying to open it again."
        }
        return error.localizedDescription
    }

    func restore(archive: URL?, parent: URL?) {
        guard let archive, let parent, services == nil, !invalidOverride, !restoring else { return }
        restored = nil
        restoring = true
        AppDelegate.restoringLibrary = true
        recoveryError = nil
        let original = paths
        let imageText = Preferences.recognizeTextInImages
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try Store.recoverLibrary(from: archive, in: parent, outside: original, imageTextEnabled: imageText)
            }
            DispatchQueue.main.async {
                self.restoring = false
                AppDelegate.restoringLibrary = false
                do { self.restored = try result.get() }
                catch { self.recoveryError = "Recovery failed. " + error.localizedDescription }
            }
        }
    }

    func openRecoveredLibrary() {
        guard services == nil, !restoring, let recovered = restored else { return }
        do {
            guard FileManager.default.fileExists(atPath: recovered.paths.database.path) else {
                throw StorageError.notFound("The recovered library")
            }
            let store = try Store(paths: recovered.paths)
            if let problem = store.quickIntegrityProblem() {
                store.close()
                throw StorageError("database_corrupt", "The recovered library failed its integrity check (\(problem)).")
            }
            // A restored session never auto-starts the agent bridge.
            let active = AppServices(store: store)
            paths = recovered.paths
            failure = nil
            AppDelegate.activeServices = active
            services = active
            active.indexer.kick()
            active.notice("Using the recovered library for this session. The default library hasn’t changed.", actionTitle: "Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([recovered.paths.root])
            }
        } catch { recoveryError = Self.launchFailure(error) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var restoringLibrary = false
    // The workspace can become available before launch finishes, or later
    // when the user opens a recovered library. Wire up both in either order.
    @MainActor static weak var activeServices: AppServices? {
        didSet { if activeServices !== oldValue { configureSessionIfReady() } }
    }
    @MainActor static var configureSession: (@MainActor (Bool) -> Void)? {
        didSet { configureSessionIfReady() }
    }

    @MainActor private static func configureSessionIfReady() {
        guard activeServices != nil else { return }
        configureSession?(Preferences.captureShortcutEnabled)
    }
    private var accessibilityObserver: NSObjectProtocol?
    private var petObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        SettingsView.applyAppearance()
        NSWindow.allowsAutomaticWindowTabbing = false
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                SettingsView.applyAppearance()
                DesktopPetController.shared.refreshMotion()
            }
        }
        let env = ProcessInfo.processInfo.environment
        Self.configureSession = { enabled in
            QuickCaptureController.shared.configure(enabled: enabled)
            DesktopPetController.shared.onActivateApp = { AppDelegate.activeServices?.presentMain() }
        }
        if env["XCTestConfigurationFilePath"] == nil && env["SHADOWNOTES_DISABLE_PET"] == nil {
            // This observer belongs to the application, which is running even
            // when a first-time user has never opened a pet window.
            petObserver = NotificationCenter.default.addObserver(
                forName: .desktopPetConfigDidChange, object: nil, queue: .main
            ) { _ in MainActor.assumeIsolated { DesktopPetController.shared.reloadFromPreferences() } }
            DesktopPetController.shared.reloadFromPreferences()
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if AppDelegate.restoringLibrary { return .terminateCancel }
        if let services = Self.activeServices, services.isRecording || services.hasPendingInsertions {
            services.presentMain()
            services.notice(services.isRecording ? "Stop and add the voice memo or cancel recording before quitting." :
                            "Finish editing or wait for files to finish importing before quitting.")
            return .terminateCancel
        }
        if let services = Self.activeServices, services.storageJob.isRunning {
            if sender.keyWindow == nil, services.openNewWindow != nil { services.presentMain() }
            services.notice("Wait for the storage operation to finish before quitting.")
            return .terminateCancel
        }
        if let services = Self.activeServices, !services.exportJobs.isEmpty {
            services.presentMain()
            services.notice("Wait for the export to finish or cancel it before quitting.")
            return .terminateCancel
        }
        guard let services = Self.activeServices else { return .terminateNow }
        if services.flushForTransition() {
            if (sender.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true {
                services.notice("Finish composing text before quitting.")
                return .terminateCancel
            }
            return services.quickCapture.prepareToQuit(store: services.store)
        }
        let alert = NSAlert()
        alert.messageText = "ShadowNotes couldn’t save your changes"
        alert.informativeText = "Your unsaved edits are still open. Check the available disk space and folder permissions, then try again."
        alert.addButton(withTitle: "Keep Editing")
        alert.runModal()
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        if let petObserver { NotificationCenter.default.removeObserver(petObserver) }
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
        MainActor.assumeIsolated {
            Self.configureSession = nil
            QuickCaptureController.shared.stop()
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
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let services = Self.activeServices, services.openNewWindow != nil else { return true }
        services.presentMain()
        return false
    }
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
            content().environmentObject(services).tint(Color(nsColor: .controlAccentColor))
        } else {
            if environment.invalidOverride {
                VStack(spacing: 16) {
                    Text(environment.failure ?? "Quit and check the library path.")
                    Button("Quit") { NSApp.terminate(nil) }
                }.padding()
            } else {
                RecoveryView(environment: environment)
            }
        }
    }
}

@MainActor
struct RecoveryView: View {
    @ObservedObject var environment: AppEnvironment

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Text("ShadowNotes couldn’t open your notebooks").font(.title2.bold())
                Text(environment.failure ?? "Unknown problem.").textSelection(.enabled)
                Text("An upgrade may have completed in part. Quit before copying the entire original folder somewhere safe. Retry with the current or a newer app. Never replace individual database files.")
                Button("Show Original Folder") { reveal(environment.paths.root) }
                Divider()
                if environment.restoring {
                    ProgressView("Restoring and checking a separate library…")
                } else if let recovered = environment.restored {
                    let summary = recovered.summary
                    Text("Recovered notes · \(summary.notes)    Boards · \(summary.boards)    Attachments · \(summary.attachments)")
                    if !summary.missingMedia.isEmpty {
                        Text("Linked files to reconnect · \(summary.missingMedia.count)")
                    }
                    Text(recovered.paths.root.path).font(.callout).textSelection(.enabled)
                    Text("Check your notes and media before relying on this copy. Opening it lasts for this session. The next launch still uses the original location.")
                    Button("Show Recovered Folder") { reveal(recovered.paths.root) }
                    Button("Open Recovered Library") { environment.openRecoveredLibrary() }
                } else {
                    Text("Choose a trusted ShadowNotes backup ZIP and a permanent local folder. Recovery creates a separate library. Keep the ZIP and linked originals.")
                    Button("Restore into New Folder…") { chooseBackup() }
                }
                if let error = environment.recoveryError {
                    Text(error).foregroundStyle(Theme.danger).textSelection(.enabled)
                    if environment.restored != nil {
                        Button("Try Another Backup…") { chooseBackup() }
                    }
                }
                Button("Quit") { NSApp.terminate(nil) }.disabled(environment.restoring)
            }
            .multilineTextAlignment(.center).frame(maxWidth: 540).padding(24).frame(maxWidth: .infinity)
        }
        .frame(minWidth: 520, minHeight: 320)
    }

    private func reveal(_ folder: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    private func chooseBackup() {
        let backup = NSOpenPanel()
        backup.allowedContentTypes = [.zip]
        backup.message = "Choose a trusted ShadowNotes backup."
        guard backup.runModal() == .OK, let archive = backup.url else { return }
        let folder = NSOpenPanel()
        folder.canChooseFiles = false
        folder.canChooseDirectories = true
        folder.canCreateDirectories = false
        folder.message = "Choose a local folder outside the original library. A new folder will be created here."
        folder.prompt = "Restore"
        environment.restore(archive: archive, parent: folder.runModal() == .OK ? folder.url : nil)
    }
}

// MARK: - Menus

private struct WritingViewKey: FocusedValueKey { typealias Value = NoteTextView }

extension FocusedValues {
    var writingView: NoteTextView? { get { self[WritingViewKey.self] } set { self[WritingViewKey.self] = newValue } }
}

struct ShadowNotesCommands: Commands {
    @FocusedValue(\.writingView) private var writingView
    @FocusedValue(\.attachmentMenu) private var attachmentMenu
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.boardHasSelectedCards) private var hasSelectedCards
    @FocusedValue(\.boardActions) private var boardActions
    @FocusedValue(\.appModel) private var model
    @FocusedValue(\.itemCommands) private var itemCommands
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
    private var activeItems: [ItemSummary] {
        if let model { return model.selectedRows }
        if let id = activeID, let item = focusedServices?.store.item(id) { return [item] }
        return []
    }
    private func canRun(_ command: BoardCommand) -> Bool { isActiveBoard && boardActions?.contains(command) == true }
    private var isActiveBoard: Bool { activeKind == .board }
    private var isEditableBoard: Bool { activeKind == .board && !isActiveTrashed }

    /// Sends a command to the main window, opening one first if none exists.
    private func send(_ command: AppCommand) {
        guard let services = AppDelegate.activeServices else { return }
        if model != nil, NSApp.keyWindow?.identifier?.rawValue.hasPrefix("main-") == true {
            command.post()
        } else {
            if services.openNewWindow == nil {
                let open = openWindow
                services.openNewWindow = { open(id: "main") }
            }
            services.presentMain(command)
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
        case .duplicate:
            guard services.flushForTransition() else { return }
            do { let copy = try services.store.duplicateItem(id); openWindow(value: copy.id) }
            catch { services.report(error) }
        case .moveToTrash:
            guard item.trashedAt == nil else { return }
            guard services.flushForTransition() else { return }
            guard services.changeItems([id], .trash) else { return }
            services.notice("Moved to Trash.", actionTitle: "Undo") { [weak services] in services?.changeItems([id], .restore) }
        default: send(command)
        }
    }

    private func inline(_ title: String, _ selector: Selector, _ key: KeyEquivalent, _ modifiers: EventModifiers = .command) -> some View {
        Button(title) { applyToBody(selector) }
            .keyboardShortcut(key, modifiers: modifiers)
            .disabled(!isEditableNote)
    }

    private func applyToBody(_ action: Selector) {
        guard let writingView, let window = writingView.window, window.isKeyWindow, writingView.isEditable,
              window.makeFirstResponder(writingView) else { return }
        NSApp.sendAction(action, to: writingView, from: nil)
    }

    private func moveSelection(to notebook: UUID?) {
        if let model {
            guard let commands = model.itemCommands else { return }
            model.move(commands.ids, to: notebook)
        }
        else if let id = activeID, let services = focusedServices, services.flushForTransition() {
            do { try services.store.moveItems([id], toNotebook: notebook) }
            catch { services.report(error) }
        }
    }

    @ViewBuilder private var moveMenu: some View {
        let rows = activeItems
        let destinations = model?.notebooks ?? focusedServices?.store.notebooks() ?? []
        Menu("Move To") {
            Button("Inbox") { moveSelection(to: nil) }
                .disabled(rows.allSatisfy { $0.notebookID == nil })
            Divider()
            ForEach(destinations) { nb in
                Button(model?.notebookPath(nb.id) ?? Notebook.displayPath(nb.id, in: destinations)) { moveSelection(to: nb.id) }
                    .disabled(rows.allSatisfy { $0.notebookID == nb.id })
            }
        }.disabled(itemCommands == nil)
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Note") { send(.newNote) }.keyboardShortcut("n")
            Button("New Board…") { send(.newBoard) }.keyboardShortcut("n", modifiers: [.command, .option])
            Button("New Notebook") { send(.newNotebook) }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Quick Capture") { QuickCaptureController.shared.show() }.keyboardShortcut("n", modifiers: [.command, .control])
            Divider()
            Button("New Window") { openWindow(id: "main") }
            Button("Open in New Window") {
                if let id = activeID { openWindow(value: id) } else { send(.openInNewWindow) }
            }.keyboardShortcut("o", modifiers: [.command, .shift]).disabled(activeID == nil)
        }
        CommandGroup(replacing: .importExport) {
            Button("Add Files to This Note…") { EditorCommand.attach.post() }.keyboardShortcut("k", modifiers: [.command, .shift]).disabled(!isEditableNote)
            Button("Add Images or Video…") { EditorCommand.media.post() }.disabled(!isEditableNote)
            Button("Record Voice Memo…") { EditorCommand.record.post() }.disabled(!isEditableNote)
            Button("Add Files as New Note…") { send(.importFiles) }
            Divider()
            if activeKind == .note {
                Menu("Export Note") {
                    Button("PDF…") { EditorCommand.exportPDF.post() }
                    Button("Markdown…") { EditorCommand.exportMarkdown.post() }
                    Button("Plain Text…") { EditorCommand.exportText.post() }
                }
            } else if isActiveBoard {
                Menu("Export Board") {
                    Button("Image…") { BoardCommand.exportPNG.post() }.disabled(!canRun(.exportPNG))
                    Button("PDF…") { BoardCommand.exportPDF.post() }.disabled(!canRun(.exportPDF))
                    Button("JSON…") { BoardCommand.exportJSON.post() }.disabled(!canRun(.exportJSON))
                    Button("Outline as Markdown…") { BoardCommand.exportMarkdown.post() }.disabled(!canRun(.exportMarkdown))
                }
            }
            if let services = focusedServices ?? AppDelegate.activeServices {
                BackupButton(services: services)
            }
        }
        CommandGroup(replacing: .printItem) {
            Button("Print…") { EditorCommand.print.post() }.keyboardShortcut("p").disabled(activeKind != .note)
        }
        CommandGroup(after: .pasteboard) {
            Button("Paste and Match Style") { applyToBody(#selector(NSTextView.pasteAsPlainText(_:))) }
                .keyboardShortcut("v", modifiers: [.command, .shift])
                .disabled(!isEditableNote)
            Button("Paste Markdown as Formatted Text") { applyToBody(#selector(NoteTextView.snPasteMarkdown(_:))) }
                .keyboardShortcut("v", modifiers: [.command, .option, .shift])
                .disabled(!isEditableNote)
            Divider()
            Button("Find in Note…") { EditorCommand.find.post() }.keyboardShortcut("f").disabled(activeKind != .note)
            Button("Find and Replace…") { EditorCommand.replace.post() }.keyboardShortcut("f", modifiers: [.command, .shift]).disabled(!isEditableNote)
            Button("Find Next") { EditorCommand.findNext.post() }.keyboardShortcut("g").disabled(activeKind != .note)
            Button("Find Previous") { EditorCommand.findPrevious.post() }.keyboardShortcut("g", modifiers: [.command, .shift]).disabled(activeKind != .note)
            Button("Search All Notes") { send(.searchAll) }.keyboardShortcut("f", modifiers: [.command, .option])
            Divider()
            Menu("Spelling and Grammar") {
                Button("Show Spelling and Grammar") { applyToBody(#selector(NSTextView.showGuessPanel(_:))) }
                    .keyboardShortcut(";", modifiers: [.command, .shift])
                Button("Check Document Now") { applyToBody(#selector(NSTextView.checkSpelling(_:))) }.keyboardShortcut(";")
            }.disabled(!isEditableNote)
        }
        CommandGroup(after: .sidebar) {
            Button("Focus Notes and Boards") { send(.focusItems) }.keyboardShortcut("l", modifiers: [.control, .command])
            Button("Show Trash") { send(.showTrash) }.keyboardShortcut("t", modifiers: [.control, .command])
            Divider()
            Button("Expand / Collapse Note") { send(.toggleExpandNote) }.keyboardShortcut("e", modifiers: [.command, .control]).disabled(model == nil || activeID == nil)
            Button("Toggle Wide Page") { EditorCommand.pageWidth.post() }.disabled(!isEditableNote)
            Button("Preview Attachment") { writingView?.previewAttachment() }.keyboardShortcut("y")
                .disabled(attachmentMenu?.enabled != true)
            Menu("Attachments") {
                Button("Next Attachment") { writingView?.selectAttachment() }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Button("Previous Attachment") { writingView?.selectAttachment(backwards: true) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Divider()
                Menu("Size") {
                    ForEach(AttachmentSize.allCases) { size in
                        Button(size.rawValue) { writingView?.resizeAttachment(to: size.fraction) }
                    }
                }
                .disabled(!isEditableNote || !(attachmentMenu?.selected?.kind == .image || attachmentMenu?.selected?.kind == .video))
            }.disabled(attachmentMenu?.enabled != true)
            Divider()
            Button("as List") { send(.listView) }
            Button("as Grid") { send(.gridView) }
            Divider()
            Button("Agent Suggestions") { openWindow(id: "agent-inbox") }.keyboardShortcut("a", modifiers: [.command, .shift])
        }
        SidebarCommands()
        CommandMenu("Item") {
            // Capture the same explicit action for the title and the shortcut.
            let selection = itemCommands
            let services = model?.services ?? focusedServices
            Button(selection?.favoriteTitle ?? "Favorite") {
                if let services { selection?.applyFavorite(to: services) }
            }.keyboardShortcut("d", modifiers: [.command, .shift]).disabled(selection == nil || services == nil)
            Button(selection?.pinTitle ?? "Pin to Top") {
                if let services { selection?.applyPin(to: services) }
            }.disabled(selection == nil || services == nil)
            moveMenu
            Button("Add Tag…") { EditorCommand.addTag.post() }.disabled(!isEditableNote)
            Button("Send to an Agent…") { EditorCommand.send.post() }.disabled(!isEditableNote)
            Button("Duplicate") { actOnFocusedItem(.duplicate) }.disabled(activeID == nil || isActiveTrashed)
            Button("Edit Title") {
                if isActiveBoard { BoardCommand.focusTitle.post() } else { EditorCommand.focusTitle.post() }
            }.keyboardShortcut("t", modifiers: [.command, .shift]).disabled(activeID == nil || isActiveTrashed)
            Divider()
            Button("Restore from Trash") {
                if let model { model.restore(Array(model.selection)) }
                else if let id = activeID { focusedServices?.changeItems([id], .restore) }
            }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(!hasActiveSelection || !isActiveTrashed)
            Button("Move to Trash") {
                // While text is being edited, ⌘⌫ keeps its standard meaning: delete to the start of the line.
                let usedKeyboard = NSApp.currentEvent?.type == .keyDown
                if usedKeyboard, let text = NSApp.keyWindow?.firstResponder as? NSTextView, text.isEditable {
                    text.deleteToBeginningOfLine(nil)
                } else { actOnFocusedItem(.moveToTrash) }
            }.keyboardShortcut(.delete, modifiers: .command).disabled(selection == nil)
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
            Button("Toggle Checklist Item") { applyToBody(#selector(NoteTextView.snToggleChecked(_:))) }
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
                Button(c.title) { c.post() }.disabled(!canRun(c))
            }
            Divider()
            Button(BoardCommand.connectSelected.title) { BoardCommand.connectSelected.post() }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(!canRun(.connectSelected))
            ForEach([BoardCommand.toggleEdgeDirection, .noteFromSelection, .tasksFromSelection], id: \.self) { c in
                Button(c.menuTitle(hasSelectedCards: hasSelectedCards == true)) { c.post() }.disabled(!canRun(c))
            }
            Divider()
            Menu("Align") {
                ForEach([BoardCommand.alignLeft, .alignCenterX, .alignRight, .alignTop, .alignCenterY, .alignBottom, .distributeH, .distributeV], id: \.self) { c in Button(c.title) { c.post() }.disabled(!canRun(c)) }
            }.disabled(!isEditableBoard)
            Menu("Arrange") {
                ForEach([BoardCommand.layoutRadial, .layoutGrid, .layoutFlow, .bringToFront, .sendToBack], id: \.self) { c in Button(c.title) { c.post() }.disabled(!canRun(c)) }
            }.disabled(!isEditableBoard)
            Divider()
            Button(BoardCommand.zoomIn.title) { BoardCommand.zoomIn.post() }.keyboardShortcut("=", modifiers: .command).disabled(!isActiveBoard)
            Button(BoardCommand.zoomOut.title) { BoardCommand.zoomOut.post() }.keyboardShortcut("-", modifiers: .command).disabled(!isActiveBoard)
            Button(BoardCommand.zoomToFit.title) { BoardCommand.zoomToFit.post() }.keyboardShortcut("1", modifiers: .command).disabled(!isActiveBoard)
            Button(BoardCommand.resetZoom.title) { BoardCommand.resetZoom.post() }.keyboardShortcut("0", modifiers: .command).disabled(!isActiveBoard)
            Divider()
            ForEach([BoardCommand.toggleOutline, .toggleMinimap, .toggleGrid, .toggleSnap], id: \.self) { c in
                Button(c.title) { c.post() }.disabled(!canRun(c))
            }
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { send(.showShortcuts) }.keyboardShortcut("/")
            Button("Show Welcome") { send(.showWelcome) }
        }
    }
}

private struct BoardCardSelectionKey: FocusedValueKey { typealias Value = Bool }

extension FocusedValues {
    var boardHasSelectedCards: Bool? {
        get { self[BoardCardSelectionKey.self] }
        set { self[BoardCardSelectionKey.self] = newValue }
    }
}

extension BoardCommand {
    func menuTitle(hasSelectedCards: Bool) -> String {
        guard !hasSelectedCards else { return title }
        switch self {
        case .noteFromSelection: return "Create Note from Entire Board"
        case .tasksFromSelection: return "Create Tasks from Entire Board"
        default: return title
        }
    }
}
