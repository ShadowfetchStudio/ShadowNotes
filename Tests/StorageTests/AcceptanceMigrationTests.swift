import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class AcceptanceMigrationTests: StoreTestCase {
    private func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "DA120000-CAFE-4123-BEEF-%012d", n))!
    }

    private func oracle(_ action: String, in directory: URL, args: [String] = []) throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Scripts/Acceptance/seed.py")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = ["python3", "-B", script.path, action, directory.path] + args
        try task.run()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0, "Independent migration oracle failed at \(action)")
    }

    private func fixture(_ version: Int, index: String = "aligned") throws -> URL {
        let directory = root.appendingPathComponent("fixture-v\(version)")
        try oracle("seed", in: directory, args: ["--version", String(version), "--index", index])
        return directory
    }

    private func verify(_ directory: URL) throws {
        for open in 1...3 {
            let legacy = try Store(root: directory.appendingPathComponent("workspace"))
            defer { legacy.close() }
            XCTAssertNil(try legacy.bootstrapIfNeeded())
            XCTAssertNil(legacy.integrityProblem())
            XCTAssertEqual(legacy.indexedItemCount, 6)
            XCTAssertEqual(legacy.search(SearchQuery(text: "terminus")).map(\.item.id), [id(14)])
            XCTAssertEqual(legacy.search(SearchQuery(text: "Meadowlark")).map(\.item.id), [id(13)])
            XCTAssertTrue(legacy.search(SearchQuery(text: "discarded")).isEmpty)
            XCTAssertEqual(try legacy.note(id(14)).blocks.first?.plainText.count, 100_000)
            XCTAssertEqual(try legacy.note(id(11)).blocks.first?.runs.first?.bold, true)
            XCTAssertEqual(try legacy.board(id(17)).document.nodes.last?.targetItemID, id(13))
            XCTAssertEqual(legacy.agentClient(id(61))?.notebookIDs, [id(1)])
            XCTAssertEqual(legacy.agentClient(id(62))?.itemIDs, [id(16)])
            XCTAssertEqual(legacy.agentClient(id(62))?.allowsBinary, false)
            XCTAssertEqual(legacy.agentClient(id(62))?.queryVerified, false)
            XCTAssertNotNil(legacy.resolve(try XCTUnwrap(legacy.attachment(id(41)))).url)
            XCTAssertNotNil(legacy.resolve(try XCTUnwrap(legacy.attachment(id(42)))).url)
            print("T07 \(directory.lastPathComponent) open \(open)")
            try oracle("check", in: directory)
        }
    }

    func testV1WithLegacySearchOrder() throws { try verify(fixture(1, index: "reversed")) }
    func testV2WithMissingIndex() throws { try verify(fixture(2, index: "empty")) }
    func testV3WithLegacySearchOrder() throws { try verify(fixture(3, index: "reversed")) }
    func testCurrentLibraryIsStable() throws { try verify(fixture(4)) }

    func testFutureVersionRefusalPreservesJournalPermissionsAndDirectories() throws {
        let paths = WorkspacePaths(root: root.appendingPathComponent("future"), caches: root.appendingPathComponent("future-cache"))
        let fm = FileManager.default
        try fm.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: paths.root.path)
        let writer = try Database(path: paths.database.path)
        try writer.exec("PRAGMA journal_mode=DELETE; PRAGMA user_version=999")
        writer.close()
        let original = try Data(contentsOf: paths.database)
        let children = try fm.contentsOfDirectory(atPath: paths.root.path).sorted()
        XCTAssertThrowsError(try Store(paths: paths)) {
            XCTAssertEqual(($0 as? StorageError)?.code, "database_too_new")
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: paths.root.path).sorted(), children)
        XCTAssertFalse(fm.fileExists(atPath: paths.caches.path))
        XCTAssertEqual(try fm.attributesOfItem(atPath: paths.root.path)[.posixPermissions] as? Int, 0o750)
        XCTAssertEqual(try Data(contentsOf: paths.database), original)
        let reader = try Database(path: paths.database.path, readOnly: true)
        defer { reader.close() }
        XCTAssertEqual(try reader.first("PRAGMA journal_mode") { $0.string("journal_mode") }, "delete")
    }

    func testPreflightSeesCommittedWALAndMigrationRechecksAfterPreflight() throws {
        let paths = WorkspacePaths(root: root.appendingPathComponent("live"))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        let writer = try Database(path: paths.database.path)
        defer { writer.close() }
        try writer.exec("PRAGMA wal_autocheckpoint=0; PRAGMA user_version=1; PRAGMA wal_checkpoint(TRUNCATE)")
        try Schema.preflight(paths.database)
        try writer.exec("PRAGMA user_version=999")
        XCTAssertThrowsError(try Schema.migrate(writer)) {
            XCTAssertEqual(($0 as? StorageError)?.code, "database_too_new")
        }
        XCTAssertThrowsError(try Store(paths: paths)) {
            XCTAssertEqual(($0 as? StorageError)?.code, "database_too_new")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.objects.path))
        XCTAssertEqual(try writer.scalarInt("PRAGMA user_version"), 999)
    }

    func testLegacyAndNewTagSeparatorsSurviveLookupReopenAndArchive() throws {
        let legacy = try store.createNote(in: nil, title: "Legacy")
        let raw = "red\u{1F}blue", tagID = UUID()
        try store.db.run("INSERT INTO tags(id, name) VALUES(?, ?)", [tagID, raw])
        try store.db.run("INSERT INTO item_tags(item_id, tag_id) VALUES(?, ?)", [legacy.id, tagID])
        let names = ["red%1fblue", "a%25\u{1F}\u{1F}b", raw, "100%", "red\u{0}blue"].sorted()
        let fresh = try store.createNote(in: nil, title: "Fresh", tags: names)
        func verifyTags(_ library: Store) throws {
            XCTAssertEqual(try library.note(legacy.id).item.tags, [raw])
            XCTAssertEqual(try library.note(fresh.id).item.tags, names)
            XCTAssertEqual(Set(library.items(in: .tag(raw)).map(\.id)), [legacy.id, fresh.id])
            XCTAssertEqual(library.items(in: .tag("red%1fblue")).map(\.id), [fresh.id])
            XCTAssertEqual(library.items(in: .tag("red\u{0}blue")).map(\.id), [fresh.id])
            XCTAssertTrue(library.items(in: .tag("red")).isEmpty)
            XCTAssertTrue(library.items(in: .tag("blue")).isEmpty)
        }
        try verifyTags(store)
        try reopen()
        try verifyTags(store)
        let archive = root.appendingPathComponent("tags.zip")
        try store.exportArchive(to: archive)
        let restored = try Store(root: root.appendingPathComponent("restored"))
        defer { restored.close() }
        try restored.importArchive(from: archive)
        try verifyTags(restored)
    }

    func testInterruptedUpgradeRollsBackAndCanRetry() throws {
        let directory = try fixture(1)
        let path = directory.appendingPathComponent("workspace/ShadowNotes.sqlite")
        let db = try Database(path: path.path)
        try db.exec("""
            CREATE TRIGGER deny_v4 BEFORE INSERT ON meta WHEN new.key = 'needs_search_rowid_rebuild'
            BEGIN SELECT raise(ABORT, 'interrupted upgrade'); END;
            """)
        XCTAssertThrowsError(try Schema.migrate(db))
        XCTAssertEqual(try db.scalarInt("PRAGMA user_version"), 1)
        try db.exec("DROP TRIGGER deny_v4")
        db.close()
        try oracle("check-original", in: directory)
        try verify(directory)
    }

    func testUnflushedBoardSearchIsRecoveredByNextReader() throws {
        let card = BoardNode(x: 0, y: 0, text: "Firstword")
        let board = try store.createBoard(in: nil, title: "Board", document: BoardDocument(nodes: [card]))
        var changed = card
        changed.text = "Secondword"
        try store.applyBoardChange(BoardChange(upsertNodes: [changed]), to: board.id)
        // Do not let the original store close or flush its in-memory dirty list.
        let reader = try Store(paths: store.paths)
        defer { reader.close() }
        XCTAssertEqual(try reader.board(board.id).document.nodes.first?.text, "Secondword")
        XCTAssertEqual(reader.search(SearchQuery(text: "Secondword")).map(\.item.id), [board.id])
        XCTAssertTrue(reader.search(SearchQuery(text: "Firstword")).isEmpty)
    }
}

extension AcceptanceMigrationTests {
    private func repairCurrentIndex(_ index: String) throws {
        let directory = try fixture(4, index: index)
        let library = try Store(root: directory.appendingPathComponent("workspace"))
        XCTAssertNil(library.integrityProblem())
        XCTAssertFalse(try library.searchIndexIsAligned())
        var polls = 0
        var progress: [Double] = []
        try library.rebuildSearchIndex(progress: { progress.append($0) }, isCancelled: {
            polls += 1
            return polls >= 5
        })
        XCTAssertEqual(polls, 5)
        XCTAssertTrue(progress.isEmpty)
        XCTAssertFalse(try library.searchIndexIsAligned())
        XCTAssertEqual(library.indexedItemCount, index == "empty" ? 0 : 6)
        try library.rebuildSearchIndex(progress: { progress.append($0) })
        XCTAssertEqual(progress, [1])
        XCTAssertTrue(try library.searchIndexIsAligned())
        library.close()
        try verify(directory)
    }

    func testCurrentEmptyIndexCancelAndRetry() throws { try repairCurrentIndex("empty") }
    func testCurrentReversedIndexCancelAndRetry() throws { try repairCurrentIndex("reversed") }

    func testSearchAlignmentRejectsNullOrOrphanAndTrash() throws {
        XCTAssertTrue(try store.searchIndexIsAligned())
        _ = try store.createNote(in: nil, title: "One")
        for sql in ["UPDATE search SET item_id=NULL", "UPDATE search SET rowid=99",
                    "UPDATE items SET trashed_at=1"] {
            try store.db.run(sql)
            XCTAssertFalse(try store.searchIndexIsAligned())
            try store.rebuildSearchIndex()
            XCTAssertTrue(try store.searchIndexIsAligned())
        }
    }

    func testSearchCheckReportsUnavailableTable() throws {
        try store.db.run("DROP TABLE search")
        XCTAssertThrowsError(try store.searchIndexIsAligned())
    }
}

extension AcceptanceMigrationTests {
    func testCancelDuringSecondSearchBatchPreservesFirstBatch() throws {
        for n in 0..<220 { _ = try store.createNote(in: nil, title: "Entry \(n)") }
        try store.db.run("DELETE FROM search")
        var progress: [Double] = []
        var polls = 0
        try store.rebuildSearchIndex(progress: { progress.append($0) }, isCancelled: {
            if !progress.isEmpty { polls += 1 }
            return polls >= 5
        })
        XCTAssertEqual(store.indexedItemCount, 200)
        XCTAssertFalse(progress.contains(1))
        try store.rebuildSearchIndex(progress: { progress.append($0) })
        XCTAssertEqual(progress.filter { $0 == 1 }.count, 1)
        XCTAssertTrue(try store.searchIndexIsAligned())
        XCTAssertEqual(store.indexedItemCount, 220)
    }
}
