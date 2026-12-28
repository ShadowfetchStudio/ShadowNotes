import Foundation
import Darwin
import ShadowNotesCore

/// Local checkpoints never enter the derived search index, archive, or agent service.
private struct EditorDraft: Codable {
    let process: Int32
    let processStartSec: UInt64?
    let processStartUsec: UInt64?
    let noteID: UUID
    let title: String
    let blocks: [ContentBlock]
}

private func processStartTime(pid: Int32) -> (sec: UInt64, usec: UInt64)? {
    guard pid > 0 else { return nil }
    var info = proc_bsdinfo()
    let size = MemoryLayout<proc_bsdinfo>.stride
    let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
    guard ret == Int32(size) else { return nil }
    return (info.pbi_start_tvsec, info.pbi_start_tvusec)
}

extension Store {
    public func checkpointDraft(_ session: UUID, noteID: UUID, title: String, blocks: [ContentBlock]) throws {
        let pid = getpid()
        let start = processStartTime(pid: pid)
        let draft = EditorDraft(process: pid, processStartSec: start?.sec, processStartUsec: start?.usec, noteID: noteID, title: title, blocks: blocks)
        let encoded = try JSON.string(draft)
        try sync {
            try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)", ["draft:" + session.uuidString, encoded])
        }
    }

    /// A board edit can return to its starting value after a checkpoint.
    public func discardDraft(_ session: UUID) throws {
        try sync { try db.run("DELETE FROM meta WHERE key = ?", ["draft:" + session.uuidString]) }
    }

    /// Commit the checkpoint first. A failed note transaction must leave the draft recoverable.
    public func commitDraft(_ session: UUID, noteID: UUID, title: String, blocks: [ContentBlock],
                            expectedRevision: Int, source: String) throws -> ItemSummary {
        try checkpointDraft(session, noteID: noteID, title: title, blocks: blocks)
        return try sync {
            try db.transaction {
                let saved: ItemSummary
                do {
                    // AppKit can keep an undo action alive past the cleanup
                    // interval, even before the note's first automatic revision.
                    // Snapshot only when an editor drops the last use in this note.
                    let prior = try db.query("SELECT attachment_id FROM attachment_refs WHERE item_id = ?", [noteID]) {
                        $0.uuid("attachment_id")
                    }
                    let removed = !prior.isEmpty && !Set(prior).isSubset(of: blocks.compactMap(\.attachmentID))
                    saved = try saveNote(noteID, title: title, blocks: blocks, expectedRevision: expectedRevision, source: source,
                                         snapshotReason: removed ? "Before removing an attachment" : nil)
                } catch let failure as StorageError where failure.code == "not_found" {
                    // A second writer may have emptied Trash. Confirm deletion under
                    // the same write lock before sending the draft to conflict recovery.
                    guard try db.scalarInt("SELECT EXISTS(SELECT 1 FROM items WHERE id = ?)", [noteID]) == 0 else {
                        throw failure
                    }
                    throw StorageError("revision_conflict", "The original note was deleted while you were editing it.")
                }
                try db.run("DELETE FROM meta WHERE key = ?", ["draft:" + session.uuidString])
                return saved
            }
        }
    }

    /// Preserve local edits when a concurrent writer committed first.
    public func preserveConflictingDraft(_ session: UUID, noteID: UUID, title: String, blocks: [ContentBlock]) throws -> ItemSummary {
        try checkpointDraft(session, noteID: noteID, title: title, blocks: blocks)
        return try sync {
            try db.transaction {
                let current = try db.first("SELECT \(Self.itemColumns) FROM items WHERE id = ?", [noteID], Self.item)
                if current == nil {
                    // The stale editor may have recorded its caret after deletion.
                    try db.run("DELETE FROM meta WHERE key = ?", ["writingPosition:" + noteID.uuidString])
                }
                let copy = try createRecoveryNote(title: title, blocks: blocks, tags: current?.tags ?? [], conflict: true)
                try db.run("DELETE FROM meta WHERE key = ?", ["draft:" + session.uuidString])
                return copy
            }
        }
    }

    // A checkpoint may contain a field the writer was still correcting. Keep its
    // full value in the recovery body. If the expanded note exceeds the block
    // limit, creation fails and the transaction leaves the checkpoint intact.
    private func createRecoveryNote(title: String, blocks: [ContentBlock], tags: [String] = [], conflict: Bool = false) throws -> ItemSummary {
        var recovered = [ContentBlock]()
        func retain(_ text: String, as label: String) {
            recovered.append(ContentBlock(.heading3, label))
            var remaining = text[...]
            while !remaining.isEmpty {
                let part = remaining.prefix(Limits.maxBlockTextLength)
                recovered.append(ContentBlock(kind: .code, code: String(part)))
                remaining = remaining[part.endIndex...]
            }
        }
        let clean = Validation.cleanTitle(title)
        if (try? Validation.validatedTitle(title)) == nil { retain(title, as: "Full title") }
        let labeled = "Recovered edits — " + clean
        let name = conflict && labeled.count <= Limits.maxTitleLength ? labeled : clean
        for var block in blocks {
            block.id = UUID()
            if block.kind.isMedia {
                if block.caption.count > Limits.maxMediaTextLength {
                    retain(block.caption, as: "Full caption")
                    block.caption = String(block.caption.prefix(Limits.maxMediaTextLength))
                }
                if block.altText.count > Limits.maxMediaTextLength {
                    retain(block.altText, as: "Full image description")
                    block.altText = String(block.altText.prefix(Limits.maxMediaTextLength))
                }
            } else if block.kind == .code, block.language.count > Limits.maxCodeLanguageLength {
                retain(block.language, as: "Full code language")
                block.language = String(block.language.prefix(Limits.maxCodeLanguageLength))
            }
            recovered.append(block)
        }
        return try createNote(in: privateRecoveryNotebook(), title: name, blocks: recovered, tags: tags)
    }

    /// Only run at startup. A second live process must not consume the first process's checkpoints,
    /// while a reused PID from an earlier boot or unrelated process still recovers.
    public func recoverInterruptedDrafts() throws -> (recovered: [UUID], failed: Int) {
        try recoverDrafts { draft in
            guard draft.process > 0 else { return false }
            let alive = kill(draft.process, 0) == 0 || errno == EPERM
            guard alive else { return false }
            if let savedSec = draft.processStartSec, let savedUsec = draft.processStartUsec {
                // If we can inspect the running PID's start time and it differs, the PID was recycled.
                // If EPERM prevents proc_pidinfo (e.g. a root daemon like launchd), it cannot be our user-owned ShadowNotes process.
                guard let live = processStartTime(pid: draft.process) else { return false }
                return live.sec == savedSec && live.usec == savedUsec
            }
            // Legacy drafts without start time: only treat same-user live PIDs as active.
            return kill(draft.process, 0) == 0
        }
    }

    func recoverDrafts(isRunning: (Int32) -> Bool) throws -> (recovered: [UUID], failed: Int) {
        try recoverDrafts { draft in isRunning(draft.process) }
    }

    // Called in the writer transaction which creates the recovery item. A folder with
    // this display name, or an old recovery folder now shared, is not private.
    func privateRecoveryNotebook() throws -> UUID {
        if let raw = meta("recoveryNotebook"), let id = UUID(uuidString: raw),
           let existing = notebook(id), existing.parentID == nil, existing.name == "Recovered Drafts",
           try db.scalarInt("SELECT COUNT(*) FROM agent_grants WHERE notebook_id = ?", [id]) == 0 {
            return id
        }
        let id = try createNotebook(name: "Recovered Drafts").id
        try db.run("INSERT OR REPLACE INTO meta(key, value) VALUES('recoveryNotebook', ?)", [id])
        return id
    }

    private func recoverDrafts(isDraftActive: (EditorDraft) -> Bool) throws -> (recovered: [UUID], failed: Int) {
        try sync {
            let keys = try db.query("SELECT key FROM meta WHERE key GLOB 'draft:*'") { $0.string("key") }
            var recovered = [UUID](), failed = 0
            for key in keys {
                do {
                    let result: UUID? = try db.transaction {
                        guard let encoded = try db.first("SELECT value FROM meta WHERE key = ?", [key], { $0.string("value") }) else { return nil }
                        let draft = try JSON.decode(EditorDraft.self, encoded)
                        guard !isDraftActive(draft) else { return nil }
                        // Never overwrite a newer revision or place a private draft in a granted Inbox.
                        let copy = try createRecoveryNote(title: draft.title, blocks: draft.blocks)
                        try db.run("DELETE FROM meta WHERE key = ?", [key])
                        return copy.id
                    }
                    if let result { recovered.append(result) }
                } catch {
                    // A damaged checkpoint cannot prevent launch or destroy any other checkpoint.
                    failed += 1
                }
            }
            return (recovered, failed)
        }
    }
}
