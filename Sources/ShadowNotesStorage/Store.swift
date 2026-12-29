import Foundation
import Darwin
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
    case allNotes, inbox, boards, favorites, pinned, trash, recent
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
    // Share immutable arrays across windows. Both connection-local writes and
    // commits by another process invalidate the list before the next lookup.
    private struct ListSnapshot {
        let scope: ItemScope
        let sort: ItemSort
        let rows: [ItemSummary]
    }
    private var lists: [ListSnapshot] = []
    private var countSnapshot: (local: Int64, external: Int, counts: Counts)?
    private var listChanges: Int64?
    private var listDataVersion: Int?

    private var stagingLease: Int32 = -1
    private var pendingChange = StoreChange()
    private var deferredChange = StoreChange()
    private var hasDeferredChange = false
    private var changeScheduled = false
    // A read may leave the writer lock to search or load media. Detect changes
    // that could invalidate the item's scope or its attachment references.
    private var visibilityRevision: UInt64 = 0
    private var lastExternalVersion: Int?
    package var agentReadRevision: UInt64 {
        sync {
            // SQLite increments data_version when another connection commits.
            // A local counter alone misses a move or deletion from a second app.
            let external = try? db.scalarInt("PRAGMA data_version")
            if external == nil || external != lastExternalVersion { visibilityRevision &+= 1 }
            lastExternalVersion = external
            return visibilityRevision
        }
    }
    /// Injected clock for deterministic tests.
    public var now: () -> Date = { Date() }

    public init(paths: WorkspacePaths) throws {
        self.paths = paths
        try Schema.preflight(paths.database)
        try paths.prepare()
        db = try Database(path: paths.database.path)
        try Schema.migrate(db)
        searchDB = try Database(path: paths.database.path, readOnly: true)
        db.onTransactionCommit = { [weak self] in self?.flushDeferredNotifications() }
        db.onTransactionRollback = { [weak self] in self?.discardDeferredNotifications() }
        try finishSearchUpgrade()
        // A helper or second window may open the workspace during an import.
        // Only the first active store may reclaim files from a crashed process.
        let descriptor = Darwin.open(paths.staging.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor >= 0 {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                cleanStaging()
                // A cleanup failure must not lock the user out of their notes.
                // Retain the journal and retry with error reporting on import.
                try? recoverInterruptedArchiveImports()
            }
            if flock(descriptor, LOCK_SH) == 0 { stagingLease = descriptor }
            else { Darwin.close(descriptor) }
        }
    }

    deinit {
        if stagingLease >= 0 { Darwin.close(stagingLease) }
    }

    public convenience init(root: URL) throws { try self.init(paths: WorkspacePaths(root: root)) }

    public func close() {
        sync {
            guard db.isOpen else { return }
            flushIndex()
            searchLock.lock()
            lists.removeAll()
            searchDB.close()
            searchLock.unlock()
            db.close()
            if stagingLease >= 0 {
                Darwin.close(stagingLease)
                stagingLease = -1
            }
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
        if scopes.contains(.notebooks) || scopes.contains(.content) { visibilityRevision &+= 1 }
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
            let previous = db.totalChanges
            defer { preserveListsAfterVisit(previous) }
            if let value { try? db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, value]) }
            else { try? db.run("DELETE FROM meta WHERE key = ?", [key]) }
        }
    }

    /// Runs SQLite's full integrity check. Returns nil when healthy, otherwise a description.
    public func integrityProblem() -> String? {
        // Keep the store open during the check, without taking the editor lock.
        // Reusing a reader across bulk commits can give a stale FTS checksum.
        searchSync { reader in
            guard reader.isOpen, let scan = try? Database(path: paths.database.path, readOnly: true) else {
                return "check failed"
            }
            defer { scan.close() }
            let rows = (try? scan.query("PRAGMA integrity_check") { $0.string("integrity_check") }) ?? ["check failed"]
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
            let t = now()
            let sort = try db.transaction {
                let depth = try validatedDepth(parentID, excluding: id)
                guard depth < Limits.maxNotebookDepth else {
                    throw StorageError("too_deep", "Notebooks can be nested up to \(Limits.maxNotebookDepth) levels.")
                }
                let sort = Double(try db.scalarInt("SELECT COALESCE(MAX(sort_index), 0) + 1 FROM notebooks"))
                try db.run("INSERT INTO notebooks(id, name, parent_id, sort_index, created_at, modified_at, is_sample) VALUES(?,?,?,?,?,?,?)",
                           [id, clean, parentID, sort, t, t, isSample])
                return sort
            }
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

    // Validate the whole path while holding the database writer lock. The
    // in-process Store lock alone cannot serialize a second connection.
    private func validatedDepth(_ parentID: UUID?, excluding id: UUID) throws -> Int {
        var ancestors = Set<UUID>(), cursor = parentID
        while let current = cursor {
            guard current != id, ancestors.insert(current).inserted else {
                throw StorageError("invalid_argument", "A notebook cannot be moved inside itself.")
            }
            guard let parent = try db.first("SELECT * FROM notebooks WHERE id = ?", [current], Self.notebook) else {
                throw StorageError.notFound("The parent notebook")
            }
            cursor = parent.parentID
        }
        return ancestors.count
    }

    public func moveNotebook(_ id: UUID, toParent parentID: UUID?) throws {
        try sync {
            let timestamp = now()
            try db.transaction {
                let depth = try validatedDepth(parentID, excluding: id)
                let subtree = try notebookSubtree(id)
                guard depth + subtree.height <= Limits.maxNotebookDepth else {
                    throw StorageError("too_deep", "Notebooks can be nested up to \(Limits.maxNotebookDepth) levels.")
                }
                try db.run("UPDATE notebooks SET parent_id = ?, modified_at = ? WHERE id = ?", [parentID, timestamp, id])
                guard db.changes == 1 else { throw StorageError.notFound("That notebook") }
            }
            notify([.notebooks])
        }
    }

    private func notebookSubtree(_ id: UUID) throws -> (ids: [UUID], height: Int) {
        var ids = [id], seen: Set<UUID> = [id], queue = [(id, 1)], height = 1
        while let (current, level) = queue.popLast() {
            let children = try db.query("SELECT id FROM notebooks WHERE parent_id = ?", [current]) { $0.uuid("id") }
            for child in children {
                guard seen.insert(child).inserted else {
                    throw StorageError("record_corrupt", "These notebooks contain a circular reference.")
                }
                ids.append(child)
                queue.append((child, level + 1))
                height = max(height, level + 1)
            }
        }
        return (ids, height)
    }

    public func descendantNotebookIDs(of id: UUID) -> [UUID] {
        sync { (try? notebookSubtree(id).ids) ?? [id] }
    }

    /// Removes a notebook and its sub-notebooks. Their notes and boards move to the Trash (restorable); nothing is erased.
    public func deleteNotebook(_ id: UUID) throws {
        try sync {
            try db.transaction {
                let ids = try notebookSubtree(id).ids
                let t = now()
                for nb in ids {
                    let affected = try db.query("SELECT rowid, id FROM items WHERE notebook_id = ? AND trashed_at IS NULL", [nb]) { ($0.int64("rowid"), $0.uuid("id")) }
                    // Older imports could retain Inbox origin even after replacement in a notebook.
                    try db.run("DELETE FROM meta WHERE key IN (SELECT 'inboxOrigin:' || id FROM items WHERE notebook_id = ?)", [nb])
                    try db.run("UPDATE items SET trashed_at = COALESCE(trashed_at, ?), notebook_id = NULL, revision = revision + 1 WHERE notebook_id = ?", [t, nb])
                    for (rowid, itemID) in affected {
                        try deleteSearchEntry(itemID, rowid: rowid)
                    }
                    try db.run("DELETE FROM agent_grants WHERE notebook_id = ?", [nb])
                }
                for nb in ids.reversed() { try db.run("DELETE FROM notebooks WHERE id = ?", [nb]) }
            }
            notify([.notebooks, .items, .agents])
        }
    }

    // MARK: - Items

    static let taggedItems = """
        SELECT item_id FROM item_tags WHERE tag_id IN
            (SELECT id FROM tags WHERE name = ? COLLATE SN_UNICODE)
        """

    // Escape the escape character first so literal "%1F" and a unit separator
    // remain distinct. This also preserves tags saved by earlier versions.
    static let itemColumns = """
        items.id, items.kind, items.notebook_id, items.title, items.excerpt, items.created_at, items.modified_at,
        items.trashed_at, items.favorite, items.pinned, items.sort_index, items.revision,
        items.provenance, items.source_name, items.thumb_attachment_id,
        CASE WHEN EXISTS (SELECT 1 FROM item_tags) THEN
            (SELECT group_concat(replace(replace(t.name, '%', '%25'), char(31), '%1F'), char(31))
             FROM item_tags it JOIN tags t ON t.id = it.tag_id WHERE it.item_id = items.id)
        END AS tag_list
        """

    static func item(_ r: Row) -> ItemSummary {
        let tags = (r.optString("tag_list") ?? "").split(separator: "\u{1F}").map { part -> String in
            guard part.utf8.contains(0x25) else { return String(part) }
            return String(part).replacingOccurrences(of: "%1F", with: "\u{1F}", options: .literal)
                .replacingOccurrences(of: "%25", with: "%", options: .literal)
        }
        return ItemSummary(id: r.uuid("id"), kind: ItemKind(rawValue: r.string("kind")) ?? .note, notebookID: r.optUUID("notebook_id"),
                    title: r.string("title"), excerpt: r.string("excerpt"), createdAt: r.date("created_at"),
                    modifiedAt: r.date("modified_at"), trashedAt: r.optDate("trashed_at"), isFavorite: r.bool("favorite"),
                    isPinned: r.bool("pinned"), sortIndex: r.double("sort_index"), revision: r.int("revision"),
                    provenance: Provenance(rawValue: r.string("provenance")) ?? .human, sourceName: r.optString("source_name"),
                    thumbnailAttachmentID: r.optUUID("thumb_attachment_id"),
                    tags: tags.count > 1 ? Set(tags).sorted() : tags)
    }

    public func item(_ id: UUID) -> ItemSummary? {
        sync { try? db.first("SELECT \(Self.itemColumns) FROM items WHERE id = ?", [id]) { Self.item($0) } }
    }

    public func items(in scope: ItemScope, sort: ItemSort = .updated, limit: Int = 20_000) -> [ItemSummary] {
        items(in: scope, sort: sort, limit: limit, restrictedTo: nil)
    }

    package func items(in scope: ItemScope, sort: ItemSort, limit: Int, restrictedTo ids: Set<UUID>?) -> [ItemSummary] {
        sync {
            // Never retain an uncommitted view. Recents is ordered by visits,
            // and custom limits may represent partial or diagnostic queries.
            let reusable = ids == nil && limit == 20_000 && scope != .recent && !db.isInTransaction
            let version = reusable ? try? db.scalarInt("PRAGMA data_version") : nil
            if let version {
                if listChanges != db.totalChanges || listDataVersion != version {
                    lists.removeAll(keepingCapacity: true)
                    listChanges = db.totalChanges
                    listDataVersion = version
                }
                if let index = lists.firstIndex(where: { $0.scope == scope && $0.sort == sort }) {
                    let snapshot = lists.remove(at: index)
                    lists.append(snapshot)
                    return snapshot.rows
                }
            }
            var conditions: [String] = [], params: [SQLBindable?] = []
            var live = true
            switch scope {
            case .allNotes: conditions.append("kind = 'note'")
            case .inbox: conditions.append("notebook_id IS NULL")
            case .boards: conditions.append("kind = 'board'")
            case .favorites: conditions.append("favorite = 1")
            case .pinned: conditions.append("pinned = 1")
            case .trash: live = false; conditions.append("trashed_at IS NOT NULL")
            case .recent: break
            case .notebook(let id):
                let ids = descendantNotebookIDs(of: id)
                conditions.append("notebook_id IN (\(ids.map { _ in "?" }.joined(separator: ",")))")
                params.append(contentsOf: ids.map { $0 as SQLBindable? })
            case .tag(let tag):
                conditions.append("id IN (\(Self.taggedItems))")
                params.append(tag)
            }
            if let ids {
                // IDs originate from UUID values only. Large selections can
                // exceed the host parameter limit of system SQLite.
                guard !ids.isEmpty else { return [] }
                let values = ids.map { "'"+$0.uuidString+"'" }.joined(separator: ",")
                conditions.append("items.id IN (" + values + ")")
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
            let sql = "SELECT \(Self.itemColumns) FROM items WHERE \(conditions.joined(separator: " AND ")) ORDER BY \(order), items.id LIMIT \(cap)"
            guard let rows = try? db.query(sql, params, { Self.item($0) }) else { return [] }
            if version != nil {
                lists.append(ListSnapshot(scope: scope, sort: sort, rows: rows))
                while lists.count > 3 || lists.reduce(0, { $0 + $1.rows.count }) > 20_000 {
                    lists.removeFirst()
                }
            }
            return rows
        }
    }

    public struct Counts: Equatable, Sendable {
        public var allNotes = 0, boards = 0
        public var inbox = 0, trash = 0, favorites = 0, pinned = 0
        public var perNotebook: [UUID: Int] = [:]
        public init() {}
    }

    public func counts() -> Counts {
        sync {
            let version = db.isInTransaction ? nil : try? db.scalarInt("PRAGMA data_version")
            let local = db.totalChanges
            if let cached = countSnapshot, cached.external == version, cached.local == local {
                return cached.counts
            }
            var c = Counts()
            let totals = try? db.first("""
                SELECT sum(notebook_id IS NULL AND trashed_at IS NULL) AS inbox,
                    sum(trashed_at IS NOT NULL) AS trash, sum(favorite AND trashed_at IS NULL) AS favorites,
                    sum(pinned AND trashed_at IS NULL) AS pinned,
                    sum(kind = 'note' AND trashed_at IS NULL) AS notes,
                    sum(kind = 'board' AND trashed_at IS NULL) AS boards FROM items
                """, [], { ($0.int("inbox"), $0.int("trash"), $0.int("favorites"), $0.int("pinned"), $0.int("notes"), $0.int("boards")) })
            if let counts = totals {
                (c.inbox, c.trash, c.favorites, c.pinned, c.allNotes, c.boards) = counts
            }
            let groups = try? db.query("SELECT notebook_id, COUNT(*) AS n FROM items WHERE trashed_at IS NULL AND notebook_id IS NOT NULL GROUP BY notebook_id") { ($0.uuid("notebook_id"), $0.int("n")) }
            // A parent scope displays all descendants. Its badge must agree.
            let hierarchy = try? db.query("SELECT id, parent_id FROM notebooks") { ($0.uuid("id"), $0.optUUID("parent_id")) }
            let parents = Dictionary(uniqueKeysWithValues: hierarchy ?? [])
            for (id, n) in groups ?? [] {
                var cursor: UUID? = id, visited = Set<UUID>()
                while let nb = cursor, visited.insert(nb).inserted {
                    c.perNotebook[nb, default: 0] += n
                    cursor = parents[nb] ?? nil
                }
            }
            if let version, let local, totals != nil, groups != nil, hierarchy != nil {
                countSnapshot = (local, version, c)
            }
            return c
        }
    }

    func insertItem(_ item: ItemSummary) throws {
        // A peer may still have a draft based on the previous lifetime of
        // this ID. Never let a restored row reuse one of those revisions.
        let key = "deletedRevision:" + item.id.uuidString
        let prior = try db.first("SELECT value FROM meta WHERE key = ?", [key]) { $0.int("value") }
        guard (prior ?? 0) < Int.max - 1, item.revision < Int.max - 1 else {
            throw StorageError("invalid_revision", "The item revision is out of range.")
        }
        let revision = max(item.revision, (prior ?? 0) + 1)
        if prior != nil { try db.run("DELETE FROM meta WHERE key = ?", [key]) }
        try db.run("""
            INSERT INTO items(id, kind, notebook_id, title, excerpt, created_at, modified_at, trashed_at, favorite, pinned, sort_index, revision, provenance, source_name, thumb_attachment_id)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, [item.id, item.kind.rawValue, item.notebookID, item.title, item.excerpt, item.createdAt, item.modifiedAt, item.trashedAt,
                  item.isFavorite, item.isPinned, item.sortIndex, revision, item.provenance.rawValue, item.sourceName, item.thumbnailAttachmentID])
    }

    func requireNotebook(_ id: UUID?) throws {
        if let id, notebook(id) == nil { throw StorageError.notFound("That notebook") }
    }

    func nextSortIndex() -> Double { -now().timeIntervalSince1970 }

    // Reading a note updates opened_at and remembered editor positions. Neither
    // field is shown or sorted in the cached scopes. Never mask a prior change
    // or an additional write performed by a trigger.
    private func preserveListsAfterVisit(_ previous: Int64?) {
        guard let previous, previous == listChanges, let current = db.totalChanges,
              current == previous + 1 else { return }
        listChanges = current
    }

    public func markOpened(_ id: UUID) {
        sync {
            let date = now()
            let previous = db.totalChanges
            try? db.run("UPDATE items SET opened_at = ? WHERE id = ?", [date, id])
            preserveListsAfterVisit(previous)
        }
    }

    /// A modification (for example an import or an approved suggestion) does
    /// not mean the writer opened the item. Use only explicit visits here.
    public var lastOpenedItemID: UUID? {
        sync {
            try? db.first("""
                SELECT id FROM items WHERE opened_at IS NOT NULL AND trashed_at IS NULL
                ORDER BY opened_at DESC, rowid DESC LIMIT 1
                """) { $0.uuid("id") }
        }
    }

    func touch(_ id: UUID, bumpRevision: Bool = true) throws {
        try db.run("UPDATE items SET modified_at = ?, revision = revision + ? WHERE id = ?", [now(), bumpRevision ? 1 : 0, id])
    }

    public func renameItem(_ id: UUID, to title: String, expectedRevision: Int? = nil, source: String? = nil) throws {
        try sync {
            try db.transaction {
                guard let current = item(id), current.trashedAt == nil else { throw StorageError.notFound("That item") }
                if let expectedRevision, current.revision != expectedRevision {
                    throw StorageError("revision_conflict", "This item changed elsewhere. Check the latest title and try again.")
                }
                try db.run("UPDATE items SET title = ? WHERE id = ?", [try Validation.validatedTitle(title), id])
                try touch(id)
                try reindex(id)
            }
            notify([.items], items: [id], source: source)
        }
    }

    public func moveItems(_ ids: [UUID], toNotebook notebookID: UUID?) throws {
        try sync {
            try db.transaction {
                try requireNotebook(notebookID)
                for id in Set(ids) {
                    guard let existing = item(id), existing.trashedAt == nil else { throw StorageError.notFound("That item") }
                    guard existing.notebookID != notebookID else { continue }
                    try db.run("UPDATE items SET notebook_id = ?, revision = revision + 1 WHERE id = ?", [notebookID, id])
                }
            }
            visibilityRevision &+= 1
            notify([.items], items: ids)
        }
    }

    public enum ItemAction { case favorite(Bool), pin(Bool), trash, restore }

    /// Batch changes either complete together or leave the UI and index untouched.
    /// User-facing callers must wait for this throwing path before announcing success.
    public func changeItems(_ ids: [UUID], action: ItemAction) throws {
        guard !ids.isEmpty else { return }
        try sync {
            let timestamp = now()
            try db.transaction {
                // An orphaned item and a genuine Inbox item both have a NULL
                // notebook. Only an explicit Inbox origin permits resharing.
                var sharedInbox = false
                var recovery: UUID?
                if case .restore = action {
                    sharedInbox = try db.scalarInt("SELECT EXISTS(SELECT 1 FROM agent_clients WHERE includes_inbox AND revoked_at IS NULL)") != 0
                }
                for id in Set(ids) {
                    switch action {
                    case .favorite(let value):
                        try db.run("UPDATE items SET favorite = ? WHERE id = ?", [value, id])
                    case .pin(let value):
                        try db.run("UPDATE items SET pinned = ? WHERE id = ?", [value, id])
                    case .trash:
                        try db.run("""
                            INSERT OR REPLACE INTO meta(key,value)
                            SELECT ?, '1' FROM items WHERE id = ? AND notebook_id IS NULL AND trashed_at IS NULL
                            """, ["inboxOrigin:" + id.uuidString, id])
                        try db.run("UPDATE items SET revision = revision + (trashed_at IS NULL), trashed_at = COALESCE(trashed_at, ?) WHERE id = ?", [timestamp, id])
                    case .restore:
                        let key = "inboxOrigin:" + id.uuidString
                        if sharedInbox, try db.scalarInt("""
                            SELECT EXISTS(SELECT 1 FROM items WHERE id = ? AND trashed_at IS NOT NULL
                                AND NOT EXISTS(SELECT 1 FROM notebooks WHERE id = items.notebook_id)
                                AND NOT EXISTS(SELECT 1 FROM meta WHERE key = ?))
                            """, [id, key]) != 0 {
                            if recovery == nil { recovery = try privateRecoveryNotebook() }
                            try db.run("UPDATE items SET notebook_id = ? WHERE id = ?", [recovery, id])
                        }
                        try db.run("DELETE FROM meta WHERE key = ?", [key])
                        try db.run("UPDATE items SET revision = revision + (trashed_at IS NOT NULL), trashed_at = NULL, notebook_id = CASE WHEN notebook_id IN (SELECT id FROM notebooks) THEN notebook_id ELSE NULL END WHERE id = ?", [id])
                    }
                    guard db.changes == 1 else { throw StorageError.notFound("That item") }
                    switch action {
                    case .trash: try deleteSearchEntry(id)
                    case .restore:
                        // A board can be trashed before its deferred preview
                        // work runs. Restore the preview and index together.
                        if try db.scalarInt("SELECT kind = 'board' FROM items WHERE id = ?", [id]) == 1 {
                            let board = try boardDocument(id)
                            try refreshDerived(boardID: id, preloaded: board)
                            try reindex(id, preloadedBoard: board)
                            try db.run("DELETE FROM meta WHERE key = ?", ["index-board:" + id.uuidString])
                        } else {
                            try reindex(id)
                        }
                    default: break
                    }
                }
            }
            if case .trash = action { visibilityRevision &+= 1 }
            notify([.items], items: ids)
        }
    }

    // Source-compatible conveniences for noninteractive clients.
    @discardableResult public func setFavorite(_ ids: [UUID], _ value: Bool) -> Bool {
        (try? changeItems(ids, action: .favorite(value))) != nil
    }
    @discardableResult public func setPinned(_ ids: [UUID], _ value: Bool) -> Bool {
        (try? changeItems(ids, action: .pin(value))) != nil
    }
    @discardableResult public func trashItems(_ ids: [UUID]) -> Bool {
        (try? changeItems(ids, action: .trash)) != nil
    }
    @discardableResult public func restoreItems(_ ids: [UUID]) -> Bool {
        (try? changeItems(ids, action: .restore)) != nil
    }

    public func setSortIndex(_ id: UUID, _ value: Double) {
        sync { try? db.run("UPDATE items SET sort_index = ? WHERE id = ?", [value, id]); notify([.items], items: [id]) }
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
                    try removeAttachmentReferences(itemID: id)
                    try db.run("DELETE FROM links WHERE source_item_id = ?", [id])
                    try db.run("DELETE FROM item_tags WHERE item_id = ?", [id])
                    try db.run("DELETE FROM revisions WHERE item_id = ?", [id])
                    try db.run("DELETE FROM meta WHERE key IN (?, ?)", ["writingPosition:" + id.uuidString, "inboxOrigin:" + id.uuidString])
                    try deleteSearchEntry(id, rowid: rowid)
                    try db.run("DELETE FROM agent_grants WHERE item_id = ?", [id])
                    // Retain only the ID and revision, in the same transaction.
                    try db.run("INSERT OR REPLACE INTO meta(key, value) SELECT ?, revision FROM items WHERE id = ?",
                               ["deletedRevision:" + id.uuidString, id])
                    try db.run("DELETE FROM items WHERE id = ?", [id])
                }
                try db.run("DELETE FROM tags WHERE id NOT IN (SELECT tag_id FROM item_tags)")
            }
            visibilityRevision &+= 1
            notify([.items, .tags], items: ids)
        }
    }

    public struct TrashSnapshot: Equatable, Sendable {
        fileprivate struct Entry: Equatable, Sendable {
            let id: UUID
            let revision: Int
            let trashedAt: Date
        }
        fileprivate let entries: [Entry]
        public var count: Int { entries.count }
        package var ids: [UUID] { entries.map(\.id) }

        /// Bind confirmation to the versions the user saw, even if another
        /// writer already changed them before the list could refresh.
        package static func selection(_ rows: [ItemSummary]) -> TrashSnapshot? {
            guard !rows.isEmpty, Set(rows.map(\.id)).count == rows.count else { return nil }
            var entries: [Entry] = []
            for row in rows {
                guard let time = row.trashedAt else { return nil }
                entries.append(Entry(id: row.id, revision: row.revision, trashedAt: time))
            }
            return TrashSnapshot(entries: entries)
        }
    }

    /// Only selected rows participate. An unrelated addition to Trash must
    /// neither enlarge the deletion nor invalidate the user's selection.
    package func deletePermanently(ifUnchanged expected: TrashSnapshot) throws {
        try sync {
            try db.transaction {
                for entry in expected.entries {
                    let matches = try db.first("SELECT revision, trashed_at FROM items WHERE id = ?", [entry.id]) { row in
                        row.int("revision") == entry.revision && row.optDate("trashed_at") == entry.trashedAt
                    }
                    guard matches == true else {
                        throw StorageError("trash_changed", "The selected items changed. Nothing was deleted. Review Trash and try again.")
                    }
                }
                try deletePermanently(expected.ids)
            }
        }
    }

    /// Read the entire set, including rows beyond the visible page. A failed
    /// read must never be treated as permission to delete a different set.
    public func trashSnapshot() throws -> TrashSnapshot {
        try sync {
            let entries = try db.query("SELECT id, revision, trashed_at FROM items WHERE trashed_at IS NOT NULL ORDER BY id") { row in
                guard let id = row.optUUID("id") else {
                    throw StorageError("record_corrupt", "An item in the Trash has an invalid identifier.")
                }
                return TrashSnapshot.Entry(id: id, revision: row.int("revision"), trashedAt: row.date("trashed_at"))
            }
            return TrashSnapshot(entries: entries)
        }
    }

    /// Immediate, noninteractive deletion. Dialogs must retain their original snapshot.
    public func emptyTrash() throws {
        try emptyTrash(ifUnchanged: trashSnapshot())
    }

    public func emptyTrash(ifUnchanged expected: TrashSnapshot) throws {
        try sync {
            try db.transaction {
                // Hold the writer lock from the comparison through deletion.
                let current = try trashSnapshot()
                guard expected == current else {
                    throw StorageError("trash_changed", "Trash changed. Nothing was deleted. Review Trash and choose Empty Trash again.")
                }
                if current.count > 0 { try deletePermanently(current.ids) }
            }
        }
    }

    // MARK: - Tags

    public func tags() -> [TagCount] {
        sync {
            (try? db.query("""
                SELECT t.name, COUNT(DISTINCT i.id) AS n FROM tags t JOIN item_tags it ON it.tag_id = t.id
                JOIN items i ON i.id = it.item_id AND i.trashed_at IS NULL GROUP BY t.name COLLATE SN_UNICODE ORDER BY t.name
                """) { TagCount(name: $0.string("name"), count: $0.int("n")) }) ?? []
        }
    }

    /// An editor supplies the tags it displayed. Apply only its additions
    /// and removals so another window's edits survive a stale snapshot.
    public func setTags(_ rawTags: [String], for id: UUID, replacing displayed: [String]? = nil) throws {
        try sync {
            try db.transaction {
                guard let current = try db.first("SELECT \(Self.itemColumns) FROM items WHERE id = ?", [id], Self.item) else {
                    throw StorageError.notFound("That item")
                }
                let tags: [String]
                if let displayed {
                    guard current.trashedAt == nil else {
                        throw StorageError("invalid_state", "Restore this item before editing its tags.")
                    }
                    let old = Set(displayed), desired = Set(rawTags.compactMap(Validation.normalizeTag))
                    let merged = Set(current.tags).subtracting(old.subtracting(desired)).union(desired.subtracting(old))
                    guard merged.count <= Limits.maxTagsPerItem else {
                        throw StorageError("too_large", "An item can have up to \(Limits.maxTagsPerItem) tags.")
                    }
                    tags = merged.sorted()
                } else {
                    tags = Validation.normalizeTags(rawTags)
                }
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

    /// The sidebar can display readable collections when another is damaged.
    /// An archive must preserve every record or leave the previous ZIP intact.
    func archiveCollections() throws -> [SmartCollection] {
        try sync {
            try db.query("SELECT id, name, query FROM smart_collections ORDER BY name COLLATE NOCASE") { row in
                let name = row.string("name")
                guard let id = row.optUUID("id"), !name.isEmpty, name == Validation.cleanTitle(name),
                      let query = try? JSON.decode(SearchQuery.self, row.string("query")) else {
                    throw StorageError("record_corrupt", "A saved search could not be read. The previous backup is unchanged. Recover the library from a verified copy.")
                }
                return SmartCollection(id: id, name: row.string("name"), query: query)
            }
        }
    }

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
            return try db.transaction {
                guard try db.scalarInt("SELECT EXISTS(SELECT 1 FROM meta WHERE key = 'bootstrapped') OR EXISTS(SELECT 1 FROM items) OR EXISTS(SELECT 1 FROM notebooks)") == 0 else { return nil }
                let notebook = try createNotebook(name: "Notes")
                let first = try createNote(in: notebook.id, title: "", blocks: [])
                if includeSample { try installSampleNotebook() }
                try db.run("INSERT INTO meta(key,value) VALUES('bootstrapped','1')")
                return first.id
            }
        }
    }

    @discardableResult
    public func installSampleNotebook() throws -> UUID {
        try sync {
            try db.transaction {
                if let existing = try db.first("SELECT id FROM notebooks WHERE is_sample = 1 ORDER BY sort_index, id LIMIT 1", [], { $0.uuid("id") }) {
                    return existing
                }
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
}
