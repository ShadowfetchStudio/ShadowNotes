import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia

let itemDragType = "studio.shadowfetch.shadownotes.item"

/// The three-pane main window: sidebar, item list, workspace.
public struct MainWindowView: View {
    @EnvironmentObject private var services: AppServices
    public init() {}
    public var body: some View { MainWindowContent(model: AppModel(services: services)) }
}

private struct MainWindowContent: View {
    @StateObject private var model: AppModel
    @EnvironmentObject private var services: AppServices
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @SceneStorage("sidebar") private var savedSidebar = "all"
    @SceneStorage("openItem") private var savedOpen = ""
    @SceneStorage("viewMode") private var savedViewMode = "list"
    @SceneStorage("sort") private var savedSort = "updated"
    @SceneStorage("previousColumns") private var previousColumns = "all"
    @SceneStorage("columns") private var savedColumns = "all"
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var window: NSWindow?
    @State private var previewAttachmentID: UUID?
    @State private var restored = false
    @State private var showWelcome = false

    init(model: @autoclosure @escaping () -> AppModel) { _model = StateObject(wrappedValue: model()) }

    var body: some View {
        decorated
            .onAppear { restore() }
            .onChange(of: window) { _, value in
                // The hosting view surrounding the split has its own AX
                // group. Leave all of the split's native descendants intact.
                value?.contentView?.setAccessibilityLabel("Notes and boards")
                if value?.isKeyWindow == true { claimServices() }
            }
            .onChange(of: model.sidebar) { _, value in savedSidebar = value.restorationKey }
            .onChange(of: model.openID) { _, value in savedOpen = value?.uuidString ?? "" }
            .onChange(of: model.viewMode) { _, value in savedViewMode = value.rawValue }
            .onChange(of: model.sort) { _, value in savedSort = value.rawValue }
            .onChange(of: columns) { _, value in saveColumns(value) }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                if let w = note.object as? NSWindow, w === window { claimServices() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .appCommand)) { note in handle(note) }
            .onReceive(NotificationCenter.default.publisher(for: .showWelcomeAgain)) { _ in showWelcome = true }
            .onReceive(NotificationCenter.default.publisher(for: .openAttachmentPreview, object: services)) { note in
                guard let id = note.userInfo?["attachmentID"] as? UUID else { return }
                let target = note.userInfo?["window"] as? NSWindow
                if target === window || (target == nil && window?.isKeyWindow == true) { previewAttachmentID = id }
            }
            .onOpenURL { url in if let id = ItemLink.itemID(from: url.absoluteString) { model.open(id) } }
            .focusedSceneValue(\.appModel, model)
            .focusedSceneValue(\.itemCommands, model.itemCommands)
            .focusedSceneValue(\.appServices, services)
            .focusedSceneValue(\.activeItemID, model.openID)
            .focusedSceneValue(\.activeItemKind, model.openKind)
            .focusedSceneValue(\.activeItemIsTrashed, model.isTrash && !model.isSearching)
    }

    private var detailAction: String {
        if columns == .detailOnly { return previousColumns == "double" ? "Show List" : "Show Sidebar and List" }
        return model.openKind == .board ? "Expand Board" : "Expand Note"
    }

    private func toggleDetail() {
        if columns == .detailOnly {
            columns = previousColumns == "double" ? .doubleColumn : .all
        } else if model.openID != nil {
            previousColumns = columns == .doubleColumn ? "double" : "all"
            columns = .detailOnly
        }
    }

    private func saveColumns(_ value: NavigationSplitViewVisibility) {
        if value == .all { savedColumns = "all" } else if value == .doubleColumn { savedColumns = "double" } else { savedColumns = "detail" }
    }

    private func handle(_ note: Notification) {
        guard let raw = note.userInfo?["command"] as? String, let command = AppCommand(rawValue: raw) else { return }
        guard window?.isKeyWindow == true || (NSApp.keyWindow == nil && window?.isMainWindow == true) else { return }
        run(command)
    }

    private var visibleColumns: Binding<NavigationSplitViewVisibility> {
        Binding(get: { columns == .detailOnly ? .doubleColumn : columns }, set: { next in
            // AppKit reports the intermediate sidebar-only collapse while
            // hiding both panes. That callback must not cancel Expand Note.
            if next == .detailOnly || (columns == .detailOnly && next == .doubleColumn) { return }
            columns = next
        })
    }

    private var decorated: some View {
        NavigationSplitView(columnVisibility: visibleColumns) {
            SidebarView(model: model)
                .navigationSplitViewColumnWidth(min: 170, ideal: 220, max: 300)
        } content: {
            ItemListView(model: model)
                .navigationSplitViewColumnWidth(min: 232, ideal: 310, max: 440)
        } detail: {
            workspace
                .background(FocusColumns(visibility: columns))
        }
        .navigationTitle(model.scopeTitle)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    toggleDetail()
                } label: {
                    Label(detailAction,
                          systemImage: columns == .detailOnly ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .help("\(detailAction) (⌃⌘E)")
                .disabled(model.openID == nil && columns != .detailOnly)
                .accessibilityLabel(detailAction)
                Button { model.newNote() } label: { Label("New Note", systemImage: "square.and.pencil") }
                    .help("New Note (⌘N)")
                Button { model.showTemplateChooser = true } label: { Label("New Board", systemImage: "rectangle.3.group") }
                    .help("New Board (⌥⌘N)")
                if services.agentsEnabled || services.pendingProposals > 0 {
                    AgentInboxButton { openWindow(id: "agent-inbox") }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { BannerView() }
        .overlay(alignment: .bottomTrailing) {
            VStack(alignment: .trailing, spacing: 10) {
                if showWelcome { WelcomeCard { showWelcome = false; Preferences.welcomeDismissed = true } }
                ImportProgressView()
            }
            .padding(16)
        }
        .background(WindowAccessor(window: $window))
        .modifier(MainDialogs(model: model, previewAttachmentID: $previewAttachmentID))
    }

    @ViewBuilder private var workspace: some View {
        Group {
            if model.selection.count > 1 {
                MultiSelectionView(model: model)
            } else if let id = model.openID {
                if model.openKind == .board { BoardWorkspaceView(boardID: id, writingRequest: $model.canvasRequest) }
                else { NoteEditorView(noteID: id, writingRequest: $model.writingRequest) }
            } else if model.isTrash && !model.isSearching {
                EmptyStateView(symbol: "trash", title: "Trash", message: "Select an item to restore it or delete it permanently.")
            } else if model.currentScope == .boards && !model.isSearching {
                EmptyStateView(symbol: "rectangle.3.group", title: "Start a board", message: "Collect ideas on a blank canvas or start with a template.",
                               actionTitle: "New Board") { model.showTemplateChooser = true }
            } else {
                EmptyStateView(symbol: "square.and.pencil", title: "Nothing selected", message: "Choose a note or board from the list, or start a new one.",
                               actionTitle: "New Note") { model.newNote() }
            }
        }
        .frame(minWidth: 354, maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.paper)
    }

    private func claimServices() {
        let open = openWindow
        services.openNewWindow = { open(id: "main") }
        let settings = openSettings
        services.openSettingsWindow = { settings() }
        if let window { services.mainWindowReady(window) }
        services.openItem = { [weak model, weak window] id in
            model?.open(id)
            if let window {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    private func restore() {
        guard !restored else { return }
        restored = true
        claimServices()
        if let s = SidebarSelection(restorationKey: savedSidebar) { model.sidebar = s }
        model.viewMode = ListViewMode(rawValue: savedViewMode) ?? .list
        model.sort = ItemSort(rawValue: savedSort) ?? .updated
        columns = savedColumns == "double" ? .doubleColumn : (savedColumns == "detail" ? .detailOnly : .all)
        model.resumeWriting(savedID: UUID(uuidString: savedOpen), launchID: AppLaunch.firstNoteID)
        AppLaunch.firstNoteID = nil
    }

    private func run(_ command: AppCommand) {
        switch command {
        case .newNote: model.newNote()
        case .newBoard: model.showTemplateChooser = true
        case .newNotebook: columns = .all; model.newNotebook()
        case .searchAll: columns = .all; model.searchEverywhere = true; model.searchFocused = true
        case .focusItems, .showTrash:
            if columns == .detailOnly { toggleDetail() }
            if command == .showTrash {
                columns = .all
                model.showTrash()
                guard model.isTrash, !model.isSearching else { return }
            }
            model.focusItems()
        case .importFiles: model.importFilesPanel()
        case .showShortcuts: model.showShortcuts = true
        case .listView: model.viewMode = .list
        case .gridView: model.viewMode = .grid
        case .toggleFavorite: model.itemCommands?.applyFavorite(to: services)
        case .togglePinned: model.itemCommands?.applyPin(to: services)
        case .moveToTrash: model.trashSelection()
        case .duplicate: if let id = model.openID { model.duplicate(id) }
        case .openInNewWindow: if let id = model.openID { openWindow(value: id) }
        case .agentInbox: openWindow(id: "agent-inbox")
        case .showWelcome: showWelcome = true
        case .toggleExpandNote: toggleDetail()
        }
    }
}


/// Sheets and confirmation alerts of the main window.
struct MainDialogs: ViewModifier {
    @ObservedObject var model: AppModel
    @EnvironmentObject private var services: AppServices
    @Binding var previewAttachmentID: UUID?

    func body(content: Content) -> some View {
        content
        .sheet(isPresented: $model.showTemplateChooser) { TemplateChooser { model.newBoard($0) } }
        .sheet(isPresented: $model.showShortcuts) { ShortcutsView() }
        .sheet(item: Binding(get: { previewAttachmentID.map(IdentifiedID.init) }, set: { previewAttachmentID = $0?.id })) { MediaPreviewView(attachmentID: $0.id) }
        .alert("Delete permanently?", isPresented: Binding(get: { model.confirmDelete != nil },
                set: { if !$0 { model.confirmDelete = nil } }), presenting: model.confirmDelete) { snapshot in
            Button("Delete", role: .destructive) { model.deletePermanently(snapshot) }
            Button("Cancel", role: .cancel) {}
        } message: { snapshot in
            Text("\(snapshot.count == 1 ? "This item" : "These \(snapshot.count) items") will be deleted for good. This can’t be undone.")
        }
        .alert("Empty the Trash?", isPresented: Binding(get: { model.confirmEmptyTrash != nil },
                set: { if !$0 { model.confirmEmptyTrash = nil } }), presenting: model.confirmEmptyTrash) { snapshot in
            Button("Empty Trash", role: .destructive) { model.emptyTrash(snapshot) }
            Button("Cancel", role: .cancel) {}
        } message: { snapshot in
            Text("\(snapshot.count) item\(snapshot.count == 1 ? "" : "s") will be deleted for good. This can’t be undone.")
        }
        .alert("Delete this notebook?", isPresented: Binding(get: { model.confirmDeleteNotebook != nil },
                set: { if !$0 { model.confirmDeleteNotebook = nil } }), presenting: model.confirmDeleteNotebook) { notebook in
            Button("Delete Notebook", role: .destructive) { model.deleteNotebook(notebook) }
            Button("Cancel", role: .cancel) {}
        } message: { notebook in Text(model.deletionMessage(for: notebook)) }
    }
}

struct IdentifiedID: Identifiable { let id: UUID }

/// Commands routed from the menu bar to the key main window.
public enum AppCommand: String {
    case newNote, newBoard, newNotebook, searchAll, focusItems, showTrash, importFiles, showShortcuts, listView, gridView
    case toggleFavorite, togglePinned, moveToTrash, duplicate, openInNewWindow, agentInbox, showWelcome, toggleExpandNote
    public func post() { NotificationCenter.default.post(name: .appCommand, object: nil, userInfo: ["command": rawValue]) }
}

public extension Notification.Name {
    static let appCommand = Notification.Name("ShadowNotesAppCommand")
}

struct ItemCommandsKey: FocusedValueKey { typealias Value = SelectionCommands }
struct AppModelKey: FocusedValueKey { typealias Value = AppModel }
struct AppServicesKey: FocusedValueKey { typealias Value = AppServices }
struct ActiveItemIDKey: FocusedValueKey { typealias Value = UUID }
struct ActiveItemKindKey: FocusedValueKey { typealias Value = ItemKind }
struct ActiveItemIsTrashedKey: FocusedValueKey { typealias Value = Bool }
struct BoardActionsKey: FocusedValueKey { typealias Value = Set<BoardCommand> }
extension FocusedValues {
    var boardActions: Set<BoardCommand>? { get { self[BoardActionsKey.self] } set { self[BoardActionsKey.self] = newValue } }
    var itemCommands: SelectionCommands? { get { self[ItemCommandsKey.self] } set { self[ItemCommandsKey.self] = newValue } }
    var appModel: AppModel? { get { self[AppModelKey.self] } set { self[AppModelKey.self] = newValue } }
    var appServices: AppServices? { get { self[AppServicesKey.self] } set { self[AppServicesKey.self] = newValue } }
    var activeItemID: UUID? { get { self[ActiveItemIDKey.self] } set { self[ActiveItemIDKey.self] = newValue } }
    var activeItemKind: ItemKind? { get { self[ActiveItemKindKey.self] } set { self[ActiveItemKindKey.self] = newValue } }
    var activeItemIsTrashed: Bool? { get { self[ActiveItemIsTrashedKey.self] } set { self[ActiveItemIsTrashedKey.self] = newValue } }
}

/// Set at launch so the first window opens straight into the starter note.
@MainActor public enum AppLaunch { public static var firstNoteID: UUID? }

struct WindowAccessor: NSViewRepresentable {
    @Binding var window: NSWindow?
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { window = view.window }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        if window == nil { DispatchQueue.main.async { window = nsView.window } }
    }
}

/// In a three-column Mac split view the content list can remain noncollapsible
/// after a divider is dragged, even when SwiftUI reports detailOnly. Collapse
/// the existing items so the text view and its responder chain stay mounted.
private struct FocusColumns: NSViewRepresentable {
    let visibility: NavigationSplitViewVisibility

    final class Probe: NSView {
        var requested: NavigationSplitViewVisibility?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { scheduleLayout() }
        }
        func scheduleLayout() {
            DispatchQueue.main.async { [weak self] in self?.applyLayout() }
        }
        private func applyLayout() {
            guard let requested, let window else { return }
            var parent = superview
            while let view = parent {
                defer { parent = view.superview }
                guard let split = view as? NSSplitView, split.isVertical,
                      let controller = split.delegate as? NSSplitViewController,
                      controller.splitViewItems.count == 3 else { continue }
                let items = controller.splitViewItems
                // AppKit exposes each of SwiftUI's three hosting views as a
                // separate group. Name the panes without merging their rows.
                for (item, label) in zip(items, ["Navigation", "Items", "Editor"]) {
                    let pane = item.viewController.view
                    if pane.accessibilityLabel() != label { pane.setAccessibilityLabel(label) }
                }
                let focus = requested == .detailOnly
                let original = window.frame
                let restoringList = items[1].isCollapsed && !focus
                items[1].canCollapse = true
                // Restoring the list must take space back from the writing
                // surface, even if the user just resized the sidebar.
                for item in items.prefix(2) {
                    item.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
                }
                let hideSidebar = focus || requested == .doubleColumn
                if items[0].isCollapsed != hideSidebar { items[0].isCollapsed = hideSidebar }
                if items[1].isCollapsed != focus { items[1].isCollapsed = focus }
                // NSSplitViewController can enlarge a floating window while
                // restoring an item with a preferred width, even with the
                // fixed split view preference. Keep the user's window frame.
                if restoringList, !window.inLiveResize, !window.styleMask.contains(.fullScreen) {
                    split.layoutSubtreeIfNeeded()
                    if window.frame != original { window.setFrame(original, display: true, animate: false) }
                }
                return
            }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        guard view.requested != visibility else { return }
        view.requested = visibility
        view.scheduleLayout()
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List(selection: Binding<SidebarSelection?>(get: { model.sidebar }, set: { if let v = $0 { model.sidebar = v } })) {
            Section {
                row(.scope(.allNotes), "All Notes", "note.text", count: model.counts.allNotes)
                row(.scope(.inbox), "Inbox", "tray", count: model.counts.inbox, drop: { model.move($0, to: nil) })
                row(.scope(.boards), "Boards", "rectangle.3.group", count: model.counts.boards)
                row(.scope(.pinned), "Pinned", "pin", count: model.counts.pinned)
                row(.scope(.favorites), "Favorites", "star", count: model.counts.favorites)
                row(.scope(.recent), "Recents", "clock")
            }
            Section {
                // A sidebar section header merges a button into its static
                // title on macOS. Keep the create control a real AXButton.
                HStack {
                    Text("Notebooks").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondaryInk)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { model.newNotebook() } label: { Image(systemName: "plus").frame(width: 24, height: 24).contentShape(Rectangle()) }
                        .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                        .help("New Notebook (⇧⌘N)").accessibilityLabel("New Notebook")
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Notebook controls")
                .selectionDisabled()
                .listRowSeparator(.hidden)
                let descendants = children
                ForEach(roots) { NotebookRows(model: model, notebook: $0, children: descendants) }
                if model.notebooks.isEmpty {
                    Text("No notebooks yet").font(.system(size: 12)).foregroundStyle(Theme.tertiaryInk)
                        .selectionDisabled().listRowSeparator(.hidden)
                }
            }
            if !model.smartCollections.isEmpty {
                Section {
                    ForEach(model.smartCollections) { collection in
                        Label(collection.name, systemImage: "sparkle.magnifyingglass").tag(SidebarSelection.smart(collection.id))
                            .lineLimit(1).help(collection.name).listRowSeparator(.hidden)
                            .contextMenu { Button("Delete Smart Collection") { model.store.deleteSmartCollection(collection.id) } }
                    }
                } header: {
                    Text("Smart Collections").foregroundStyle(Theme.secondaryInk)
                }
            }
            if !model.tags.isEmpty {
                Section {
                    ForEach(model.tags) { tag in
                        row(.scope(.tag(tag.name)), tag.name, "number", count: tag.count)
                    }
                } header: {
                    Text("Tags").foregroundStyle(Theme.secondaryInk)
                }
            }
            Section {
                row(.scope(.trash), "Trash", "trash", count: model.counts.trash, drop: { model.trash($0) })
                    .contextMenu { Button("Empty Trash…") { model.requestEmptyTrash() }.disabled(model.counts.trash == 0) }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(Theme.sidebar)
        .environment(\.defaultMinListRowHeight, 30)
        .accessibilityLabel("Sidebar")
    }

    private var roots: [Notebook] { model.notebooks.filter { $0.parentID == nil } }
    private var children: [UUID: [Notebook]] { Dictionary(grouping: model.notebooks.filter { $0.parentID != nil }, by: { $0.parentID! }) }

    private func row(_ value: SidebarSelection, _ title: String, _ symbol: String, count: Int = 0, drop: (([UUID]) -> Void)? = nil) -> some View {
        Label(title, systemImage: symbol)
            .lineLimit(1)
            .help(title)
            .modifier(SidebarCount(count: count, selected: model.sidebar == value))
            .tag(value)
            .modifier(ItemDrop(model: model, action: drop))
            .listRowSeparator(.hidden)
    }
}

private struct SidebarCount: ViewModifier {
    let count: Int
    let selected: Bool
    @Environment(\.backgroundProminence) private var prominence

    func body(content: Content) -> some View {
        let color: Color = selected || prominence == .increased ? .primary : Theme.ink
        content.badge(count > 0 ? Text(count, format: .number).font(.callout.weight(.semibold).monospacedDigit()).foregroundStyle(color) : nil)
    }
}

/// Accepts items dragged from the list.
struct ItemDrop: ViewModifier {
    let model: AppModel
    let action: (([UUID]) -> Void)?
    @State private var targeted = false
    func body(content: Content) -> some View {
        if let action {
            content
                .onDrop(of: [itemDragType], isTargeted: $targeted) { providers in
                    guard let provider = providers.first else { return false }
                    provider.loadDataRepresentation(forTypeIdentifier: itemDragType) { data, _ in
                        guard let data, let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) else { return }
                        DispatchQueue.main.async { action(model.ids(for: id)) }
                    }
                    return true
                }
                .listRowBackground(targeted ? RoundedRectangle(cornerRadius: 6).fill(Theme.selection).padding(.horizontal, 8) : nil)
        } else { content }
    }
}

struct NotebookRows: View {
    @ObservedObject var model: AppModel
    let notebook: Notebook
    let children: [UUID: [Notebook]]
    @State private var expanded = true

    var body: some View {
        if let kids = children[notebook.id], !kids.isEmpty {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(kids) { NotebookRows(model: model, notebook: $0, children: children) }
            } label: { label }
            .listRowSeparator(.hidden)
        } else { label }
    }

    private var label: some View {
        NotebookLabel(model: model, notebook: notebook)
            .listRowSeparator(.hidden)
            .modifier(SidebarCount(count: model.counts.perNotebook[notebook.id] ?? 0,
                                   selected: model.sidebar == .scope(.notebook(notebook.id))))
            .tag(SidebarSelection.scope(.notebook(notebook.id)))
            .modifier(ItemDrop(model: model, action: { model.move($0, to: notebook.id) }))
            .contextMenu {
                Button("Rename") { model.renamingNotebook = notebook.id }
                Button("New Notebook Inside") { model.newNotebook(parent: notebook.id) }
                Menu("Move Notebook To") {
                    if notebook.parentID != nil { Button("Top Level") { model.moveNotebook(notebook.id, to: nil) } }
                    let excluded = Set(model.store.descendantNotebookIDs(of: notebook.id))
                    ForEach(model.notebooks.filter { !excluded.contains($0.id) }) { parent in
                        Button(model.notebookPath(parent.id)) { model.moveNotebook(notebook.id, to: parent.id) }
                            .disabled(parent.id == notebook.parentID)
                    }
                }
                Divider()
                Button("Delete Notebook…") { model.confirmDeleteNotebook = notebook }
            }
    }
}

struct NotebookLabel: View {
    @ObservedObject var model: AppModel
    let notebook: Notebook
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        if model.renamingNotebook == notebook.id {
            HStack(spacing: 6) {
                Image(systemName: "book.closed").foregroundStyle(Theme.accent)
                TextField("Notebook name", text: $draft)
                    .textFieldStyle(.plain).focused($focused)
                    .accessibilityLabel("Notebook name")
                    .onSubmit { commit() }
                    .onExitCommand { model.renamingNotebook = nil }
                    .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
                    .onAppear { draft = notebook.name; DispatchQueue.main.async { focused = true } }
            }
        } else {
            Label(notebook.name, systemImage: notebook.isSample ? "book" : "book.closed")
                .lineLimit(1)
                .help(notebook.isSample ? "Example content. Delete this notebook whenever you like." : notebook.name)
        }
    }

    private func commit() {
        guard model.renamingNotebook == notebook.id else { return }
        model.renameNotebook(notebook.id, to: draft)
        model.renamingNotebook = nil
    }
}

// MARK: - Item list

struct ItemListView: View {
    @ObservedObject var model: AppModel
    @EnvironmentObject private var services: AppServices
    @Environment(\.openWindow) private var openWindow
    @FocusState private var searchFocus: Bool
    @FocusState private var listFocus: Bool
    @State private var savingCollection = false
    @State private var collectionName = ""
    @State private var fileDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.separator)
            content
            if model.canShowMore {
                Divider()
                Button("Show More") { model.showMore() }
                    .accessibilityValue("\(model.displayedItems.count) of \(model.sectionTotal) shown")
                    .padding(.vertical, 8)
            }
        }
        .background(Theme.list)
        .onChange(of: model.searchFocused, initial: true) { _, value in
            if value { searchFocus = true; model.searchFocused = false }
        }
        .task(id: model.listFocusRequest) {
            guard model.listFocusRequest else { return }
            // The list may just have replaced an empty state, or been
            // expanded from the detail-only split view in the same change.
            searchFocus = false
            listFocus = false
            await Task.yield()
            guard !Task.isCancelled else { return }
            listFocus = true
            model.listFocusRequest = false
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $fileDropTargeted) { providers in
            let receive = model.fileDropReceiver()
            var urls = [URL?](repeating: nil, count: providers.count)
            let group = DispatchGroup()
            for (index, p) in providers.enumerated() {
                group.enter()
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    DispatchQueue.main.async {
                        if let url, url.isFileURL { urls[index] = url }
                        group.leave()
                    }
                }
            }
            group.notify(queue: .main) {
                let files = urls.compactMap { $0 }
                guard files.count == providers.count else {
                    services.report(StorageError("file_drop", "Some files couldn’t be read. Nothing was added. Drop the files again or use File › Add Files as New Note."))
                    return
                }
                receive(files)
            }
            return true
        }
        .overlay { if fileDropTargeted { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent, lineWidth: 2).padding(4).allowsHitTesting(false) } }
    }

    private var header: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.tertiaryInk).accessibilityHidden(true)
                TextField(searchPrompt, text: $model.searchText)
                    .textFieldStyle(.plain).focused($searchFocus)
                    .onSubmit { model.openSearchResult() }
                    .onExitCommand {
                        model.clearSearch()
                        searchFocus = false
                        if let id = model.openID { model.requestWritingFocus(on: id) }
                    }
                    .accessibilityLabel(searchPrompt)
                if model.isSearching {
                    Button { model.clearSearch() } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 22, height: 24).contentShape(Rectangle())
                    }
                        .buttonStyle(.plain).foregroundStyle(Theme.tertiaryInk).help("Clear search").accessibilityLabel("Clear search")
                }
            }
            .padding(.leading, 9).padding(.trailing, 5).frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 7)
                .strokeBorder(searchFocus ? Color.accentColor : Theme.separator, lineWidth: searchFocus ? 2 : 1)
                .allowsHitTesting(false))

            HStack(spacing: 4) {
                Text(sectionSummary)
                    .font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryInk).lineLimit(1)
                Spacer()
                if model.isTrash, !model.isSearching, model.counts.trash > 0 {
                    Button("Empty…") { model.requestEmptyTrash() }.controlSize(.small).help("Delete everything in the Trash for good")
                }
                // Filters can start a search without any text. Trash only
                // searches live items, so keep its idle toolbar unambiguous.
                if !model.isTrash || model.isSearching { filters }
                if !model.isSearching {
                    Menu {
                        Picker("Sort By", selection: $model.sort) {
                            ForEach(ItemSort.allCases, id: \.self) { Text($0.label).tag($0) }
                        }.pickerStyle(.inline)
                    } label: {
                        Image(systemName: "arrow.up.arrow.down").frame(width: 24, height: 24)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Sort").accessibilityLabel("Sort").accessibilityValue(model.sort.label)
                    .disabled(model.currentScope == nil)
                }
                Button { model.viewMode = model.viewMode == .list ? .grid : .list } label: {
                    Image(systemName: model.viewMode == .list ? "square.grid.2x2" : "list.bullet")
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(model.viewMode == .list ? "Show as grid" : "Show as list")
                .accessibilityLabel(model.viewMode == .list ? "Show as grid" : "Show as list")
            }
            .foregroundStyle(Theme.secondaryInk)
            .frame(height: 24)
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 5)
    }

    private var searchPrompt: String {
        supportsScopedSearch && !model.searchEverywhere ? "Search \(model.scopeTitle)" : "Search all notes"
    }

    private var sectionSummary: String {
        if model.searching { return "Searching…" }
        if model.searchFailed { return "Search failed" }
        if model.canShowMore { return "\(model.displayedItems.count) of \(model.sectionTotal)" }
        guard model.isSearching, let hits = model.hits else {
            let n = model.sectionTotal
            return "\(n) item\(n == 1 ? "" : "s")"
        }
        if hits.isEmpty, filterCount > 0 { return filterCount == 1 ? "1 filter" : "\(filterCount) filters" }
        return hits.isEmpty ? "No results" : "\(hits.count) result\(hits.count == 1 ? "" : "s")"
    }

    private var supportsScopedSearch: Bool {
        switch model.currentScope {
        case .notebook, .inbox, .favorites, .pinned, .boards, .tag: return true
        default: return false
        }
    }

    private var filterCount: Int { model.filterCount }

    private var filterHelp: String {
        if filterCount > 0 { return "Filter results (\(filterCount) active)" }
        if model.isSearching { return "Filter results" }
        return supportsScopedSearch && !model.searchEverywhere
            ? "Filter \(model.scopeTitle)" : "Filter all notes and boards"
    }

    private var filters: some View {
        HStack(spacing: 4) {
            if supportsScopedSearch {
                Menu {
                    Picker("Search scope", selection: $model.searchEverywhere) {
                        Text("Everywhere").tag(true)
                        Text(model.scopeTitle).tag(false)
                    }.pickerStyle(.inline)
                } label: {
                    Label(model.searchEverywhere ? "Everywhere" : model.scopeTitle,
                          systemImage: model.searchEverywhere ? "globe" : "scope")
                        .labelStyle(.iconOnly).frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Search scope")
                .accessibilityValue(model.searchEverywhere ? "Everywhere" : model.scopeTitle)
                .help(model.searchEverywhere ? "Search everywhere" : "Searching \(model.scopeTitle)")
            }
            Menu {
                Picker("Kind", selection: Binding(get: { model.effectiveKind }, set: { model.filterKind = $0 })) {
                    Text("Any Kind").tag(ItemKind?.none)
                    Text("Notes").tag(ItemKind?.some(.note))
                    Text("Boards").tag(ItemKind?.some(.board))
                }.disabled(model.kindLocked)
                Picker("Edited", selection: $model.filterEdited) {
                    ForEach(EditedWithin.allCases) { option in Text(option.label).tag(option) }
                }
                Toggle("Has attachments", isOn: $model.filterHasMedia)
                if filterCount > 0 {
                    Divider()
                    Button("Reset Filters") { model.resetFilters() }
                }
            } label: {
                Image(systemName: filterCount == 0 ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    .foregroundStyle(filterCount == 0 ? Theme.secondaryInk : Theme.accent)
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(filterHelp).accessibilityHint(filterHelp)
            .accessibilityLabel("Search filters").accessibilityValue("\(filterCount) active")
            if model.isSearching { saveSearchButton }
        }
    }

    private var saveSearchButton: some View {
        Button { collectionName = model.searchText; savingCollection = true } label: {
            Label("Save Search", systemImage: "bookmark").labelStyle(.iconOnly)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Save this search as a Smart Collection in the sidebar")
        .popover(isPresented: $savingCollection) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Save as Smart Collection").font(.headline)
                TextField("Name", text: $collectionName).textFieldStyle(.roundedBorder).frame(width: 220)
                    .onSubmit { saveCollection() }
                HStack {
                    Button("Cancel") { savingCollection = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Save") { saveCollection() }.keyboardShortcut(.defaultAction)
                }
            }.padding(14)
        }
    }

    private func saveCollection() {
        savingCollection = false
        model.saveSearchAsCollection(named: collectionName)
    }

    @ViewBuilder private var content: some View {
        let rows = model.displayedItems
        if model.searchFailed && !model.searching {
            EmptyStateView(symbol: "exclamationmark.triangle", title: "Search failed",
                           message: "Couldn’t load these results. Your search is still here.",
                           actionTitle: "Try Again") { model.runSearch() }
        } else if model.searching && (model.hits?.isEmpty ?? true) {
            // Keep the search status in the header. Do not flash a spinner or
            // the previous empty state between short, asynchronous lookups.
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty {
            emptyState
        } else if model.viewMode == .grid {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 152, maximum: 220), spacing: 12)], spacing: 12) {
                    ForEach(rows) { item in
                        ItemCard(model: model, item: item, selected: model.selection.contains(item.id), action: { tapCard(item.id) })
                            .contextMenu { ItemMenu(model: model, ids: model.ids(for: item.id), openWindow: { openWindow(value: $0) }, card: item) }
                            .onDrag { dragProvider(item) }
                    }
                }
                .padding(12)
            }
            .focusable()
            .focused($listFocus)
            .onDeleteCommand(perform: requestDelete)
            .accessibilityLabel("Notes and boards grid")
        } else {
            List(selection: $model.selection) {
                ForEach(rows) { item in
                    ItemRow(model: model, item: item, snippet: model.snippets[item.id], showNotebook: showsNotebook, notebookName: showsNotebook ? notebookName(item) : "")
                        .tag(item.id)
                        .listRowSeparatorTint(Theme.separator)
                        .onDrag { dragProvider(item) }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .focused($listFocus)
            .contextMenu(forSelectionType: UUID.self) { ids in
                if !ids.isEmpty { ItemMenu(model: model, ids: Array(ids), openWindow: { openWindow(value: $0) }) }
            } primaryAction: { ids in if let id = ids.first, ids.count == 1 { openWindow(value: id) } }
            .onDeleteCommand(perform: requestDelete)
            .accessibilityLabel("Notes and boards")
        }
    }

    private var showsNotebook: Bool { if case .notebook = model.currentScope, !model.isSearching { return false } else { return true } }
    private func notebookName(_ item: ItemSummary) -> String {
        guard let id = item.notebookID else { return "Inbox" }
        return model.notebookPath(id)
    }

    func requestDelete() {
        guard model.isTrash && !model.isSearching else { model.trashSelection(); return }
        guard !model.selection.isEmpty else { return }
        model.requestPermanentDelete(Array(model.selection))
    }

    private func tapCard(_ id: UUID) {
        if NSEvent.modifierFlags.contains(.command) {
            var visible = model.selection.intersection(model.displayedIDs)
            if !visible.insert(id).inserted { visible.remove(id) }
            model.selection = visible
        } else { model.selection = [id] }
    }

    private func dragProvider(_ item: ItemSummary) -> NSItemProvider {
        let provider = NSItemProvider()
        let payload = Data(item.id.uuidString.utf8)
        provider.registerDataRepresentation(forTypeIdentifier: itemDragType, visibility: .ownProcess) { completion in completion(payload, nil); return nil }
        provider.suggestedName = item.displayTitle
        return provider
    }

    @ViewBuilder private var emptyState: some View {
        if filterCount > 0 {
            EmptyStateView(symbol: "line.3.horizontal.decrease.circle", title: "No matches",
                           message: filterCount == 1 && model.filterHasMedia
                            ? "Only items with attachments are included."
                            : "Try searching without the current filters.",
                           actionTitle: "Reset Filters") { model.resetFilters() }
        } else if model.isSearching && supportsScopedSearch && !model.searchEverywhere {
            EmptyStateView(symbol: "magnifyingglass", title: "No matches here",
                           message: "Look outside this selection without changing your search.",
                           actionTitle: "Search All Notes") { model.searchEverywhere = true }
        } else if model.isSearching {
            EmptyStateView(symbol: "magnifyingglass", title: "No results", message: "Try a shorter phrase or a different spelling.",
                           actionTitle: "Clear Search") { model.clearSearch() }
        } else {
            switch model.currentScope {
            case .trash: EmptyStateView(symbol: "trash", title: "Trash is empty", message: "Deleted notes and boards wait here until you remove them for good.")
            case .inbox: EmptyStateView(symbol: "tray", title: "Inbox is empty", message: "Quick captures land here. Accepted notes go to the destination shown in their preview.")
            case .favorites: EmptyStateView(symbol: "star", title: "No favorites yet", message: "Mark a note as a favorite to keep it close.")
            case .pinned: EmptyStateView(symbol: "pin", title: "No pinned items", message: "Choose Pin from the Item menu to keep a note or board here.")
            case .boards: EmptyStateView(symbol: "rectangle.3.group", title: "No boards yet", message: "Boards are open canvases for brainstorming.", actionTitle: "New Board") { model.showTemplateChooser = true }
            case .none: EmptyStateView(symbol: "sparkle.magnifyingglass", title: "Nothing matches", message: "This smart collection has no matching items right now.")
            default: EmptyStateView(symbol: "note.text", title: "No notes here yet", message: "Start writing, or drop files here to keep them.", actionTitle: "New Note") { model.newNote() }
            }
        }
    }
}

extension ItemSummary {
    /// An optional name stays optional. Keep the first paragraph useful in the
    /// list without writing a generated title into the note or exported files.
    var listHeading: String {
        guard kind == .note, title.isEmpty, !excerpt.isEmpty else { return displayTitle }
        let first = excerpt.components(separatedBy: "  ").first ?? excerpt
        return first.count > 72 ? String(first.prefix(72)) + "…" : first
    }

    var listPreview: String {
        guard kind == .note, title.isEmpty else { return excerpt }
        let first = excerpt.components(separatedBy: "  ").first ?? excerpt
        return excerpt.dropFirst(min(72, first.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A match that covers the heading belongs on that line. Keep the
/// ordinary preview below it instead of printing the same title twice.
private struct SearchMatch {
    let title: Text
    let preview: Text?

    /// Turns the store's match markers into emphasized text.
    init?(_ snippet: String?, heading: String) {
        guard let snippet, snippet.contains(SearchHit.markStart) else { return nil }
        var result = AttributedString()
        var buffer = "", marking = false
        func flush() {
            guard !buffer.isEmpty else { return }
            var part = AttributedString(buffer)
            if marking {
                part.inlinePresentationIntent = .stronglyEmphasized
                part.foregroundColor = Theme.ink
                part.backgroundColor = Theme.highlight
            }
            result.append(part); buffer = ""
        }
        for ch in snippet {
            if ch == SearchHit.markStart { flush(); marking = true }
            else if ch == SearchHit.markEnd { flush(); marking = false }
            else { buffer.append(ch == "\n" ? " " : ch) }
        }
        flush()
        if String(result.characters) == heading {
            title = Text(result)
            preview = nil
        } else {
            title = Text(heading)
            preview = Text(result)
        }
    }
}

struct ItemRow: View {
    @ObservedObject var model: AppModel
    let item: ItemSummary
    let snippet: String?
    let showNotebook: Bool
    let notebookName: String
    @State private var draftTitle = ""
    @FocusState private var renameFocused: Bool

    @Environment(\.backgroundProminence) private var prominence

    // Use the same adaptive foreground as the title for both inactive
    // selection gray and the focused system accent.
    private var selected: Bool { prominence == .increased || model.selection.contains(item.id) }

    var body: some View {
        let heading = item.listHeading
        let match = SearchMatch(snippet, heading: heading)
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if item.kind == .board { Image(systemName: "rectangle.3.group").font(.system(size: 11)).foregroundStyle(selected ? Color.primary : Theme.accent).accessibilityLabel("Board") }
                    if model.renamingItem == item.id {
                        TextField("Untitled", text: $draftTitle)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13, weight: .semibold))
                            .focused($renameFocused)
                            .onAppear { draftTitle = item.title; DispatchQueue.main.async { renameFocused = true } }
                            .onSubmit { commitRename() }
                            .onExitCommand { model.renamingItem = nil }
                            .onChange(of: renameFocused) { _, focused in if !focused { commitRename() } }
                            .accessibilityLabel("Rename \(item.displayTitle)")
                    } else {
                        (match?.title ?? Text(heading)).font(.headline).foregroundStyle(.primary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if item.isPinned { Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(selected ? Color.primary : Theme.tertiaryInk).accessibilityLabel("Pinned") }
                    if item.isFavorite { Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(selected ? Color.primary : Theme.gold).accessibilityLabel("Favorite") }
                }
                if let preview = match?.preview { preview.font(.system(size: 12)).foregroundStyle(selected ? Color.primary : Theme.secondaryInk).lineLimit(3) }
                else if !item.listPreview.isEmpty { Text(item.listPreview).font(.callout).foregroundStyle(selected ? Color.primary : Theme.secondaryInk).lineLimit(2) }
                RowMetadata(date: Self.dateText(item.trashedAt ?? item.modifiedAt),
                            notebook: showNotebook ? notebookName : "", tags: item.tags,
                            fromAgent: item.provenance == .agent, selected: selected)
            }
            if let id = item.thumbnailAttachmentID { AttachmentThumbnail(attachmentID: id, size: 52) }
        }
        .padding(.horizontal, 4).padding(.vertical, 7)
        .accessibilityElement(children: model.renamingItem == item.id ? .contain : .combine)
    }

    private func commitRename() {
        guard model.renamingItem == item.id else { return }
        model.renameItem(item.id, to: draftTitle)
        model.renamingItem = nil
    }

    static func dateText(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

/// Keep the date intact and collapse tags before shortening a folder path.
private struct RowMetadata: View {
    let date: String
    let notebook: String
    let tags: [String]
    let fromAgent: Bool
    let selected: Bool

    var body: some View {
        HStack(spacing: 5) {
            Text(date).fixedSize()
            if fromAgent { Image(systemName: "sparkles").accessibilityLabel("From an agent") }
            if !notebook.isEmpty {
                Text("·").accessibilityHidden(true)
                Text(notebook).truncationMode(.middle).help(notebook)
            }
            if !tags.isEmpty {
                ViewThatFits(in: .horizontal) {
                    if tags.count <= 2 {
                        Text(tags.map { "#" + $0 }.joined(separator: "  ")).fixedSize()
                    }
                    Label("\(tags.count)", systemImage: "tag").fixedSize()
                }
                .help(tags.joined(separator: ", "))
                .accessibilityLabel("Tags, \(tags.joined(separator: ", "))")
            }
        }
        .lineLimit(1)
        .font(.system(size: 11))
        .foregroundStyle(selected ? Color.primary : Theme.tertiaryInk)
    }
}

struct ItemCard: View {
    @ObservedObject var model: AppModel
    let item: ItemSummary
    let selected: Bool
    let action: () -> Void
    @State private var draftTitle = ""
    @FocusState private var renameFocused: Bool

    var body: some View {
        let heading = item.listHeading
        let match = SearchMatch(model.snippets[item.id], heading: heading)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.paper)
                    if let id = item.thumbnailAttachmentID {
                        VStack(spacing: 0) {
                            AttachmentThumbnail(attachmentID: id, size: nil)
                            if let preview = match?.preview {
                                thumbnailExcerpt(preview)
                                    .font(.callout).foregroundStyle(Theme.secondaryInk)
                                    .lineLimit(2).multilineTextAlignment(.leading)
                                    .padding(.horizontal, 7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .frame(height: 44)
                            }
                        }
                    } else if let preview = match?.preview {
                        preview.font(.callout).foregroundStyle(Theme.secondaryInk).padding(9)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    else if item.kind == .board { Image(systemName: "rectangle.3.group").font(.system(size: 28, weight: .light)).foregroundStyle(Theme.gold) }
                    else if item.excerpt.isEmpty { Image(systemName: "note.text").font(.title2).foregroundStyle(Theme.tertiaryInk) }
                    else { Text(item.listPreview.isEmpty ? item.excerpt : item.listPreview).font(.callout).foregroundStyle(Theme.secondaryInk).padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading) }
                }
                .frame(height: 112).clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
                HStack(spacing: 4) {
                    if model.renamingItem == item.id {
                        TextField("Untitled", text: $draftTitle)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, weight: .semibold))
                            .focused($renameFocused)
                            .onAppear { draftTitle = item.title; DispatchQueue.main.async { renameFocused = true } }
                            .onSubmit { commitRename() }
                            .onExitCommand { model.renamingItem = nil }
                            .onChange(of: renameFocused) { _, focused in if !focused { commitRename() } }
                    } else {
                        (match?.title ?? Text(heading)).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if item.isPinned { Image(systemName: "pin.fill").font(.system(size: 8.5)).foregroundStyle(Theme.tertiaryInk).accessibilityLabel("Pinned") }
                    if item.isFavorite { Image(systemName: "star.fill").font(.system(size: 8.5)).foregroundStyle(Theme.gold).accessibilityLabel("Favorite") }
                }
                Text(ItemRow.dateText(item.trashedAt ?? item.modifiedAt)).font(.caption).foregroundStyle(Theme.tertiaryInk)
            }
            .padding(9)
            .background(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(selected ? Theme.accent : Theme.separator, lineWidth: selected ? 2 : 0.75))
            .shadow(color: .black.opacity(selected ? 0.10 : 0.04), radius: selected ? 8 : 3, y: 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: model.renamingItem == item.id ? .contain : .combine)
        .accessibilityLabel("\(item.kind == .board ? "Board" : "Note"): \(heading), \(ItemRow.dateText(item.trashedAt ?? item.modifiedAt))\(item.isFavorite ? ", favorite" : "")\(item.isPinned ? ", pinned" : "")")
        .accessibilityValue(match?.preview ?? Text(""))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    // Keep the first hit inside two lines even when the store returns a long
    // lead-in. The accessibility value above retains the complete excerpt.
    private func thumbnailExcerpt(_ preview: Text) -> Text {
        guard let snippet = model.snippets[item.id],
              let start = snippet.firstIndex(of: SearchHit.markStart),
              snippet[..<start].count > 12 else { return preview }
        let context = snippet[..<start].suffix(12).drop(while: { !$0.isWhitespace })
        let shortened = "…\(context)\(snippet[start...])"
        return SearchMatch(shortened, heading: "")?.preview ?? preview
    }

    private func commitRename() {
        guard model.renamingItem == item.id else { return }
        model.renameItem(item.id, to: draftTitle)
        model.renamingItem = nil
    }
}

struct AttachmentThumbnail: View {
    @EnvironmentObject private var services: AppServices
    let attachmentID: UUID
    let size: CGFloat?
    @State private var image: NSImage?
    @State private var isVideo = false
    @State private var is4K = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            // Decoded image proportions must never change the grid's cell width.
            Rectangle().fill(Theme.separator.opacity(0.45))
                .overlay {
                    if let image { Image(nsImage: image).resizable().scaledToFill() }
                }
            if isVideo {
                HStack(spacing: 2) {
                    Image(systemName: "play.fill").font(.system(size: 7))
                    if is4K { Text("4K").font(.system(size: 7.5, weight: .bold)) }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 4).padding(.vertical, 2)
                .background(.black.opacity(0.65), in: Capsule())
                .padding(4)
            }
        }
        .frame(width: size, height: size)
        .frame(maxWidth: size == nil ? .infinity : nil, maxHeight: size == nil ? .infinity : nil)
        .clipShape(RoundedRectangle(cornerRadius: size == nil ? 8 : 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size == nil ? 8 : 7, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .accessibilityHidden(true)
        .task(id: "\(attachmentID)-\(services.attachmentRevisions[attachmentID] ?? 0)") {
            image = nil
            isVideo = false
            is4K = false
            if let a = services.store.attachment(attachmentID) {
                isVideo = a.category == .video
                is4K = MediaInspector.resolutionBadge(width: a.pixelWidth, height: a.pixelHeight) == "4K"
                if let cached = services.thumbnails.cached(attachmentID, maxPixel: 320) { image = cached; return }
                let thumbnail = await services.thumbnails.thumbnail(for: a, maxPixel: 320)
                if !Task.isCancelled { image = thumbnail }
            }
        }
    }
}

/// The title and the write share one snapshot. Repeating a command before
/// the next list refresh must not reverse the action the user saw.
struct SelectionCommands: Equatable {
    let ids: [UUID]
    private let makeFavorite: Bool
    private let pin: Bool

    var favoriteTitle: String { makeFavorite ? "Favorite" : "Remove from Favorites" }
    var pinTitle: String { pin ? "Pin to Top" : "Unpin" }

    init(rows: [ItemSummary]) {
        ids = rows.map(\.id)
        makeFavorite = rows.isEmpty || !rows.allSatisfy(\.isFavorite)
        pin = rows.isEmpty || !rows.allSatisfy(\.isPinned)
    }

    @MainActor func applyFavorite(to services: AppServices) {
        services.changeItems(ids, .favorite(makeFavorite))
    }

    @MainActor func applyPin(to services: AppServices) {
        services.changeItems(ids, .pin(pin))
    }
}

struct ItemMenu: View {
    @ObservedObject var model: AppModel
    let ids: [UUID]
    let openWindow: (UUID) -> Void
    var card: ItemSummary?

    private var commands: SelectionCommands {
        if ids.count == 1, let card, card.id == ids.first { return SelectionCommands(rows: [card]) }
        let targets = Set(ids)
        return SelectionCommands(rows: model.displayedItems.filter { targets.contains($0.id) })
    }

    var body: some View {
        if model.isTrash && !model.isSearching {
            Button("Restore") { model.restore(ids) }
            Button("Delete Permanently…") { model.requestPermanentDelete(ids) }
        } else {
            if ids.count == 1, let id = ids.first {
                Button("Open in New Window") { openWindow(id) }
                Button("Rename") { model.renamingItem = id }
                Button("Duplicate") { model.duplicate(id) }
                Button("Copy Link") { model.copyLink(id) }
                Divider()
            }
            let selection = commands
            Button(selection.favoriteTitle) { selection.applyFavorite(to: model.services) }
                .disabled(selection.ids.count != ids.count)
            Button(selection.pinTitle) { selection.applyPin(to: model.services) }
                .disabled(selection.ids.count != ids.count)
            Menu("Move To") {
                Button("Inbox") { model.move(ids, to: nil) }
                Divider()
                ForEach(model.notebooks) { nb in Button(model.notebookPath(nb.id)) { model.move(ids, to: nb.id) } }
            }
            Menu("Export") {
                Button("Markdown…") { model.export(ids, format: .markdown) }
                Button("Plain Text…") { model.export(ids, format: .plainText) }
            }
            Divider()
            Button("Move to Trash") { model.trashFromMenu(ids) }
                .disabled(model.searching || model.searchFailed || selection.ids.count != ids.count)
        }
    }
}

struct MultiSelectionView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let commands = SelectionCommands(rows: model.selectedRows)
        VStack(spacing: 14) {
            Image(systemName: "square.stack").font(.system(size: 34, weight: .light)).foregroundStyle(Theme.gold)
                .accessibilityHidden(true)
            Text("\(model.selection.count) items selected").font(.title3.weight(.semibold)).foregroundStyle(Theme.ink)
            ViewThatFits(in: .horizontal) {
                HStack { buttons(commands) }.fixedSize()
                VStack(spacing: 10) { buttons(commands) }
            }
            .disabled(model.searching || commands.ids.count != model.selection.count)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func buttons(_ commands: SelectionCommands) -> some View {
        if model.isTrash && !model.isSearching {
            Button("Restore") { model.restore(commands.ids) }
            Button("Delete Permanently…") { model.requestPermanentDelete(commands.ids) }
        } else {
            Button(commands.favoriteTitle) { commands.applyFavorite(to: model.services) }
            Button("Export as Markdown…") { model.export(commands.ids, format: .markdown) }
            Button("Move to Trash") { model.trashFromMenu(commands.ids) }
        }
    }
}

// MARK: - Overlays

struct BannerView: View {
    @EnvironmentObject private var services: AppServices
    var body: some View {
        if let banner = services.banner {
            HStack(spacing: 10) {
                Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(banner.isError ? Theme.danger : Theme.success)
                Text(banner.message).font(.system(size: 12.5)).foregroundStyle(Theme.ink).lineLimit(3)
                if let title = banner.actionTitle, let action = services.bannerAction {
                    Button(title, action: action).controlSize(.small)
                }
                Button { if services.banner?.id == banner.id { services.banner = nil } } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(Theme.tertiaryInk).accessibilityLabel("Dismiss message")
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card).shadow(color: .black.opacity(0.18), radius: 10, y: 3))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.separator))
            .frame(maxWidth: 520)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .transition(.opacity)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(banner.isError ? "Problem" : "Notice")
        }
    }
}

struct ImportProgressView: View {
    @EnvironmentObject private var services: AppServices
    var body: some View {
        let active = services.importJobs.filter { !$0.isFinished }
        FloatingStorageProgress(job: services.storageJob)
        ForEach(services.exportJobs) { job in
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityLabel(job.label)
                Text(job.label)
                Button("Cancel") { job.cancellation.value = true }
                    .controlSize(.small).accessibilityLabel("Cancel export")
            }
            .padding(12).background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.separator))
        }
        if !active.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(active.count == 1 ? "Importing" : "\(active.count) imports").font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    Button(active.count == 1 ? "Cancel" : "Cancel All") { services.cancelImports() }
                        .controlSize(.small).accessibilityLabel(active.count == 1 ? "Cancel import" : "Cancel all imports")
                }
                ForEach(active.prefix(3)) { job in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.count > 1 ? "\(job.position) of \(job.count) · \(job.filename)" : job.filename)
                            .font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle)
                        if job.count == 0 || job.progress == 1 {
                            ProgressView().controlSize(.small).accessibilityLabel(job.count == 0 ? "Preparing import" : "Checking file")
                        } else {
                            ProgressView(value: job.progress).controlSize(.small)
                                .accessibilityLabel("Adding \(job.filename)").accessibilityValue("\(Int(job.progress * 100)) percent")
                        }
                    }
                }
            }
            .padding(12).frame(width: 260)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card).shadow(color: .black.opacity(0.18), radius: 10, y: 3))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.separator))
        } else if services.indexingRemaining > 0 {
            StatusPill(symbol: "text.viewfinder", text: "Reading text in \(services.indexingRemaining) attachment\(services.indexingRemaining == 1 ? "" : "s")…")
        }
    }
}

struct WelcomeCard: View {
    var dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Welcome to ShadowNotes").font(.system(size: 16, weight: .semibold, design: .serif)).foregroundStyle(Theme.ink)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(Theme.tertiaryInk).accessibilityLabel("Close welcome")
            }
            tip("square.and.pencil", "Just start typing. Notes save themselves.")
            tip("paperclip", "Drop in images, audio, video, PDFs or any file.")
            tip("rectangle.3.group", "Press ⌥⌘N for a board when you want to brainstorm.")
            tip("lock", "Notes stay on this Mac by default. Agents you connect may send shared content online.")
            HStack {
                Text("For examples, choose Settings → General → Add Sample Notebook.").font(.system(size: 11)).foregroundStyle(Theme.tertiaryInk)
                Spacer()
                Button("Got It") { dismiss() }
            }
        }
        .padding(16).frame(width: 340)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.card).shadow(color: .black.opacity(0.2), radius: 14, y: 4))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.separator))
    }
    private func tip(_ symbol: String, _ text: String) -> some View {
        Label { Text(text).font(.system(size: 12.5)).foregroundStyle(Theme.secondaryInk) } icon: { Image(systemName: symbol).foregroundStyle(Theme.accent).frame(width: 18) }
    }
}

struct TemplateChooser: View {
    @Environment(\.dismiss) private var dismiss
    var choose: (BoardTemplate) -> Void
    @State private var selected: BoardTemplate = .blank

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Board").font(.title2.weight(.semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                ForEach(BoardTemplate.allCases) { template in
                    Button { selected = template } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Image(systemName: template.symbol).font(.system(size: 20))
                                Spacer()
                                if selected == template { Image(systemName: "checkmark.circle.fill") }
                            }.foregroundStyle(Color.accentColor)
                            Text(template.label).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink)
                            Text(template.summary).font(.callout).foregroundStyle(.secondary).lineLimit(3, reservesSpace: true).multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                        .background(RoundedRectangle(cornerRadius: 9).fill(Theme.card))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(selected == template ? Color.accentColor : Theme.separator, lineWidth: selected == template ? 2 : 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(template.label)
                    .accessibilityHint(template.summary)
                    .accessibilityAddTraits(selected == template ? .isSelected : [])
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { dismiss(); choose(selected) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 540)
    }
}

struct ShortcutsView: View {
    @Environment(\.dismiss) private var dismiss
    static let groups: [(String, [(String, String)])] = [
        ("Everywhere", [("⌘N", "New note"), ("⌥⌘N", "New board"), ("⇧⌘N", "New notebook"), ("⌃⌘N", "Quick capture"), ("⌃⌘E", "Expand or collapse note"), ("⌥⌘F", "Search all notes"),
                        ("⌃⌘L", "Focus notes and boards"), ("⌃⌘T", "Show Trash"), ("⇧⌘R", "Restore from Trash"),
                        ("⌃⌘S", "Show or hide the sidebar"), ("⌘,", "Settings"), ("⇧⌘A", "Agent suggestions"), ("⌘/", "This list")]),
        ("Notes", [("⇧⌘T", "Edit the title (or ↑ from the first line)"), ("⌘F", "Find in this note"), ("⇧⌘F", "Find and replace"), ("⌘G  ⇧⌘G", "Next and previous match"),
                   ("⇧⌘V", "Paste and match style"), ("⌥⇧⌘V", "Paste Markdown as formatted text"), ("⌘B  ⌘I  ⌘U", "Bold, italic, underline"), ("⇧⌘H", "Highlight"), ("⌘K", "Add link"),
                   ("⌥⌘1 – 3", "Headings"), ("⌥⌘0", "Plain text"), ("⇧⌘7  ⇧⌘8", "Numbered, bulleted list"), ("⇧⌘L", "Checklist"), ("⇧⌘↩", "Toggle checklist item"),
                   ("⇥  ⇧⇥", "Indent, outdent list item"), ("#, -, 1., [ ], >  then Space", "Start a heading, list, checklist or quote"), ("⇧⌘K", "Add files")]),
        ("Boards", [("⇧⌘T", "Edit the board title"), ("Double-click", "New card"), ("⌘-scroll or pinch", "Zoom"), ("Space-drag or scroll", "Pan"), ("⌘1", "Zoom to fit"), ("⌘0", "Actual size"), ("↩", "New card, or edit the selected one"), ("⇥", "Select the next card"), ("Arrow keys", "Move the selection"),
                    ("⌥⇥", "Extend selection"), ("⌥Arrow keys", "Resize selected cards"), ("Esc", "Cancel drag or clear selection"),
                    ("C  ⇧C", "Next or previous connection"),
                    ("⌘L", "Connect selected cards"), ("⌘D", "Duplicate"), ("⌫", "Delete selection")]),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keyboard Shortcuts").font(.system(size: 18, weight: .semibold, design: .serif))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Self.groups, id: \.0) { group in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(group.0).sectionLabelStyle()
                            ForEach(group.1, id: \.0) { pair in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(pair.0).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.ink).frame(width: 210, alignment: .leading)
                                    Text(pair.1).font(.system(size: 12.5)).foregroundStyle(Theme.secondaryInk)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20).frame(width: 520, height: 520)
    }
}
