import Combine
import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    private func awaitResults(_ model: AppModel, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(4)
        while model.searching && Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertFalse(model.searching, file: file, line: line)
    }

    func testRepeatedReturnWhileSearchingOpensOnceWithoutRestarting() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        store.now = { start }
        let target = try store.createNote(in: nil, title: "Headland")
        let other = try store.createNote(in: nil, title: "Harbour")
        let model = AppModel(services: services)
        model.open(other.id)
        var loading: [Bool] = []
        let observation = model.$searching.dropFirst().sink { loading.append($0) }
        var focused: [UUID] = []
        let focus = model.$writingRequest.compactMap { $0 }.sink { focused.append($0) }
        defer { observation.cancel(); focus.cancel() }

        // Cross the rolling filter boundary while the first result is pending.
        // Restarting the query on Return would now exclude the target.
        let cutoff = start.addingTimeInterval(7 * 86_400)
        store.now = { cutoff.addingTimeInterval(-1) }
        model.searchText = "Headland"
        model.filterEdited = .week
        store.now = { cutoff.addingTimeInterval(1) }
        for _ in 0..<5 { model.openSearchResult() }
        awaitResults(model)
        XCTAssertEqual(loading, [true, false])
        XCTAssertEqual(focused, [target.id])
        XCTAssertEqual(model.displayedIDs, [target.id])
        XCTAssertEqual(model.openID, target.id)
        XCTAssertEqual(model.writingRequest, target.id)

        model.runSearch()
        awaitResults(model)
        XCTAssertTrue(model.displayedIDs.isEmpty, "A fresh query must use the new cutoff")
        model.filterEdited = .any
        awaitResults(model)

        // A newer query cancels the earlier Return, even before dispatch.
        model.searchText = "Harbour"
        model.openSearchResult()
        model.searchText = "NoSuchMatch"
        awaitResults(model)
        XCTAssertTrue(model.displayedIDs.isEmpty)
        XCTAssertEqual(model.openID, target.id)
        model.searchText = "Harbour"
        model.openSearchResult()
        awaitResults(model)
        XCTAssertEqual(model.openID, other.id)
        XCTAssertEqual(model.writingRequest, other.id)
    }

    func testNarrowingGridSelectionNeverTrashesHiddenNotes() throws {
        let one = try store.createNote(in: nil, title: "Daffodils")
        let two = try store.createNote(in: nil, title: "Hyacinths")
        let model = AppModel(services: services)
        model.viewMode = .grid
        model.selection = [one.id, two.id]
        model.searchText = "Daffodils"
        awaitResults(model)
        XCTAssertEqual(model.displayedIDs, [one.id])
        XCTAssertEqual(model.selection, [one.id])
        model.trash(model.ids(for: one.id))
        XCTAssertNotNil(store.item(one.id)?.trashedAt)
        XCTAssertNil(store.item(two.id)?.trashedAt)
    }

    func testItemMenuRequiresACompleteVisibleEditableSelection() throws {
        let live = try store.createNote(in: nil, title: "Packing list")
        let old = try store.createNote(in: nil, title: "Old itinerary")
        try store.changeItems([old.id], action: .trash)
        let model = AppModel(services: services)
        model.selection = []
        XCTAssertNil(model.itemCommands)
        model.selection = [live.id, old.id]
        XCTAssertNil(model.itemCommands)
        model.selection = [live.id]
        let first = try XCTUnwrap(model.itemCommands)
        XCTAssertEqual(first.ids, [live.id])
        first.applyFavorite(to: services)
        model.reloadItems()
        XCTAssertNotEqual(model.itemCommands, first)
        XCTAssertEqual(model.itemCommands?.favoriteTitle, "Remove from Favorites")
        model.sidebar = .scope(.trash)
        model.selection = [old.id]
        XCTAssertEqual(model.displayedIDs, [old.id])
        XCTAssertNil(model.itemCommands)
    }

    func testRepeatedSelectionCommandsKeepTheActionShownInTheMenu() throws {
        let first = try store.createNote(in: nil, title: "Packing list", isFavorite: true)
        let second = try store.createNote(in: nil, title: "Tickets", isFavorite: true, isPinned: true)
        let model = AppModel(services: services)
        model.selection = [first.id, second.id]
        let menu = try XCTUnwrap(model.itemCommands)
        XCTAssertEqual(menu.favoriteTitle, "Remove from Favorites")
        XCTAssertEqual(menu.pinTitle, "Pin to Top")
        // Both invocations use the same visible menu, before the list refreshes.
        menu.applyFavorite(to: services)
        menu.applyFavorite(to: services)
        // Another window already pinned the last unpinned note.
        try store.changeItems([first.id], action: .pin(true))
        menu.applyPin(to: services)
        for id in [first.id, second.id] {
            let item = try XCTUnwrap(store.item(id))
            XCTAssertFalse(item.isFavorite)
            XCTAssertTrue(item.isPinned)
        }
    }

    func testResetFiltersPreservesTheEntireSelectionOnSaveFailure() throws {
        let live = try store.createNote(in: nil, title: "Initial draft")
        let model = AppModel(services: services)
        model.sidebar = .scope(.trash)
        model.filterKind = .note
        model.filterEdited = .week
        awaitResults(model)
        model.openSearchResult()
        XCTAssertEqual(model.openID, live.id)
        let editor = NoteEditorModel(noteID: live.id, services: services)
        editor.title = "Unsaved edits"
        try store.db.exec("PRAGMA query_only = ON")
        defer { try? store.db.exec("PRAGMA query_only = OFF") }
        model.resetFilters()
        XCTAssertEqual(model.filterKind, .note)
        XCTAssertEqual(model.filterEdited, .week)
        XCTAssertEqual(model.displayedIDs, [live.id])
        XCTAssertEqual(model.sidebar, .scope(.trash))
        XCTAssertEqual(model.openID, live.id)
        XCTAssertTrue(services.banner?.isError == true)
        try store.db.exec("PRAGMA query_only = OFF")
        model.resetFilters()
        XCTAssertFalse(model.isSearching)
        XCTAssertEqual(model.sidebar, .scope(.inbox))
        XCTAssertEqual(model.openID, live.id)
        XCTAssertEqual(store.item(live.id)?.title, "Unsaved edits")
        XCTAssertEqual(store.item(live.id)?.revision, live.revision + 1)
    }

    func testCollectionRestoreWaitsForResultsAndPrunesRenamedNotes() throws {
        _ = try store.createNote(in: nil, title: "Cove trail")
        _ = try store.createNote(in: nil, title: "Cove inlet")
        let c = SmartCollection(name: "Coast", query: SearchQuery(text: "Cove"))
        try store.saveSmartCollection(c)
        let results = store.search(c.query)
        XCTAssertEqual(results.count, 2)
        let target = try XCTUnwrap(results.last?.id)
        let model = AppModel(services: services)
        model.sidebar = .smart(c.id)
        model.resumeWriting(savedID: target, launchID: nil)
        awaitResults(model)
        XCTAssertEqual(model.sidebar, .smart(c.id))
        XCTAssertEqual(model.openID, target)
        XCTAssertEqual(model.writingRequest, target)
        model.open(target)
        model.renameItem(target, to: "Orchard")
        awaitResults(model)
        XCTAssertEqual(model.displayedIDs, [results.first?.id].compactMap { $0 })
        XCTAssertEqual(model.openID, results.first?.id)
    }

    func testCollectionDoesNotFollowOldHitsWhenClearingBeforeLookup() throws {
        let note = try store.createNote(in: nil, title: "Cove")
        let c = SmartCollection(name: "Coast", query: SearchQuery(text: "Cove"))
        try store.saveSmartCollection(c)
        let model = AppModel(services: services)
        model.sidebar = .smart(c.id)
        awaitResults(model)
        model.searchText = "x"
        model.searchText = ""
        awaitResults(model)
        XCTAssertEqual(model.sidebar, .smart(c.id))
        XCTAssertEqual(model.openID, note.id)
        XCTAssertEqual(model.hits?.map(\.id), [note.id])
    }

    func testClearingLastFilterPreservesGlobalResult() throws {
        let book = try store.createNotebook(name: "Home")
        _ = try store.createNote(in: book.id, title: "Binoculars")
        let other = try store.createNote(in: nil, title: "Cove")
        let model = AppModel(services: services)
        model.sidebar = .scope(.notebook(book.id))
        model.filterKind = .note
        awaitResults(model)
        model.open(other.id)
        model.filterKind = nil
        XCTAssertFalse(model.isSearching)
        XCTAssertEqual(model.sidebar, .scope(.inbox))
        XCTAssertEqual(model.openID, other.id)
    }

    func testNewNoteInTagRollsBackIfTaggingFails() throws {
        let first = try store.createNote(in: nil, title: "Keep", tags: ["garden"])
        let model = AppModel(services: services)
        model.sidebar = .scope(.tag("garden"))
        try store.db.exec("CREATE TRIGGER fail_tag BEFORE INSERT ON item_tags BEGIN SELECT RAISE(ABORT, 'test failure'); END")
        model.newNote()
        XCTAssertEqual(store.items(in: .allNotes).map(\.id), [first.id])
        XCTAssertEqual(model.openID, first.id)
        try store.db.exec("DROP TRIGGER fail_tag")
        model.newNote()
        XCTAssertEqual(store.items(in: .allNotes).count, 2)
        XCTAssertEqual(store.item(try XCTUnwrap(model.openID))?.tags, ["garden"])
    }
}

extension NoteEditorModelTests {
    func testShowTrashOverridesLiveSearchResultAndReturnsToDeletedItems() throws {
        let deleted = try store.createNote(in: nil, title: "Draft")
        let live = try store.createNote(in: nil, title: "Published")
        try store.changeItems([deleted.id], action: .trash)
        let model = AppModel(services: services)
        model.sidebar = .scope(.trash)
        model.searchText = "Published"
        awaitResults(model)
        model.open(live.id)
        model.showTrash()
        XCTAssertTrue(model.isTrash)
        XCTAssertFalse(model.isSearching)
        XCTAssertEqual(model.displayedIDs, [deleted.id])
        XCTAssertEqual(model.openID, deleted.id)
    }
}

extension NoteEditorModelTests {
    func testFocusingResultsDoesNotTargetTheUnmatchedOpenNote() throws {
        let previous = try store.createNote(in: nil, title: "Previous")
        let match = try store.createNote(in: nil, title: "Visible")
        let model = AppModel(services: services)
        model.open(previous.id)
        model.searchText = "Visible"
        awaitResults(model)
        model.focusItems()
        XCTAssertEqual(model.selection, [match.id])
        XCTAssertTrue(model.selection.isSubset(of: model.displayedIDs))
    }

    func testCreatingInPinnedAndFavoritesUsesSingleInsert() throws {
        let model = AppModel(services: services)
        try store.db.exec("""
            CREATE TRIGGER reject_late_flags BEFORE UPDATE OF favorite, pinned ON items
            BEGIN SELECT RAISE(ABORT, 'second write refused'); END
            """)
        for scope in [ItemScope.pinned, .favorites] {
            model.sidebar = .scope(scope)
            model.newNote()
            let opened = try XCTUnwrap(model.openID)
            XCTAssertEqual(model.displayedIDs, [opened])
            XCTAssertEqual(store.items(in: scope).map(\.id), [opened])
        }
        XCTAssertEqual(store.items(in: .allNotes).count, 2)
    }

    func testSmartCollectionCanResumeABoardWithoutLeavingTheCollection() throws {
        let board = try store.createBoard(in: nil, title: "Hike", document: BoardDocument())
        let collection = SmartCollection(name: "Trips", query: SearchQuery(text: "Hike"))
        try store.saveSmartCollection(collection)
        let model = AppModel(services: services)
        model.sidebar = .smart(collection.id)
        model.resumeWriting(savedID: board.id, launchID: nil)
        awaitResults(model)
        XCTAssertEqual(model.sidebar, .smart(collection.id))
        XCTAssertEqual(model.canvasRequest, board.id)
        XCTAssertEqual(model.openID, board.id)
    }
}

extension NoteEditorModelTests {
    func testFocusWhileWaitingForResultsCannotSelectRowsFromOldScope() throws {
        let unmatched = try store.createNote(in: nil, title: "A different note")
        let match = try store.createNote(in: nil, title: "Ginkgo")
        let saved = SmartCollection(name: "Trees", query: SearchQuery(text: "Ginkgo"))
        try store.saveSmartCollection(saved)
        let model = AppModel(services: services)
        model.open(unmatched.id)
        model.sidebar = .smart(saved.id)
        XCTAssertTrue(model.searching)
        XCTAssertTrue(model.displayedItems.isEmpty)
        XCTAssertTrue(model.displayedIDs.isEmpty)
        model.focusItems()
        XCTAssertNil(model.openID)
        awaitResults(model)
        XCTAssertEqual(model.openID, match.id)
    }
}

extension NoteEditorModelTests {
    func testTrashCommandRechecksSelectionWhileSearchIsPendingFailedOrNarrowed() throws {
        let a = try store.createNote(in: nil, title: "Harbour")
        let b = try store.createNote(in: nil, title: "Meadows")
        let model = AppModel(services: services)
        model.viewMode = .grid
        model.selection = [a.id, b.id]
        XCTAssertEqual(model.itemCommands?.ids.count, 2)

        model.searchText = "Harbour"
        model.trashSelection()
        XCTAssertNil(store.item(a.id)?.trashedAt)
        XCTAssertNil(store.item(b.id)?.trashedAt)
        awaitResults(model)
        XCTAssertEqual(model.selection, [a.id])

        model.searchText = "Meadows"
        awaitResults(model)
        XCTAssertEqual(model.displayedIDs, [b.id])
        XCTAssertEqual(model.openID, a.id)
        model.trashSelection()
        XCTAssertNil(store.item(a.id)?.trashedAt)

        model.selection = [b.id]
        try store.db.exec("ALTER TABLE items RENAME TO unavailable_items")
        model.runSearch()
        awaitResults(model)
        try store.db.exec("ALTER TABLE unavailable_items RENAME TO items")
        XCTAssertTrue(model.searchFailed)
        model.trashSelection()
        XCTAssertNil(store.item(b.id)?.trashedAt)

        model.runSearch()
        awaitResults(model)
        model.trashSelection()
        XCTAssertNotNil(store.item(b.id)?.trashedAt)
        XCTAssertNil(store.item(a.id)?.trashedAt)
    }

    func testListDeleteAndHeldContextMenuRejectStaleRowsButAllowUnselectedRow() throws {
        let a = try store.createNote(in: nil, title: "Cove trail")
        let b = try store.createNote(in: nil, title: "Cove map")
        let model = AppModel(services: services)
        let list = ItemListView(model: model)
        model.searchText = "Cove"
        awaitResults(model)
        model.selection = [a.id, b.id]
        let heldGroup = model.ids(for: a.id)
        XCTAssertEqual(Set(heldGroup), [a.id, b.id])
        model.searchText = "trail"
        XCTAssertTrue(model.searching)
        XCTAssertEqual(model.displayedIDs.count, 2, "The previous results are still on screen")
        list.requestDelete()
        model.trashFromMenu(heldGroup)
        model.trashFromMenu([b.id])
        XCTAssertTrue(store.items(in: .trash).isEmpty)
        awaitResults(model)
        XCTAssertEqual(model.selection, [a.id])
        model.trashFromMenu(heldGroup)
        model.trashFromMenu([b.id])
        XCTAssertTrue(store.items(in: .trash).isEmpty)

        try store.db.exec("ALTER TABLE items RENAME TO unavailable_items")
        model.runSearch()
        awaitResults(model)
        try store.db.exec("ALTER TABLE unavailable_items RENAME TO items")
        XCTAssertTrue(model.searchFailed)
        list.requestDelete()
        model.trashFromMenu([a.id])
        XCTAssertTrue(store.items(in: .trash).isEmpty)

        model.searchText = "Cove"
        awaitResults(model)
        model.selection = [a.id]
        model.trashFromMenu(heldGroup)
        XCTAssertTrue(store.items(in: .trash).isEmpty, "The old group is visible but no longer selected")
        model.trashFromMenu([b.id])
        XCTAssertEqual(store.items(in: .trash).map(\.id), [b.id])
        XCTAssertNil(store.item(a.id)?.trashedAt)
    }

    func testLinkCannotResetLiveSearchInTrashUntilEditorCanSave() throws {
        let deleted = try store.createNote(in: nil, title: "Deleted")
        let source = try store.createNote(in: nil, title: "Harbour")
        let other = try store.createNote(in: nil, title: "Meadows")
        try store.changeItems([deleted.id], action: .trash)
        let model = AppModel(services: services)
        model.sidebar = .scope(.trash)
        model.searchText = "Harbour"
        model.filterKind = .note
        awaitResults(model)
        model.open(source.id)
        let editor = NoteEditorModel(noteID: source.id, services: services)
        editor.title = "Edited Harbour"
        try store.db.exec("PRAGMA query_only = ON")
        defer { try? store.db.exec("PRAGMA query_only = OFF") }
        for destination in [other.id, deleted.id] {
            model.open(destination)
            XCTAssertEqual(model.sidebar, .scope(.trash))
            XCTAssertEqual(model.searchText, "Harbour")
            XCTAssertEqual(model.filterKind, .note)
            XCTAssertEqual(model.displayedIDs, [source.id])
            XCTAssertEqual(model.openID, source.id)
            XCTAssertTrue(services.banner?.isError == true)
        }
        try store.db.exec("PRAGMA query_only = OFF")
        model.open(other.id)
        XCTAssertEqual(model.openID, other.id)
        XCTAssertEqual(model.sidebar, .scope(.inbox))
        XCTAssertFalse(model.isSearching)
        XCTAssertEqual(store.item(source.id)?.title, "Edited Harbour")
        XCTAssertEqual(store.item(source.id)?.revision, source.revision + 1)
    }

    func testDuplicateFollowsFreshMembershipAfterListAndCollectionRefreshes() throws {
        let book = try store.createNotebook(name: "Travel")
        let note = try store.createNote(in: book.id, title: "Harbour", tags: ["trip"])
        let board = try store.createBoard(in: book.id, title: "Meadows")
        try store.setTags(["trip"], for: board.id)
        try store.changeItems([note.id, board.id], action: .pin(true))
        try store.changeItems([note.id, board.id], action: .favorite(true))
        let pinned = SmartCollection(name: "Pinned", query: SearchQuery(pinnedOnly: true))
        let tagged = SmartCollection(name: "Tagged", query: SearchQuery(tag: "trip"))
        try store.saveSmartCollection(pinned)
        try store.saveSmartCollection(tagged)
        let model = AppModel(services: services)
        let scopes: [SidebarSelection] = [.scope(.favorites), .scope(.pinned), .smart(pinned.id), .smart(tagged.id)]
        for scope in scopes {
            for original in [note, board] {
                model.sidebar = scope
                awaitResults(model)
                model.open(original.id)
                let before = Set(store.items(in: .notebook(book.id)).map(\.id))
                model.duplicate(original.id)
                let copies = store.items(in: .notebook(book.id)).filter { !before.contains($0.id) }
                XCTAssertEqual(copies.count, 1)
                let copy = try XCTUnwrap(copies.first)
                XCTAssertEqual(copy.kind, original.kind)
                XCTAssertFalse(copy.isPinned)
                XCTAssertFalse(copy.isFavorite)
                // A store notification may supersede the first lookup before
                // completion, or start a second lookup after it has settled.
                model.reloadItems()
                awaitResults(model)
                model.reloadItems()
                awaitResults(model)
                XCTAssertEqual(model.sidebar, scope == .smart(tagged.id) ? scope : .scope(.notebook(book.id)))
                XCTAssertEqual(model.openID, copy.id)
                XCTAssertTrue(model.displayedIDs.contains(copy.id))
            }
        }
    }

    func testNewerSelectionOrFilterCancelsPendingReturnWithoutCancellingLookup() throws {
        let a = try store.createNote(in: nil, title: "Cove")
        let b = try store.createNote(in: nil, title: "Cove")
        let model = AppModel(services: services)
        model.sidebar = .scope(.inbox)
        model.searchText = "Cove"
        awaitResults(model)
        let first = try XCTUnwrap(model.displayedIDs.first)
        let other = first == a.id ? b.id : a.id
        model.selection = [first]
        model.runSearch()
        model.openSearchResult()
        model.selection = [other]
        awaitResults(model)
        XCTAssertEqual(model.openID, other)
        XCTAssertNil(model.writingRequest)

        let changes: [() -> Void] = [
            { model.filterKind = .note },
            { model.resetFilters() },
            { model.searchEverywhere = false }
        ]
        for change in changes {
            model.runSearch()
            model.openSearchResult()
            change()
            awaitResults(model)
            XCTAssertEqual(model.displayedIDs.first, first)
            XCTAssertEqual(model.openID, other)
            XCTAssertNil(model.writingRequest)
        }
        model.runSearch()
        model.openSearchResult()
        model.runSearch()
        awaitResults(model)
        XCTAssertEqual(model.openID, first, "A background refresh should still honor Return")

        model.saveSearchAsCollection(named: "Coves")
        model.openSearchResult()
        model.selection = [other]
        awaitResults(model)
        XCTAssertEqual(model.openID, other)
        XCTAssertNil(model.writingRequest)
    }

    func testCopyLinkReportsFailedWriteAndCanRetryWithoutUsingSystemPasteboard() throws {
        let note = try store.createNote(in: nil)
        let model = AppModel(services: services)
        model.copyLink(note.id) { link in
            XCTAssertEqual(link, ItemLink.url(for: note.id))
            return false
        }
        XCTAssertTrue(services.banner?.isError == true)
        model.copyLink(note.id) { _ in true }
        XCTAssertTrue(services.banner?.isError == false)
    }

    func testSessionInstallsCaptureShortcutOnceWhetherLibraryIsReadyAtLaunchOrRecoveredLater() {
        let previous = AppDelegate.activeServices
        let configure = AppDelegate.configureSession
        AppDelegate.activeServices = nil
        defer {
            AppDelegate.configureSession = nil
            AppDelegate.activeServices = previous
            AppDelegate.configureSession = configure
        }
        var registrations: [Bool] = []
        AppDelegate.configureSession = { registrations.append($0) }
        XCTAssertTrue(registrations.isEmpty)
        AppDelegate.activeServices = services
        AppDelegate.activeServices = services
        XCTAssertEqual(registrations, [Preferences.captureShortcutEnabled])
        AppDelegate.configureSession = nil
        AppDelegate.activeServices = nil
        registrations.removeAll()
        AppDelegate.activeServices = services
        XCTAssertTrue(registrations.isEmpty)
        AppDelegate.configureSession = { registrations.append($0) }
        XCTAssertEqual(registrations, [Preferences.captureShortcutEnabled])
    }
}
