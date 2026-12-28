import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class AcceptanceSearchTests: StoreTestCase {
    func testMixedAccentAndEmojiQueriesRespectScopeBeforeAndAfterRebuild() throws {
        let book = try store.createNotebook(name: "Fruit")
        let visible = try ["Café 🍐", "CAFE\u{301} 🍐"].map { try store.createNote(in: book.id, title: $0).id }
        _ = try store.createNote(in: nil, title: "cafe 🍐")
        _ = try store.createNote(in: book.id, title: "Café 🍏")
        for pass in 0...1 {
            if pass == 1 { try store.rebuildSearchIndex() }
            for text in ["cafe 🍐", "Café 🍐", "CAFE\u{301} 🍐"] {
                let query = SearchQuery(text: text)
                let hits = store.search(query, access: AccessScope(notebookIDs: [book.id]))
                XCTAssertEqual(Set(hits.map(\.id)), Set(visible))
                XCTAssertTrue(hits.allSatisfy { $0.snippet.contains(SearchHit.markStart) })
                XCTAssertTrue(store.search(query, access: AccessScope()).isEmpty)
            }
        }
    }

    func testRepeatedHitsAndLongWordsReturnBoundedHighlightedExcerpts() throws {
        let body = String(repeating: "Orchard ", count: 12_000) + "finalword"
        let note = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, body)])
        for word in ["orchard", "finalword"] {
            let result = try XCTUnwrap(store.search(SearchQuery(text: word)).first)
            XCTAssertEqual(result.id, note.id)
            XCTAssertEqual(result.matchedField, "body")
            XCTAssertTrue(result.snippet.contains(SearchHit.markStart))
            XCTAssertTrue(result.plainSnippet.localizedCaseInsensitiveContains(word))
            XCTAssertLessThan(result.snippet.count, 200)
        }
    }

    func testPinnedTagScopeHasStableIdentityAndSurvivesReopen() throws {
        let root = try store.createNotebook(name: "Root")
        let child = try store.createNotebook(name: "Child", parentID: root.id)
        let pinned = try store.createNote(in: child.id, title: "Same", tags: ["Field"])
        let favorite = try store.createNote(in: root.id, title: "Same", tags: ["Field"])
        try store.changeItems([pinned.id], action: .pin(true))
        try store.changeItems([favorite.id], action: .favorite(true))
        XCTAssertEqual(store.counts().perNotebook[root.id], 2)
        XCTAssertEqual(store.items(in: .pinned).map(\.id), [pinned.id])
        XCTAssertEqual(store.items(in: .favorites).map(\.id), [favorite.id])
        let q = SearchQuery(text: "Same", tag: "field", pinnedOnly: true)
        let collection = SmartCollection(name: "Pinned field notes", query: q)
        try store.saveSmartCollection(collection)
        try reopen()
        XCTAssertEqual(store.smartCollections().first?.query, q)
        XCTAssertEqual(store.search(q).map(\.id), [pinned.id])
        try store.changeItems([pinned.id], action: .trash)
        XCTAssertTrue(store.search(q).isEmpty)
        XCTAssertEqual(store.counts().pinned, 0)
        try store.changeItems([pinned.id], action: .restore)
        XCTAssertEqual(store.search(q).map(\.id), [pinned.id])
        try store.changeItems([pinned.id], action: .pin(false))
        XCTAssertTrue(store.search(q).isEmpty)
        let legacy = try JSONDecoder().decode(SearchQuery.self, from: Data(#"{"text":"","inboxOnly":false,"favoritesOnly":true,"limit":50,"offset":0}"#.utf8))
        XCTAssertNil(legacy.pinnedOnly)
        XCTAssertEqual(store.search(legacy).map(\.id), [favorite.id])
    }

    func testUnicodeAndWordBoundariesStayWithinVisibleScope() throws {
        let book = try store.createNotebook(name: "Only this notebook")
        let line = "Café cafe\u{301} 👩🏽‍💻 🍐 原稿の検索 中文笔记 مرحبا بالعالم O'Neill"
        let visible = try store.createNote(in: book.id, title: "Same", blocks: [ContentBlock(.paragraph, line)])
        let hidden = try store.createNote(in: nil, title: "Same", blocks: [ContentBlock(.paragraph, line)])
        let deleted = try store.createNote(in: book.id, title: "Same", blocks: [ContentBlock(.paragraph, line)])
        try store.changeItems([deleted.id], action: .trash)
        let access = AccessScope(notebookIDs: [book.id])
        for query in ["cafe", "cafe\u{301}", "👩🏽‍💻", "🍐", "検索", "笔记", "مرحبا", "O'Neill", "Café 🍐"] {
            let hits = store.search(SearchQuery(text: query), access: access)
            XCTAssertEqual(hits.map(\.item.id), [visible.id], query)
            XCTAssertEqual(hits.first?.matchedField, "body", query)
            XCTAssertTrue(hits.first?.snippet.contains(SearchHit.markStart) == true, query)
        }
        XCTAssertTrue(store.search(SearchQuery(text: "Café 🪿"), access: access).isEmpty)
        XCTAssertTrue(store.search(SearchQuery(text: "🍐"), access: AccessScope()).isEmpty)
        XCTAssertEqual(Set(store.search(SearchQuery(text: "🍐")).map(\.item.id)), [visible.id, hidden.id])
    }

    func testRelinkAndConvertImmediatelyInvalidatePreviousSearchText() throws {
        let first = try tempFile("one.txt", Data("OriginalPhrase".utf8))
        let second = try tempFile("two.txt", Data("Replacement".utf8))
        let file = try store.importFile(at: first, mode: .link)
        let note = try store.createNote(in: nil, blocks: [ContentBlock(kind: .file, attachmentID: file.id)])
        store.setExtractedText("OriginalPhrase", status: .done, for: file.id)
        XCTAssertEqual(store.search(SearchQuery(text: "OriginalPhrase")).first?.id, note.id)
        try store.relink(file.id, to: second)
        XCTAssertTrue(store.search(SearchQuery(text: "OriginalPhrase")).isEmpty)
        store.setExtractedText("Replacement", status: .done, for: file.id)
        XCTAssertEqual(store.search(SearchQuery(text: "Replacement")).first?.matchedField, "attachments")
        try store.convertLinkedToCopied(file.id)
        XCTAssertTrue(store.search(SearchQuery(text: "Replacement")).isEmpty)
        try reopen()
        XCTAssertTrue(store.search(SearchQuery(text: "Replacement")).isEmpty)
    }

    func testTrashOnlyFilesAreNotQueuedForTextExtraction() throws {
        let a = try store.importData(Self.pngData, filename: "test.png")
        let n = try store.createNote(in: nil, blocks: [ContentBlock(kind: .image, attachmentID: a.id)])
        XCTAssertEqual(store.attachmentsNeedingTextCount(), 1)
        try store.changeItems([n.id], action: .trash)
        XCTAssertEqual(store.attachmentsNeedingTextCount(), 0)
        XCTAssertTrue(store.attachmentsNeedingText().isEmpty)
        try store.changeItems([n.id], action: .restore)
        XCTAssertEqual(store.attachmentsNeedingText().map(\.id), [a.id])
    }

    func testDuplicateTitlesKeepStablePagingAndScopedHitsAfterAnIndexRepair() throws {
        let book = try store.createNotebook(name: "Outings")
        let items = try (0..<105).map { i in
            try store.createNote(in: book.id, title: "Walk", blocks: [ContentBlock(.paragraph, "The same text \(i)")])
        }
        let query = SearchQuery(text: "same", notebookID: book.id, limit: 50)
        let page1 = store.search(query)
        var next = query
        next.offset = 50
        let page2 = store.search(next)
        XCTAssertEqual(page1.count, 50)
        XCTAssertEqual(page2.count, 50)
        XCTAssertEqual(Set((page1+page2).map(\.id)).count, 100)
        try store.rebuildSearchIndex()
        XCTAssertEqual(store.search(query).map(\.id), page1.map(\.id))
        try store.moveItems([items[0].id], toNotebook: nil)
        XCTAssertFalse(store.search(query).contains { $0.id == items[0].id })
    }
}

extension AcceptanceSearchTests {
    func testListSnapshotsRespectSortLimitsTagsAndRollback() throws {
        let first = try store.createNote(in: nil, title: "Zinnia")
        let second = try store.createNote(in: nil, title: "Aster")
        try store.changeItems([first.id], action: .pin(true))
        let initial = store.items(in: .allNotes, sort: .title)
        XCTAssertEqual(initial.map(\.id), [first.id, second.id])
        try store.changeItems([first.id], action: .pin(false))
        XCTAssertEqual(store.items(in: .allNotes, sort: .title).map(\.id), [second.id, first.id])
        XCTAssertEqual(store.items(in: .allNotes, sort: .title, limit: 1).map(\.id), [second.id])
        XCTAssertTrue(store.items(in: .tag("summer")).isEmpty)
        try store.setTags(["summer"], for: second.id)
        XCTAssertEqual(store.items(in: .tag("summer")).map(\.id), [second.id])
        enum Abort: Error { case rollBack }
        XCTAssertThrowsError(try store.db.transaction {
            try store.renameItem(first.id, to: "Acacia")
            XCTAssertEqual(store.items(in: .allNotes, sort: .title).first?.title, "Acacia")
            throw Abort.rollBack
        })
        XCTAssertEqual(store.items(in: .allNotes, sort: .title).map(\.title), ["Aster", "Zinnia"])
        store.markOpened(first.id)
        XCTAssertEqual(store.items(in: .recent).first?.id, first.id)
        store.markOpened(second.id)
        XCTAssertEqual(store.items(in: .recent).first?.id, second.id)
    }
}
