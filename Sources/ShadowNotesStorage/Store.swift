import Foundation
import ShadowNotesCore

/// Where a workspace keeps its files. Authoritative data and rebuildable caches are kept apart.
public struct WorkspacePaths: Sendable {
    public let root: URL
    public let caches: URL

    public init(root: URL, caches: URL? = nil) {
        self.root = root
        self.caches = caches ?? root.appendingPathComponent("Caches", isDirectory: true)
    }

    public var database: URL { root.appendingPathComponent("ShadowNotes.sqlite") }
    public var objects: URL { root.appendingPathComponent("Objects", isDirectory: true) }
    public var staging: URL { root.appendingPathComponent("Staging", isDirectory: true) }
    public var thumbnails: URL { caches.appendingPathComponent("Thumbnails", isDirectory: true) }
    public var agentSocket: URL { root.appendingPathComponent("agent.sock") }

    /// Default location: ~/Library/Application Support/ShadowNotes, caches in ~/Library/Caches/ShadowNotes.
    /// `SHADOWNOTES_WORKSPACE` overrides the root (used by tests so the real workspace is never touched).
    public static func `default`() -> WorkspacePaths {
        let fm = FileManager.default
        if let override = ProcessInfo.processInfo.environment["SHADOWNOTES_WORKSPACE"], !override.isEmpty {
            return WorkspacePaths(root: URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true))
        }
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ShadowNotes", isDirectory: true)
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ShadowNotes", isDirectory: true)
        return WorkspacePaths(root: support, caches: caches)
    }

    func prepare() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        for dir in [objects, staging, thumbnails] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    }
}

public enum ItemScope: Hashable, Sendable {
    case allNotes, inbox, boards, favorites, trash, recent
    case notebook(UUID)
    case tag(String)
}

public struct StoreChange: Sendable {
    public enum Scope: String, Sendable { case items, notebooks, tags, content, attachments, agents, proposals, collections }
    public var scopes: Set<Scope> = []
    public var itemIDs: Set<UUID> = []
    /// Tokens identifying who made the change, so an editor can ignore its own saves.
    public var sources: Set<String> = []
}

/// The single owner of the workspace database. Every mutation — from the UI or from an agent — goes through here.
public final class Store: @unchecked Sendable {
    public static let didChangeNotification = Notification.Name("ShadowNotesStoreDidChange")

    public let paths: WorkspacePaths
    let db: Database
    private let searchDB: Database
    private let lock = NSRecursiveLock()
    private let searchLock = NSLock()
    private var pendingChange = StoreChange()
    private var deferredChange = StoreChange()
    private var hasDeferredChange = false
    private var changeScheduled = false
    var dirtyIndexItems = Set<UUID>()
    /// Injected clock for deterministic tests.
    public var now: () -> Date = { Date() }

    public init(paths: WorkspacePaths) throws {
        self.paths = paths
        try paths.prepare()
        db = try Database(path: paths.database.path)
        try Schema.migrate(db)
        searchDB = try Database(path: paths.database.path, readOnly: true)
        db.onTransactionCommit = { [weak self] in self?.flushDeferredNotifications() }
        db.onTransactionRollback = { [weak self] in self?.discardDeferredNotifications() }
        if meta("needs_search_rowid_rebuild") == "1" {
            if indexedItemCount > 0 { try rebuildSearchIndex() }
            setMeta("needs_search_rowid_rebuild", nil)
        }
        cleanStaging()
    }

    public convenience init(root: URL) throws { try self.init(paths: WorkspacePaths(root: root)) }

    public func close() {
        sync {
            flushIndex()
            searchLock.lock()
            searchDB.close()
            searchLock.unlock()
            db.close()
        }
    }

    @discardableResult
    func sync<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    func searchSync<T>(_ body: (Database) throws -> T) rethrows -> T {
        searchLock.lock(); defer { searchLock.unlock() }
        return try body(searchDB)
    }

    func notify(_ scopes: Set<StoreChange.Scope>, items: [UUID] = [], source: String? = nil) {
        lock.lock()
        if db.isInTransaction {
            deferredChange.scopes.formUnion(scopes)
            deferredChange.itemIDs.formUnion(items)
            if let source { deferredChange.sources.insert(source) } else { deferredChange.sources.insert("") }
            hasDeferredChange = true
            lock.unlock()
            return
        }
        enqueueNotificationLocked(scopes: scopes, items: items, sources: [source ?? ""])
        lock.unlock()
    }

    private func flushDeferredNotifications() {
        lock.lock()
        guard hasDeferredChange else { lock.unlock(); return }
        let change = deferredChange
        deferredChange = StoreChange()
        hasDeferredChange = false
        enqueueNotificationLocked(scopes: change.scopes, items: Array(change.itemIDs), sources: change.sources)
        lock.unlock()
    }

    private func discardDeferredNotifications() {
        lock.lock()
        deferredChange = StoreChange()
        hasDeferredChange = false
        lock.unlock()
    }

    private func enqueueNotificationLocked(scopes: Set<StoreChange.Scope>, items: [UUID], sources: Set<String>) {
        pendingChange.scopes.formUnion(scopes)
        pendingChange.itemIDs.formUnion(items)
        pendingChange.sources.formUnion(sources)
        guard !changeScheduled else { return }
        changeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let change = self.pendingChange
            self.pendingChange = StoreChange()
            self.changeScheduled = false
            self.lock.unlock()
            NotificationCenter.default.post(name: Store.didChangeNotification, object: self, userInfo: ["change": change])
        }
    }

    // MARK: - Meta

    public func meta(_ key: String) -> String? {
        sync { try? db.first("SELECT value FROM meta WHERE key = ?", [key]) { $0.string("value") } }
    }

    public func setMeta(_ key: String, _ value: String?) {
        sync {
            if let value { try? db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, value]) }
            else { try? db.run("DELETE FROM meta WHERE key = ?", [key]) }
        }
    }

    /// Runs SQLite's full integrity check. Returns nil when healthy, otherwise a description.
    public func integrityProblem() -> String? {
        sync {
            let rows = (try? db.query("PRAGMA integrity_check") { $0.string("integrity_check") }) ?? ["check failed"]
            return rows == ["ok"] ? nil : rows.prefix(5).joined(separator: "; ")
        }
    }

    /// Faster structural integrity check for launch (skips cross-checking every index entry).
    public func quickIntegrityProblem() -> String? {
        sync {
            let rows = (try? db.query("PRAGMA quick_check") { $0.string("quick_check") }) ?? ["check failed"]
            return rows == ["ok"] ? nil : rows.prefix(5).joined(separator: "; ")
        }
    }

    // MARK: - Notebooks

    public func notebooks() -> [Notebook] {
        sync {
            (try? db.query("SELECT * FROM notebooks ORDER BY sort_index, name COLLATE NOCASE") { Self.notebook($0) }) ?? []
        }
    }

    public func notebook(_ id: UUID) -> Notebook? {
        sync { try? db.first("SELECT * FROM notebooks WHERE id = ?", [id]) { Self.notebook($0) } }
    }

    static func notebook(_ r: Row) -> Notebook {
        Notebook(id: r.uuid("id"), name: r.string("name"), parentID: r.optUUID("parent_id"), sortIndex: r.double("sort_index"),
                 createdAt: r.date("created_at"), modifiedAt: r.date("modified_at"), isSample: r.bool("is_sample"))
    }

    func depth(ofNotebook id: UUID?) -> Int {
        var depth = 0, current = id
        while let c = current, depth < 32 {
            depth += 1
            current = (try? db.first("SELECT parent_id FROM notebooks WHERE id = ?", [c]) { $0.optUUID("parent_id") }) ?? nil
        }
        return depth
    }

    @discardableResult
    public func createNotebook(name: String, parentID: UUID? = nil, id: UUID = UUID(), isSample: Bool = false) throws -> Notebook {
        try sync {
            let clean = String(Validation.cleanTitle(name).prefix(Limits.maxNotebookNameLength))
            guard !clean.isEmpty else { throw StorageError("invalid_argument", "A notebook needs a name.") }
            if let parentID {
                guard notebook(parentID) != nil else { throw StorageError.notFound("The parent notebook") }
                guard depth(ofNotebook: parentID) < Limits.maxNotebookDepth else {
                    throw StorageError("too_deep", "Notebooks can be nested up to \(Limits.maxNotebookDepth) levels.")
                }
            }
            let t = now()
            let sort = Double(try db.scalarInt("SELECT COALESCE(MAX(sort_index), 0) + 1 FROM notebooks"))
            try db.run("INSERT INTO notebooks(id, name, parent_id, sort_index, created_at, modified_at, is_sample) VALUES(?,?,?,?,?,?,?)",
                       [id, clean, parentID, sort, t, t, isSample])
            notify([.notebooks])
            return Notebook(id: id, name: clean, parentID: parentID, sortIndex: sort, createdAt: t, modifiedAt: t, isSample: isSample)
        }
    }

    public func renameNotebook(_ id: UUID, to name: String) throws {
        try sync {
            let clean = String(Validation.cleanTitle(name).prefix(Limits.maxNotebookNameLength))
            guard !clean.isEmpty else { throw StorageError("invalid_argument", "A notebook needs a name.") }
            try db.run("UPDATE notebooks SET name = ?, modified_at = ? WHERE id = ?", [clean, now(), id])
            notify([.notebooks])
        }
    }

    public func moveNotebook(_ id: UUID, toParent parentID: UUID?) throws {
        try sync {
            guard notebook(id) != nil else { throw StorageError.notFound("That notebook") }
            if let parentID { guard notebook(parentID) != nil else { throw StorageError.notFound("The parent notebook") } }
            var cursor = parentID
            while let c = cursor {
                guard c != id else { throw StorageError("invalid_argument", "A notebook cannot be moved inside itself.") }
                cursor = notebook(c)?.parentID
            }
            guard depth(ofNotebook: parentID) + subtreeHeight(id) <= Limits.maxNotebookDepth else {
                throw StorageError("too_deep", "Notebooks can be nested up to \(Limits.maxNotebookDepth) levels.")
            }
            try db.run("UPDATE notebooks SET parent_id = ?, modified_at = ? WHERE id = ?", [parentID, now(), id])
            notify([.notebooks])
        }
    }

    private func subtreeHeight(_ id: UUID) -> Int {
        let children = (try? db.query("SELECT id FROM notebooks WHERE parent_id = ?", [id]) { $0.uuid("id") }) ?? []
        return 1 + (children.map(subtreeHeight).max() ?? 0)
    }

    public func descendantNotebookIDs(of id: UUID) -> [UUID] {
        sync {
            var out = [id], queue = [id]
            while let current = queue.popLast() {
                let children = (try? db.query("SELECT id FROM notebooks WHERE parent_id = ?", [current]) { $0.uuid("id") }) ?? []
                out.append(contentsOf: children); queue.append(contentsOf: children)
            }
            return out
        }
    }

    /// Removes a notebook and its sub-notebooks. Their notes and boards move to the Trash (restorable); nothing is erased.
    public func deleteNotebook(_ id: UUID) throws {
        try sync {
            let ids = descendantNotebookIDs(of: id)
            try db.transaction {
                let t = now()
                for nb in ids {
                    let affected = try db.query("SELECT rowid, id FROM items WHERE notebook_id = ? AND trashed_at IS NULL", [nb]) { ($0.int64("rowid"), $0.uuid("id")) }
                    try db.run("UPDATE items SET trashed_at = COALESCE(trashed_at, ?), notebook_id = NULL WHERE notebook_id = ?", [t, nb])
                    for (rowid, itemID) in affected {
                        try deleteSearchEntry(itemID, rowid: rowid)
                        dirtyIndexItems.remove(itemID)
                    }
                    try db.run("DELETE FROM agent_grants WHERE notebook_id = ?", [nb])
                }
                for nb in ids.reversed() { try db.run("DELETE FROM notebooks WHERE id = ?", [nb]) }
            }
            notify([.notebooks, .items, .agents])
        }
    }

    // MARK: - Items

    static let itemColumns = """
        items.*, (SELECT group_concat(t.name, char(31)) FROM item_tags it JOIN tags t ON t.id = it.tag_id WHERE it.item_id = items.id) AS tag_list
        """

    static func item(_ r: Row) -> ItemSummary {
        ItemSummary(id: r.uuid("id"), kind: ItemKind(rawValue: r.string("kind")) ?? .note, notebookID: r.optUUID("notebook_id"),
                    title: r.string("title"), excerpt: r.string("excerpt"), createdAt: r.date("created_at"),
                    modifiedAt: r.date("modified_at"), trashedAt: r.optDate("trashed_at"), isFavorite: r.bool("favorite"),
                    isPinned: r.bool("pinned"), sortIndex: r.double("sort_index"), revision: r.int("revision"),
                    provenance: Provenance(rawValue: r.string("provenance")) ?? .human, sourceName: r.optString("source_name"),
                    thumbnailAttachmentID: r.optUUID("thumb_attachment_id"),
                    tags: (r.optString("tag_list") ?? "").split(separator: "\u{1F}").map(String.init).sorted())
    }

    public func item(_ id: UUID) -> ItemSummary? {
        sync { try? db.first("SELECT \(Self.itemColumns) FROM items WHERE id = ?", [id]) { Self.item($0) } }
    }

    public func items(in scope: ItemScope, sort: ItemSort = .updated, limit: Int = 20_000) -> [ItemSummary] {
        sync {
            var conditions: [String] = [], params: [SQLBindable?] = []
            var live = true
            switch scope {
            case .allNotes: conditions.append("kind = 'note'")
            case .inbox: conditions.append("notebook_id IS NULL")
            case .boards: conditions.append("kind = 'board'")
            case .favorites: conditions.append("favorite = 1")
            case .trash: live = false; conditions.append("trashed_at IS NOT NULL")
            case .recent: break
            case .notebook(let id):
                let ids = descendantNotebookIDs(of: id)
                conditions.append("notebook_id IN (\(ids.map { _ in "?" }.joined(separator: ",")))")
                params.append(contentsOf: ids.map { $0 as SQLBindable? })
            case .tag(let tag):
                conditions.append("id IN (SELECT it.item_id FROM item_tags it JOIN tags t ON t.id = it.tag_id WHERE t.name = ?)")
                params.append(tag)
            }
            if live { conditions.append("trashed_at IS NULL") }
            var order: String
            switch sort {
            case .updated: order = "modified_at DESC"
            case .created: order = "created_at DESC"
            case .title: order = "title COLLATE NOCASE ASC, modified_at DESC"
            case .manual: order = "sort_index ASC, created_at DESC"
            }
            if case .trash = scope { order = "trashed_at DESC" } else if case .recent = scope { order = "COALESCE(opened_at, modified_at) DESC" } else { order = "pinned DESC, " + order }
            let cap = { if case .recent = scope { return min(limit, 30) } else { return limit } }()
            let sql = "SELECT \(Self.itemColumns) FROM items WHERE \(conditions.joined(separator: " AND ")) ORDER BY \(order) LIMIT \(cap)"
            return (try? db.query(sql, params) { Self.item($0) }) ?? []
        }
    }

    public struct Counts: Equatable, Sendable {
        public var inbox = 0, trash = 0, favorites = 0
        public var perNotebook: [UUID: Int] = [:]
        public init() {}
    }

    public func counts() -> Counts {
        sync {
            var c = Counts()
            c.inbox = (try? db.scalarInt("SELECT COUNT(*) FROM items WHERE notebook_id IS NULL AND trashed_at IS NULL")) ?? 0
            c.trash = (try? db.scalarInt("SELECT COUNT(*) FROM items WHERE trashed_at IS NOT NULL")) ?? 0
            c.favorites = (try? db.scalarInt("SELECT COUNT(*) FROM items WHERE favorite = 1 AND trashed_at IS NULL")) ?? 0
            let rows = (try? db.query("SELECT notebook_id, COUNT(*) AS n FROM items WHERE trashed_at IS NULL AND notebook_id IS NOT NULL GROUP BY notebook_id") { ($0.uuid("notebook_id"), $0.int("n")) }) ?? []
            for (id, n) in rows { c.perNotebook[id] = n }
            return c
        }
    }

    func insertItem(_ item: ItemSummary) throws {
        try db.run("""
            INSERT INTO items(id, kind, notebook_id, title, excerpt, created_at, modified_at, trashed_at, favorite, pinned, sort_index, revision, provenance, source_name, thumb_attachment_id)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, [item.id, item.kind.rawValue, item.notebookID, item.title, item.excerpt, item.createdAt, item.modifiedAt, item.trashedAt,
                  item.isFavorite, item.isPinned, item.sortIndex, item.revision, item.provenance.rawValue, item.sourceName, item.thumbnailAttachmentID])
    }

    func requireNotebook(_ id: UUID?) throws {
        if let id, notebook(id) == nil { throw StorageError.notFound("That notebook") }
    }

    func nextSortIndex() -> Double { -now().timeIntervalSince1970 }

    public func markOpened(_ id: UUID) {
        sync { try? db.run("UPDATE items SET opened_at = ? WHERE id = ?", [now(), id]) }
    }

    func touch(_ id: UUID, bumpRevision: Bool = true) throws {
        try db.run("UPDATE items SET modified_at = ?, revision = revision + ? WHERE id = ?", [now(), bumpRevision ? 1 : 0, id])
    }

    public func renameItem(_ id: UUID, to title: String, source: String? = nil) throws {
        try sync {
            guard item(id) != nil else { throw StorageError.notFound("That item") }
            try db.transaction {
                try db.run("UPDATE items SET title = ? WHERE id = ?", [Validation.cleanTitle(title), id])
                try touch(id)
                try reindex(id)
            }
            notify([.items], items: [id], source: source)
        }
    }

    public func moveItems(_ ids: [UUID], toNotebook notebookID: UUID?) throws {
        try sync {
            try requireNotebook(notebookID)
            try db.transaction { for id in ids { try db.run("UPDATE items SET notebook_id = ? WHERE id = ?", [notebookID, id]) } }
            notify([.items], items: ids)
        }
    }

    public func setFavorite(_ ids: [UUID], _ value: Bool) {
        guard !ids.isEmpty else { return }
        sync {
            try? db.transaction { for id in ids { try db.run("UPDATE items SET favorite = ? WHERE id = ?", [value, id]) } }
            notify([.items], items: ids)
        }
    }

    public func setPinned(_ ids: [UUID], _ value: Bool) {
        guard !ids.isEmpty else { return }
        sync {
            try? db.transaction { for id in ids { try db.run("UPDATE items SET pinned = ? WHERE id = ?", [value, id]) } }
            notify([.items], items: ids)
        }
    }

    public func setSortIndex(_ id: UUID, _ value: Double) {
        sync { try? db.run("UPDATE items SET sort_index = ? WHERE id = ?", [value, id]); notify([.items], items: [id]) }
    }

    public func trashItems(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        sync {
            let t = now()
            try? db.transaction {
                for id in ids {
                    try db.run("UPDATE items SET trashed_at = ? WHERE id = ? AND trashed_at IS NULL", [t, id])
                    try deleteSearchEntry(id)
                    dirtyIndexItems.remove(id)
                }
            }
            notify([.items], items: ids)
        }
    }

    public func restoreItems(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        sync {
            try? db.transaction {
                for id in ids {
                    // If the notebook was deleted in the meantime the item returns to the Inbox.
                    try db.run("UPDATE items SET trashed_at = NULL, notebook_id = CASE WHEN notebook_id IN (SELECT id FROM notebooks) THEN notebook_id ELSE NULL END WHERE id = ?", [id])
                    try reindex(id)
                }
            }
            notify([.items], items: ids)
        }
    }

    /// Permanently erases items that are already in the Trash. Attachments stay until garbage collection finds them unreferenced.
    public func deletePermanently(_ ids: [UUID]) throws {
        try sync {
            try db.transaction {
                for id in ids {
                    guard let rowid = try db.first("SELECT rowid FROM items WHERE id = ? AND trashed_at IS NOT NULL", [id], { $0.int64("rowid") }) else {
                        throw StorageError("invalid_state", "Only items in the Trash can be deleted permanently.")
                    }
                    for table in ["blocks", "nodes", "edges"] { try db.run("DELETE FROM \(table) WHERE item_id = ?", [id]) }
                    try db.run("DELETE FROM attachment_refs WHERE item_id = ?", [id])
                    try db.run("DELETE FROM links WHERE source_item_id = ?", [id])
                    try db.run("DELETE FROM item_tags WHERE item_id = ?", [id])
                    try db.run("DELETE FROM revisions WHERE item_id = ?", [id])
                    try deleteSearchEntry(id, rowid: rowid)
                    dirtyIndexItems.remove(id)
                    try db.run("DELETE FROM agent_grants WHERE item_id = ?", [id])
                    try db.run("DELETE FROM items WHERE id = ?", [id])
                }
                try db.run("DELETE FROM tags WHERE id NOT IN (SELECT tag_id FROM item_tags)")
            }
            notify([.items, .tags], items: ids)
        }
    }

    public func emptyTrash() throws {
        let ids = items(in: .trash).map(\.id)
        try deletePermanently(ids)
    }

    // MARK: - Tags

    public func tags() -> [TagCount] {
        sync {
            (try? db.query("""
                SELECT t.name, COUNT(i.id) AS n FROM tags t JOIN item_tags it ON it.tag_id = t.id
                JOIN items i ON i.id = it.item_id AND i.trashed_at IS NULL GROUP BY t.id ORDER BY t.name
                """) { TagCount(name: $0.string("name"), count: $0.int("n")) }) ?? []
        }
    }

    public func setTags(_ rawTags: [String], for id: UUID) throws {
        try sync {
            let tags = Validation.normalizeTags(rawTags)
            try db.transaction {
                try db.run("DELETE FROM item_tags WHERE item_id = ?", [id])
                for tag in tags {
                    try db.run("INSERT OR IGNORE INTO tags(id, name) VALUES(?, ?)", [UUID(), tag])
                    try db.run("INSERT OR IGNORE INTO item_tags(item_id, tag_id) SELECT ?, id FROM tags WHERE name = ?", [id, tag])
                }
                try db.run("DELETE FROM tags WHERE id NOT IN (SELECT tag_id FROM item_tags)")
                try reindex(id)
            }
            notify([.items, .tags], items: [id])
        }
    }

    // MARK: - Smart collections

    public func smartCollections() -> [SmartCollection] {
        sync {
            (try? db.query("SELECT * FROM smart_collections ORDER BY name COLLATE NOCASE") { r -> SmartCollection? in
                guard let q = try? JSON.decode(SearchQuery.self, r.string("query")) else { return nil }
                return SmartCollection(id: r.uuid("id"), name: r.string("name"), query: q)
            })?.compactMap { $0 } ?? []
        }
    }

    public func saveSmartCollection(_ c: SmartCollection) throws {
        try sync {
            let name = Validation.cleanTitle(c.name)
            guard !name.isEmpty else { throw StorageError("invalid_argument", "A collection needs a name.") }
            try db.run("INSERT INTO smart_collections(id, name, query) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET name = excluded.name, query = excluded.query",
                       [c.id, name, try JSON.string(c.query)])
            notify([.collections])
        }
    }

    public func deleteSmartCollection(_ id: UUID) {
        sync { try? db.run("DELETE FROM smart_collections WHERE id = ?", [id]); notify([.collections]) }
    }

    // MARK: - Backlinks

    /// Items that link to `id` through structured links (note links and board note cards), never guessed from titles.
    public func backlinks(to id: UUID) -> [ItemSummary] {
        sync {
            (try? db.query("""
                SELECT \(Self.itemColumns) FROM items WHERE trashed_at IS NULL AND id IN (SELECT source_item_id FROM links WHERE target_item_id = ?)
                ORDER BY modified_at DESC
                """, [id]) { Self.item($0) }) ?? []
        }
    }

    // MARK: - First launch

    public var isEmpty: Bool {
        sync { ((try? db.scalarInt("SELECT COUNT(*) FROM items")) ?? 0) == 0 && ((try? db.scalarInt("SELECT COUNT(*) FROM notebooks")) ?? 0) == 0 }
    }

    /// Creates the starter workspace the first time ShadowNotes runs: one notebook with an empty note, plus the optional sample notebook.
    @discardableResult
    public func bootstrapIfNeeded(includeSample: Bool = true) throws -> UUID? {
        try sync {
            guard meta("bootstrapped") == nil, isEmpty else { return nil }
            let notebook = try createNotebook(name: "Notes")
            let first = try createNote(in: notebook.id, title: "", blocks: [])
            if includeSample { try installSampleNotebook() }
            setMeta("bootstrapped", "1")
            return first.id
        }
    }

    @discardableResult
    public func installSampleNotebook() throws -> UUID {
        try sync {
            if let existing = notebooks().first(where: \.isSample) { return existing.id }
            let nb = try createNotebook(name: SampleContent.notebookName, isSample: true)
            let welcome = try createNote(in: nb.id, title: "Welcome to ShadowNotes", blocks: SampleContent.welcomeBlocks(), provenance: .sample)
            let recipe = try createNote(in: nb.id, title: "Lemon Pasta (example)", blocks: SampleContent.recipeBlocks(), provenance: .sample)
            try setTags(["example", "recipe"], for: recipe.id)
            try setTags(["example"], for: welcome.id)
            let board = try createBoard(in: nb.id, title: "Weekend Trip Ideas", document: SampleContent.tripBoard(welcomeNoteID: welcome.id), provenance: .sample)
            try setTags(["example"], for: board.id)
            return nb.id
        }
    }
}
