import Foundation
import ShadowNotesCore

/// Versioned schema. Each migration runs once inside a transaction; `PRAGMA user_version` records progress.
enum Schema {
    static let migrations: [String] = [
        // v1
        """
        CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE notebooks(
            id TEXT PRIMARY KEY, name TEXT NOT NULL, parent_id TEXT REFERENCES notebooks(id),
            sort_index REAL NOT NULL DEFAULT 0, created_at REAL NOT NULL, modified_at REAL NOT NULL, is_sample INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE items(
            id TEXT PRIMARY KEY, kind TEXT NOT NULL, notebook_id TEXT, title TEXT NOT NULL DEFAULT '', excerpt TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL, modified_at REAL NOT NULL, opened_at REAL, trashed_at REAL,
            favorite INTEGER NOT NULL DEFAULT 0, pinned INTEGER NOT NULL DEFAULT 0, sort_index REAL NOT NULL DEFAULT 0,
            revision INTEGER NOT NULL DEFAULT 1, provenance TEXT NOT NULL DEFAULT 'human', source_name TEXT,
            thumb_attachment_id TEXT, viewport TEXT, has_media INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX items_notebook ON items(notebook_id, trashed_at);
        CREATE INDEX items_modified ON items(modified_at);
        CREATE TABLE blocks(
            id TEXT PRIMARY KEY, item_id TEXT NOT NULL, position INTEGER NOT NULL, payload TEXT NOT NULL);
        CREATE INDEX blocks_item ON blocks(item_id, position);
        CREATE TABLE nodes(
            id TEXT PRIMARY KEY, item_id TEXT NOT NULL, x REAL NOT NULL, y REAL NOT NULL, w REAL NOT NULL, h REAL NOT NULL,
            z INTEGER NOT NULL DEFAULT 0, payload TEXT NOT NULL);
        CREATE INDEX nodes_item ON nodes(item_id);
        CREATE TABLE edges(
            id TEXT PRIMARY KEY, item_id TEXT NOT NULL, from_id TEXT NOT NULL, to_id TEXT NOT NULL,
            label TEXT NOT NULL DEFAULT '', directed INTEGER NOT NULL DEFAULT 1);
        CREATE INDEX edges_item ON edges(item_id);
        CREATE TABLE attachments(
            id TEXT PRIMARY KEY, sha256 TEXT, filename TEXT NOT NULL, content_type TEXT NOT NULL, category TEXT NOT NULL,
            byte_size INTEGER NOT NULL, storage TEXT NOT NULL, bookmark BLOB, original_path TEXT,
            pixel_width INTEGER, pixel_height INTEGER, duration REAL, created_at REAL NOT NULL,
            extracted_text TEXT, text_status TEXT NOT NULL DEFAULT 'none');
        CREATE INDEX attachments_sha ON attachments(sha256);
        CREATE TABLE attachment_refs(attachment_id TEXT NOT NULL, item_id TEXT NOT NULL, owner_id TEXT NOT NULL, PRIMARY KEY(attachment_id, owner_id));
        CREATE INDEX attachment_refs_item ON attachment_refs(item_id);
        CREATE TABLE tags(id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE);
        CREATE TABLE item_tags(item_id TEXT NOT NULL, tag_id TEXT NOT NULL, PRIMARY KEY(item_id, tag_id));
        CREATE TABLE links(source_item_id TEXT NOT NULL, owner_id TEXT NOT NULL, target_item_id TEXT NOT NULL, PRIMARY KEY(owner_id, target_item_id));
        CREATE INDEX links_target ON links(target_item_id);
        CREATE INDEX links_source ON links(source_item_id);
        CREATE TABLE revisions(
            id TEXT PRIMARY KEY, item_id TEXT NOT NULL, created_at REAL NOT NULL, reason TEXT NOT NULL,
            revision INTEGER NOT NULL, title TEXT NOT NULL, snapshot TEXT NOT NULL);
        CREATE INDEX revisions_item ON revisions(item_id, created_at);
        CREATE TABLE smart_collections(id TEXT PRIMARY KEY, name TEXT NOT NULL, query TEXT NOT NULL);
        CREATE TABLE agent_clients(
            id TEXT PRIMARY KEY, name TEXT NOT NULL, preset TEXT NOT NULL, permission TEXT NOT NULL,
            token_hash TEXT NOT NULL, token_salt TEXT NOT NULL, created_at REAL NOT NULL, expires_at REAL, revoked_at REAL,
            paused INTEGER NOT NULL DEFAULT 0, last_seen_at REAL, last_handshake_at REAL, last_client_info TEXT,
            off_device INTEGER NOT NULL DEFAULT 1, includes_inbox INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE agent_grants(client_id TEXT NOT NULL, notebook_id TEXT, item_id TEXT);
        CREATE INDEX agent_grants_client ON agent_grants(client_id);
        CREATE TABLE agent_activity(
            id TEXT PRIMARY KEY, client_id TEXT, client_name TEXT NOT NULL, at REAL NOT NULL, tool TEXT NOT NULL,
            summary TEXT NOT NULL, item_count INTEGER NOT NULL DEFAULT 0, byte_count INTEGER NOT NULL DEFAULT 0,
            succeeded INTEGER NOT NULL DEFAULT 1, error_code TEXT);
        CREATE INDEX agent_activity_at ON agent_activity(at);
        CREATE TABLE proposals(
            id TEXT PRIMARY KEY, client_id TEXT NOT NULL, client_name TEXT NOT NULL, kind TEXT NOT NULL, status TEXT NOT NULL,
            created_at REAL NOT NULL, decided_at REAL, target_notebook_id TEXT, target_item_id TEXT, base_revision INTEGER,
            payload TEXT NOT NULL, idempotency_key TEXT, result TEXT, status_detail TEXT);
        CREATE UNIQUE INDEX proposals_idem ON proposals(client_id, idempotency_key) WHERE idempotency_key IS NOT NULL;
        CREATE VIRTUAL TABLE search USING fts5(
            item_id UNINDEXED, title, body, tags, attachments,
            tokenize = 'unicode61 remove_diacritics 2', prefix = '2 3 4');
        """,
        "ALTER TABLE agent_clients ADD COLUMN allows_binary INTEGER NOT NULL DEFAULT 0;",
        "ALTER TABLE agent_clients ADD COLUMN query_verified INTEGER NOT NULL DEFAULT 0;",
        "INSERT OR REPLACE INTO meta(key, value) VALUES('needs_search_rowid_rebuild', '1');",
    ]

    // Check the committed version (including any WAL frames) before workspace
    // preparation changes permissions or the writer selects a journal mode.
    static func preflight(_ database: URL) throws {
        guard FileManager.default.fileExists(atPath: database.path) else { return }
        let reader = try Database(path: database.path, readOnly: true)
        defer { reader.close() }
        _ = try supportedVersion(reader)
    }

    private static func supportedVersion(_ db: Database) throws -> Int {
        let current = try db.scalarInt("PRAGMA user_version")
        guard current >= 0 else {
            throw StorageError("database_corrupt", "The notebook database version is invalid. Restore a verified backup.")
        }
        guard current <= migrations.count else {
            throw StorageError("database_too_new", "This notebook was created by a newer version of ShadowNotes. Update the app to open it; nothing was changed.")
        }
        return current
    }

    static func migrate(_ db: Database) throws {
        // Acquire the writer lock before reading the version. A simultaneous
        // open cannot act on an outdated version halfway through an upgrade.
        try db.transaction {
            let current = try supportedVersion(db)
            for version in current..<migrations.count {
                try db.exec(migrations[version])
                try db.exec("PRAGMA user_version = \(version + 1)")
            }
            try db.run("""
                INSERT INTO meta(key, value) VALUES('schema', ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value WHERE meta.value != excluded.value
                """, [String(shadowNotesSchemaVersion)])
        }
    }
}
