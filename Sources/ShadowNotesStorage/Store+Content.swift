import Foundation
import ShadowNotesCore

public struct NoteContent: Equatable, Sendable {
    public var item: ItemSummary
    public var blocks: [ContentBlock]
}

public struct BoardContent: Equatable, Sendable {
    public var item: ItemSummary
    public var document: BoardDocument
}

/// The UndoManager action owns this reference. Other connections must see it
/// as soon as the corresponding board change commits, even across processes.
package final class BoardUndoMedia: Sendable {
    private let store: Store
    private let key = "boardUndoMedia:v1:" + UUID().uuidString

    fileprivate init(store: Store, attachments: Set<UUID>) throws {
        self.store = store
        try store.db.run("INSERT INTO meta(key,value) VALUES(?,?)", [key, try JSON.string(attachments)])
    }

    deinit {
        store.sync {
            // A failed release is safe. The next exclusive opener clears it.
            if store.db.isOpen { try? store.db.run("DELETE FROM meta WHERE key = ?", [key]) }
        }
    }
}

struct NoteSnapshot: Codable {
    var title: String
    var blocks: [ContentBlock]
}

/// Restricts reads to what an agent grant covers. `nil` wherever it is accepted means unrestricted (the user).
public struct AccessScope: Equatable, Sendable {
    public var includesInbox: Bool
    public var notebookIDs: Set<UUID>
    public var itemIDs: Set<UUID>
    public init(includesInbox: Bool = false, notebookIDs: Set<UUID> = [], itemIDs: Set<UUID> = []) {
        self.includesInbox = includesInbox; self.notebookIDs = notebookIDs; self.itemIDs = itemIDs
    }
    public func allows(_ item: ItemSummary) -> Bool {
        guard item.trashedAt == nil else { return false }
        if itemIDs.contains(item.id) { return true }
        if let nb = item.notebookID { return notebookIDs.contains(nb) }
        return includesInbox
    }
}

extension Store {
    static let revisionInterval: TimeInterval = 10 * 60
    static let maxRevisionsPerItem = 30

    // MARK: - Notes

    public func note(_ id: UUID) throws -> NoteContent {
        try sync {
            try db.readSnapshot {
                guard let item = item(id), item.kind == .note else { throw StorageError.notFound("That note") }
                return NoteContent(item: item, blocks: try blocks(of: id))
            }
        }
    }

    func blocks(of id: UUID) throws -> [ContentBlock] {
        try db.query("SELECT id, payload FROM blocks WHERE item_id = ? ORDER BY position", [id]) { row in
            guard let block = try? JSON.decode(ContentBlock.self, row.string("payload")), block.id == row.uuid("id") else {
                throw StorageError("record_corrupt", "A note block is damaged. Restore this note from a verified backup.")
            }
            return block
        }
    }

    @discardableResult
    public func createNote(in notebookID: UUID?, title: String = "", blocks: [ContentBlock] = [], provenance: Provenance = .human,
                           sourceName: String? = nil, id: UUID = UUID(), tags: [String] = [],
                           isFavorite: Bool = false, isPinned: Bool = false) throws -> ItemSummary {
        try sync {
            let clean = try Validation.sanitizeBlocks(blocks)
            let t = now()
            let item = ItemSummary(id: id, kind: .note, notebookID: notebookID, title: try Validation.validatedTitle(title), createdAt: t, modifiedAt: t,
                                   isFavorite: isFavorite, isPinned: isPinned, sortIndex: nextSortIndex(),
                                   provenance: provenance, sourceName: sourceName)
            try db.transaction {
                try requireNotebook(notebookID)
                try insertItem(item)
                try writeBlocks(clean, itemID: id)
                try refreshDerived(noteID: id, blocks: clean)
                if !tags.isEmpty { try setTags(tags, for: id) }
                else { try insertSearchEntry(id) } // setTags reindexes after refreshDerived populated attachment_refs
            }
            notify([.items, .content], items: [id])
            return self.item(id) ?? item
        }
    }

    /// Saves a note. Only blocks that changed are rewritten. With `expectedRevision`, a concurrent change makes the save fail
    /// with `revision_conflict` instead of overwriting.
    @discardableResult
    public func saveNote(_ id: UUID, title: String? = nil, blocks: [ContentBlock]? = nil, expectedRevision: Int? = nil,
                         source: String? = nil, snapshotReason: String? = nil) throws -> ItemSummary {
        let clean = try blocks.map { try Validation.sanitizeBlocks($0) }
        let newTitle = try title.map(Validation.validatedTitle)
        return try sync {
            let saved = try db.transaction {
                guard let current = item(id), current.kind == .note else { throw StorageError.notFound("That note") }
                if let expectedRevision, expectedRevision != current.revision {
                    throw StorageError("revision_conflict", "This note changed since it was read (now revision \(current.revision)).")
                }
                guard current.trashedAt == nil else { throw StorageError("invalid_state", "Restore this note before editing it.") }
                try snapshotIfDue(current, reason: snapshotReason)
                var changed = false
                if let newTitle, newTitle != current.title { try db.run("UPDATE items SET title = ? WHERE id = ?", [newTitle, id]); changed = true }
                if let clean {
                    if try writeBlocks(clean, itemID: id) { changed = true; try refreshDerived(noteID: id, blocks: clean) }
                }
                if changed { try touch(id); try reindex(id) }
                guard let saved = item(id) else { throw StorageError.notFound("That note") }
                return saved
            }
            notify([.items, .content], items: [id], source: source)
            return saved
        }
    }

    /// Diff-writes blocks. Returns true when anything changed.
    @discardableResult
    func writeBlocks(_ blocks: [ContentBlock], itemID: UUID) throws -> Bool {
        var existing: [String: (position: Int, payload: String)] = [:]
        for row in try db.query("SELECT id, position, payload FROM blocks WHERE item_id = ?", [itemID], { ($0.string("id"), $0.int("position"), $0.string("payload")) }) {
            existing[row.0] = (row.1, row.2)
        }
        var changed = false
        var keep = Set<String>()
        for (position, block) in blocks.enumerated() {
            let key = block.id.uuidString
            keep.insert(key)
            let payload = try JSON.string(block)
            if let old = existing[key] {
                if old.payload != payload { try db.run("UPDATE blocks SET payload = ?, position = ? WHERE id = ?", [payload, position, key]); changed = true }
                else if old.position != position { try db.run("UPDATE blocks SET position = ? WHERE id = ?", [position, key]); changed = true }
            } else {
                guard try db.scalarInt("SELECT COUNT(*) FROM nodes WHERE id = ?", [block.id]) == 0 else {
                    throw StorageError("invalid_argument", "A block ID is already used by a board card.")
                }
                try db.run("INSERT INTO blocks(id, item_id, position, payload) VALUES(?,?,?,?)", [key, itemID, position, payload])
                changed = true
            }
        }
        for key in existing.keys where !keep.contains(key) { try db.run("DELETE FROM blocks WHERE id = ?", [key]); changed = true }
        return changed
    }

    /// Updates excerpt, thumbnail, attachment references and structured links for a note.
    func refreshDerived(noteID id: UUID, blocks: [ContentBlock]) throws {
        let thumb = blocks.first { ($0.kind == .image || $0.kind == .video || $0.kind == .pdf) && $0.attachmentID != nil }?.attachmentID
        let hasMedia = blocks.contains { $0.attachmentID != nil }
        try db.run("UPDATE items SET excerpt = ?, thumb_attachment_id = ?, has_media = ? WHERE id = ?", [blocks.excerpt(), thumb, hasMedia, id])
        try removeAttachmentReferences(itemID: id, keeping: Set(blocks.compactMap(\.attachmentID)))
        try db.run("DELETE FROM links WHERE source_item_id = ?", [id])
        for b in blocks {
            if let a = b.attachmentID { try db.run("INSERT OR IGNORE INTO attachment_refs(attachment_id, item_id, owner_id) VALUES(?,?,?)", [a, id, b.id]) }
            for target in Set(b.linkedItemIDs) where target != id {
                try db.run("INSERT OR IGNORE INTO links(source_item_id, owner_id, target_item_id) VALUES(?,?,?)", [id, b.id, target])
            }
        }
    }

    // MARK: - Revisions

    func snapshotIfDue(_ current: ItemSummary, reason: String?) throws {
        let last = try db.first("SELECT created_at FROM revisions WHERE item_id = ? ORDER BY created_at DESC LIMIT 1", [current.id]) { $0.date("created_at") }
        let due = last.map { now().timeIntervalSince($0) >= Self.revisionInterval } ?? (now().timeIntervalSince(current.createdAt) >= 60)
        guard reason != nil || due else { return }
        try snapshot(current, reason: reason ?? "Autosave")
    }

    @discardableResult
    func snapshot(_ current: ItemSummary, reason: String) throws -> UUID {
        let snap = NoteSnapshot(title: current.title, blocks: try blocks(of: current.id))
        let rid = UUID()
        try db.run("INSERT INTO revisions(id, item_id, created_at, reason, revision, title, snapshot) VALUES(?,?,?,?,?,?,?)",
                   [rid, current.id, now(), reason, current.revision, current.title, try JSON.string(snap)])
        try db.run("""
            DELETE FROM revisions WHERE item_id = ? AND id NOT IN (SELECT id FROM revisions WHERE item_id = ? ORDER BY created_at DESC LIMIT \(Self.maxRevisionsPerItem))
            """, [current.id, current.id])
        return rid
    }

    public func revisions(of id: UUID) -> [RevisionInfo] {
        sync {
            (try? db.query("SELECT id, item_id, created_at, reason, revision, title FROM revisions WHERE item_id = ? ORDER BY created_at DESC", [id]) {
                RevisionInfo(id: $0.uuid("id"), itemID: $0.uuid("item_id"), createdAt: $0.date("created_at"), reason: $0.string("reason"),
                             revision: $0.int("revision"), title: $0.string("title"))
            }) ?? []
        }
    }

    public func revisionContent(_ revisionID: UUID) -> (title: String, blocks: [ContentBlock])? {
        sync {
            guard let json = try? db.first("SELECT snapshot FROM revisions WHERE id = ?", [revisionID], { $0.string("snapshot") }),
                  let snap = try? JSON.decode(NoteSnapshot.self, json) else { return nil }
            return (snap.title, snap.blocks)
        }
    }

    /// Restores an earlier revision. The current content is snapshotted first, so restoring never loses anything.
    @discardableResult
    public func restoreRevision(_ revisionID: UUID) throws -> ItemSummary {
        try sync {
            guard let itemID = try db.first("SELECT item_id FROM revisions WHERE id = ?", [revisionID], { $0.uuid("item_id") }),
                  let content = revisionContent(revisionID) else { throw StorageError.notFound("That revision") }
            return try saveNote(itemID, title: content.title, blocks: content.blocks, snapshotReason: "Before restoring an earlier version")
        }
    }

    // MARK: - Boards

    public func board(_ id: UUID) throws -> BoardContent {
        try sync {
            try db.readSnapshot {
                guard let item = item(id), item.kind == .board else { throw StorageError.notFound("That board") }
                return BoardContent(item: item, document: try boardDocument(id))
            }
        }
    }

    func boardDocument(_ id: UUID) throws -> BoardDocument {
        let nodes = try db.query("SELECT id, payload FROM nodes WHERE item_id = ? ORDER BY z, rowid", [id]) { row in
            guard let node = try? JSON.decode(BoardNode.self, row.string("payload")), node.id == row.uuid("id") else {
                throw StorageError("record_corrupt", "A board card is damaged. Restore this board from a verified backup.")
            }
            return node
        }
        let edges = try db.query("SELECT id, from_id, to_id, label, directed FROM edges WHERE item_id = ? ORDER BY rowid", [id]) {
            BoardEdge(id: $0.uuid("id"), from: $0.uuid("from_id"), to: $0.uuid("to_id"), label: $0.string("label"), directed: $0.bool("directed"))
        }
        let ids = Set(nodes.map(\.id))
        guard edges.allSatisfy({ ids.contains($0.from) && ids.contains($0.to) && $0.from != $0.to }) else {
            throw StorageError("record_corrupt", "A connection points outside this board. Restore it from a verified backup.")
        }
        let viewport = (try db.first("SELECT viewport FROM items WHERE id = ?", [id]) { $0.optString("viewport") } ?? nil)
            .flatMap { try? JSON.decode(BoardViewport.self, $0) } ?? BoardViewport()
        return BoardDocument(nodes: nodes, edges: edges, viewport: viewport)
    }

    @discardableResult
    public func createBoard(in notebookID: UUID?, title: String = "", document: BoardDocument = BoardDocument(), provenance: Provenance = .human,
                            sourceName: String? = nil, id: UUID = UUID()) throws -> ItemSummary {
        try sync {
            let t = now()
            let item = ItemSummary(id: id, kind: .board, notebookID: notebookID, title: try Validation.validatedTitle(title), createdAt: t, modifiedAt: t,
                                   sortIndex: nextSortIndex(), provenance: provenance, sourceName: sourceName)
            try db.transaction {
                try requireNotebook(notebookID)
                try insertItem(item)
                try db.run("UPDATE items SET viewport = ? WHERE id = ?", [try JSON.string(document.viewport), id])
                try writeBoardChange(BoardChange(upsertNodes: document.nodes, upsertEdges: document.edges), boardID: id)
                let savedDoc = try boardDocument(id)
                try refreshDerived(boardID: id, preloaded: savedDoc)
                try reindex(id, preloadedBoard: savedDoc)
            }
            notify([.items, .content], items: [id])
            return self.item(id) ?? item
        }
    }

    /// Applies node and edge changes in one transaction. Invalid edges (missing endpoints) are rejected, not silently dropped.
    public func applyBoardChange(_ change: BoardChange, to boardID: UUID, expectedRevision: Int? = nil,
                                 completingDraft session: UUID? = nil, source: String? = nil) throws {
        _ = try applyBoardChange(change, to: boardID, expectedRevision: expectedRevision, completingDraft: session,
                                 source: source, retainingForUndo: nil)
    }

    package func applyBoardChange(_ change: BoardChange, to boardID: UUID, expectedRevision: Int?,
                                  completingDraft session: UUID?, source: String?, retainingForUndo inverse: BoardChange?) throws -> BoardUndoMedia? {
        guard !change.isEmpty else { return nil }
        return try sync {
            var undoMedia: BoardUndoMedia?
            try db.transaction {
                guard let item = item(boardID), item.kind == .board else { throw StorageError.notFound("That board") }
                guard item.trashedAt == nil else { throw StorageError("invalid_state", "Restore this board before editing it.") }
                if let expectedRevision, item.revision != expectedRevision {
                    throw StorageError("revision_conflict", "This board changed elsewhere. Check the latest cards and try again.")
                }
                if let inverse {
                    let removed = Set(inverse.upsertNodes.compactMap(\.attachmentID))
                        .subtracting(change.upsertNodes.compactMap(\.attachmentID))
                    if !removed.isEmpty { undoMedia = try BoardUndoMedia(store: self, attachments: removed) }
                }
                try writeBoardChange(change, boardID: boardID)
                try touch(boardID)
                try markBoardForIndexing(boardID)
                if let session { try discardDraft(session) }
            }
            notify([.content], items: [boardID], source: source)
            return undoMedia
        }
    }

    func writeBoardChange(_ change: BoardChange, boardID: UUID) throws {
        for id in change.deleteEdgeIDs { try db.run("DELETE FROM edges WHERE id = ? AND item_id = ?", [id, boardID]) }
        for id in change.deleteNodeIDs {
            try db.run("DELETE FROM nodes WHERE id = ? AND item_id = ?", [id, boardID])
            try db.run("DELETE FROM edges WHERE item_id = ? AND (from_id = ? OR to_id = ?)", [boardID, id, id])
            try removeAttachmentReferences(itemID: boardID, ownerID: id)
            try db.run("DELETE FROM links WHERE owner_id = ? AND source_item_id = ?", [id, boardID])
        }
        var count = change.upsertNodes.isEmpty ? 0 : try db.scalarInt("SELECT COUNT(*) FROM nodes WHERE item_id = ?", [boardID])
        var boardNodes: Set<UUID>? = nil
        if change.upsertNodes.count > 16 {
            boardNodes = Set(try db.query("SELECT id FROM nodes WHERE item_id = ?", [boardID]) { $0.uuid("id") })
        }
        for raw in change.upsertNodes {
            let node = try Validation.sanitizeNode(raw)
            let isAlreadyOnBoard: Bool
            if let existingSet = boardNodes, existingSet.contains(node.id) {
                isAlreadyOnBoard = true
            } else {
                let owner = try db.first("SELECT item_id FROM nodes WHERE id = ?", [node.id]) { $0.uuid("item_id") }
                if let owner, owner != boardID { throw StorageError("invalid_argument", "A card ID is already used on another board.") }
                isAlreadyOnBoard = (owner == boardID)
            }
            if !isAlreadyOnBoard {
                count += 1
                guard count <= Limits.maxNodesPerBoard else {
                    throw StorageError("too_large", "A board can hold at most \(Limits.maxNodesPerBoard) cards.")
                }
                guard try db.scalarInt("SELECT COUNT(*) FROM blocks WHERE id = ?", [node.id]) == 0 else {
                    throw StorageError("invalid_argument", "A card ID is already used by a note block.")
                }
                boardNodes?.insert(node.id)
            }
            try db.run("""
                INSERT INTO nodes(id, item_id, x, y, w, h, z, payload) VALUES(?,?,?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET x = excluded.x, y = excluded.y, w = excluded.w, h = excluded.h, z = excluded.z, payload = excluded.payload
                """, [node.id, boardID, node.x, node.y, node.width, node.height, node.z, try JSON.string(node)])
            if isAlreadyOnBoard {
                try removeAttachmentReferences(itemID: boardID, ownerID: node.id, keeping: node.attachmentID.map { [$0] } ?? [])
            }
            try db.run("DELETE FROM links WHERE owner_id = ? AND source_item_id = ?", [node.id, boardID])
            if let a = node.attachmentID { try db.run("INSERT OR IGNORE INTO attachment_refs(attachment_id, item_id, owner_id) VALUES(?,?,?)", [a, boardID, node.id]) }
            if let target = node.targetItemID, target != boardID {
                try db.run("INSERT OR IGNORE INTO links(source_item_id, owner_id, target_item_id) VALUES(?,?,?)", [boardID, node.id, target])
            }
        }
        for raw in change.upsertEdges {
            let edge = Validation.sanitizeEdge(raw)
            guard edge.from != edge.to else { throw StorageError("invalid_argument", "A connection needs two different cards.") }
            if let owner = try db.first("SELECT item_id FROM edges WHERE id = ?", [edge.id], { $0.uuid("item_id") }), owner != boardID {
                throw StorageError("invalid_argument", "A connection ID is already used on another board.")
            }
            let bothExist: Bool
            if let existingSet = boardNodes {
                bothExist = existingSet.contains(edge.from) && existingSet.contains(edge.to)
            } else {
                bothExist = try db.scalarInt("SELECT COUNT(*) FROM nodes WHERE item_id = ? AND id IN (?, ?)", [boardID, edge.from, edge.to]) == 2
            }
            guard bothExist else { throw StorageError("invalid_argument", "A connection points at a card that is not on this board.") }
            try db.run("""
                INSERT INTO edges(id, item_id, from_id, to_id, label, directed) VALUES(?,?,?,?,?,?)
                ON CONFLICT(id) DO UPDATE SET from_id = excluded.from_id, to_id = excluded.to_id, label = excluded.label, directed = excluded.directed
                """, [edge.id, boardID, edge.from, edge.to, edge.label, edge.directed])
        }
    }

    func refreshDerived(boardID id: UUID, preloaded: BoardDocument? = nil) throws {
        let doc = try preloaded ?? boardDocument(id)
        let texts = doc.nodes.filter { $0.kind != .frame }.prefix(6).map { BoardOutline.title(of: $0) }
        let count = doc.nodes.count
        let excerpt = (count == 0 ? "Empty board" : "\(count) card\(count == 1 ? "" : "s")") + (texts.isEmpty ? "" : " · " + texts.joined(separator: " · "))
        let thumb = doc.nodes.first { $0.kind == .image && $0.attachmentID != nil }?.attachmentID
        try db.run("UPDATE items SET excerpt = ?, thumb_attachment_id = ?, has_media = ? WHERE id = ?",
                   [String(excerpt.prefix(240)), thumb, doc.nodes.contains { $0.attachmentID != nil }, id])
    }

    public func saveViewport(_ viewport: BoardViewport, for boardID: UUID) {
        _ = saveViewport(viewport, for: boardID, expectedRevision: nil)
    }

    package func saveViewport(_ viewport: BoardViewport, for boardID: UUID, expectedRevision: Int?) -> Bool {
        sync {
            do {
                try db.run("UPDATE items SET viewport = ? WHERE id = ? AND kind = 'board' AND (? IS NULL OR revision = ?)",
                           [try JSON.string(viewport), boardID, expectedRevision, expectedRevision])
                return db.changes == 1
            } catch { return false }
        }
    }

    // MARK: - Duplicate

    /// A card and its connections must change identity together. Do not
    /// silently discard a damaged edge when preserving an existing board.
    static func independentBoard(_ source: BoardDocument) throws -> BoardDocument {
        var document = source
        var identifiers: [UUID: UUID] = [:]
        for i in document.nodes.indices {
            let new = UUID()
            guard identifiers.updateValue(new, forKey: document.nodes[i].id) == nil else {
                throw StorageError("record_corrupt", "This board contains duplicate cards.")
            }
            document.nodes[i].id = new
        }
        document.edges = try source.edges.map { edge in
            guard let from = identifiers[edge.from], let to = identifiers[edge.to], from != to else {
                throw StorageError("record_corrupt", "A connection points outside this board.")
            }
            return BoardEdge(from: from, to: to, label: edge.label, directed: edge.directed)
        }
        return document
    }

    @discardableResult
    public func duplicateItem(_ id: UUID) throws -> ItemSummary {
        try sync {
            guard let original = item(id) else { throw StorageError.notFound("That item") }
            let title = original.title.isEmpty || original.title.count + 5 > Limits.maxTitleLength ? original.title : original.title + " copy"
            let copy: ItemSummary
            switch original.kind {
            case .note:
                let blocks = try Validation.sanitizeBlocks(try blocks(of: id), regenerateIDs: true)
                copy = try createNote(in: original.notebookID, title: title, blocks: blocks, tags: original.tags)
            case .board:
                let doc = try Self.independentBoard(boardDocument(id))
                copy = try db.transaction {
                    let board = try createBoard(in: original.notebookID, title: title, document: doc)
                    try setTags(original.tags, for: board.id)
                    return board
                }
            }
            return item(copy.id) ?? copy
        }
    }

    // MARK: - Search index

    /// Removes the search row for one item in O(log N) via `items.rowid` when available.
    func deleteSearchEntry(_ id: UUID, rowid: Int64? = nil) throws {
        if let r = rowid ?? (try? db.first("SELECT rowid FROM items WHERE id = ?", [id], { $0.int64("rowid") })) {
            try db.run("DELETE FROM search WHERE rowid = ?", [r])
        } else {
            try db.run("DELETE FROM search WHERE item_id = ?", [id.uuidString])
        }
    }

    /// Rebuilds the search row for one item from its current content.
    func reindex(_ id: UUID, preloadedBoard: BoardDocument? = nil) throws {
        try deleteSearchEntry(id)
        try insertSearchEntry(id, preloadedBoard: preloadedBoard)
    }

    // Aligns `search.rowid` with `items.rowid` so updates and deletes use FTS5's O(log N) rowid B-tree instead of full table scans.
    private func insertSearchEntry(_ id: UUID, preloadedBoard: BoardDocument? = nil) throws {
        guard let row = try db.first("SELECT rowid, \(Self.itemColumns) FROM items WHERE id = ?", [id], { ($0.int64("rowid"), Self.item($0)) }) else { return }
        let (rowid, item) = row
        guard item.trashedAt == nil else { return }
        let body: String
        switch item.kind {
        case .note: body = try blocks(of: id).plainText
        case .board:
            let doc = try preloadedBoard ?? boardDocument(id)
            // Exclude `.noteRef` cached titles from the board's FTS body so private linked note titles never leak through board searches.
            body = (doc.nodes.filter { $0.kind != .noteRef }.map(\.plainText) + doc.edges.map(\.label)).filter { !$0.isEmpty }.joined(separator: "\n")
        }
        let attachmentText = try db.query("""
            SELECT a.filename, a.extracted_text FROM attachments a WHERE a.id IN (SELECT attachment_id FROM attachment_refs WHERE item_id = ?)
            """, [id]) { $0.string("filename") + "\n" + ($0.optString("extracted_text") ?? "") }.joined(separator: "\n")
        try db.run("INSERT INTO search(rowid, item_id, title, body, tags, attachments) VALUES(?,?,?,?,?,?)",
                   [rowid, id.uuidString, item.title, body.replacingOccurrences(of: "\u{2028}", with: " "), item.tags.joined(separator: " "), attachmentText])
    }

    /// Historical FTS rows can occupy a different item's target rowid.
    /// Replace the entire derived index together or leave the retry marker intact.
    func finishSearchUpgrade() throws {
        guard try db.scalarInt("SELECT EXISTS(SELECT 1 FROM meta WHERE key='needs_search_rowid_rebuild')") != 0 else { return }
        try db.transaction {
            try replaceSearchRows()
            try db.run("DELETE FROM meta WHERE key='needs_search_rowid_rebuild'")
        }
    }

    private func replaceSearchRows(isCancelled: () -> Bool = { false }) throws {
        let ids = try db.query("SELECT id FROM items WHERE trashed_at IS NULL") { $0.uuid("id") }
        try db.run("DELETE FROM search")
        for id in ids {
            if isCancelled() { throw CancellationError() }
            try insertSearchEntry(id)
        }
        if isCancelled() { throw CancellationError() }
    }

    /// Store the work marker in the same transaction as the edit. An abrupt
    /// exit or a search from another process can no longer lose a board update.
    func markBoardForIndexing(_ id: UUID) throws {
        try db.run("INSERT OR IGNORE INTO meta(key,value) VALUES(?,?)", ["index-board:" + id.uuidString, id])
    }

    public func flushIndex() {
        sync {
            guard db.isOpen,
                  let dirty = try? db.query("SELECT value FROM meta WHERE key GLOB 'index-board:*'", [], { $0.uuid("value") }),
                  !dirty.isEmpty else { return }
            var updated: [UUID] = []
            for id in dirty {
                do {
                    try db.transaction {
                        if let item = try db.first("SELECT \(Self.itemColumns) FROM items WHERE id = ?", [id], Self.item),
                           item.kind == .board, item.trashedAt == nil {
                            let doc = try boardDocument(id)
                            try refreshDerived(boardID: id, preloaded: doc)
                            try reindex(id, preloadedBoard: doc)
                        }
                        try db.run("DELETE FROM meta WHERE key = ?", ["index-board:" + id.uuidString])
                    }
                    updated.append(id)
                } catch {
                    // A failed transaction keeps the work marker for retry.
                    continue
                }
            }
            if !updated.isEmpty { notify([.items], items: updated) }
        }
    }

    // FTS rowids are unique. If all entries match live items, equal counts
    // prove coverage too. This checks membership, not the indexed text.
    private func hasInvalidSearchRows(in db: Database) throws -> Bool {
        try db.scalarInt("""
            SELECT EXISTS(SELECT 1 FROM search LEFT JOIN items i ON i.rowid = search.rowid
                WHERE i.id IS NULL OR i.id IS NOT search.item_id OR i.trashed_at IS NOT NULL)
            """) != 0
    }

    public func searchIndexIsAligned() throws -> Bool {
        try searchSync { db in
            guard db.isOpen else { throw StorageError("closed", "The library is closed.") }
            return try db.readSnapshot {
                guard try !hasInvalidSearchRows(in: db) else { return false }
                return try db.scalarInt("SELECT count(*) FROM search") ==
                    db.scalarInt("SELECT count(*) FROM items WHERE trashed_at IS NULL")
            }
        }
    }

    /// Roll back the active transaction on cancellation. Earlier batches stay valid.
    public func rebuildSearchIndex(progress: ((Double) -> Void)? = nil, isCancelled: () -> Bool = { false }) throws {
        guard !isCancelled() else { return }
        do {
            let realigned = try sync {
                guard try hasInvalidSearchRows(in: db) else { return false }
                try db.transaction { try replaceSearchRows(isCancelled: isCancelled) }
                return true
            }
            if !realigned {
                let ids = try sync { try db.query("SELECT id FROM items WHERE trashed_at IS NULL") { $0.uuid("id") } }
                for start in stride(from: 0, to: ids.count, by: 200) {
                    let end = min(start + 200, ids.count)
                    try sync {
                        try db.transaction {
                            for id in ids[start..<end] {
                                if isCancelled() { throw CancellationError() }
                                try reindex(id)
                            }
                            if isCancelled() { throw CancellationError() }
                        }
                    }
                    if end < ids.count { progress?(Double(end) / Double(ids.count)) }
                }
                guard !isCancelled() else { return }
                try sync { try db.run("DELETE FROM search WHERE item_id NOT IN (SELECT id FROM items WHERE trashed_at IS NULL)") }
            }
            progress?(1)
        } catch is CancellationError {
            return
        }
    }

    public var indexedItemCount: Int { sync { (try? db.scalarInt("SELECT COUNT(*) FROM search")) ?? 0 } }

    static func ftsExpression(_ text: String) -> String? {
        let terms = text.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).prefix(12)
        guard !terms.isEmpty else { return nil }
        return terms.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    // Unicode61 drops symbols and treats many unspaced scripts as a single
    // token. For those queries use bounded literal terms with the same scope
    // predicates as the ranked path. No user text becomes SQL syntax.
    private static func literalTerms(_ text: String) -> [String] {
        guard text.unicodeScalars.contains(where: { scalar in
            switch scalar.value {
            case 0x3040...0x30ff, 0x3400...0x9fff, 0xac00...0xd7a3, 0xf900...0xfaff, 0x20000...0x3134f: return true
            default: return scalar.properties.isEmojiPresentation || scalar.properties.generalCategory == .otherSymbol
            }
        }) else { return [] }
        return text.split(whereSeparator: \.isWhitespace).prefix(12).map(String.init)
    }

    private static func literalSnippet(_ text: String, terms: [String]) -> String? {
        for term in terms {
            guard let range = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            let left = text[..<range.lowerBound].suffix(55)
            let right = text[range.upperBound...].prefix(90)
            return "\(left)\(SearchHit.markStart)\(text[range])\(SearchHit.markEnd)\(right)"
                .replacingOccurrences(of: "\n", with: " ")
        }
        return nil
    }

    /// Full-text and filtered search. Runs on a separate read-only connection, so long searches never block saving.
    public func search(_ query: SearchQuery, access: AccessScope? = nil) -> [SearchHit] {
        (try? readSearch(query, access: access, window: nil, keeping: []).hits) ?? []
    }

    /// Read a fresh prefix for the notebook UI. Replacing the prefix avoids
    /// duplicates and skips when a note changes rank between Show More clicks.
    package func searchWindow(_ query: SearchQuery, limit: Int, keeping ids: Set<UUID>) throws -> (hits: [SearchHit], total: Int) {
        try readSearch(query, access: nil, window: max(limit, 1), keeping: ids)
    }

    private func readSearch(_ query: SearchQuery, access: AccessScope?, window: Int?,
                            keeping ids: Set<UUID>) throws -> (hits: [SearchHit], total: Int) {
        flushIndex()
        var conditions = ["items.trashed_at IS NULL"], params: [SQLBindable?] = []
        let text = String(query.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1024))
        let literals = Self.literalTerms(text)
        let expression = literals.isEmpty ? Self.ftsExpression(text) : nil
        if !text.isEmpty, expression == nil, literals.isEmpty { return ([], 0) }
        if let expression { conditions.insert("search MATCH ?", at: 0); params.append(expression) }
        for term in literals {
            conditions.append("sn_contains(search.title || char(10) || search.body || char(10) || search.tags || char(10) || search.attachments, ?)")
            params.append(term)
        }
        if let kind = query.kind { conditions.append("items.kind = ?"); params.append(kind.rawValue) }
        if query.inboxOnly { conditions.append("items.notebook_id IS NULL") }
        else if let nb = query.notebookID {
            let ids = descendantNotebookIDs(of: nb)
            conditions.append("items.notebook_id IN (\(ids.map { _ in "?" }.joined(separator: ",")))")
            params.append(contentsOf: ids.map { $0 as SQLBindable? })
        }
        if let tag = query.tag.flatMap(Validation.normalizeTag) {
            conditions.append("items.id IN (\(Self.taggedItems))"); params.append(tag)
        }
        if let after = query.modifiedAfter { conditions.append("items.modified_at >= ?"); params.append(after) }
        if let before = query.modifiedBefore { conditions.append("items.modified_at <= ?"); params.append(before) }
        if let media = query.hasMedia { conditions.append("items.has_media = ?"); params.append(media) }
        if query.favoritesOnly { conditions.append("items.favorite = 1") }
        if query.pinnedOnly == true { conditions.append("items.pinned = 1") }
        if let access {
            var parts: [String] = []
            if access.includesInbox { parts.append("items.notebook_id IS NULL") }
            if !access.notebookIDs.isEmpty {
                parts.append("items.notebook_id IN (\(access.notebookIDs.map { _ in "?" }.joined(separator: ",")))")
                params.append(contentsOf: access.notebookIDs.map { $0 as SQLBindable? })
            }
            if !access.itemIDs.isEmpty {
                parts.append("items.id IN (\(access.itemIDs.map { _ in "?" }.joined(separator: ",")))")
                params.append(contentsOf: access.itemIDs.map { $0 as SQLBindable? })
            }
            guard !parts.isEmpty else { return ([], 0) }
            conditions.append("(" + parts.joined(separator: " OR ") + ")")
        }
        let limit = window ?? min(max(query.limit, 1), 500)
        let offset = window == nil ? max(query.offset, 0) : 0
        let fields: String
        let source: String
        let order: String
        if expression != nil {
            // Keep snippets bounded for very long fields. Break equal ranks
            // by persistent ID so rebuilding the index cannot reorder ties.
            fields = """
                \(Self.itemColumns),
                    snippet(search, 1, char(57344), char(57345), '…', 16) AS s_title,
                    CASE WHEN length(search.body) > 4096 THEN search.body
                        ELSE snippet(search, 2, char(57344), char(57345), '…', 16) END AS s_body,
                    snippet(search, 3, char(57344), char(57345), '…', 8) AS s_tags,
                    CASE WHEN length(search.attachments) > 4096 THEN search.attachments
                        ELSE snippet(search, 4, char(57344), char(57345), '…', 16) END AS s_att
                """
            source = "search CROSS JOIN items ON items.rowid = search.rowid AND items.id = search.item_id"
            order = "rank, items.id"
            conditions.append("rank MATCH 'bm25(0.0,8.0,1.0,4.0,1.5)'")
        } else {
            if literals.isEmpty {
                fields = Self.itemColumns
                source = "items"
            } else {
                fields = "\(Self.itemColumns), search.body AS s_body, search.title AS s_title, search.tags AS s_tags, search.attachments AS s_att"
                source = "search JOIN items ON items.rowid = search.rowid AND items.id = search.item_id"
            }
            order = "items.modified_at DESC, items.id"
        }
        let matches = "FROM \(source) WHERE \(conditions.joined(separator: " AND "))"
        let sql = "SELECT \(fields) \(matches) ORDER BY \(order) LIMIT ? OFFSET ?"
        let hasText = expression != nil || !literals.isEmpty
        let terms = literals.isEmpty
            ? text.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).prefix(12).map(String.init)
            : literals
        return try searchSync { reader in
            guard reader.isOpen else { throw StorageError("closed", "The library is closed.") }
            // A read transaction keeps totals and visible rows on one snapshot.
            if window != nil { try reader.exec("BEGIN DEFERRED") }
            defer { if window != nil { try? reader.exec("ROLLBACK") } }
            func hit(_ r: Row) -> SearchHit {
                let item = Self.item(r)
                guard hasText else { return SearchHit(item: item, snippet: item.excerpt, matchedField: "") }
                let mark = String(SearchHit.markStart)
                for (column, field) in [("s_body", "body"), ("s_title", "title"), ("s_att", "attachments"), ("s_tags", "tags")] {
                    let s = r.string(column)
                    if !literals.isEmpty || s.utf8.count > 4096 {
                        if let snippet = Self.literalSnippet(s, terms: terms) {
                            return SearchHit(item: item, snippet: snippet, matchedField: field)
                        }
                        continue
                    }
                    if s.contains(mark) { return SearchHit(item: item, snippet: s.replacingOccurrences(of: "\n", with: " "), matchedField: field) }
                }
                return SearchHit(item: item, snippet: item.excerpt, matchedField: "")
            }
            var rows = try reader.query(sql, params + [limit, offset], hit)
            guard window != nil, rows.count == limit else { return (rows, rows.count) }
            let total = try reader.scalarInt("SELECT COUNT(*) \(matches)", params)
            // A collection can resume a selection beyond the first page, or
            // an edit can push a selected row below the last visible rank.
            let missing = ids.subtracting(rows.map(\.id))
            if total > limit, !missing.isEmpty {
                let tail = try reader.query("SELECT items.id \(matches) ORDER BY \(order) LIMIT -1 OFFSET ?",
                                            params + [limit]) { $0.uuid("id") }
                if let last = tail.lastIndex(where: missing.contains) {
                    rows += try reader.query(sql, params + [last + 1, limit], hit)
                }
            }
            return (rows, total)
        }
    }
}
