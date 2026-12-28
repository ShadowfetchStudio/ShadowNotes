import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    private func awaitPage(_ model: AppModel, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(5)
        while model.searching && Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertFalse(model.searching, file: file, line: line)
        XCTAssertFalse(model.searchFailed, file: file, line: line)
    }

    private func seedMatchingNotes(_ count: Int) throws {
        // Reverse insertion order to expose ties accidentally ordered by rowid.
        try store.db.exec("""
            WITH RECURSIVE numbers(n) AS (
                VALUES(\(count)) UNION ALL SELECT n - 1 FROM numbers WHERE n > 1
            )
            INSERT INTO items(id, kind, title, created_at, modified_at)
            SELECT printf('00000000-0000-4000-8000-%012d', n), 'note', 'Cove', 1, 1 FROM numbers
            """)
    }

    func testSearchAndCollectionPagingRetainsSelectionAndResumesLastResult() throws {
        try seedMatchingNotes(501)
        try store.rebuildSearchIndex()
        let model = AppModel(services: services)
        let ids = model.displayedIDs
        guard ids.count == 501 else { return XCTFail("Missing fixture notes") }
        XCTAssertEqual(ids, ids.sorted { $0.uuidString < $1.uuidString })
        model.searchText = "Cove"
        awaitPage(model)
        XCTAssertEqual(model.displayedIDs, Array(ids.prefix(200)))
        XCTAssertEqual(model.sectionTotal, 501)
        XCTAssertTrue(model.canShowMore)
        model.selection = [ids[1], ids[199]]
        model.showMore()
        awaitPage(model)
        XCTAssertEqual(model.displayedIDs, Array(ids.prefix(400)))
        XCTAssertEqual(model.selection, [ids[1], ids[199]])
        model.viewMode = .grid
        model.showMore()
        awaitPage(model)
        XCTAssertEqual(model.displayedIDs, ids)
        XCTAssertFalse(model.canShowMore)
        model.saveSearchAsCollection(named: "Coves")
        awaitPage(model)
        XCTAssertEqual(model.displayedIDs, Array(ids.prefix(500)))
        XCTAssertEqual(model.sectionTotal, 501)
        model.selection = [ids[499]]
        model.showMore()
        awaitPage(model)
        XCTAssertEqual(model.displayedIDs, ids)
        XCTAssertEqual(model.openID, ids[499])
        XCTAssertFalse(model.canShowMore)

        let reopened = AppModel(services: services)
        reopened.sidebar = model.sidebar
        reopened.resumeWriting(savedID: ids[500], launchID: nil)
        awaitPage(reopened)
        XCTAssertEqual(reopened.openID, ids[500])
        XCTAssertEqual(reopened.displayedIDs, ids)
        XCTAssertEqual(reopened.writingRequest, ids[500])
        XCTAssertEqual(store.search(SearchQuery(text: "Cove", limit: 501)).count, 500)
    }

    func testShowMoreRefreshesTiesAndDiscardsSupersededResults() throws {
        try seedMatchingNotes(201)
        let model = AppModel(services: services)
        model.filterKind = .note
        awaitPage(model)
        XCTAssertEqual(model.sectionTotal, 201)
        let chosen = try XCTUnwrap(model.displayedIDs.last)
        model.selection = [chosen]
        let new = try store.createNote(in: nil, title: "New")
        model.showMore()
        awaitPage(model)
        XCTAssertEqual(model.displayedIDs.first, new.id)
        XCTAssertEqual(Set(model.displayedIDs).count, 202)
        XCTAssertEqual(model.openID, chosen)
        model.filterEdited = .week
        awaitPage(model)
        XCTAssertEqual(model.displayedIDs, [new.id])
        model.filterEdited = .any
        awaitPage(model)
        XCTAssertEqual(model.displayedIDs.count, 200)
        model.showMore()
        model.searchText = "New"
        awaitPage(model)
        XCTAssertEqual(model.displayedIDs, [new.id])
        XCTAssertEqual(model.sectionTotal, 1)
        XCTAssertFalse(model.canShowMore)
    }

    func testDeepLinksKeepOnlySelectedOverflowThroughRefreshAndPaging() throws {
        try seedMatchingNotes(100_000)
        let model = AppModel(services: services)
        let near = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000020001"))
        let far = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000100000"))
        model.open(near)
        let editor = NoteEditorModel(noteID: near, services: services)
        editor.title = "Revised"
        try store.db.exec("PRAGMA query_only = ON")
        defer { try? store.db.exec("PRAGMA query_only = OFF") }
        model.open(far)
        XCTAssertEqual(model.openID, near)
        XCTAssertEqual(model.displayedIDs.last, near)
        XCTAssertFalse(model.displayedIDs.contains(far))
        try store.db.exec("PRAGMA query_only = OFF")
        model.open(far)
        XCTAssertEqual(model.openID, far)
        XCTAssertEqual(store.item(near)?.title, "Revised")
        try store.db.run("UPDATE items SET modified_at = 1 WHERE id = ?", [near])
        model.reloadAll()
        for target in [near, far] {
            model.open(target)
            XCTAssertEqual(model.displayedIDs.last, target)
            XCTAssertEqual(model.openID, target)
            XCTAssertEqual(model.sectionTotal, 100_000)
            XCTAssertEqual(model.items.count, 20_001)
        }
        model.showMore()
        XCTAssertEqual(Set(model.displayedIDs).count, 40_001)
        XCTAssertTrue(model.displayedIDs.contains(near))
        XCTAssertEqual(model.openID, far)
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        try peer.changeItems([far], action: .trash)
        model.reloadAll()
        XCTAssertFalse(model.displayedIDs.contains(far))
        XCTAssertNotEqual(model.openID, far)
        XCTAssertEqual(model.sectionTotal, 99_999)
        XCTAssertEqual(store.counts().trash, 1)
        try store.changeItems([far], action: .restore)
        XCTAssertEqual(store.counts().trash, 0)
    }

    func testItemPagesReachLastInboxAndTrashRowAndKeepRecentsBounded() throws {
        try seedMatchingNotes(20_001)
        let model = AppModel(services: services)
        model.sidebar = .scope(.inbox)
        XCTAssertEqual(model.sectionTotal, 20_001)
        XCTAssertEqual(model.displayedItems.count, 20_000)
        let chosen = try XCTUnwrap(model.displayedIDs.last)
        model.selection = [chosen]
        model.showMore()
        XCTAssertEqual(model.openID, chosen)
        XCTAssertEqual(Set(model.displayedIDs).count, 20_001)
        XCTAssertFalse(model.canShowMore)
        let last = try XCTUnwrap(model.displayedIDs.last)
        model.sidebar = .scope(.allNotes)
        XCTAssertTrue(model.canShowMore)
        model.resumeWriting(savedID: last, launchID: nil)
        XCTAssertEqual(model.sidebar, .scope(.allNotes))
        XCTAssertEqual(model.openID, last)
        XCTAssertEqual(model.displayedIDs.last, last)
        model.sidebar = .scope(.recent)
        XCTAssertEqual(model.sectionTotal, 30)
        XCTAssertFalse(model.canShowMore)
        try store.db.exec("UPDATE items SET trashed_at = CASE WHEN id = '\(last.uuidString)' THEN 1 ELSE 2 END")
        model.reloadAll()
        model.sidebar = .scope(.trash)
        XCTAssertEqual(model.displayedItems.count, 20_000)
        XCTAssertEqual(model.sectionTotal, 20_001)
        model.viewMode = .grid
        model.showMore()
        XCTAssertEqual(Set(model.displayedIDs).count, 20_001)
        XCTAssertEqual(model.displayedIDs.last, last)
        model.selection = [last]
        model.restore([last])
        model.reloadAll()
        XCTAssertNil(try XCTUnwrap(store.item(last)).trashedAt)
        XCTAssertEqual(model.sectionTotal, 20_000)
        XCTAssertFalse(model.canShowMore)
    }

    func testExactPageAndFailedLookupNeverOfferMisleadingCounts() throws {
        try seedMatchingNotes(200)
        let model = AppModel(services: services)
        model.filterKind = .note
        awaitPage(model)
        XCTAssertEqual(model.sectionTotal, 200)
        XCTAssertFalse(model.canShowMore)
        try store.db.exec("ALTER TABLE items RENAME TO unavailable_items")
        model.runSearch()
        let end = Date().addingTimeInterval(5)
        while model.searching && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertTrue(model.searchFailed)
        XCTAssertFalse(model.canShowMore)
        XCTAssertTrue(model.displayedIDs.isEmpty)
        try store.db.exec("ALTER TABLE unavailable_items RENAME TO items")
        model.runSearch()
        awaitPage(model)
        XCTAssertEqual(model.sectionTotal, 200)
    }

    func testBoardScopeReflectsEffectiveKindAndRestoresEverywhereFilter() throws {
        let note = try store.createNote(in: nil, title: "Cove")
        let board = try store.createBoard(in: nil, title: "Cove")
        let model = AppModel(services: services)
        model.sidebar = .scope(.boards)
        model.searchText = "Cove"
        model.filterKind = .note
        model.searchEverywhere = false
        awaitPage(model)
        XCTAssertEqual(model.displayedIDs, [board.id])
        XCTAssertEqual(model.effectiveKind, .board)
        XCTAssertEqual(model.filterCount, 0)
        model.searchEverywhere = true
        awaitPage(model)
        XCTAssertEqual(model.effectiveKind, .note)
        XCTAssertEqual(model.filterCount, 1)
        XCTAssertEqual(model.displayedIDs, [note.id])
    }

    func testSavedEditedFiltersRollForwardWhileLegacyDatesStayFixed() throws {
        let day: TimeInterval = 86_400
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        store.now = { start }
        let first = try store.createNote(in: nil, title: "First")
        let model = AppModel(services: services)
        model.filterEdited = .week
        model.saveSearchAsCollection(named: "Week")
        awaitPage(model)
        model.filterEdited = .month
        model.saveSearchAsCollection(named: "Month")
        awaitPage(model)

        let fixed = SearchQuery(modifiedAfter: start.addingTimeInterval(-7 * day))
        let legacy = SmartCollection(name: "Fixed date", query: fixed)
        try store.saveSmartCollection(legacy)
        let saved = store.smartCollections()
        let week = try XCTUnwrap(saved.first { $0.name == "Week" })
        let month = try XCTUnwrap(saved.first { $0.name == "Month" })
        XCTAssertEqual(week.query.modifiedWithinDays, 7)
        XCTAssertEqual(month.query.modifiedWithinDays, 30)
        XCTAssertEqual(week.query.modifiedAfter, fixed.modifiedAfter)
        XCTAssertEqual(saved.first { $0.id == legacy.id }?.query, fixed)

        store.now = { start.addingTimeInterval(8 * day) }
        let second = try store.createNote(in: nil, title: "Second")
        let reopened = AppModel(services: services)
        reopened.sidebar = .smart(week.id)
        awaitPage(reopened)
        XCTAssertEqual(reopened.displayedIDs, [second.id])
        reopened.filterEdited = .week
        awaitPage(reopened)
        XCTAssertEqual(reopened.displayedIDs, [second.id])
        reopened.sidebar = .smart(month.id)
        awaitPage(reopened)
        XCTAssertEqual(reopened.displayedIDs, [second.id, first.id])

        store.now = { start.addingTimeInterval(31 * day) }
        reopened.reloadItems()
        awaitPage(reopened)
        XCTAssertEqual(reopened.displayedIDs, [second.id])
        reopened.sidebar = .smart(legacy.id)
        awaitPage(reopened)
        XCTAssertEqual(reopened.displayedIDs, [second.id, first.id])
        XCTAssertEqual(store.smartCollections(), saved)
    }

    func testNotebookDeletionPreviewAndSharedInboxRecovery() throws {
        let parent = try store.createNotebook(name: "Work")
        let child = try store.createNotebook(name: "Plans", parentID: parent.id)
        let note = try store.createNote(in: child.id)
        let client = try store.createAgentClient(AgentClient(name: "Fixture", preset: .test,
                                                            includesInbox: true, notebookIDs: [child.id])).client
        let model = AppModel(services: services)
        model.confirmDeleteNotebook = parent
        let preview = model.deletionMessage(for: parent)
        for phrase in ["Work", "1 nested notebook", "1 agent", "permanently", "Inbox", "Recovered Drafts"] {
            XCTAssertTrue(preview.contains(phrase), phrase)
        }
        model.confirmDeleteNotebook = nil
        XCTAssertEqual(store.item(note.id)?.notebookID, child.id)
        XCTAssertEqual(store.agentClient(client.id)?.notebookIDs, [child.id])
        model.deleteNotebook(parent)
        XCTAssertNotNil(store.item(note.id)?.trashedAt)
        XCTAssertEqual(store.agentClient(client.id)?.notebookIDs, [])
        model.restore([note.id])
        let destination = try XCTUnwrap(store.item(note.id)?.notebookID)
        XCTAssertEqual(store.notebook(destination)?.name, "Recovered Drafts")
        XCTAssertTrue(store.items(in: .inbox).isEmpty)
    }
}
