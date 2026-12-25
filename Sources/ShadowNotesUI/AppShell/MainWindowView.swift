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
    @SceneStorage("sidebar") private var savedSidebar = "all"
    @SceneStorage("openItem") private var savedOpen = ""
    @SceneStorage("viewMode") private var savedViewMode = "list"
    @SceneStorage("sort") private var savedSort = "updated"
    @SceneStorage("columns") private var savedColumns = "all"
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var window: NSWindow?
    @State private var previewAttachmentID: UUID?
    @State private var restored = false
    @State private var showWelcome = !Preferences.welcomeDismissed

    init(model: @autoclosure @escaping () -> AppModel) { _model = StateObject(wrappedValue: model()) }

    var body: some View {
        decorated
            .onAppear { restore() }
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
            .focusedSceneValue(\.appServices, services)
            .focusedSceneValue(\.activeItemID, model.openID)
            .focusedSceneValue(\.activeItemKind, model.openKind)
            .focusedSceneValue(\.activeItemIsTrashed, model.isTrash && !model.isSearching)
    }

    private func saveColumns(_ value: NavigationSplitViewVisibility) {
        if value == .all { savedColumns = "all" } else if value == .doubleColumn { savedColumns = "double" } else { savedColumns = "detail" }
    }

    private func handle(_ note: Notification) {
        guard let raw = note.userInfo?["command"] as? String, let command = AppCommand(rawValue: raw) else { return }
        guard window?.isKeyWindow == true || (NSApp.keyWindow == nil && window?.isMainWindow == true) else { return }
        run(command)
    }

    private var windowTitle: String {
        if let id = model.openID, let item = services.store.item(id) { return item.displayTitle }
        return model.scopeTitle
    }

    private var decorated: some View {
        NavigationSplitView(columnVisibility: $columns) {
            SidebarView(model: model)
                .navigationSplitViewColumnWidth(min: 185, ideal: 220, max: 300)
        } content: {
            ItemListView(model: model)
                .navigationSplitViewColumnWidth(min: 250, ideal: 310, max: 440)
        } detail: {
            workspace
        }
        .navigationTitle(windowTitle)
        .navigationSubtitle(model.openID != nil ? model.scopeTitle : "")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    columns = (columns == .detailOnly ? .all : .detailOnly)
                } label: {
                    Label(columns == .detailOnly ? "Show Sidebar & List" : "Expand Note",
                          systemImage: columns == .detailOnly ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }
                .help(columns == .detailOnly ? "Show Sidebar & List (⌃⌘E)" : "Expand Note to Full Window (⌃⌘E)")
                .disabled(model.openID == nil && columns != .detailOnly)
                Button { model.newNote() } label: { Label("New Note", systemImage: "square.and.pencil") }
                    .help("New Note (⌘N)")
                Button { model.showTemplateChooser = true } label: { Label("New Board", systemImage: "rectangle.3.group") }
                    .help("New Board (⌥⌘N)")
                AgentInboxButton { openWindow(id: "agent-inbox") }
            }
        }
        .calmAnimation(columns)
        .overlay(alignment: .top) { BannerView().padding(.top, 8) }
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
                if model.openKind == .board { BoardWorkspaceView(boardID: id) } else { NoteEditorView(noteID: id) }
            } else {
                EmptyStateView(symbol: "square.and.pencil", title: "Nothing selected", message: "Choose a note or board from the list, or start a new one.",
                               actionTitle: "New Note") { model.newNote() }
            }
        }
        .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.paper)
    }

    private func claimServices() {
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
        if let id = UUID(uuidString: savedOpen), let item = services.store.item(id), item.trashedAt == nil { model.open(id) }
        else if let pending = AppLaunch.firstNoteID, services.store.item(pending) != nil { AppLaunch.firstNoteID = nil; model.open(pending) }
        else if model.openID == nil, let first = model.items.first {
            let recent = services.store.items(in: .recent, limit: 1).first?.id
            model.selection = [recent.flatMap { model.displayedIDs.contains($0) ? $0 : nil } ?? first.id]
        }
    }

    private func run(_ command: AppCommand) {
        switch command {
        case .newNote: model.newNote()
        case .newBoard: model.showTemplateChooser = true
        case .newNotebook: model.newNotebook()
        case .searchAll: columns = .all; model.searchEverywhere = true; model.searchFocused = true
        case .importFiles: model.importFilesPanel()
        case .showShortcuts: model.showShortcuts = true
        case .listView: model.viewMode = .list
        case .gridView: model.viewMode = .grid
        case .toggleFavorite: model.toggleFavorite(Array(model.selection))
        case .togglePinned: model.togglePinned(Array(model.selection))
        case .moveToTrash: if !(model.isTrash && !model.isSearching) { model.trash(Array(model.selection)) }
        case .duplicate: if let id = model.openID { model.duplicate(id) }
        case .openInNewWindow: if let id = model.openID { openWindow(value: id) }
        case .agentInbox: openWindow(id: "agent-inbox")
        case .showWelcome: showWelcome = true
        case .toggleExpandNote: columns = (columns == .detailOnly ? .all : .detailOnly)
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
        .alert("Delete permanently?", isPresented: Binding(get: { model.confirmDelete != nil }, set: { if !$0 { model.confirmDelete = nil } })) {
            Button("Delete", role: .destructive) { if let ids = model.confirmDelete { model.deletePermanently(ids) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(model.confirmDelete?.count == 1 ? "This item" : "These \(model.confirmDelete?.count ?? 0) items") will be deleted for good. This can’t be undone.")
        }
        .alert("Empty the Trash?", isPresented: $model.confirmEmptyTrash) {
            Button("Empty Trash", role: .destructive) { model.emptyTrash() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("\(model.counts.trash) item\(model.counts.trash == 1 ? "" : "s") will be deleted for good. This can’t be undone.") }
        .alert("Delete this notebook?", isPresented: Binding(get: { model.confirmDeleteNotebook != nil }, set: { if !$0 { model.confirmDeleteNotebook = nil } })) {
            Button("Delete Notebook", role: .destructive) { if let nb = model.confirmDeleteNotebook { model.deleteNotebook(nb) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Notes and boards inside “\(model.confirmDeleteNotebook?.name ?? "")” move to the Trash, where you can restore them.") }
    }
}

struct IdentifiedID: Identifiable { let id: UUID }

/// Commands routed from the menu bar to the key main window.
public enum AppCommand: String {
    case newNote, newBoard, newNotebook, searchAll, importFiles, showShortcuts, listView, gridView
    case toggleFavorite, togglePinned, moveToTrash, duplicate, openInNewWindow, agentInbox, showWelcome, toggleExpandNote
    public func post() { NotificationCenter.default.post(name: .appCommand, object: nil, userInfo: ["command": rawValue]) }
}

public extension Notification.Name {
    static let appCommand = Notification.Name("ShadowNotesAppCommand")
}

struct AppModelKey: FocusedValueKey { typealias Value = AppModel }
struct AppServicesKey: FocusedValueKey { typealias Value = AppServices }
struct ActiveItemIDKey: FocusedValueKey { typealias Value = UUID }
struct ActiveItemKindKey: FocusedValueKey { typealias Value = ItemKind }
struct ActiveItemIsTrashedKey: FocusedValueKey { typealias Value = Bool }
extension FocusedValues {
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

// MARK: - Sidebar

struct SidebarView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List(selection: Binding<SidebarSelection?>(get: { model.sidebar }, set: { if let v = $0 { model.sidebar = v } })) {
            Section {
                row(.scope(.allNotes), "All Notes", "note.text")
                row(.scope(.inbox), "Inbox", "tray", count: model.counts.inbox, drop: { model.move($0, to: nil) })
                row(.scope(.boards), "Boards", "rectangle.3.group")
                row(.scope(.favorites), "Favorites", "star", count: model.counts.favorites)
                row(.scope(.recent), "Recents", "clock")
            }
            Section {
                ForEach(roots) { NotebookRows(model: model, notebook: $0, children: children) }
                if model.notebooks.isEmpty {
                    Text("No notebooks yet").font(.system(size: 12)).foregroundStyle(Theme.tertiaryInk)
                }
            } header: {
                HStack {
                    Text("Notebooks")
                    Spacer()
                    Button { model.newNotebook() } label: { Image(systemName: "plus") }
                        .buttonStyle(.plain).help("New Notebook (⇧⌘N)").accessibilityLabel("New Notebook")
                }
            }
            if !model.smartCollections.isEmpty {
                Section("Smart Collections") {
                    ForEach(model.smartCollections) { collection in
                        Label(collection.name, systemImage: "sparkle.magnifyingglass").tag(SidebarSelection.smart(collection.id))
                            .contextMenu { Button("Delete Smart Collection") { model.store.deleteSmartCollection(collection.id) } }
                    }
                }
            }
            if !model.tags.isEmpty {
                Section("Tags") {
                    ForEach(model.tags) { tag in
                        row(.scope(.tag(tag.name)), tag.name, "number", count: tag.count)
                    }
                }
            }
            Section {
                row(.scope(.trash), "Trash", "trash", count: model.counts.trash, drop: { model.trash($0) })
                    .contextMenu { Button("Empty Trash…") { model.confirmEmptyTrash = true }.disabled(model.counts.trash == 0) }
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Sidebar")
    }

    private var roots: [Notebook] { model.notebooks.filter { $0.parentID == nil } }
    private var children: [UUID: [Notebook]] { Dictionary(grouping: model.notebooks.filter { $0.parentID != nil }, by: { $0.parentID! }) }

    private func row(_ value: SidebarSelection, _ title: String, _ symbol: String, count: Int = 0, drop: (([UUID]) -> Void)? = nil) -> some View {
        Label(title, systemImage: symbol)
            .badge(count)
            .tag(value)
            .modifier(ItemDrop(model: model, action: drop))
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
        } else { label }
    }

    private var label: some View {
        NotebookLabel(model: model, notebook: notebook)
            .badge(model.counts.perNotebook[notebook.id] ?? 0)
            .tag(SidebarSelection.scope(.notebook(notebook.id)))
            .modifier(ItemDrop(model: model, action: { model.move($0, to: notebook.id) }))
            .contextMenu {
                Button("Rename") { model.renamingNotebook = notebook.id }
                Button("New Notebook Inside") { model.newNotebook(parent: notebook.id) }
                if notebook.parentID != nil { Button("Move to Top Level") { try? model.store.moveNotebook(notebook.id, toParent: nil) } }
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
                    .onSubmit { commit() }
                    .onExitCommand { model.renamingNotebook = nil }
                    .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
                    .onAppear { draft = notebook.name; DispatchQueue.main.async { focused = true } }
            }
        } else {
            Label(notebook.name, systemImage: notebook.isSample ? "book" : "book.closed")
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
    @State private var savingCollection = false
    @State private var collectionName = ""
    @State private var fileDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if model.isSearching { filters }
            Divider().overlay(Theme.separator)
            content
        }
        .background(Theme.list)
        .onChange(of: model.searchFocused) { _, value in if value { searchFocus = true; model.searchFocused = false } }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $fileDropTargeted) { providers in
            var urls: [URL] = []
            let group = DispatchGroup()
            for p in providers {
                group.enter()
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    DispatchQueue.main.async {
                        if let url { urls.append(url) }
                        group.leave()
                    }
                }
            }
            group.notify(queue: .main) { if !urls.isEmpty { model.newNote(withFiles: urls) } }
            return true
        }
        .overlay { if fileDropTargeted { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent, lineWidth: 2).padding(4).allowsHitTesting(false) } }
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.tertiaryInk)
                TextField("Search all notes", text: $model.searchText)
                    .textFieldStyle(.plain).focused($searchFocus)
                    .onExitCommand { model.clearSearch(); searchFocus = false }
                    .accessibilityLabel("Search all notes")
                if model.isSearching {
                    Button { model.clearSearch() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(Theme.tertiaryInk).help("Clear search").accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 9).frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(searchFocus ? Theme.accent.opacity(0.7) : Theme.separator))

            HStack(spacing: 4) {
                Text(model.isSearching ? resultSummary : countSummary)
                    .font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryInk).lineLimit(1)
                Spacer()
                if model.isTrash, model.counts.trash > 0 {
                    Button("Empty…") { model.confirmEmptyTrash = true }.controlSize(.small).help("Delete everything in the Trash for good")
                }
                Menu {
                    Picker("Sort By", selection: $model.sort) { ForEach(ItemSort.allCases, id: \.self) { Text($0.label).tag($0) } }.pickerStyle(.inline)
                } label: { Label("Sort", systemImage: "arrow.up.arrow.down").labelStyle(.iconOnly) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Sort").accessibilityLabel("Sort").accessibilityValue(model.sort.label)
                .disabled(model.isSearching || model.currentScope == nil)
                Button { model.viewMode = model.viewMode == .list ? .grid : .list } label: {
                    Image(systemName: model.viewMode == .list ? "square.grid.2x2" : "list.bullet")
                }
                .buttonStyle(.borderless).help(model.viewMode == .list ? "Show as grid" : "Show as list")
                .accessibilityLabel(model.viewMode == .list ? "Show as grid" : "Show as list")
            }
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 8)
    }

    private var countSummary: String {
        let n = model.displayedItems.count
        return "\(n) item\(n == 1 ? "" : "s")"
    }
    private var resultSummary: String {
        guard let hits = model.hits else { return "Searching…" }
        return hits.isEmpty ? "No results" : "\(hits.count) result\(hits.count == 1 ? "" : "s")"
    }

    private var supportsScopedSearch: Bool {
        switch model.currentScope {
        case .notebook, .inbox, .favorites, .boards, .tag: return true
        default: return false
        }
    }

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if supportsScopedSearch {
                    Picker("", selection: $model.searchEverywhere) {
                        Text("Everywhere").tag(true)
                        Text(model.scopeTitle).tag(false)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
                    .accessibilityLabel("Search scope")
                }
                Menu(model.filterKind == nil ? "Any Kind" : (model.filterKind == .note ? "Notes" : "Boards")) {
                    Button("Any Kind") { model.filterKind = nil }
                    Button("Notes") { model.filterKind = .note }
                    Button("Boards") { model.filterKind = .board }
                }.fixedSize().accessibilityLabel("Filter by kind").accessibilityValue(model.filterKind == nil ? "Any Kind" : (model.filterKind == .note ? "Notes" : "Boards"))
                Menu(model.filterEdited.label) { ForEach(EditedWithin.allCases) { option in Button(option.label) { model.filterEdited = option } } }.fixedSize()
                    .accessibilityLabel("Filter by date").accessibilityValue(model.filterEdited.label)
                Toggle("Has attachments", isOn: $model.filterHasMedia).toggleStyle(.button)
                Button("Save…") { collectionName = model.searchText; savingCollection = true }
                    .help("Save this search as a Smart Collection in the sidebar")
                    .popover(isPresented: $savingCollection) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Save as Smart Collection").font(.headline)
                            TextField("Name", text: $collectionName).textFieldStyle(.roundedBorder).frame(width: 220)
                                .onSubmit { savingCollection = false; model.saveSearchAsCollection(named: collectionName) }
                            HStack { Spacer(); Button("Save") { savingCollection = false; model.saveSearchAsCollection(named: collectionName) }.keyboardShortcut(.defaultAction) }
                        }.padding(14)
                    }
            }
            .controlSize(.small).padding(.horizontal, 12).padding(.bottom, 8)
        }
    }

    @ViewBuilder private var content: some View {
        let rows = model.displayedItems
        if rows.isEmpty {
            emptyState
        } else if model.viewMode == .grid {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 152, maximum: 220), spacing: 12)], spacing: 12) {
                    ForEach(rows) { item in
                        ItemCard(model: model, item: item, selected: model.selection.contains(item.id), action: { tapCard(item.id) })
                            .contextMenu { ItemMenu(model: model, ids: model.ids(for: item.id), openWindow: { openWindow(value: $0) }) }
                            .onDrag { dragProvider(item) }
                    }
                }
                .padding(12)
            }
            .onDeleteCommand {
                if model.isTrash && !model.isSearching { model.confirmDelete = Array(model.selection) }
                else { model.trash(Array(model.selection)) }
            }
            .accessibilityLabel("Notes and boards grid")
        } else {
            List(selection: $model.selection) {
                ForEach(rows) { item in
                    ItemRow(model: model, item: item, snippet: snippet(for: item.id), showNotebook: showsNotebook, notebookName: notebookName(item))
                        .tag(item.id)
                        .listRowSeparatorTint(Theme.separator)
                        .onDrag { dragProvider(item) }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: UUID.self) { ids in
                if !ids.isEmpty { ItemMenu(model: model, ids: Array(ids), openWindow: { openWindow(value: $0) }) }
            } primaryAction: { ids in if let id = ids.first, ids.count == 1 { openWindow(value: id) } }
            .onDeleteCommand {
                if model.isTrash && !model.isSearching { model.confirmDelete = Array(model.selection) }
                else { model.trash(Array(model.selection)) }
            }
            .accessibilityLabel("Notes and boards")
        }
    }

    private var showsNotebook: Bool { if case .notebook = model.currentScope, !model.isSearching { return false } else { return true } }
    private func notebookName(_ item: ItemSummary) -> String {
        guard let id = item.notebookID else { return "Inbox" }
        return model.notebooks.first { $0.id == id }?.name ?? ""
    }
    private func snippet(for id: UUID) -> String? { model.hits?.first { $0.id == id }.flatMap { $0.snippet.isEmpty ? nil : $0.snippet } }

    private func tapCard(_ id: UUID) {
        if NSEvent.modifierFlags.contains(.command) {
            if model.selection.contains(id) { model.selection.remove(id) } else { model.selection.insert(id) }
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
        if model.isSearching {
            if model.hits == nil { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else {
                EmptyStateView(symbol: "magnifyingglass", title: "No results", message: "Try fewer words, or check the filters above.",
                               actionTitle: "Clear Search") { model.clearSearch() }
            }
        } else {
            switch model.currentScope {
            case .trash: EmptyStateView(symbol: "trash", title: "Trash is empty", message: "Deleted notes and boards wait here until you remove them for good.")
            case .inbox: EmptyStateView(symbol: "tray", title: "Inbox is empty", message: "Quick captures and accepted agent suggestions land here.")
            case .favorites: EmptyStateView(symbol: "star", title: "No favorites yet", message: "Mark a note as a favorite to keep it close.")
            case .boards: EmptyStateView(symbol: "rectangle.3.group", title: "No boards yet", message: "Boards are open canvases for brainstorming.", actionTitle: "New Board") { model.showTemplateChooser = true }
            case .none: EmptyStateView(symbol: "sparkle.magnifyingglass", title: "Nothing matches", message: "This smart collection has no matching items right now.")
            default: EmptyStateView(symbol: "note.text", title: "No notes here yet", message: "Start writing, or drop files here to keep them.", actionTitle: "New Note") { model.newNote() }
            }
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

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if item.kind == .board { Image(systemName: "rectangle.3.group").font(.system(size: 11)).foregroundStyle(Theme.accent).accessibilityLabel("Board") }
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
                        Text(item.displayTitle).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if item.isPinned { Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(Theme.tertiaryInk).accessibilityLabel("Pinned") }
                    if item.isFavorite { Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(Theme.gold).accessibilityLabel("Favorite") }
                }
                if let snippet { Text(Self.highlighted(snippet)).font(.system(size: 12)).foregroundStyle(Theme.secondaryInk).lineLimit(3) }
                else if !item.excerpt.isEmpty { Text(item.excerpt).font(.system(size: 12)).foregroundStyle(Theme.secondaryInk).lineLimit(2) }
                HStack(spacing: 5) {
                    Text(Self.dateText(item.trashedAt ?? item.modifiedAt))
                    if showNotebook, !notebookName.isEmpty { Text("·"); Text(notebookName).lineLimit(1) }
                    if item.provenance == .agent { Text("·"); Image(systemName: "sparkles").accessibilityLabel("From an agent") }
                    ForEach(item.tags.prefix(2), id: \.self) { Text("#\($0)").lineLimit(1) }
                }
                .font(.system(size: 11)).foregroundStyle(Theme.tertiaryInk)
            }
            if let id = item.thumbnailAttachmentID { AttachmentThumbnail(attachmentID: id, size: 52) }
        }
        .padding(.vertical, 5)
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

    /// Turns the store's match markers into emphasized text.
    static func highlighted(_ snippet: String) -> AttributedString {
        var result = AttributedString()
        var buffer = "", marking = false
        func flush() {
            guard !buffer.isEmpty else { return }
            var part = AttributedString(buffer)
            if marking { part.font = .system(size: 12, weight: .bold); part.foregroundColor = Theme.ink; part.backgroundColor = Theme.highlight }
            result.append(part); buffer = ""
        }
        for ch in snippet {
            if ch == SearchHit.markStart { flush(); marking = true }
            else if ch == SearchHit.markEnd { flush(); marking = false }
            else { buffer.append(ch == "\n" ? " " : ch) }
        }
        flush()
        return result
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
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.paper)
                    if let id = item.thumbnailAttachmentID { AttachmentThumbnail(attachmentID: id, size: nil) }
                    else if item.kind == .board { Image(systemName: "rectangle.3.group").font(.system(size: 28, weight: .light)).foregroundStyle(Theme.gold) }
                    else { Text(item.excerpt).font(.system(size: 10.5)).foregroundStyle(Theme.secondaryInk).padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading) }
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
                        Text(item.displayTitle).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if item.isPinned { Image(systemName: "pin.fill").font(.system(size: 8.5)).foregroundStyle(Theme.tertiaryInk).accessibilityLabel("Pinned") }
                    if item.isFavorite { Image(systemName: "star.fill").font(.system(size: 8.5)).foregroundStyle(Theme.gold).accessibilityLabel("Favorite") }
                }
                Text(ItemRow.dateText(item.modifiedAt)).font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryInk)
            }
            .padding(9)
            .background(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(selected ? Theme.accent : Theme.separator, lineWidth: selected ? 2 : 0.75))
            .shadow(color: .black.opacity(selected ? 0.10 : 0.04), radius: selected ? 8 : 3, y: 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: model.renamingItem == item.id ? .contain : .combine)
        .accessibilityLabel("\(item.kind == .board ? "Board" : "Note"): \(item.displayTitle), \(ItemRow.dateText(item.modifiedAt))\(item.isFavorite ? ", favorite" : "")\(item.isPinned ? ", pinned" : "")")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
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
            Group {
                if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
                else { Rectangle().fill(Theme.separator.opacity(0.45)) }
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
        .task(id: attachmentID) {
            if let a = services.store.attachment(attachmentID) {
                isVideo = a.category == .video
                is4K = MediaInspector.resolutionBadge(width: a.pixelWidth, height: a.pixelHeight) == "4K"
                if let cached = services.thumbnails.cached(attachmentID, maxPixel: 320) { image = cached; return }
                image = await services.thumbnails.thumbnail(for: a, maxPixel: 320)
            }
        }
    }
}

struct ItemMenu: View {
    @ObservedObject var model: AppModel
    let ids: [UUID]
    let openWindow: (UUID) -> Void

    var body: some View {
        if model.isTrash && !model.isSearching {
            Button("Restore") { model.restore(ids) }
            Button("Delete Permanently…") { model.confirmDelete = ids }
        } else {
            if ids.count == 1, let id = ids.first {
                Button("Open in New Window") { openWindow(id) }
                Button("Rename") { model.renamingItem = id }
                Button("Duplicate") { model.duplicate(id) }
                Button("Copy Link") { model.copyLink(id) }
                Divider()
            }
            Button("Favorite / Unfavorite") { model.toggleFavorite(ids) }
            Button("Pin / Unpin") { model.togglePinned(ids) }
            Menu("Move To") {
                Button("Inbox") { model.move(ids, to: nil) }
                Divider()
                ForEach(model.notebooks) { nb in Button(nb.name) { model.move(ids, to: nb.id) } }
            }
            Menu("Export") {
                Button("Markdown…") { model.export(ids, format: .markdown) }
                Button("Plain Text…") { model.export(ids, format: .plainText) }
            }
            Divider()
            Button("Move to Trash") { model.trash(ids) }
        }
    }
}

struct MultiSelectionView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "square.stack").font(.system(size: 34, weight: .light)).foregroundStyle(Theme.gold)
            Text("\(model.selection.count) items selected").font(.system(size: 18, weight: .semibold, design: .serif)).foregroundStyle(Theme.ink)
            HStack {
                if model.isTrash && !model.isSearching {
                    Button("Restore") { model.restore(Array(model.selection)) }
                    Button("Delete Permanently…") { model.confirmDelete = Array(model.selection) }
                } else {
                    Button("Favorite") { model.toggleFavorite(Array(model.selection)) }
                    Button("Export as Markdown…") { model.export(Array(model.selection), format: .markdown) }
                    Button("Move to Trash") { model.trash(Array(model.selection)) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                if let title = banner.actionTitle {
                    Button(title) { services.bannerAction?(); services.banner = nil }.controlSize(.small)
                }
                Button { services.banner = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(Theme.tertiaryInk).accessibilityLabel("Dismiss message")
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card).shadow(color: .black.opacity(0.18), radius: 10, y: 3))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.separator))
            .frame(maxWidth: 520)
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
        if !active.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(active.count == 1 ? "Adding 1 file" : "Adding \(active.count) files").font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    Button("Cancel") { services.cancelImports() }.controlSize(.small)
                }
                ForEach(active.prefix(3)) { job in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.filename).font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle)
                        ProgressView(value: job.progress).controlSize(.small)
                            .accessibilityLabel("Adding \(job.filename)").accessibilityValue("\(Int(job.progress * 100)) percent")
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
            tip("lock", "Everything stays on this Mac. No account needed.")
            HStack {
                Text("The Sample Notebook is only examples. Delete it anytime.").font(.system(size: 11)).foregroundStyle(Theme.tertiaryInk)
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
            Text("New Board").font(.system(size: 18, weight: .semibold, design: .serif))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                ForEach(BoardTemplate.allCases) { template in
                    Button { selected = template } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Image(systemName: template.symbol).font(.system(size: 20)).foregroundStyle(Theme.accent)
                            Text(template.label).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink)
                            Text(template.summary).font(.system(size: 11)).foregroundStyle(Theme.secondaryInk).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                        .background(RoundedRectangle(cornerRadius: 9).fill(Theme.card))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(selected == template ? Theme.accent : Theme.separator, lineWidth: selected == template ? 2 : 1))
                    }
                    .buttonStyle(.plain)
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
                        ("⌃⌘S", "Show or hide the sidebar"), ("⌘,", "Settings"), ("⇧⌘A", "Agent suggestions"), ("⌘/", "This list")]),
        ("Notes", [("⇧⌘T", "Edit the title (or ↑ from the first line)"), ("⌘F", "Find in this note"), ("⌘B  ⌘I  ⌘U", "Bold, italic, underline"), ("⇧⌘H", "Highlight"), ("⌘K", "Add link"),
                   ("⌥⌘1 – 3", "Headings"), ("⌥⌘0", "Plain text"), ("⇧⌘7  ⇧⌘8", "Numbered, bulleted list"), ("⇧⌘L", "Checklist"), ("⇧⌘↩", "Toggle checklist item"),
                   ("⇥  ⇧⇥", "Indent, outdent list item"), ("#, -, 1., [ ], >  then Space", "Start a heading, list, checklist or quote"), ("⇧⌘K", "Add files")]),
        ("Boards", [("⇧⌘T", "Edit the board title"), ("Double-click", "New card"), ("⌘-scroll or pinch", "Zoom"), ("Space-drag or scroll", "Pan"), ("⌘1", "Zoom to fit"), ("⌘0", "Actual size"), ("↩", "New card, or edit the selected one"), ("⇥", "Select the next card"), ("Arrow keys", "Move the selection"),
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
