import SwiftUI
import AppKit
import ShadowNotesCore
import ShadowNotesStorage

extension Notebook {
    /// Use the same sibling numbering for moves and proposal destinations.
    static func displayPath(_ id: UUID, in notebooks: [Notebook]) -> String {
        var path: [String] = []
        var visited = Set<UUID>()
        var cursor: UUID? = id
        while let key = cursor {
            guard visited.insert(key).inserted, let nb = notebooks.first(where: { $0.id == key }) else {
                return "Notebook unavailable"
            }
            // Quote literal names that could be read as a system destination,
            // a breadcrumb or a generated sibling number. Double embedded quotes.
            let quote = ["Inbox", "Top Level", "Notebook unavailable"].contains(nb.name) ||
                nb.name.contains("›") || nb.name.contains("\"") || nb.name.hasSuffix(")")
            let label = quote ? "\"" + nb.name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : nb.name
            let peers = notebooks.filter { $0.parentID == nb.parentID && $0.name == nb.name }
            if peers.count > 1, let position = peers.firstIndex(where: { $0.id == key }) {
                path.append("\(label) (\(position + 1))")
            } else { path.append(label) }
            cursor = nb.parentID
        }
        return path.reversed().joined(separator: " › ")
    }
}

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
            case .pinned: return "pinned"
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
        case "pinned": self = .scope(.pinned)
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
    var days: Int? {
        switch self {
        case .any: return nil
        case .week: return 7
        case .month: return 30
        }
    }
    func cutoff(at date: Date) -> Date? {
        days.map { date.addingTimeInterval(-Double($0) * 86_400) }
    }
}

/// Navigation and list state for one main window.
@MainActor
public final class AppModel: ObservableObject {
    public let services: AppServices
    var store: Store { services.store }

    @Published public var sidebar: SidebarSelection = .scope(.allNotes) {
        didSet {
            guard sidebar != oldValue, !revertingScope else { return }
            guard openID == nil || services.flushForTransition() else {
                revertingScope = true
                sidebar = oldValue
                revertingScope = false
                return
            }
            scopeChanged()
        }
    }
    private var revertingScope = false
    @Published public var selection: Set<UUID> = [] {
        didSet {
            // A selection made after Return wins, including reselecting the
            // same row while the next result page is still being computed.
            pendingOpen = nil
            guard selection != oldValue, !revertingSelection else { return }
            if openID != nil, !services.flushForTransition() {
                revertingSelection = true
                selection = oldValue
                revertingSelection = false
                return
            }
            selectionChanged()
        }
    }
    private var revertingSelection = false
    @Published public private(set) var openID: UUID?
    @Published public private(set) var openKind: ItemKind?
    @Published var writingRequest: UUID?
    @Published var canvasRequest: UUID?
    @Published public var sort: ItemSort = .updated { didSet { if sort != oldValue { reloadItems() } } }
    @Published public var viewMode: ListViewMode = .list

    @Published public var searchText = "" {
        didSet { if searchText != oldValue { queryChanged(typing: true) { searchText = oldValue } } }
    }
    @Published public var searchEverywhere = true {
        didSet {
            guard searchEverywhere != oldValue, !suppressSearchTrigger else { return }
            pendingOpen = nil
            searchLimit = 0
            pendingUndoSelection = nil
            runSearch()
        }
    }
    @Published public var filterKind: ItemKind? {
        didSet { if filterKind != oldValue { queryChanged { filterKind = oldValue } } }
    }
    @Published public var filterHasMedia = false {
        didSet { if filterHasMedia != oldValue { queryChanged { filterHasMedia = oldValue } } }
    }
    @Published public var filterEdited: EditedWithin = .any {
        didSet { if filterEdited != oldValue { queryChanged { filterEdited = oldValue } } }
    }
    @Published public var searchFocused = false
    @Published var listFocusRequest = false

    func focusItems() {
        pendingOpen = nil
        writingRequest = nil
        canvasRequest = nil
        if selection.isEmpty || (openID.map { !containsItem($0) } ?? false) {
            selection = displayedItems.first.map { [$0.id] } ?? []
        }
        listFocusRequest = true
    }

    @Published public private(set) var items: [ItemSummary] = []
    @Published public private(set) var hits: [SearchHit]? {
        didSet {
            searchItems = hits?.map(\.item)
            snippets.removeAll(keepingCapacity: true)
            for hit in hits ?? [] where !hit.snippet.isEmpty { snippets[hit.id] = hit.snippet }
        }
    }
    private var searchItems: [ItemSummary]?
    private(set) var snippets: [UUID: String] = [:]
    @Published private(set) var searching = false
    @Published private(set) var searchFailed = false
    private var searchTotal = 0
    private var searchLimit = 0
    private static let listPage = 20_000
    private var listLimit = AppModel.listPage
    private enum PendingOpen: Equatable {
        case first
        case copy(UUID)
    }
    private var pendingOpen: PendingOpen?
    private var selectInCollection = false
    private var resumeInCollection: UUID?
    private var pendingUndoSelection: Set<UUID>?
    private var showingQueryResults = false
    @Published public private(set) var notebooks: [Notebook] = [] {
        didSet { notebookPaths.removeAll(keepingCapacity: true) }
    }
    private var notebookPaths: [UUID: String] = [:]
    @Published public private(set) var tags: [TagCount] = []
    @Published public private(set) var smartCollections: [SmartCollection] = []
    @Published public private(set) var counts = Store.Counts()

    @Published var showTemplateChooser = false
    @Published var renamingNotebook: UUID?
    @Published var renamingItem: UUID?
    @Published var confirmDelete: Store.TrashSnapshot?
    @Published var confirmEmptyTrash: Store.TrashSnapshot?
    @Published var confirmDeleteNotebook: Notebook?
    @Published var showShortcuts = false

    private var observer: NSObjectProtocol?
    private var reloadScheduled = false
    private var pendingScopes: Set<StoreChange.Scope> = []
    private var suppressSearchTrigger = false
    private var searchWork: DispatchWorkItem?
    private var lookup: DispatchWorkItem?
    private let searchQueue = DispatchQueue(label: "studio.shadowfetch.ShadowNotes.search", qos: .userInitiated)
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

    // Retain the user's Everywhere filter while Boards supplies its own kind.
    var kindLocked: Bool { currentScope == .boards && !searchEverywhere }
    var effectiveKind: ItemKind? { kindLocked ? .board : filterKind }
    var filterCount: Int {
        (kindLocked || filterKind == nil ? 0 : 1) + (filterHasMedia ? 1 : 0) + (filterEdited == .any ? 0 : 1)
    }

    /// Reset a combination of filters in one transition, keeping typed words
    /// and scope. A failed save while leaving filter-only search keeps them all.
    func resetFilters() {
        guard filtersActive else { return }
        pendingOpen = nil
        guard !searchText.trimmingCharacters(in: .whitespaces).isEmpty else {
            // Reset the temporary filter inside a saved collection. Escape
            // still follows the current document back to its own notebook.
            if case .smart = sidebar {
                guard openID == nil || services.flushForTransition() else { return }
                resumeInCollection = openID
                selectInCollection = true
                resetSearch()
                return
            }
            finishSearch()
            return
        }
        pendingUndoSelection = nil
        suppressSearchTrigger = true
        clearFilterValues()
        suppressSearchTrigger = false
        searchLimit = 0
        runSearch()
    }

    private func clearFilterValues() {
        if filterKind != nil { filterKind = nil }
        if filterHasMedia { filterHasMedia = false }
        if filterEdited != .any { filterEdited = .any }
    }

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
            case .pinned: return "Pinned"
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
        if scopes.contains(.collections) {
            smartCollections = store.smartCollections()
            if case .smart(let id) = sidebar, !smartCollections.contains(where: { $0.id == id }) { sidebar = .scope(.allNotes) }
        }
        let oldTrash = counts.trash
        if scopes.contains(.items) || scopes.contains(.notebooks) {
            counts = store.counts()
        }
        // Trash and Restore change live tag counts without editing any tags.
        if scopes.contains(.tags) || counts.trash != oldTrash { tags = store.tags() }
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
        searchWork?.cancel()
        lookup?.cancel()
        if searching { searching = false }
        searchGeneration += 1
        if hits != nil { hits = nil }
        searchFailed = false
        if let scope = currentScope {
            let rows = store.items(in: scope, sort: sort, limit: listLimit)
            items = revealing(selection, in: rows, scope: scope)
        }
        pruneSelection()
    }

    // Sorting, restoring a scene or following a deep link can put the target
    // beyond the visible prefix. Don't expand a different notebook on a miss.
    private func revealing(_ ids: Set<UUID>, in rows: [ItemSummary], scope: ItemScope) -> [ItemSummary] {
        guard !ids.isEmpty, rows.count >= listLimit, let total = scopeCount, total > listLimit,
              scope != .recent else { return rows }
        let prefix = rows.prefix(listLimit)
        let missing = ids.subtracting(prefix.map(\.id))
        guard !missing.isEmpty else { return Array(prefix) }
        // Keep only the selected overflow, ordered by the very same query as
        // the prefix. Show More folds those rows back in at their true rank.
        let extra = store.items(in: scope, sort: sort, limit: missing.count, restrictedTo: missing)
        return prefix + extra
    }

    private var scopeCount: Int? {
        switch currentScope {
        case .allNotes: return counts.allNotes
        case .boards: return counts.boards
        case .inbox: return counts.inbox
        case .pinned: return counts.pinned
        case .favorites: return counts.favorites
        case .trash: return counts.trash
        case .notebook(let id): return counts.perNotebook[id]
        case .tag(let tag): return tags.first { $0.name == tag }?.count
        case .recent, .none: return nil
        }
    }

    var sectionTotal: Int {
        if hits != nil { return searchTotal }
        return items.count >= listLimit ? max(items.count, scopeCount ?? 0) : items.count
    }

    var canShowMore: Bool { !searching && !searchFailed && displayedItems.count < sectionTotal }

    func showMore() {
        guard canShowMore else { return }
        if let hits {
            searchLimit = hits.count + (isSearching ? 200 : 500)
            runSearch()
        } else {
            listLimit += Self.listPage
            reloadItems()
        }
    }

    private func pruneSelection() {
        // One open item is the common case. Avoid building an entire ID set
        // on every navigation, including the return from search.
        if selection.count > 1 { selection = selection.intersection(displayedIDs) }
        if let openID, !isSearching, !containsItem(openID) {
            selection = displayedItems.first.map { [$0.id] } ?? []
        }
    }

    private func containsItem(_ id: UUID) -> Bool {
        displayedItems.contains { $0.id == id }
    }

    var displayedIDs: [UUID] { displayedItems.map(\.id) }
    var displayedItems: [ItemSummary] {
        // The ordinary list still belongs to the previous scope while the
        // first set of results is loading. Keep it out of keyboard commands.
        if let searchItems { return searchItems }
        return searching || currentScope == nil ? [] : items
    }

    private func scopeChanged() {
        // Explicit navigation exits global search. Never leave an unrelated
        // item editable next to an empty or different notebook.
        searchFocused = false
        listLimit = Self.listPage
        resumeInCollection = nil
        selectInCollection = currentScope == nil
        resetSearch()
        if selectInCollection {
            selection = []
        } else if selection.isEmpty, let first = items.first {
            selection = [first.id]
        }
    }

    private func selectionChanged() {
        pendingUndoSelection = nil
        if !selection.isEmpty {
            selectInCollection = false
            resumeInCollection = nil
        }
        writingRequest = nil
        canvasRequest = nil
        if selection.count == 1, let id = selection.first {
            guard id != openID else { return }
            if let scope = currentScope, !isSearching, canShowMore, !containsItem(id) {
                items = revealing([id], in: items, scope: scope)
            }
            openID = id
            openKind = store.item(id)?.kind
            if openKind == .board, !isTrash { store.markOpened(id) }
        } else {
            openID = nil; openKind = nil
        }
    }

    // MARK: Search

    private func queryChanged(typing: Bool = false, restore: () -> Void) {
        guard !suppressSearchTrigger else { return }
        pendingOpen = nil
        searchLimit = 0
        pendingUndoSelection = nil
        guard isSearching else {
            // Backspace and filter changes have already updated their binding.
            // If the editor blocks navigation, keep the live result in search.
            if !finishSearch() {
                suppressSearchTrigger = true
                restore()
                suppressSearchTrigger = false
            }
            return
        }
        // A global search begun in Trash targets live results. The deleted
        // selection must stop receiving menu commands before results arrive.
        if isTrash, hits == nil, !selection.isEmpty { selection = [] }
        guard typing else { runSearch(); return }
        searchGeneration += 1
        searchWork?.cancel()
        lookup?.cancel()
        if !searching { searching = true }
        let work = DispatchWorkItem { [weak self] in self?.runSearch() }
        searchWork = work
        // Coalesce same-turn key events without making every query wait for
        // a timer. The serial worker and generation check discard stale work.
        DispatchQueue.main.async(execute: work)
    }

    func openSearchResult() {
        // A lookup is already queued or running. Let its generation consume
        // Return once, even if the user holds the key down.
        if searching { pendingOpen = .first; return }
        guard let first = hits?.first else { return }
        open(first.id)
        requestWritingFocus(on: first.id)
    }

    func buildQuery() -> SearchQuery {
        var query = SearchQuery(text: searchText, kind: effectiveKind, modifiedAfter: filterEdited.cutoff(at: store.now()),
                                hasMedia: filterHasMedia ? true : nil, limit: 200)
        if !searchEverywhere {
            switch currentScope {
            case .notebook(let id): query.notebookID = id
            case .inbox: query.inboxOnly = true
            case .favorites: query.favoritesOnly = true
            case .pinned: query.pinnedOnly = true
            case .tag(let tag): query.tag = tag
            default: break
            }
        }
        return query
    }

    func runSearch() {
        searchGeneration += 1
        searchWork?.cancel()
        lookup?.cancel()
        let query: SearchQuery
        let userQuery = isSearching
        if case .smart(let id) = sidebar, !userQuery {
            guard var saved = smartCollections.first(where: { $0.id == id })?.query else { hits = []; searchTotal = 0; searching = false; return }
            // Resolve only explicit rolling filters on the execution copy.
            // Legacy dates cannot tell us whether the user intended a range.
            if let days = saved.modifiedWithinDays, let period = EditedWithin.allCases.first(where: { $0.days == days }) {
                saved.modifiedAfter = period.cutoff(at: store.now())
            }
            saved.limit = 500
            query = saved
        } else if userQuery {
            resumeInCollection = nil
            selectInCollection = false
            query = buildQuery()
        } else { reloadItems(); return }
        // Preserve loaded pages across refreshes, never across a different query.
        let limit = max(searchLimit, query.limit)
        var retained = pendingUndoSelection ?? []
        if let resumeInCollection { retained.insert(resumeInCollection) }
        if case .copy(let id) = pendingOpen { retained.insert(id) }
        if searchLimit > 0 { retained.formUnion(selection) }
        let keeping = retained
        if !searching { searching = true }
        if searchFailed { searchFailed = false }
        let generation = searchGeneration, store = store
        let work = DispatchWorkItem { [weak self] in
            let page = try? store.searchWindow(query, limit: limit, keeping: keeping)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.searchGeneration == generation else { return }
                self.searching = false
                let target = self.pendingOpen
                self.pendingOpen = nil
                guard let page else {
                    self.searchFailed = true
                    self.searchTotal = 0
                    self.hits = []
                    if case .copy(let id) = target { self.open(id) }
                    return
                }
                let result = page.hits
                self.searchTotal = page.total
                self.searchLimit = max(limit, result.count)
                self.showingQueryResults = userQuery
                self.hits = result
                // Only the latest result generation may consume Undo. Store
                // refreshes can supersede a lookup before it finishes.
                let restoredIDs = self.pendingUndoSelection?.intersection(self.displayedIDs)
                self.pendingUndoSelection = nil
                if case .copy(let id) = target {
                    // Use fresh results to decide whether the copy belongs
                    // here or needs to be revealed in its own notebook.
                    self.open(id)
                } else if target == .first || self.selectInCollection {
                    let focus = target == .first || self.resumeInCollection != nil
                    let restored = self.resumeInCollection.flatMap { id in result.first { $0.id == id } }
                    self.resumeInCollection = nil
                    self.selectInCollection = false
                    let chosen = restored ?? result.first
                    self.selection = chosen.map { [$0.id] } ?? []
                    if focus, let id = chosen?.id { self.requestWritingFocus(on: id) }
                } else if let restoredIDs, !restoredIDs.isEmpty {
                    self.selection = restoredIDs
                } else {
                    // A grid, unlike a native list, cannot prune its selection
                    // automatically when a query hides part of a group.
                    self.pruneSelection()
                }
            }
        }
        lookup = work
        searchQueue.async(execute: work)
    }

    func showTrash() {
        // A direct navigation command takes precedence over following a hit.
        if isTrash {
            guard !isSearching || services.flushForTransition() else { return }
            resetSearch()
        } else {
            sidebar = .scope(.trash)
        }
    }

    func clearSearch() {
        // Smart collections also have hits when the field is empty. Escape
        // then only returns focus to the editor.
        guard isSearching else { return }
        finishSearch()
    }

    @discardableResult
    private func finishSearch() -> Bool {
        // Escape should leave the writer in the chosen document, including
        // when a global search led outside the notebook they started in.
        if showingQueryResults, let openID, hits?.contains(where: { $0.id == openID }) == true,
           currentScope == nil || !items.contains(where: { $0.id == openID }),
           let item = store.item(openID), item.trashedAt == nil {
            let destination = SidebarSelection.scope(item.notebookID.map(ItemScope.notebook) ?? .inbox)
            if sidebar != destination {
                sidebar = destination
                return sidebar == destination
            }
        }
        // Another window may have removed the note from the cached list while
        // searching. Save before clearing hits, since reloading can switch notes.
        guard openID == nil || services.flushForTransition() else { return false }
        resetSearch()
        return true
    }

    private func resetSearch() {
        pendingUndoSelection = nil
        showingQueryResults = false
        searchLimit = 0
        searchFailed = false
        pendingOpen = nil
        if searching { searching = false }
        searchWork?.cancel()
        lookup?.cancel()
        searchWork = nil
        searchGeneration += 1
        suppressSearchTrigger = true
        if !searchText.isEmpty { searchText = "" }
        clearFilterValues()
        suppressSearchTrigger = false
        if hits != nil { hits = nil }
        reloadItems()
    }

    func saveSearchAsCollection(named name: String) {
        var query = buildQuery(); query.limit = 500
        query.modifiedWithinDays = filterEdited.days
        let collection = SmartCollection(name: name.isEmpty ? (searchText.isEmpty ? "Saved Search" : searchText) : name, query: query)
        do {
            try store.saveSmartCollection(collection)
            smartCollections = store.smartCollections()
            sidebar = .smart(collection.id)
        } catch { services.report(error) }
    }

    // MARK: Actions

    public func open(_ id: UUID) {
        guard let item = store.item(id) else { services.notice("That item is no longer available."); return }
        // A link can leave a live search result in Trash. Keep both the query
        // and its results until the editor permits that transition.
        if isSearching, item.trashedAt != nil || !containsItem(id) {
            guard openID == nil || services.flushForTransition() else { return }
            resetSearch()
        }
        if let scope = currentScope, !isSearching, canShowMore, !containsItem(id) {
            // A rejected selection must keep its previous overflow row.
            guard openID == nil || services.flushForTransition() else { return }
            items = revealing([id], in: items, scope: scope)
        }
        if item.trashedAt != nil {
            sidebar = .scope(.trash)
        }
        else if !containsItem(id) {
            sidebar = item.notebookID.map { .scope(.notebook($0)) } ?? .scope(.inbox)
        }
        selection = [id]
    }

    public func newNote() {
        guard services.flushForTransition() else { return }
        if isTrash || currentScope == .boards || currentScope == nil { sidebar = .scope(.allNotes) }
        if isSearching { resetSearch() }
        do {
            let initialTags: [String]
            if case .tag(let tag) = currentScope { initialTags = [tag] } else { initialTags = [] }
            let note = try store.createNote(in: targetNotebookID, tags: initialTags,
                                            isFavorite: currentScope == .favorites, isPinned: currentScope == .pinned)
            reloadAll()
            selection = [note.id]
            requestWritingFocus(on: note.id)
        } catch { services.report(error) }
    }

    public func renameItem(_ id: UUID, to rawTitle: String) {
        guard services.flushForTransition() else { return }
        do {
            try store.renameItem(id, to: rawTitle)
            reloadAll()
        } catch { services.report(error) }
    }

    public func newBoard(_ template: BoardTemplate) {
        guard services.flushForTransition() else { return }
        if isTrash { sidebar = .scope(.boards) }
        if isSearching { resetSearch() }
        do {
            let board = try store.createBoard(in: targetNotebookID, title: template == .blank ? "" : template.label, document: template.document())
            reloadAll()
            if !containsItem(board.id) { sidebar = .scope(.boards) }
            selection = [board.id]
            requestWritingFocus(on: board.id)
        } catch { services.report(error) }
    }

    /// Bind the destination before file providers start resolving. Imports
    /// can outlive either the user's selection or the destination notebook.
    func fileDropReceiver() -> ([URL]) -> Void {
        let destination = isTrash ? nil : targetNotebookID
        let originalScope = sidebar, originalSelection = selection
        let originalQuery = searchText, mode = Preferences.importMode
        return { [self] files in
            let ticket = services.beginInsertion()
            Task { @MainActor in
                defer { services.finishInsertion(ticket) }
                let attachments = await services.importFiles(files, mode: mode)
                guard !attachments.isEmpty else { return }
                let blocks = attachments.map { ContentBlock(kind: $0.category.blockKind, attachmentID: $0.id) } + [ContentBlock(kind: .paragraph)]
                let title = attachments.count == 1 ? (attachments[0].filename as NSString).deletingPathExtension : ""
                do {
                    let note = try store.createNote(in: destination, title: title, blocks: blocks)
                    let stillHere = sidebar == originalScope && selection == originalSelection && searchText == originalQuery
                    reloadAll()
                    if stillHere { open(note.id) }
                    else if services.banner?.isError != true {
                        services.notice("Files added to a new note.", actionTitle: "Show Note") { [weak self] in self?.open(note.id) }
                    }
                } catch {
                    services.discardUnusedImports(attachments)
                    services.report(error)
                }
            }
        }
    }

    func requestWritingFocus(on id: UUID) {
        guard openID == id, let item = store.item(id), item.trashedAt == nil else { return }
        switch item.kind {
        case .note: writingRequest = id
        case .board: canvasRequest = id
        }
    }

    func resumeWriting(savedID: UUID?, launchID: UUID?) {
        if let launchID, store.item(launchID)?.trashedAt == nil, store.item(launchID) != nil {
            open(launchID)
        } else if let savedID, let item = store.item(savedID), item.trashedAt == nil {
            if selectInCollection {
                // The previous scope's rows cannot tell us whether the
                // restored note or board belongs to this saved query.
                resumeInCollection = savedID
                runSearch()
                return
            }
            open(savedID)
        } else if sidebar == .scope(.allNotes), let recent = store.lastOpenedItemID {
            open(recent)
        } else if openID == nil, let first = items.first, currentScope != nil {
            selection = [first.id]
        }
        if let openID { requestWritingFocus(on: openID) }
    }

    func newNotebook(parent: UUID? = nil) {
        guard services.flushForTransition() else { return }
        do {
            let nb = try store.createNotebook(name: "New Notebook", parentID: parent)
            reloadAll()
            sidebar = .scope(.notebook(nb.id))
            renamingNotebook = nb.id
        } catch { services.report(error) }
    }

    func notebookPath(_ id: UUID) -> String {
        if let cached = notebookPaths[id] { return cached }
        let result = Notebook.displayPath(id, in: notebooks)
        notebookPaths[id] = result
        return result
    }

    func moveNotebook(_ id: UUID, to parent: UUID?) {
        guard services.flushForTransition() else { return }
        do {
            try store.moveNotebook(id, toParent: parent)
            reloadAll()
            sidebar = .scope(.notebook(id))
        } catch { services.report(error) }
    }

    func renameNotebook(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do { try store.renameNotebook(id, to: trimmed) } catch { services.report(error) }
    }

    func deletionMessage(for notebook: Notebook) -> String {
        let tree = Set(store.descendantNotebookIDs(of: notebook.id))
        let nested = tree.subtracting([notebook.id]).count
        let grants = store.agentClients().reduce(0) { $0 + tree.intersection($1.notebookIDs).count }
        let name = notebookPath(notebook.id)
        let children = nested == 0 ? "" : " and \(nested) nested notebook\(nested == 1 ? "" : "s")"
        let access = grants == 0 ? "" : " This also removes \(grants) agent access grant\(grants == 1 ? "" : "s")."
        return "“\(name)”\(children) will be permanently deleted.\(access)\n\nNotes and boards move to Trash. Restoring them sends them to Inbox, or to Recovered Drafts if Inbox is shared. Restoring items won’t recreate notebooks or their sharing settings."
    }

    func deleteNotebook(_ notebook: Notebook) {
        guard services.flushForTransition() else { return }
        do {
            try store.deleteNotebook(notebook.id)
            services.notice("“\(notebook.name)” was removed. Its notes and boards are in Trash.", actionTitle: "Show Trash") { [weak self] in
                self?.showTrash()
            }
        } catch { services.report(error) }
    }

    var selectedRows: [ItemSummary] {
        guard let first = selection.first else { return [] }
        if selection.count == 1 { return displayedItems.first { $0.id == first }.map { [$0] } ?? [] }
        return displayedItems.filter { selection.contains($0.id) }
    }

    var itemCommands: SelectionCommands? {
        guard !searching, !searchFailed, !selection.isEmpty else { return nil }
        let rows = selectedRows
        guard rows.count == selection.count, rows.allSatisfy({ $0.trashedAt == nil }) else { return nil }
        return SelectionCommands(rows: rows)
    }

    func ids(for id: UUID) -> [UUID] {
        selection.count > 1 && selection.contains(id) ? selectedRows.map(\.id) : [id]
    }

    func trashSelection() {
        // Both Delete and the shortcut must target a complete live selection.
        guard let command = itemCommands else { return }
        trash(command.ids)
    }

    func trashFromMenu(_ ids: [UUID]) {
        // A contextual click can legitimately target one unselected row.
        // A group must still be the entire selection when its action fires.
        guard !searching, !searchFailed, !ids.isEmpty else { return }
        if ids.count == 1, let id = ids.first {
            guard displayedItems.contains(where: { $0.id == id && $0.trashedAt == nil }) else { return }
        } else {
            guard let command = itemCommands, command.ids.count == ids.count,
                  Set(command.ids) == Set(ids) else { return }
        }
        trash(ids)
    }

    func trash(_ ids: [UUID]) {
        guard !ids.isEmpty, services.flushForTransition() else { return }
        let next = neighbor(excluding: Set(ids))
        guard services.changeItems(ids, .trash) else { return }
        selection = next.map { [$0] } ?? []
        let location = (sidebar, selection, searchText)
        let filters = (searchEverywhere, filterKind, filterHasMedia, filterEdited)
        services.notice(ids.count == 1 ? "Moved to Trash." : "Moved \(ids.count) items to Trash.", actionTitle: "Undo") { [weak services, weak self] in
            // The shared banner can outlive the window that moved the items.
            // Only restore the selection if the writer is still in the same place.
            guard services?.changeItems(ids, .restore) == true else { return }
            guard let self, (self.sidebar, self.selection, self.searchText) == location,
                  (self.searchEverywhere, self.filterKind, self.filterHasMedia, self.filterEdited) == filters else { return }
            if self.isSearching || self.currentScope == nil {
                self.pendingUndoSelection = Set(ids)
                self.runSearch()
                return
            }
            self.reloadItems()
            if ids.count == 1, let first = ids.first { self.open(first) }
            else { self.selection = Set(ids).intersection(self.displayedIDs) }
        }
    }

    private func neighbor(excluding ids: Set<UUID>) -> UUID? {
        let all = displayedIDs
        guard let first = all.firstIndex(where: { ids.contains($0) }) else { return nil }
        return all[(first + 1)...].first { !ids.contains($0) } ?? all[..<first].last { !ids.contains($0) }
    }

    func restore(_ ids: [UUID]) {
        if services.changeItems(ids, .restore) { selection.subtract(ids) }
    }

    func requestPermanentDelete(_ ids: [UUID]) {
        guard isTrash, !isSearching, confirmDelete == nil else { return }
        let targets = Set(ids)
        let rows = displayedItems.filter { targets.contains($0.id) }
        guard rows.count == ids.count, let snapshot = Store.TrashSnapshot.selection(rows) else {
            services.notice("The selection changed. Review Trash and try again.")
            return
        }
        confirmDelete = snapshot
    }

    func deletePermanently(_ snapshot: Store.TrashSnapshot) {
        confirmDelete = nil
        guard services.flushForTransition() else { return }
        do {
            try store.deletePermanently(ifUnchanged: snapshot)
            selection.subtract(snapshot.ids)
            services.notice(snapshot.count == 1 ? "Item permanently deleted." : "\(snapshot.count) items permanently deleted.")
        } catch {
            if (error as? StorageError)?.code == "trash_changed" { reloadAll() }
            services.report(error)
        }
    }

    func requestEmptyTrash() {
        do {
            let snapshot = try store.trashSnapshot()
            guard snapshot.count > 0 else {
                reloadAll()
                services.notice("Trash is already empty.")
                return
            }
            confirmEmptyTrash = snapshot
        } catch { services.report(error) }
    }

    func emptyTrash(_ snapshot: Store.TrashSnapshot) {
        confirmEmptyTrash = nil
        guard services.flushForTransition() else { return }
        do {
            try store.emptyTrash(ifUnchanged: snapshot)
            if isTrash && !isSearching { selection = [] }
            services.notice("Trash emptied.")
        } catch {
            if (error as? StorageError)?.code == "trash_changed" { reloadAll() }
            services.report(error)
        }
    }

    func move(_ ids: [UUID], to notebookID: UUID?) {
        guard !ids.isEmpty, services.flushForTransition() else { return }
        let followSelection = ids.count == 1 && ids.first == openID
        do {
            try store.moveItems(ids, toNotebook: notebookID)
            reloadAll()
            if followSelection, let id = ids.first {
                if isSearching { resetSearch() }
                sidebar = notebookID.map { .scope(.notebook($0)) } ?? .scope(.inbox)
                selection = [id]
            }
        } catch { services.report(error) }
    }

    func duplicate(_ id: UUID) {
        guard services.flushForTransition() else { return }
        do {
            let copy = try store.duplicateItem(id)
            if isSearching || currentScope == nil {
                // A saved query may include the copy by tag but exclude it by
                // pinned status. Wait for its membership in the next result.
                pendingOpen = .copy(copy.id)
                pendingUndoSelection = nil
                selectInCollection = false
                resumeInCollection = nil
                reloadAll()
            } else {
                reloadAll()
                open(copy.id)
            }
        } catch { services.report(error) }
    }

    func toggleFavorite(_ ids: [UUID]) {
        let all = ids.compactMap { store.item($0) }
        services.changeItems(ids, .favorite(!all.allSatisfy(\.isFavorite)))
    }

    func copyLink(_ id: UUID, write: (String) -> Bool = { link in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(link, forType: .string)
    }) {
        guard write(ItemLink.url(for: id)) else {
            services.report(StorageError("clipboard_failed", "The link couldn’t be copied. Try Copy Link again."))
            return
        }
        services.notice("Link copied. Paste it into a note to link here.")
    }

    func export(_ ids: [UUID], format: Store.TextExportFormat) {
        guard services.flushForTransition() else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.message = format.fidelityNotice
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        services.exportItems(ids, to: dir, format: format)
    }

    func importFilesPanel() {
        let receive = fileDropReceiver()
        let panel = NSOpenPanel()
        services.preparePanel(panel)
        panel.allowsMultipleSelection = true; panel.canChooseDirectories = true
        panel.message = "Choose files to add as a new note."
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        receive(panel.urls)
    }
}
