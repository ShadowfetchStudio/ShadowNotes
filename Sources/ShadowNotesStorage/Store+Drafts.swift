import Foundation
import Darwin
import ShadowNotesCore

/// Local checkpoints never enter the derived search index, archive, or agent service.
private struct EditorDraft: Codable {
    let process: Int32
    let noteID: UUID
    let title: String
    let blocks: [ContentBlock]
}

extension Store {
    public func checkpointDraft(_ session: UUID, noteID: UUID, title: String, blocks: [ContentBlock]) throws {
        let draft = EditorDraft(process: getpid(), noteID: noteID, title: title, blocks: blocks)
        let encoded = try JSON.string(draft)
        try sync {
            try db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)", ["draft:" + session.uuidString, encoded])
        }
    }

    /// Commit the checkpoint first. A failed note transaction must leave the draft recoverable.
    public func commitDraft(_ session: UUID, noteID: UUID, title: String, blocks: [ContentBlock],
                            expectedRevision: Int, source: String) throws -> ItemSummary {
        try checkpointDraft(session, noteID: noteID, title: title, blocks: blocks)
        return try sync {
            try db.transaction {
                let saved = try saveNote(noteID, title: title, blocks: blocks, expectedRevision: expectedRevision, source: source)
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
                guard let current = item(noteID) else { throw StorageError.notFound("Note") }
                let copy = try createNote(in: current.notebookID, title: "Recovered edits — " + title,
                                          blocks: Validation.sanitizeBlocks(blocks, regenerateIDs: true), tags: current.tags)
                try db.run("DELETE FROM meta WHERE key = ?", ["draft:" + session.uuidString])
                return copy
            }
        }
    }

    /// Only run at startup. A second live process must not consume the first process's checkpoints.
    public func recoverInterruptedDrafts() throws -> (recovered: [UUID], failed: Int) {
        try recoverDrafts { pid in pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }
    }

    func recoverDrafts(isRunning: (Int32) -> Bool) throws -> (recovered: [UUID], failed: Int) {
        try sync {
            let keys = try db.query("SELECT key FROM meta WHERE key GLOB 'draft:*'") { $0.string("key") }
            var recovered = [UUID](), failed = 0
            var notebook: UUID?
            for key in keys {
                do {
                    let result: (UUID, UUID)? = try db.transaction {
                        guard let encoded = try db.first("SELECT value FROM meta WHERE key = ?", [key], { $0.string("value") }) else { return nil }
                        let draft = try JSON.decode(EditorDraft.self, encoded)
                        guard !isRunning(draft.process) else { return nil }
                        // Never overwrite a newer revision or place a private draft in a granted Inbox.
                        let destination = try notebook ?? createNotebook(name: "Recovered Drafts").id
                        let copy = try createNote(in: destination, title: draft.title,
                                                  blocks: Validation.sanitizeBlocks(draft.blocks, regenerateIDs: true))
                        try db.run("DELETE FROM meta WHERE key = ?", [key])
                        return (destination, copy.id)
                    }
                    if let result { notebook = result.0; recovered.append(result.1) }
                } catch {
                    // A damaged checkpoint cannot prevent launch or destroy any other checkpoint.
                    failed += 1
                }
            }
            return (recovered, failed)
        }
    }
}
