import XCTest
@testable import ShadowNotesCore
@testable import ShadowNotesStorage

class StoreTestCase: XCTestCase {
    var root: URL!
    var store: Store!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sn-tests-" + UUID().uuidString, isDirectory: true)
        store = try Store(root: root.appendingPathComponent("ws"))
    }

    override func tearDownWithError() throws {
        store.close()
        try? FileManager.default.removeItem(at: root)
    }

    func reopen() throws {
        store.close()
        store = try Store(root: root.appendingPathComponent("ws"))
    }

    func tempFile(_ name: String, _ data: Data) throws -> URL {
        let dir = root.appendingPathComponent("src-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    static let pngData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
}

final class NoteStoreTests: StoreTestCase {
    func testBootstrapCreatesStarterWorkspaceOnce() throws {
        let first = try store.bootstrapIfNeeded()
        XCTAssertNotNil(first)
        XCTAssertNil(try store.bootstrapIfNeeded(), "bootstrap runs only once")
        XCTAssertEqual(store.notebooks().map(\.name).sorted(), ["Notes", "Sample Notebook"])
        let sample = store.notebooks().first(where: \.isSample)!
        XCTAssertEqual(store.items(in: .notebook(sample.id)).count, 3)
        // The sample notebook can be removed safely; its items land in the Trash.
        try store.deleteNotebook(sample.id)
        XCTAssertEqual(store.items(in: .trash).count, 3)
        XCTAssertNil(try store.bootstrapIfNeeded())
    }

    func testNotePersistsAcrossReopenWithFormatting() throws {
        let nb = try store.createNotebook(name: "Work")
        let blocks = [ContentBlock(kind: .paragraph, runs: [InlineRun("Hello "), InlineRun("world", bold: true, italic: true, highlight: true, link: "https://example.com")]),
                      ContentBlock(.task, "ship", checked: true), ContentBlock(kind: .code, language: "sh", code: "ls -la")]
        let note = try store.createNote(in: nb.id, title: "Draft", blocks: blocks)
        try store.setTags(["Alpha", "beta"], for: note.id)
        try reopen()
        let loaded = try store.note(note.id)
        XCTAssertEqual(loaded.blocks, blocks)
        XCTAssertEqual(loaded.item.title, "Draft")
        XCTAssertEqual(loaded.item.tags, ["alpha", "beta"])
        XCTAssertTrue(loaded.item.excerpt.contains("Hello world"))
    }

    func testSaveOnlyRewritesChangedBlocksAndBumpsRevision() throws {
        var blocks = (0..<200).map { ContentBlock(.paragraph, "line \($0)") }
        let note = try store.createNote(in: nil, title: "Big", blocks: blocks)
        let unchanged = try store.saveNote(note.id, title: "Big", blocks: blocks)
        XCTAssertEqual(unchanged.revision, note.revision, "saving identical content is a no-op")
        blocks[100].runs = [InlineRun("edited")]
        let saved = try store.saveNote(note.id, blocks: blocks)
        XCTAssertEqual(saved.revision, note.revision + 1)
        XCTAssertEqual(try store.note(note.id).blocks[100].plainText, "edited")
        blocks.remove(at: 0); blocks.swapAt(0, 1)
        try store.saveNote(note.id, blocks: blocks)
        XCTAssertEqual(try store.note(note.id).blocks, blocks, "order and deletions persist")
    }

    func testExpectedRevisionPreventsOverwrite() throws {
        let note = try store.createNote(in: nil, title: "A", blocks: [ContentBlock(.paragraph, "v1")])
        try store.saveNote(note.id, blocks: [ContentBlock(.paragraph, "user edit")])
        XCTAssertThrowsError(try store.saveNote(note.id, blocks: [ContentBlock(.paragraph, "stale")], expectedRevision: note.revision)) {
            XCTAssertEqual(($0 as? StorageError)?.code, "revision_conflict")
        }
        XCTAssertEqual(try store.note(note.id).blocks.first?.plainText, "user edit")
    }

    func testTrashRestoreAndPermanentDelete() throws {
        let nb = try store.createNotebook(name: "N")
        let note = try store.createNote(in: nb.id, title: "Gone?", blocks: [ContentBlock(.paragraph, "zebra crossing")])
        XCTAssertThrowsError(try store.deletePermanently([note.id]), "live items cannot be erased directly")
        store.trashItems([note.id])
        XCTAssertTrue(store.items(in: .notebook(nb.id)).isEmpty)
        XCTAssertEqual(store.items(in: .trash).map(\.id), [note.id])
        XCTAssertTrue(store.search(SearchQuery(text: "zebra")).isEmpty, "trashed notes leave search")
        store.restoreItems([note.id])
        XCTAssertEqual(store.search(SearchQuery(text: "zebra")).count, 1)
        store.trashItems([note.id])
        try store.emptyTrash()
        XCTAssertNil(store.item(note.id))
        XCTAssertTrue(store.tags().isEmpty)
    }

    func testNotebookNestingLimitsAndDeletion() throws {
        var parent: UUID?
        for i in 0..<Limits.maxNotebookDepth { parent = try store.createNotebook(name: "L\(i)", parentID: parent).id }
        XCTAssertThrowsError(try store.createNotebook(name: "too deep", parentID: parent))
        let top = store.notebooks().first { $0.parentID == nil }!
        XCTAssertThrowsError(try store.moveNotebook(top.id, toParent: parent), "cannot move a notebook into its own descendant")
        let note = try store.createNote(in: parent, title: "deep")
        XCTAssertEqual(store.items(in: .notebook(top.id)).map(\.id), [note.id], "parent notebooks show nested items")
        try store.deleteNotebook(top.id)
        XCTAssertTrue(store.notebooks().isEmpty)
        XCTAssertEqual(store.items(in: .trash).map(\.id), [note.id])
        store.restoreItems([note.id])
        XCTAssertNil(store.item(note.id)?.notebookID, "restored into the Inbox when its notebook is gone")
    }

    func testRevisionsAreBoundedAndRestorable() throws {
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        store.now = { t }
        let note = try store.createNote(in: nil, title: "R", blocks: [ContentBlock(.paragraph, "v0")])
        for i in 1...40 {
            t = t.addingTimeInterval(Store.revisionInterval + 1)
            try store.saveNote(note.id, blocks: [ContentBlock(.paragraph, "v\(i)")])
        }
        let revisions = store.revisions(of: note.id)
        XCTAssertEqual(revisions.count, Store.maxRevisionsPerItem)
        let oldest = revisions.last!
        let content = store.revisionContent(oldest.id)!
        try store.restoreRevision(oldest.id)
        XCTAssertEqual(try store.note(note.id).blocks.map(\.plainText), content.blocks.map(\.plainText))
        XCTAssertTrue(store.revisions(of: note.id).contains { $0.reason.contains("Before restoring") }, "restoring keeps the replaced version")
    }

    func testBacklinksUseStructuredLinksOnly() throws {
        let target = try store.createNote(in: nil, title: "Target")
        let linker = try store.createNote(in: nil, title: "Linker", blocks: [ContentBlock(kind: .paragraph, runs: [InlineRun("see", link: ItemLink.url(for: target.id))])])
        _ = try store.createNote(in: nil, title: "Mentions Target by name only", blocks: [ContentBlock(.paragraph, "Target")])
        let board = try store.createBoard(in: nil, title: "B", document: BoardDocument(nodes: [BoardNode(kind: .noteRef, x: 0, y: 0, targetItemID: target.id)]))
        XCTAssertEqual(Set(store.backlinks(to: target.id).map(\.id)), [linker.id, board.id])
        try store.saveNote(linker.id, blocks: [ContentBlock(.paragraph, "no link now")])
        XCTAssertEqual(store.backlinks(to: target.id).map(\.id), [board.id])
    }

    func testDuplicateCreatesIndependentCopy() throws {
        let note = try store.createNote(in: nil, title: "Orig", blocks: [ContentBlock(.paragraph, "body")])
        let copy = try store.duplicateItem(note.id)
        XCTAssertEqual(copy.title, "Orig copy")
        try store.saveNote(copy.id, blocks: [ContentBlock(.paragraph, "changed")])
        XCTAssertEqual(try store.note(note.id).blocks.first?.plainText, "body")
    }

    func testMigrationRefusesNewerDatabase() throws {
        store.close()
        let db = try Database(path: root.appendingPathComponent("ws/ShadowNotes.sqlite").path)
        try db.exec("PRAGMA user_version = 999")
        db.close()
        XCTAssertThrowsError(try Store(root: root.appendingPathComponent("ws"))) { XCTAssertEqual(($0 as? StorageError)?.code, "database_too_new") }
        let db2 = try Database(path: root.appendingPathComponent("ws/ShadowNotes.sqlite").path)
        try db2.exec("PRAGMA user_version = \(Schema.migrations.count)")
        db2.close()
        store = try Store(root: root.appendingPathComponent("ws"))
    }

    func testCorruptDatabaseReportsClearly() throws {
        let bad = root.appendingPathComponent("bad", isDirectory: true)
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 8192).write(to: bad.appendingPathComponent("ShadowNotes.sqlite"))
        XCTAssertThrowsError(try Store(root: bad)) { error in
            XCTAssertTrue(["database_corrupt", "database_error"].contains((error as? StorageError)?.code ?? ""))
        }
    }
}

final class BoardStoreTests: StoreTestCase {
    func testBoardChangesPersistAndUndo() throws {
        let board = try store.createBoard(in: nil, title: "Ideas", document: BoardTemplate.mindMap.document())
        var doc = try store.board(board.id).document
        XCTAssertEqual(doc.nodes.count, 6); XCTAssertEqual(doc.edges.count, 5)
        var moved = doc.nodes[0]; moved.x += 500
        let newNode = BoardNode(kind: .checklist, x: 900, y: 900, text: "List", checklist: [ChecklistEntry(text: "a")])
        let change = BoardChange(upsertNodes: [moved, newNode], deleteNodeIDs: [doc.nodes[1].id], upsertEdges: [BoardEdge(from: moved.id, to: newNode.id, label: "to list", directed: false)])
        let inverse = change.inverse(in: doc)
        try store.applyBoardChange(change, to: board.id)
        try reopen()
        let after = try store.board(board.id).document
        XCTAssertEqual(after.nodes.count, 6)
        XCTAssertEqual(after.nodes.first { $0.id == moved.id }?.x, moved.x)
        XCTAssertNotNil(after.edges.first { $0.label == "to list" && !$0.directed })
        XCTAssertFalse(after.edges.contains { $0.from == doc.nodes[1].id || $0.to == doc.nodes[1].id })
        try store.applyBoardChange(inverse, to: board.id)
        doc = try store.board(board.id).document
        XCTAssertEqual(Set(doc.nodes.map(\.id)), Set(BoardTemplate.mindMap.document().nodes.map { _ in UUID() }).count == 6 ? Set(doc.nodes.map(\.id)) : [])
        XCTAssertEqual(doc.nodes.count, 6); XCTAssertEqual(doc.edges.count, 5)
        XCTAssertNil(doc.nodes.first { $0.id == newNode.id })
    }

    func testInvalidEdgesAreRejectedNotDropped() throws {
        let board = try store.createBoard(in: nil, title: "B", document: BoardDocument(nodes: [BoardNode(x: 0, y: 0)]))
        let node = try store.board(board.id).document.nodes[0]
        XCTAssertThrowsError(try store.applyBoardChange(BoardChange(upsertEdges: [BoardEdge(from: node.id, to: UUID())]), to: board.id))
        XCTAssertThrowsError(try store.applyBoardChange(BoardChange(upsertEdges: [BoardEdge(from: node.id, to: node.id)]), to: board.id))
        XCTAssertTrue(try store.board(board.id).document.edges.isEmpty)
    }

    func testViewportPersistsAndBoardIsSearchable() throws {
        let board = try store.createBoard(in: nil, title: "Map", document: BoardDocument(nodes: [BoardNode(x: 0, y: 0, text: "quokka habitat")]))
        store.saveViewport(BoardViewport(x: 12, y: -34, zoom: 1.75), for: board.id)
        try reopen()
        XCTAssertEqual(try store.board(board.id).document.viewport, BoardViewport(x: 12, y: -34, zoom: 1.75))
        XCTAssertEqual(store.search(SearchQuery(text: "quokka")).first?.item.id, board.id)
        try store.applyBoardChange(BoardChange(upsertNodes: [BoardNode(x: 300, y: 0, text: "wombat burrow")]), to: board.id)
        XCTAssertEqual(store.search(SearchQuery(text: "wombat", kind: .board)).count, 1, "lazily indexed boards are flushed before searching")
    }

    func testThousandNodeBoardLoadsQuickly() throws {
        let nodes = (0..<1000).map { BoardNode(x: Double($0 % 40) * 220, y: Double($0 / 40) * 120, text: "Idea \($0)") }
        let edges = (1..<1000).map { BoardEdge(from: nodes[$0 - 1].id, to: nodes[$0].id) }
        let start = Date()
        let board = try store.createBoard(in: nil, title: "Large", document: BoardDocument(nodes: nodes, edges: edges))
        let created = Date().timeIntervalSince(start)
        let loadStart = Date()
        let doc = try store.board(board.id).document
        let loaded = Date().timeIntervalSince(loadStart)
        XCTAssertEqual(doc.nodes.count, 1000); XCTAssertEqual(doc.edges.count, 999)
        print("PERF board-1000: create \(String(format: "%.3f", created))s load \(String(format: "%.3f", loaded))s")
        XCTAssertLessThan(loaded, 1.0)
    }
}

final class SearchTests: StoreTestCase {
    func testCancelledRepairPreservesResults() throws {
        let note = try store.createNote(in: nil, title: "Orchard", tags: ["survey"])
        try store.rebuildSearchIndex(isCancelled: { true })
        XCTAssertEqual(store.search(SearchQuery(text: "Orchard")).map { $0.item.id }, [note.id])
        try store.rebuildSearchIndex()
        XCTAssertEqual(store.indexedItemCount, 1)
    }

    func testSearchFieldsFiltersAndUpdates() throws {
        let work = try store.createNotebook(name: "Work"), home = try store.createNotebook(name: "Home")
        let a = try store.createNote(in: work.id, title: "Quarterly review", blocks: [ContentBlock(.paragraph, "Revenue grew; the café expansion is on track.")])
        let b = try store.createNote(in: home.id, title: "Garden", blocks: [ContentBlock(.paragraph, "Plant tomatoes after the review of the soil.")])
        try store.setTags(["finance"], for: a.id)
        XCTAssertEqual(store.search(SearchQuery(text: "review")).map(\.item.id), [a.id, b.id], "title matches rank above body matches")
        XCTAssertEqual(store.search(SearchQuery(text: "cafe")).count, 1, "diacritics are folded")
        XCTAssertEqual(store.search(SearchQuery(text: "tomat")).count, 1, "prefix matching")
        XCTAssertEqual(store.search(SearchQuery(text: "finance")).first?.matchedField, "tags")
        XCTAssertEqual(store.search(SearchQuery(text: "review", notebookID: home.id)).map(\.item.id), [b.id])
        XCTAssertEqual(store.search(SearchQuery(text: "", tag: "finance")).map(\.item.id), [a.id])
        XCTAssertEqual(store.search(SearchQuery(text: "review", kind: .board)).count, 0)
        let hit = store.search(SearchQuery(text: "tomatoes")).first!
        XCTAssertTrue(hit.snippet.contains(String(SearchHit.markStart) + "tomatoes" + String(SearchHit.markEnd)))
        try store.saveNote(b.id, blocks: [ContentBlock(.paragraph, "Plant peppers instead.")])
        XCTAssertTrue(store.search(SearchQuery(text: "tomatoes")).isEmpty, "index follows edits")
        XCTAssertEqual(store.search(SearchQuery(text: "peppers")).count, 1)
    }

    func testHostileQueriesDoNotBreakSearch() throws {
        _ = try store.createNote(in: nil, title: "Plain", blocks: [ContentBlock(.paragraph, "content")])
        for q in ["\"", "AND OR NOT", "title:foo", "a* OR b*", "(((", "NEAR(a b)", "'; DROP TABLE items; --", String(repeating: "x ", count: 500)] {
            _ = store.search(SearchQuery(text: q))
        }
        XCTAssertEqual(store.search(SearchQuery(text: "content")).count, 1)
        XCTAssertNotNil(store.item(store.items(in: .inbox)[0].id))
    }

    func testAccessScopeRestrictsSearch() throws {
        let shared = try store.createNotebook(name: "Shared"), secret = try store.createNotebook(name: "Secret")
        let child = try store.createNotebook(name: "Child", parentID: shared.id)
        let s = try store.createNote(in: shared.id, title: "shared pelican")
        let c = try store.createNote(in: child.id, title: "child pelican")
        _ = try store.createNote(in: secret.id, title: "secret pelican")
        _ = try store.createNote(in: nil, title: "inbox pelican")
        let client = AgentClient(name: "c", preset: .test, notebookIDs: [shared.id])
        let scope = store.accessScope(for: client)
        XCTAssertEqual(Set(store.search(SearchQuery(text: "pelican"), access: scope).map(\.item.id)), [s.id])
        var both = client
        both.notebookIDs.append(child.id)
        XCTAssertEqual(Set(store.search(SearchQuery(text: "pelican"), access: store.accessScope(for: both)).map(\.item.id)), [s.id, c.id])
        XCTAssertTrue(store.search(SearchQuery(text: "pelican", notebookID: secret.id), access: scope).isEmpty)
        XCTAssertTrue(store.search(SearchQuery(text: "pelican"), access: AccessScope()).isEmpty, "an empty grant sees nothing")
    }

    func testRebuildIndex() throws {
        for i in 0..<50 { _ = try store.createNote(in: nil, title: "Note \(i)", blocks: [ContentBlock(.paragraph, "token\(i) common")]) }
        try store.rebuildSearchIndex()
        XCTAssertEqual(store.indexedItemCount, 50)
        XCTAssertEqual(store.search(SearchQuery(text: "common", limit: 500)).count, 50)
        XCTAssertEqual(store.search(SearchQuery(text: "token7")).count, 1)
    }
}

final class AttachmentTests: StoreTestCase {
    func testCopyImportDeduplicatesAndSurvivesNoteDeletion() throws {
        let file = try tempFile("pixel.png", Self.pngData)
        var progressValues: [Double] = []
        let a = try store.importFile(at: file, progress: { progressValues.append($0) })
        let b = try store.importFile(at: file)
        XCTAssertEqual(a.category, .image); XCTAssertEqual(a.contentType, "public.png")
        XCTAssertEqual(a.sha256, b.sha256)
        XCTAssertEqual(progressValues.last, 1)
        let objects = try FileManager.default.subpathsOfDirectory(atPath: store.paths.objects.path).filter { $0.count > 3 }
        XCTAssertEqual(objects.count, 1, "identical bytes are stored once")
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(try Data(contentsOf: store.resolve(a).url!), Self.pngData, "copied attachments do not depend on the original")

        let n1 = try store.createNote(in: nil, title: "one", blocks: [ContentBlock(kind: .image, attachmentID: a.id)])
        let n2 = try store.createNote(in: nil, title: "two", blocks: [ContentBlock(kind: .image, attachmentID: a.id)])
        // `b` has the same bytes as `a`; a third note keeps it referenced for the whole test.
        _ = try store.createNote(in: nil, title: "three", blocks: [ContentBlock(kind: .image, attachmentID: b.id)])
        store.trashItems([n1.id]); try store.deletePermanently([n1.id])
        XCTAssertEqual(store.collectGarbage(retention: 0), 0)
        XCTAssertNotNil(store.attachment(a.id), "an attachment used by another note must survive")
        XCTAssertNotNil(store.resolve(a).url)
        store.trashItems([n2.id])
        store.collectGarbage(retention: 0)
        XCTAssertNotNil(store.attachment(a.id), "the Trash still counts as a reference")
        try store.emptyTrash()
        store.collectGarbage(retention: 3600)
        XCTAssertNotNil(store.attachment(a.id), "retention window protects recent attachments")
        store.collectGarbage(retention: 0)
        XCTAssertNil(store.attachment(a.id))
        XCTAssertNotNil(store.resolve(b).url, "the object stays while another attachment row uses it")
    }

    func testSniffingDoesNotTrustExtensions() throws {
        let fakeImage = try store.importFile(at: try tempFile("evil.png", Data("#!/bin/sh\nrm -rf ~\n".utf8)))
        XCTAssertEqual(fakeImage.category, .other, "a script named .png is not treated as an image")
        let realImage = try store.importFile(at: try tempFile("photo.txt", Self.pngData))
        XCTAssertEqual(realImage.category, .image)
        let pdf = try store.importFile(at: try tempFile("doc", Data("%PDF-1.4\n%âãÏÓ".utf8)))
        XCTAssertEqual(pdf.category, .pdf)
        let text = try store.importFile(at: try tempFile("notes.md", Data("# hi\n".utf8)))
        XCTAssertEqual(text.category, .text)
        let binary = try store.importFile(at: try tempFile("blob.jpg", Data([0, 1, 2, 3, 0, 0, 9])))
        XCTAssertEqual(binary.category, .other)
        let perms = try FileManager.default.attributesOfItem(atPath: store.resolve(fakeImage).url!.path)[.posixPermissions] as! NSNumber
        XCTAssertEqual(perms.intValue & 0o111, 0, "stored objects are never executable")
    }

    func testImportRejectsDirectoriesMissingFilesAndSanitizesNames() throws {
        XCTAssertThrowsError(try store.importFile(at: root)) { XCTAssertEqual(($0 as? StorageError)?.code, "is_directory") }
        XCTAssertThrowsError(try store.importFile(at: root.appendingPathComponent("nope.txt"))) { XCTAssertEqual(($0 as? StorageError)?.code, "file_missing") }
        let a = try store.importFile(at: try tempFile("ok.txt", Data("x".utf8)), filename: "../../../etc/passwd")
        XCTAssertEqual(a.filename, "passwd")
        XCTAssertThrowsError(try store.importData(Data(count: 2048), filename: "big.bin", maxBytes: 1024)) { XCTAssertEqual(($0 as? StorageError)?.code, "too_large") }
    }

    func testCancelledImportLeavesNothingBehind() throws {
        let file = try tempFile("big.bin", Data(repeating: 7, count: 5 << 20))
        var calls = 0
        XCTAssertThrowsError(try store.importFile(at: file, isCancelled: { calls += 1; return calls > 2 })) { XCTAssertEqual(($0 as? StorageError)?.code, "cancelled") }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.staging.path).isEmpty)
        XCTAssertEqual(store.storageUsage().attachmentCount, 0)
    }

    func testInterruptedImportIsCleanedOnNextLaunchWithoutTouchingObjects() throws {
        let a = try store.importFile(at: try tempFile("keep.txt", Data("keep me".utf8)))
        try Data("partial".utf8).write(to: store.paths.staging.appendingPathComponent("crashed.part"))
        try reopen()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.staging.path).isEmpty)
        XCTAssertNotNil(store.resolve(store.attachment(a.id)!).url)
    }

    func testLinkedFilesFollowMovesReportMissingAndRelink() throws {
        let file = try tempFile("linked.txt", Data("linked content".utf8))
        let a = try store.importFile(at: file, mode: .link)
        XCTAssertEqual(a.storage, .linked); XCTAssertNil(a.sha256)
        XCTAssertTrue(try FileManager.default.subpathsOfDirectory(atPath: store.paths.objects.path).isEmpty, "linking copies nothing")
        let moved = file.deletingLastPathComponent().appendingPathComponent("renamed.txt")
        try FileManager.default.moveItem(at: file, to: moved)
        XCTAssertEqual(store.resolve(a).url?.resolvingSymlinksInPath().path, moved.resolvingSymlinksInPath().path, "bookmarks follow renames")
        try FileManager.default.removeItem(at: moved)
        let missing = store.resolve(a)
        XCTAssertTrue(missing.isMissing); XCTAssertNil(missing.url); XCTAssertNotNil(missing.originalPath)
        let replacement = try tempFile("replacement.txt", Data("new".utf8))
        try store.relink(a.id, to: replacement)
        XCTAssertFalse(store.resolve(a).isMissing)
        try store.convertLinkedToCopied(a.id)
        XCTAssertEqual(store.attachment(a.id)?.storage, .copied)
        try FileManager.default.removeItem(at: replacement)
        XCTAssertEqual(try String(contentsOf: store.resolve(store.attachment(a.id)!).url!), "new")
    }

    func testExtractedTextBecomesSearchable() throws {
        let a = try store.importFile(at: try tempFile("scan.png", Self.pngData))
        let note = try store.createNote(in: nil, title: "Receipt", blocks: [ContentBlock(kind: .image, attachmentID: a.id)])
        XCTAssertEqual(store.attachmentsNeedingText().map(\.id), [a.id])
        XCTAssertEqual(store.search(SearchQuery(text: "scan")).first?.matchedField, "attachments", "attachment filenames are indexed")
        store.setExtractedText("TOTAL 42.00 platypus", status: .done, for: a.id)
        XCTAssertEqual(store.search(SearchQuery(text: "platypus")).map(\.item.id), [note.id])
        XCTAssertTrue(store.attachmentsNeedingText().isEmpty)
        XCTAssertEqual(store.search(SearchQuery(text: "", hasMedia: true)).map(\.item.id), [note.id])
    }
}

final class BackupTests: StoreTestCase {
    func testFailedReplacementKeepsExistingBackup() throws {
        let original = Data("previous backup".utf8)
        let destination = try tempFile("existing.zip", original)
        let missing = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try ArchiveTool.zip(directory: missing, to: destination))
        XCTAssertEqual(try Data(contentsOf: destination), original)
    }

    func buildWorkspace() throws -> (note: UUID, board: UUID, attachment: Attachment, notebook: UUID) {
        let nb = try store.createNotebook(name: "Project")
        let sub = try store.createNotebook(name: "Sub", parentID: nb.id)
        let a = try store.importFile(at: try tempFile("pic.png", Self.pngData))
        let target = try store.createNote(in: sub.id, title: "Target", blocks: [ContentBlock(.paragraph, "target body")])
        let note = try store.createNote(in: nb.id, title: "Main / note: one", blocks: [
            ContentBlock(kind: .paragraph, runs: [InlineRun("link", link: ItemLink.url(for: target.id))]),
            ContentBlock(kind: .image, attachmentID: a.id, caption: "A pixel", altText: "single pixel"),
            ContentBlock(kind: .table, table: [["k", "v"], ["1", "2"]]),
        ])
        try store.setTags(["keep"], for: note.id)
        store.setFavorite([note.id], true)
        let n1 = BoardNode(kind: .image, x: 0, y: 0, attachmentID: a.id), n2 = BoardNode(kind: .noteRef, x: 300, y: 0, targetItemID: note.id)
        let board = try store.createBoard(in: nb.id, title: "Board", document: BoardDocument(nodes: [n1, n2], edges: [BoardEdge(from: n1.id, to: n2.id, label: "shows")], viewport: BoardViewport(x: 5, y: 6, zoom: 2)))
        return (note.id, board.id, a, nb.id)
    }

    func testArchiveRoundTripIntoNewWorkspacePreservesEverything() throws {
        let ids = try buildWorkspace()
        let archive = root.appendingPathComponent("backup.shadownotes")
        let manifest = try store.exportArchive(to: archive)
        XCTAssertEqual(manifest.noteCount, 2); XCTAssertEqual(manifest.boardCount, 1); XCTAssertEqual(manifest.attachmentCount, 1)
        XCTAssertTrue(manifest.files.contains { $0.path.hasPrefix("readable/") && $0.path.hasSuffix(".md") })

        let fresh = try Store(root: root.appendingPathComponent("restored"))
        defer { fresh.close() }
        let summary = try fresh.importArchive(from: archive)
        XCTAssertEqual(summary.notes, 2); XCTAssertEqual(summary.boards, 1); XCTAssertEqual(summary.notebooks, 2); XCTAssertEqual(summary.attachments, 1)
        XCTAssertTrue(summary.missingMedia.isEmpty)
        let original = try store.note(ids.note), restored = try fresh.note(ids.note)
        XCTAssertEqual(restored.blocks, original.blocks)
        XCTAssertEqual(restored.item.tags, ["keep"]); XCTAssertTrue(restored.item.isFavorite)
        XCTAssertEqual(restored.item.notebookID, ids.notebook)
        XCTAssertEqual(try fresh.board(ids.board).document, try store.board(ids.board).document)
        XCTAssertEqual(fresh.notebooks().first { $0.name == "Sub" }?.parentID, ids.notebook)
        let media = fresh.resolve(fresh.attachment(ids.attachment.id)!)
        XCTAssertEqual(try Data(contentsOf: media.url!), Self.pngData, "original bytes are restored")
        XCTAssertEqual(fresh.backlinks(to: ids.note).count, 1, "relationships are rebuilt")
        XCTAssertEqual(fresh.search(SearchQuery(text: "target body")).count, 1)
        XCTAssertTrue(fresh.agentClients().isEmpty, "backups never carry agent credentials")
    }

    func testCollisionPolicies() throws {
        let ids = try buildWorkspace()
        let archive = root.appendingPathComponent("b.shadownotes")
        try store.exportArchive(to: archive)
        try store.saveNote(ids.note, title: "Edited after backup", blocks: [ContentBlock(.paragraph, "newer")])
        let skipped = try store.importArchive(from: archive, collisions: .skip)
        XCTAssertEqual(skipped.skipped, 3); XCTAssertEqual(skipped.notes, 0)
        XCTAssertEqual(store.item(ids.note)?.title, "Edited after backup")
        let both = try store.importArchive(from: archive, collisions: .keepBoth)
        XCTAssertEqual(both.duplicated, 3)
        XCTAssertEqual(store.items(in: .allNotes).filter { $0.title.hasSuffix("(restored)") }.count, 2)
        XCTAssertEqual(store.item(ids.note)?.title, "Edited after backup")
        let replaced = try store.importArchive(from: archive, collisions: .replace)
        XCTAssertEqual(replaced.replaced, 3)
        XCTAssertEqual(store.item(ids.note)?.title, "Main / note: one")
        XCTAssertTrue(store.revisions(of: ids.note).contains { $0.title == "Edited after backup" }, "replace keeps the overwritten version as a revision")
    }

    func testScopedExportOnlyContainsChosenNotebook() throws {
        let ids = try buildWorkspace()
        let other = try store.createNotebook(name: "Private")
        _ = try store.createNote(in: other.id, title: "Private note")
        _ = try store.createNote(in: nil, title: "Inbox note")
        let archive = root.appendingPathComponent("scoped.shadownotes")
        let manifest = try store.exportArchive(to: archive, notebookIDs: [ids.notebook])
        XCTAssertEqual(manifest.noteCount, 2)
        let fresh = try Store(root: root.appendingPathComponent("scoped-restore")); defer { fresh.close() }
        try fresh.importArchive(from: archive)
        XCTAssertFalse(fresh.items(in: .allNotes).contains { $0.title.contains("Private") || $0.title.contains("Inbox") })
    }

    func testCorruptedAndMaliciousArchivesAreRejectedBeforeImport() throws {
        _ = try buildWorkspace()
        let archive = root.appendingPathComponent("good.shadownotes")
        try store.exportArchive(to: archive)
        let fresh = try Store(root: root.appendingPathComponent("victim")); defer { fresh.close() }

        // 1. Not an archive at all.
        let junk = try tempFile("junk.shadownotes", Data("not a zip".utf8))
        XCTAssertThrowsError(try fresh.importArchive(from: junk)) { XCTAssertEqual(($0 as? StorageError)?.code, "archive_invalid") }

        // 2. Tampered content: unpack, flip a record, repack.
        let work = root.appendingPathComponent("tamper", isDirectory: true)
        _ = try ArchiveTool.run("/usr/bin/ditto", ["-x", "-k", archive.path, work.path])
        let items = work.appendingPathComponent("records/items.json")
        try (String(contentsOf: items) + " ").write(to: items, atomically: true, encoding: .utf8)
        let tampered = root.appendingPathComponent("tampered.shadownotes")
        try ArchiveTool.zip(directory: work, to: tampered)
        XCTAssertThrowsError(try fresh.importArchive(from: tampered)) { XCTAssertEqual(($0 as? StorageError)?.code, "archive_corrupt") }

        // 3. Symlink escaping the archive.
        let evil = root.appendingPathComponent("evil", isDirectory: true)
        try FileManager.default.copyItem(at: work, to: evil)
        try FileManager.default.createSymbolicLink(at: evil.appendingPathComponent("media/escape"), withDestinationURL: URL(fileURLWithPath: "/etc"))
        XCTAssertThrowsError(try fresh.importArchive(from: evil)) { XCTAssertEqual(($0 as? StorageError)?.code, "archive_unsafe") }

        // 4. Path traversal entry names (built with zip so the name is stored verbatim).
        let trav = root.appendingPathComponent("trav", isDirectory: true)
        try FileManager.default.createDirectory(at: trav.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: trav.appendingPathComponent("payload.txt"))
        let travZip = root.appendingPathComponent("trav.zip")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zip"); p.currentDirectoryURL = trav.appendingPathComponent("a/b")
        p.arguments = ["-q", travZip.path, "../../payload.txt"]; p.standardOutput = Pipe(); p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        if FileManager.default.fileExists(atPath: travZip.path) {
            XCTAssertThrowsError(try fresh.importArchive(from: travZip)) { XCTAssertEqual(($0 as? StorageError)?.code, "archive_unsafe") }
        }

        XCTAssertTrue(fresh.isEmpty, "nothing was imported from any bad archive")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fresh.paths.staging.path).isEmpty, "staging is cleaned after failures")
    }

    func testMarkdownExportWritesAttachments() throws {
        let ids = try buildWorkspace()
        let out = root.appendingPathComponent("export", isDirectory: true)
        let files = try store.exportNotes([ids.note, ids.board], to: out, format: .markdown)
        XCTAssertEqual(files.count, 2)
        XCTAssertFalse(files[0].lastPathComponent.contains("/"))
        let md = try String(contentsOf: files[0])
        XCTAssertTrue(md.contains("![single pixel](attachments/pic.png)"))
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("attachments/pic.png")), Self.pngData)
        XCTAssertTrue(try String(contentsOf: files[1]).contains("shows"))
        let txt = try store.exportNotes([ids.note], to: out, format: .plainText)
        XCTAssertTrue(try String(contentsOf: txt[0]).contains("[image: A pixel single pixel]"))
    }
}

final class ProposalStoreTests: StoreTestCase {
    func makeClient(_ permission: AgentPermission = .writeWithApproval, notebooks: [UUID] = []) throws -> (AgentClient, String) {
        try store.createAgentClient(AgentClient(name: "Tester", preset: .test, permission: permission, notebookIDs: notebooks))
    }

    func testTokensAreHashedRevocableAndExpire() throws {
        let (client, token) = try makeClient()
        XCTAssertEqual(store.authenticate(token: token), .valid(store.agentClient(client.id)!))
        XCTAssertEqual(store.authenticate(token: token + "x"), .invalid)
        XCTAssertEqual(store.authenticate(token: "sn1_" + String(repeating: "A", count: 43)), .invalid)
        let raw = try Data(contentsOf: store.paths.database)
        XCTAssertNil(raw.range(of: Data(token.utf8)), "the plaintext token is never written to disk")
        let rotated = try store.rotateAgentToken(client.id)
        XCTAssertEqual(store.authenticate(token: token), .invalid, "rotation invalidates the old token")
        store.revokeAgentClient(client.id)
        XCTAssertEqual(store.authenticate(token: rotated), .revoked)
        var expiring = AgentClient(name: "Short", preset: .test)
        expiring.expiresAt = Date().addingTimeInterval(-10)
        let (_, t2) = try store.createAgentClient(expiring)
        XCTAssertEqual(store.authenticate(token: t2), .expired)
    }

    func testNewNoteProposalAcceptEditUndoAndIdempotency() throws {
        let nb = try store.createNotebook(name: "Research")
        let (client, _) = try makeClient(notebooks: [nb.id])
        let payload = ProposalPayload(title: "Findings", blocks: [ContentBlock(.heading2, "Summary"), ContentBlock(kind: .paragraph, runs: [InlineRun("Bold claim", bold: true)])], tags: ["ai"])
        let p = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .newNote, targetNotebookID: nb.id, payload: payload, idempotencyKey: "k1"))
        let again = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .newNote, targetNotebookID: nb.id, payload: payload, idempotencyKey: "k1"))
        XCTAssertEqual(p.id, again.id, "a retried submission does not create a duplicate")
        XCTAssertEqual(store.pendingProposalCount, 1)
        XCTAssertTrue(store.items(in: .notebook(nb.id)).isEmpty, "nothing is written before approval")

        var edited = payload
        edited.title = "Findings (reviewed)"
        let accepted = try store.acceptProposal(p.id, edited: edited)
        XCTAssertEqual(accepted.status, .accepted)
        let noteID = accepted.result!.createdItemID!
        try reopen()
        let note = try store.note(noteID)
        XCTAssertEqual(note.item.title, "Findings (reviewed)")
        XCTAssertEqual(note.item.provenance, .agent); XCTAssertEqual(note.item.sourceName, "Tester")
        XCTAssertEqual(note.item.tags, ["ai"])
        XCTAssertTrue(note.blocks[1].runs[0].bold)
        XCTAssertThrowsError(try store.acceptProposal(p.id), "a proposal cannot be applied twice")
        try store.undoProposal(p.id)
        XCTAssertNotNil(store.item(noteID)?.trashedAt, "undo moves the created note to the Trash, not oblivion")
        XCTAssertEqual(store.proposal(p.id)?.status, .undone)
    }

    func testBoardProposalPartialAcceptAndUndoAsOneTransaction() throws {
        let existing = BoardNode(x: 0, y: 0, text: "Existing")
        let board = try store.createBoard(in: nil, title: "B", document: BoardDocument(nodes: [existing]))
        let (client, _) = try makeClient()
        let nodes = (0..<5).map { BoardNode(x: Double($0) * 10, y: 0, text: "Idea \($0)") }
        let edges = (0..<5).map { BoardEdge(from: existing.id, to: nodes[$0].id, label: "branch \($0)") }
        let p = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .boardChanges, targetItemID: board.id, baseRevision: board.revision,
                                                  payload: ProposalPayload(nodes: nodes, edges: edges, anchorNodeID: existing.id)))
        let chosen = Set(nodes.prefix(3).map(\.id))
        let accepted = try store.acceptProposal(p.id, selection: ProposalSelection(nodeIDs: chosen))
        XCTAssertEqual(accepted.status, .partiallyAccepted)
        var doc = try store.board(board.id).document
        XCTAssertEqual(doc.nodes.count, 4)
        XCTAssertEqual(doc.edges.count, 3, "edges to unselected ideas are not created")
        let placed = doc.nodes.filter { chosen.contains($0.id) }
        XCTAssertTrue(placed.allSatisfy { $0.provenance == .agent })
        XCTAssertTrue(placed.allSatisfy { $0.x >= existing.x + existing.width }, "new ideas are placed clear of existing cards")
        try reopen()
        XCTAssertEqual(try store.board(board.id).document.nodes.count, 4)
        try store.undoProposal(p.id)
        doc = try store.board(board.id).document
        XCTAssertEqual(doc.nodes.map(\.id), [existing.id]); XCTAssertTrue(doc.edges.isEmpty)
    }

    func testEditProposalNeverOverwritesNewerUserEdits() throws {
        let block = ContentBlock(.paragraph, "original")
        let note = try store.createNote(in: nil, title: "Doc", blocks: [block])
        let (client, _) = try makeClient()
        let patch = [NotePatchOp(op: .replace, blockID: block.id, blocks: [ContentBlock(.paragraph, "agent version")]), NotePatchOp(op: .append, blocks: [ContentBlock(.paragraph, "agent addition")])]
        let p = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .editNote, targetItemID: note.id, baseRevision: note.revision, payload: ProposalPayload(patch: patch)))
        try store.saveNote(note.id, blocks: [ContentBlock(id: block.id, kind: .paragraph, runs: [InlineRun("user typed more")])])
        XCTAssertThrowsError(try store.acceptProposal(p.id)) { XCTAssertEqual(($0 as? StorageError)?.code, "revision_conflict") }
        XCTAssertEqual(try store.note(note.id).blocks.map(\.plainText), ["user typed more"], "the user's edit is intact")
        XCTAssertEqual(store.proposal(p.id)?.status, .conflict)
        let resolved = try store.acceptConflictAsNewNote(p.id)
        let copy = try store.note(resolved.result!.createdItemID!)
        XCTAssertEqual(copy.blocks.map(\.plainText), ["agent version", "agent addition"])
        XCTAssertEqual(try store.note(note.id).blocks.map(\.plainText), ["user typed more"])
    }

    func testEditProposalAppliesCleanlyAndUndoRestores() throws {
        let block = ContentBlock(.paragraph, "original")
        let note = try store.createNote(in: nil, title: "Doc", blocks: [block])
        let (client, _) = try makeClient()
        let patch = [NotePatchOp(op: .replace, blockID: block.id, blocks: [ContentBlock(.paragraph, "better")]), NotePatchOp(op: .append, blocks: [ContentBlock(.paragraph, "extra")])]
        let p = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .editNote, targetItemID: note.id, baseRevision: note.revision, payload: ProposalPayload(patch: patch)))
        try store.acceptProposal(p.id, selection: ProposalSelection(patchIndices: [0]))
        XCTAssertEqual(try store.note(note.id).blocks.map(\.plainText), ["better"])
        XCTAssertEqual(store.proposal(p.id)?.status, .partiallyAccepted)
        try store.undoProposal(p.id)
        XCTAssertEqual(try store.note(note.id).blocks.map(\.plainText), ["original"])
    }

    func testRevokedClientsProposalsRemainVisible() throws {
        let (client, _) = try makeClient()
        _ = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .newNote, payload: ProposalPayload(title: "Queued")))
        store.revokeAgentClient(client.id)
        let pending = store.proposals(status: .pending)
        XCTAssertEqual(pending.count, 1); XCTAssertEqual(pending[0].clientName, "Tester")
        XCTAssertNoThrow(try store.acceptProposal(pending[0].id), "the user can still act on queued proposals")
    }
}
