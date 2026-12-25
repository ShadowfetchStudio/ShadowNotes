import SwiftUI
import AppKit
import ShadowNotesCore
import ShadowNotesStorage

/// What the sidebar is showing.
public enum SidebarSelection: Hashable {
    case scope(ItemScope)
    case smart(UUID)

    /// Stable text form for state restoration.
    var restorationKey: String {
        switch self {
        case .smart(let id): return "smart:\(id.uuidString)"
        case .scope(let scope):
            switch scope {
            case .allNotes: return "all"
            case .inbox: return "inbox"
            case .boards: return "boards"
            case .favorites: return "favorites"
            case .trash: return "trash"
            case .recent: return "recent"
            case .notebook(let id): return "notebook:\(id.uuidString)"
            case .tag(let tag): return "tag:\(tag)"
            }
        }
    }

    init?(restorationKey key: String) {
        switch key {
        case "all": self = .scope(.allNotes)
        case "inbox": self = .scope(.inbox)
        case "boards": self = .scope(.boards)
        case "favorites": self = .scope(.favorites)
        case "trash": self = .scope(.trash)
        case "recent": self = .scope(.recent)
        default:
            let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            switch parts[0] {
            case "notebook": guard let id = UUID(uuidString: parts[1]) else { return nil }; self = .scope(.notebook(id))
            case "smart": guard let id = UUID(uuidString: parts[1]) else { return nil }; self = .smart(id)
            case "tag": self = .scope(.tag(parts[1]))
            default: return nil
            }
        }
    }
}

public enum ListViewMode: String { case list, grid }

public enum EditedWithin: String, CaseIterable, Identifiable {
    case any, week, month
    public var id: String { rawValue }
    var label: String { switch self { case .any: return "Any Time"; case .week: return "Past 7 Days"; case .month: return "Past 30 Days" } }
    var cutoff: Date? {
        switch self {
        case .any: return nil
        case .week: return Date().addingTimeInterval(-7 * 86_400)
        case .month: return Date().addingTimeInterval(-30 * 86_400)
        }
    }
}

/// Navigation and list state for one main window.
@MainActor
public final class AppModel: ObservableObject {
    public let services: AppServices
    var store: Store { services.store }

    @Published public var sidebar: SidebarSelection = .scope(.allNotes) { didSet { if sidebar != oldValue { scopeChanged() } } }
    @Published public var selection: Set<UUID> = [] { didSet { if selection != oldValue { selectionChanged() } } }
    @Published public private(set) var openID: UUID?
    @Published public private(set) var openKind: ItemKind?
    @Published public var sort: ItemSort = .updated { didSet { if sort != oldValue { reloadItems() } } }
    @Published public var viewMode: ListViewMode = .list

    @Published public var searchText = "" { didSet { if searchText != oldValue, !suppressSearchTrigger { scheduleSearch() } } }
    @Published public var searchEverywhere = true { didSet { if searchEverywhere != oldValue, !suppressSearchTrigger { runSearch() } } }
    @Published public var filterKind: ItemKind? { didSet { if filterKind != oldValue, !suppressSearchTrigger { runSearch() } } }
    @Published public var filterHasMedia = false { didSet { if filterHasMedia != oldValue, !suppressSearchTrigger { runSearch() } } }
    @Published public var filterEdited: EditedWithin = .any { didSet { if filterEdited != oldValue, !suppressSearchTrigger { runSearch() } } }
    @Published public var searchFocused = false

    @Published public private(set) var items: [ItemSummary] = []
    @Published public private(set) var hits: [SearchHit]?
    @Published public private(set) var notebooks: [Notebook] = []
    @Published public private(set) var tags: [TagCount] = []
    @Published public private(set) var smartCollections: [SmartCollection] = []
    @Published public private(set) var counts = Store.Counts()

    @Published var showTemplateChooser = false
    @Published var renamingNotebook: UUID?
    @Published var renamingItem: UUID?
    @Published var confirmDelete: [UUID]?
    @Published var confirmEmptyTrash = false
    @Published var confirmDeleteNotebook: Notebook?
    @Published var showShortcuts = false

    private var observer: NSObjectProtocol?
    private var reloadScheduled = false
    private var pendingScopes: Set<StoreChange.Scope> = []
    private var suppressSearchTrigger = false
    private var searchWork: DispatchWorkItem?
    private var searchGeneration = 0

    public init(services: AppServices) {
        self.services = services
        reloadAll()
        observer = NotificationCenter.default.addObserver(forName: Store.didChangeNotification, object: services.store, queue: .main) { [weak self] note in
            guard let change = note.userInfo?["change"] as? StoreChange else { return }
            MainActor.assumeIsolated { self?.storeChanged(change) }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    // MARK: Loading

    public var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespaces).isEmpty || filtersActive }
    var filtersActive: Bool { filterKind != nil || filterHasMedia || filterEdited != .any }

    var currentScope: ItemScope? { if case .scope(let s) = sidebar { return s } else { return nil } }
    var isTrash: Bool { currentScope == .trash }

    /// Notebook that new items go to: the selected notebook, otherwise the first regular notebook (Inbox when in Inbox).
    var targetNotebookID: UUID? {
        switch currentScope {
        case .notebook(let id): return id
        case .inbox: return nil
        default: return notebooks.first(where: { !$0.isSample && $0.parentID == nil })?.id ?? notebooks.first?.id
        }
    }

    var scopeTitle: String {
        switch sidebar {
        case .smart(let id): return smartCollections.first { $0.id == id }?.name ?? "Smart Collection"
        case .scope(let scope):
            switch scope {
            case .allNotes: return "All Notes"
            case .inbox: return "Inbox"
            case .boards: return "Boards"
            case .favorites: return "Favorites"
            case .trash: return "Trash"
            case .recent: return "Recents"
            case .notebook(let id): return notebooks.first { $0.id == id }?.name ?? "Notebook"
            case .tag(let tag): return "#\(tag)"
            }
        }
    }

    private func storeChanged(_ change: StoreChange) {
        let relevant: Set<StoreChange.Scope> = [.items, .content, .notebooks, .tags, .collections]
        let matched = change.scopes.intersection(relevant)
        guard !matched.isEmpty else { return }
        pendingScopes.formUnion(matched)
        guard !reloadScheduled else { return }
        reloadScheduled = true
        // Coalesce bursts (typing autosaves, imports) into one targeted refresh.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.reloadScheduled = false
            let scopes = self.pendingScopes
            self.pendingScopes.removeAll()
            self.reload(scopes: scopes)
        }
    }

    private func reload(scopes: Set<StoreChange.Scope>) {
        if scopes.contains(.notebooks) {
            notebooks = store.notebooks()
            if case .scope(.notebook(let id)) = sidebar, !notebooks.contains(where: { $0.id == id }) { sidebar = .scope(.allNotes) }
        }
        if scopes.contains(.tags) {
            tags = store.tags()
        }
        if scopes.contains(.collections) {
            smartCollections = store.smartCollections()
            if case .smart(let id) = sidebar, !smartCollections.contains(where: { $0.id == id }) { sidebar = .scope(.allNotes) }
        }
        if scopes.contains(.items) || scopes.contains(.notebooks) {
            counts = store.counts()
        }
        if scopes.contains(.items) || scopes.contains(.content) || scopes.contains(.tags) || scopes.contains(.notebooks) {
            reloadItems()
        }
    }

    func reloadAll() {
        notebooks = store.notebooks()
        tags = store.tags()
        smartCollections = store.smartCollections()
        counts = store.counts()
        if case .scope(.notebook(let id)) = sidebar, !notebooks.contains(where: { $0.id == id }) { sidebar = .scope(.allNotes) }
        if case .smart(let id) = sidebar, !smartCollections.contains(where: { $0.id == id }) { sidebar = .scope(.allNotes) }
        reloadItems()
    }

    func reloadItems() {
        if isSearching || currentScope == nil { runSearch(); return }
        searchGeneration += 1
        hits = nil
        if let scope = currentScope { items = store.items(in: scope, sort: sort) }
        pruneSelection()
    }

    private func pruneSelection() {
        let visible = Set(displayedIDs)
        // Keep the open item open even if it left the list (e.g. retitled out of a search); only drop multi-selection strays.
        if selection.count > 1 { selection = selection.intersection(visible) }
        if let openID, store.item(openID) == nil { selection.remove(openID); self.openID = nil; openKind = nil }
    }

    var displayedIDs: [UUID] { hits?.map(\.id) ?? items.map(\.id) }
    var displayedItems: [ItemSummary] { hits?.map(\.item) ?? items }

    private func scopeChanged() {
        if !searchEverywhere || !isSearching { reloadItems() }
        if case .smart = sidebar { runSearch() }
    }

    private func selectionChanged() {
        if selection.count == 1, let id = selection.first {
            guard id != openID else { return }
            NotificationCenter.default.post(name: .flushEditors, object: nil)
            openID = id
            openKind = store.item(id)?.kind
        } else if selection.isEmpty {
            NotificationCenter.default.post(name: .flushEditors, object: nil)
            openID = nil; openKind = nil
        }
    }

    // MARK: Search

    private func scheduleSearch() {
        searchGeneration += 1
        searchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.runSearch() }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func buildQuery() -> SearchQuery {
        var query = SearchQuery(text: searchText, kind: filterKind, modifiedAfter: filterEdited.cutoff, hasMedia: filterHasMedia ? true : nil, limit: 200)
        if !searchEverywhere {
            switch currentScope {
            case .notebook(let id): query.notebookID = id
            case .inbox: query.inboxOnly = true
            case .favorites: query.favoritesOnly = true
            case .boards: query.kind = .board
            case .tag(let tag): query.tag = tag
            default: break
            }
        }
        return query
    }

    func runSearch() {
        searchGeneration += 1
        searchWork?.cancel()
        let query: SearchQuery
        if case .smart(let id) = sidebar, !isSearching {
            guard var saved = smartCollections.first(where: { $0.id == id })?.query else { hits = []; return }
            saved.limit = 500
            query = saved
        } else if isSearching {
            query = buildQuery()
        } else { hits = nil; reloadItemsWithoutSearch(); return }
        let generation = searchGeneration, store = store
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = store.search(query)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.searchGeneration == generation else { return }
                self.hits = result
            }
        }
    }

    private func reloadItemsWithoutSearch() {
        if let scope = currentScope { items = store.items(in: scope, sort: sort) }
        pruneSelection()
    }

    func clearSearch() {
        searchWork?.cancel()
        searchWork = nil
        searchGeneration += 1
        suppressSearchTrigger = true
        searchText = ""; filterKind = nil; filterHasMedia = false; filterEdited = .any
        suppressSearchTrigger = false
        hits = nil
        reloadItems()
    }

    func saveSearchAsCollection(named name: String) {
        var query = buildQuery(); query.limit = 500
        let collection = SmartCollection(name: name.isEmpty ? (searchText.isEmpty ? "Saved Search" : searchText) : name, query: query)
        do { try store.saveSmartCollection(collection); clearSearch(); sidebar = .smart(collection.id) } catch { services.report(error) }
    }

    // MARK: Actions

    public func open(_ id: UUID) {
        guard let item = store.item(id) else { services.notice("That item is no longer available."); return }
        if item.trashedAt != nil { sidebar = .scope(.trash) }
        else if !displayedIDs.contains(id) {
            if !searchText.isEmpty || filtersActive { clearSearch() }
            sidebar = item.notebookID.map { .scope(.notebook($0)) } ?? .scope(.inbox)
        }
        selection = [id]
    }

    public func newNote() {
        if isTrash || currentScope == .boards { sidebar = .scope(.allNotes) }
        if isSearching { clearSearch() }
        do {
            let note = try store.createNote(in: targetNotebookID)
            if case .tag(let tag) = currentScope { try? store.setTags([tag], for: note.id) }
            if currentScope == .favorites { store.setFavorite([note.id], true) }
            reloadAll()
            selection = [note.id]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { EditorCommand.focusTitle.post() }
        } catch { services.report(error) }
    }

    public func renameItem(_ id: UUID, to rawTitle: String) {
        let clean = Validation.cleanTitle(rawTitle)
        do {
            try store.renameItem(id, to: clean)
            reloadAll()
        } catch { services.report(error) }
    }

    public func newBoard(_ template: BoardTemplate) {
        if isTrash { sidebar = .scope(.boards) }
        if isSearching { clearSearch() }
        do {
            let board = try store.createBoard(in: targetNotebookID, title: template == .blank ? "" : template.label, document: template.document())
            reloadAll()
            if !displayedIDs.contains(board.id) { sidebar = .scope(.boards) }
            selection = [board.id]
        } catch { services.report(error) }
    }

    /// Creates a note holding the dropped files.
    func newNote(withFiles urls: [URL]) {
        Task { @MainActor in
            let attachments = await services.importFiles(urls)
            guard !attachments.isEmpty else { return }
            let blocks = attachments.map { ContentBlock(kind: $0.category.blockKind, attachmentID: $0.id) } + [ContentBlock(kind: .paragraph)]
            let title = attachments.count == 1 ? (attachments[0].filename as NSString).deletingPathExtension : ""
            do {
                let note = try store.createNote(in: isTrash ? nil : targetNotebookID, title: title, blocks: blocks)
                reloadAll(); open(note.id)
            } catch { services.report(error) }
        }
    }

    private func focusEditorSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard let window = NSApp.keyWindow else { return }
            func find(_ view: NSView) -> NoteTextView? {
                if let t = view as? NoteTextView { return t }
                for sub in view.subviews { if let t = find(sub) { return t } }
                return nil
            }
            if let content = window.contentView, let text = find(content) { window.makeFirstResponder(text) }
        }
    }

    func newNotebook(parent: UUID? = nil) {
        do {
            let nb = try store.createNotebook(name: "New Notebook", parentID: parent)
            reloadAll()
            sidebar = .scope(.notebook(nb.id))
            renamingNotebook = nb.id
        } catch { services.report(error) }
    }

    func renameNotebook(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do { try store.renameNotebook(id, to: trimmed) } catch { services.report(error) }
    }

    func deleteNotebook(_ notebook: Notebook) {
        do {
            try store.deleteNotebook(notebook.id)
            services.notice("“\(notebook.name)” was removed. Its notes are in the Trash.")
        } catch { services.report(error) }
    }

    func ids(for id: UUID) -> [UUID] { selection.contains(id) ? Array(selection) : [id] }

    func trash(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        let next = neighbor(excluding: Set(ids))
        store.trashItems(ids)
        selection = next.map { [$0] } ?? []
        services.notice(ids.count == 1 ? "Moved to Trash." : "Moved \(ids.count) items to Trash.", actionTitle: "Undo") { [weak self] in
            self?.store.restoreItems(ids)
        }
    }

    private func neighbor(excluding ids: Set<UUID>) -> UUID? {
        let all = displayedIDs
        guard let first = all.firstIndex(where: { ids.contains($0) }) else { return nil }
        return all[(first + 1)...].first { !ids.contains($0) } ?? all[..<first].last { !ids.contains($0) }
    }

    func restore(_ ids: [UUID]) { store.restoreItems(ids); selection.subtract(ids) }

    func deletePermanently(_ ids: [UUID]) {
        do { try store.deletePermanently(ids); selection.subtract(ids) } catch { services.report(error) }
    }

    func emptyTrash() {
        do { try store.emptyTrash(); selection = [] } catch { services.report(error) }
    }

    func move(_ ids: [UUID], to notebookID: UUID?) {
        do { try store.moveItems(ids, toNotebook: notebookID) } catch { services.report(error) }
    }

    func duplicate(_ id: UUID) {
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        do { let copy = try store.duplicateItem(id); reloadAll(); selection = [copy.id] } catch { services.report(error) }
    }

    func toggleFavorite(_ ids: [UUID]) {
        let all = ids.compactMap { store.item($0) }
        store.setFavorite(ids, !all.allSatisfy(\.isFavorite))
    }

    func togglePinned(_ ids: [UUID]) {
        let all = ids.compactMap { store.item($0) }
        store.setPinned(ids, !all.allSatisfy(\.isPinned))
    }

    func copyLink(_ id: UUID) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ItemLink.url(for: id), forType: .string)
        services.notice("Link copied. Paste it into a note to link here.")
    }

    func export(_ ids: [UUID], format: Store.TextExportFormat) {
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.message = "Choose a folder for the exported items."
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        let notes = ids.filter { store.item($0)?.kind == .note }
        let boards = ids.filter { store.item($0)?.kind == .board }
        do {
            var urls = notes.isEmpty ? [] : try store.exportNotes(notes, to: dir, format: format)
            for boardID in boards {
                guard let board = try? store.board(boardID) else { continue }
                let ext = format == .markdown ? "md" : "txt"
                let base = Validation.sanitizeFilename(board.item.displayTitle)
                var dest = dir.appendingPathComponent("\(base).\(ext)")
                var suffix = 2
                while FileManager.default.fileExists(atPath: dest.path) {
                    dest = dir.appendingPathComponent("\(base) \(suffix).\(ext)")
                    suffix += 1
                }
                let text = BoardOutline.markdown(title: board.item.title, doc: board.document, itemTitle: { self.store.item($0)?.displayTitle })
                try Data(text.utf8).write(to: dest, options: .atomic)
                urls.append(dest)
            }
            let count = urls.count
            let noun = boards.isEmpty ? (count == 1 ? "note" : "notes") : (notes.isEmpty ? (count == 1 ? "board" : "boards") : (count == 1 ? "item" : "items"))
            services.notice("Exported \(count) \(noun).", actionTitle: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(urls.isEmpty ? [dir] : urls) }
        } catch { services.report(error) }
    }

    func importFilesPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true; panel.canChooseDirectories = true
        panel.message = "Choose files to add as a new note."
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        newNote(withFiles: panel.urls)
    }
}
