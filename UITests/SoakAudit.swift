import AppKit
import SQLite3
import XCTest

/// Independent read-only check after quitting, without the store or FTS
/// renderer that produced the UI under test.
enum SoakAudit {
    enum AuditFailure: Error { case unsafeFixture, open, query, malformedPayload, missingProcess }

    static func verify(workspace: URL, notes: [String], cards: [String]) throws {
        guard workspace.lastPathComponent == "library",
              workspace.deletingLastPathComponent().lastPathComponent.hasPrefix("ShadowNotesUITest-") else {
            throw AuditFailure.unsafeFixture
        }
        var connection: OpaquePointer?
        let path = workspace.appendingPathComponent("ShadowNotes.sqlite").path
        guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db = connection else { throw AuditFailure.open }
        defer { sqlite3_close(db) }
        func column(_ sql: String) throws -> [String] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw AuditFailure.query }
            defer { sqlite3_finalize(statement) }
            var result: [String] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    guard let value = sqlite3_column_text(statement, 0) else { throw AuditFailure.malformedPayload }
                    result.append(String(cString: value))
                case SQLITE_DONE: return result
                default: throw AuditFailure.query
                }
            }
        }
        XCTAssertEqual(try column("PRAGMA integrity_check"), ["ok"])
        XCTAssertTrue(try column("PRAGMA foreign_key_check").isEmpty)
        XCTAssertEqual(try column("SELECT count(*) FROM items WHERE trashed_at IS NOT NULL"), ["0"])
        XCTAssertEqual(try column("SELECT count(*) FROM items WHERE kind='note'"), [String(notes.count)])
        XCTAssertEqual(try column("SELECT count(*) FROM items WHERE kind='board'"), [String(cards.count)])
        XCTAssertEqual(try column("SELECT count(*) FROM agent_clients"), ["0"])
        XCTAssertEqual(try column("SELECT count(*) FROM meta WHERE key GLOB 'draft:*'"), ["0"])
        let bodies = try column("SELECT payload FROM blocks JOIN items ON items.id=blocks.item_id WHERE items.kind='note'").map { payload -> String in
            guard let block = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let runs = block["runs"] as? [[String: Any]] else { throw AuditFailure.malformedPayload }
            return runs.compactMap { $0["t"] as? String }.joined()
        }
        XCTAssertEqual(bodies.sorted(), notes.sorted())
        let nodes = try column("SELECT payload FROM nodes JOIN items ON items.id=nodes.item_id WHERE items.kind='board'").map { payload -> String in
            guard let card = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let text = card["text"] as? String else { throw AuditFailure.malformedPayload }
            return text
        }
        XCTAssertEqual(nodes.sorted(), cards.sorted())
        print("SNVERIFY notes=\(notes.count) boards=\(cards.count) bodies=\(bodies.count) cards=\(nodes.count)")
    }

    static func sample(suffix: String, elapsed: TimeInterval, cycle: Int, notes: Int, cards: Int) throws {
        guard suffix.hasPrefix(".QA") else { throw AuditFailure.unsafeFixture }
        let processes = NSRunningApplication.runningApplications(withBundleIdentifier: "studio.shadowfetch.ShadowNotes" + suffix)
        guard processes.count == 1, let app = processes.first else { throw AuditFailure.missingProcess }
        print("SNHEALTH \(app.processIdentifier) \(Int(elapsed * 1_000)) \(cycle) \(notes) \(cards)")
        fflush(stdout)
    }
}
