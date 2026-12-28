import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testPermanentDeleteKeepsOriginalSelectionSnapshotUntilFreshConfirmation() throws {
        let target = try store.createNote(in: nil, title: "Selected")
        let other = try store.createNote(in: nil, title: "Not selected")
        try store.changeItems([target.id, other.id], action: .trash)
        let model = AppModel(services: services)
        model.showTrash()
        model.requestPermanentDelete([target.id, UUID()])
        XCTAssertNil(model.confirmDelete, "Never narrow an incomplete selection silently")
        model.requestPermanentDelete([target.id])
        let confirmed = try XCTUnwrap(model.confirmDelete)
        XCTAssertEqual(confirmed.ids, [target.id])
        try store.changeItems([target.id], action: .restore)
        try store.saveNote(target.id, blocks: [ContentBlock(.paragraph, "Changed elsewhere")])
        try store.changeItems([target.id], action: .trash)
        model.reloadAll()
        XCTAssertEqual(model.confirmDelete, confirmed)
        model.deletePermanently(confirmed)
        XCTAssertNil(model.confirmDelete)
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(try store.note(target.id).blocks.first?.plainText, "Changed elsewhere")

        model.requestPermanentDelete([target.id])
        let retry = try XCTUnwrap(model.confirmDelete)
        XCTAssertNotEqual(retry, confirmed)
        model.deletePermanently(retry)
        XCTAssertNil(model.confirmDelete)
        XCTAssertNil(store.item(target.id))
        XCTAssertEqual(store.items(in: .trash).map(\.id), [other.id])
    }

    func testEmptyTrashRequiresNewConfirmationAfterSwapAndPreservesLiveSelection() throws {
        let live = try store.createNote(in: nil, title: "Keep writing")
        let original = try store.createNote(in: nil, title: "Original")
        let later = try store.createNote(in: nil, title: "Later")
        try store.changeItems([original.id], action: .trash)
        let model = AppModel(services: services)
        model.open(live.id)
        model.requestEmptyTrash()
        let first = try XCTUnwrap(model.confirmEmptyTrash)
        XCTAssertEqual(first.count, 1)
        try store.changeItems([original.id], action: .restore)
        try store.changeItems([later.id], action: .trash)
        model.emptyTrash(first)
        XCTAssertNil(model.confirmEmptyTrash)
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(store.items(in: .trash).map(\.id), [later.id])
        XCTAssertEqual(model.openID, live.id)

        model.requestEmptyTrash()
        let retry = try XCTUnwrap(model.confirmEmptyTrash)
        XCTAssertNotEqual(first, retry)
        model.emptyTrash(retry)
        XCTAssertNil(model.confirmEmptyTrash)
        XCTAssertEqual(services.banner?.isError, false)
        XCTAssertNil(store.item(later.id))
        XCTAssertNotNil(store.item(original.id))
        XCTAssertEqual(model.openID, live.id)
    }

    func testTrashUndoSurvivesClosingTheOriginatingWindow() throws {
        let removed = try store.createNote(in: nil, title: "Restore me")
        let current = try store.createNote(in: nil, title: "Keep writing")
        let other = AppModel(services: services)
        other.open(current.id)
        var origin: AppModel? = AppModel(services: services)
        let originatingModel = { [weak origin] in origin }
        origin?.open(removed.id)
        origin?.trash([removed.id])
        XCTAssertNotNil(store.item(removed.id)?.trashedAt)
        origin = nil
        XCTAssertNil(originatingModel())

        let undo = try XCTUnwrap(other.services.bannerAction)
        undo()
        XCTAssertNil(try XCTUnwrap(store.item(removed.id)).trashedAt)
        XCTAssertEqual(other.openID, current.id)
        XCTAssertNil(services.banner)
    }

    func testTrashUndoDoesNotLeaveNewlySelectedNotebook() throws {
        let source = try store.createNotebook(name: "Source")
        let empty = try store.createNotebook(name: "Empty")
        let note = try store.createNote(in: source.id, title: "Restore here")
        let model = AppModel(services: services)
        model.sidebar = .scope(.notebook(source.id))
        model.trash([note.id])
        model.sidebar = .scope(.notebook(empty.id))
        let undo = try XCTUnwrap(services.bannerAction)
        undo()
        XCTAssertEqual(store.items(in: .notebook(source.id)).map(\.id), [note.id])
        XCTAssertEqual(model.sidebar, .scope(.notebook(empty.id)))
        XCTAssertTrue(model.selection.isEmpty)
    }

    func testTrashUndoRespectsNewSelectionInSameList() throws {
        let a = try store.createNote(in: nil, title: "A")
        let b = try store.createNote(in: nil, title: "B")
        let c = try store.createNote(in: nil, title: "C")
        let model = AppModel(services: services)
        model.sort = .title
        model.open(a.id)
        model.trash([a.id])
        XCTAssertEqual(model.openID, b.id)
        model.open(c.id)
        let undo = try XCTUnwrap(services.bannerAction)
        undo()
        XCTAssertNil(try XCTUnwrap(store.item(a.id)).trashedAt)
        XCTAssertEqual(model.openID, c.id)
    }

    func testTrashUndoDoesNotCancelANewerSearch() throws {
        let removed = try store.createNote(in: nil, title: "Forest")
        let match = try store.createNote(in: nil, title: "Tide")
        let model = AppModel(services: services)
        model.open(removed.id)
        model.trash([removed.id])
        model.searchText = "Tide"
        let undo = try XCTUnwrap(services.bannerAction)
        undo()
        XCTAssertNil(try XCTUnwrap(store.item(removed.id)).trashedAt)
        XCTAssertEqual(model.searchText, "Tide")
        XCTAssertEqual(model.openID, match.id)
    }

    func testImmediateTrashUndoReselectsRestoredGroup() throws {
        let a = try store.createNote(in: nil, title: "A")
        let b = try store.createNote(in: nil, title: "B")
        let c = try store.createNote(in: nil, title: "C")
        let model = AppModel(services: services)
        model.selection = [a.id, b.id]
        model.trash([a.id, b.id])
        XCTAssertEqual(model.openID, c.id)
        let undo = try XCTUnwrap(services.bannerAction)
        undo()
        XCTAssertEqual(model.selection, [a.id, b.id])
        XCTAssertEqual(Set(model.displayedIDs), [a.id, b.id, c.id])
        XCTAssertTrue(store.items(in: .trash).isEmpty)
    }

    private func waitForTrashResults(_ model: AppModel, _ ids: Set<UUID>,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while (model.searching || Set(model.displayedIDs) != ids) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertFalse(model.searching, file: file, line: line)
        XCTAssertEqual(model.hits.map { Set($0.map(\.id)) }, ids, file: file, line: line)
    }

    func testTrashUndoAfterSearchRefreshKeepsQueryAndReselectsNote() throws {
        let note = try store.createNote(in: nil, title: "Coast walk")
        let neighbor = try store.createNote(in: nil, title: "Coast map")
        let model = AppModel(services: services)
        model.searchText = "Coast"
        waitForTrashResults(model, [note.id, neighbor.id])
        model.open(note.id)
        model.trash([note.id])
        waitForTrashResults(model, [neighbor.id])
        let undo = try XCTUnwrap(services.bannerAction)
        undo()
        waitForTrashResults(model, [note.id, neighbor.id])
        XCTAssertEqual(model.searchText, "Coast")
        XCTAssertEqual(model.sidebar, .scope(.allNotes))
        XCTAssertEqual(model.selection, [note.id])
    }

    func testTrashUndoAfterCollectionRefreshReselectsRestoredGroup() throws {
        let a = try store.createNote(in: nil, title: "Coast A")
        let b = try store.createNote(in: nil, title: "Coast B")
        let c = try store.createNote(in: nil, title: "Coast C")
        let collection = SmartCollection(name: "Places", query: SearchQuery(text: "Coast"))
        try store.saveSmartCollection(collection)
        let model = AppModel(services: services)
        model.sidebar = .smart(collection.id)
        waitForTrashResults(model, [a.id, b.id, c.id])
        model.selection = [a.id, b.id]
        model.trash([a.id, b.id])
        waitForTrashResults(model, [c.id])
        let undo = try XCTUnwrap(services.bannerAction)
        undo()
        waitForTrashResults(model, [a.id, b.id, c.id])
        XCTAssertEqual(model.sidebar, .smart(collection.id))
        XCTAssertEqual(model.selection, [a.id, b.id])
    }

    func testTrashUndoResultCannotReplaceSelectionMadeDuringLookup() throws {
        let a = try store.createNote(in: nil, title: "Coast A")
        let b = try store.createNote(in: nil, title: "Coast B")
        let c = try store.createNote(in: nil, title: "Coast C")
        let model = AppModel(services: services)
        model.searchText = "Coast"
        waitForTrashResults(model, [a.id, b.id, c.id])
        model.open(a.id)
        model.trash([a.id])
        waitForTrashResults(model, [b.id, c.id])
        let newTarget = model.openID == b.id ? c.id : b.id
        let undo = try XCTUnwrap(services.bannerAction)
        undo()
        model.open(newTarget)
        waitForTrashResults(model, [a.id, b.id, c.id])
        XCTAssertEqual(model.searchText, "Coast")
        XCTAssertEqual(model.openID, newTarget)
    }

    func testLastBackspaceInTrashPreservesSearchWhenSavingFails() throws {
        try checkFailedSearchExit(usingFilter: false)
    }

    func testRemovingLastFilterInTrashPreservesSearchWhenSavingFails() throws {
        try checkFailedSearchExit(usingFilter: true)
    }

    func testFailedSearchExitAfterAnotherWindowRemovesFavorite() throws {
        let note = try store.createNote(in: nil, title: "Coast", isFavorite: true)
        let model = AppModel(services: services)
        let other = AppModel(services: services)
        model.sidebar = .scope(.favorites)
        model.searchText = "Coast"
        waitForTrashResults(model, [note.id])
        model.open(note.id)

        other.toggleFavorite([note.id])
        XCTAssertTrue(store.items(in: .favorites).isEmpty)
        model.reloadItems()
        waitForTrashResults(model, [note.id])
        let editor = NoteEditorModel(noteID: note.id, services: services)
        editor.title = "Coast edits"
        try store.db.exec("PRAGMA query_only = ON")
        model.searchText = ""
        XCTAssertEqual(model.searchText, "Coast")
        XCTAssertEqual(model.hits?.map(\.id), [note.id])
        XCTAssertEqual(model.sidebar, .scope(.favorites))
        XCTAssertEqual(model.openID, note.id)
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(store.item(note.id)?.title, "Coast")

        try store.db.exec("PRAGMA query_only = OFF")
        model.searchText = ""
        XCTAssertFalse(model.isSearching)
        XCTAssertNil(model.hits)
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertEqual(store.item(note.id)?.title, "Coast edits")
        XCTAssertEqual(store.item(note.id)?.revision, note.revision + 1)
        XCTAssertTrue(store.items(in: .favorites).isEmpty)
    }

    func testClearingNoMatchesInTrashWaitsForSuccessfulSave() throws {
        let deleted = try store.createNote(in: nil, title: "Deleted")
        let live = try store.createNote(in: nil, title: "Live")
        try store.changeItems([deleted.id], action: .trash)
        let model = AppModel(services: services)
        model.sidebar = .scope(.trash)
        model.searchText = "Live"
        model.openSearchResult()
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !model.searching && model.openID == live.id }
        }, object: nil)
        wait(for: [opened], timeout: 5)
        model.searchText = "Unmatched"
        let empty = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !model.searching && model.hits?.isEmpty == true }
        }, object: nil)
        wait(for: [empty], timeout: 5)
        XCTAssertEqual(model.openID, live.id)
        let editor = NoteEditorModel(noteID: live.id, services: services)
        editor.title = "Live edits"
        try store.db.exec("PRAGMA query_only = ON")
        model.searchText = ""
        XCTAssertEqual(model.searchText, "Unmatched")
        XCTAssertTrue(model.isSearching)
        XCTAssertEqual(model.hits?.count, 0)
        XCTAssertEqual(model.openID, live.id)
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(store.item(live.id)?.title, "Live")

        try store.db.exec("PRAGMA query_only = OFF")
        model.clearSearch()
        XCTAssertTrue(model.isTrash)
        XCTAssertFalse(model.isSearching)
        XCTAssertNil(model.hits)
        XCTAssertEqual(model.openID, deleted.id)
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertEqual(store.item(live.id)?.title, "Live edits")
        XCTAssertNil(try XCTUnwrap(store.item(live.id)).trashedAt)
    }

    private func checkFailedSearchExit(usingFilter: Bool) throws {
        let deleted = try store.createNote(in: nil, title: "Deleted")
        let live = try store.createNote(in: nil, title: "Live")
        try store.changeItems([deleted.id], action: .trash)
        let model = AppModel(services: services)
        model.sidebar = .scope(.trash)
        if usingFilter { model.filterKind = .note } else { model.searchText = "Live" }
        model.openSearchResult()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !model.searching && model.openID == live.id }
        }, object: nil)
        wait(for: [ready], timeout: 5)
        let editor = NoteEditorModel(noteID: live.id, services: services)
        editor.title = "Live edits"
        try store.db.exec("PRAGMA query_only = ON")
        if usingFilter { model.filterKind = nil } else { model.searchText = "" }
        XCTAssertTrue(model.isTrash)
        XCTAssertTrue(model.isSearching)
        XCTAssertEqual(model.searchText, usingFilter ? "" : "Live")
        XCTAssertEqual(model.filterKind, usingFilter ? .note : nil)
        XCTAssertEqual(model.displayedIDs, [live.id])
        XCTAssertEqual(model.openID, live.id)
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(store.item(live.id)?.title, "Live")

        try store.db.exec("PRAGMA query_only = OFF")
        if usingFilter { model.filterKind = nil } else { model.searchText = "" }
        XCTAssertFalse(model.isSearching)
        XCTAssertNil(model.hits)
        XCTAssertEqual(model.sidebar, .scope(.inbox))
        XCTAssertEqual(model.openID, live.id)
        XCTAssertEqual(editor.saveState, .saved)
        XCTAssertEqual(store.item(live.id)?.title, "Live edits")
        XCTAssertNotNil(store.item(deleted.id)?.trashedAt)
    }
}
