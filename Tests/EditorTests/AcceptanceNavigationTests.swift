import Foundation
import AppKit
import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testBackupRequiresCompletedInsertsAndReportsTheFlushedContents() throws {
        let note = try store.createNote(in: nil)
        let model = NoteEditorModel(noteID: note.id, services: services)
        model.textView.insertText("Fresh draft", replacementRange: model.textView.selectedRange())
        let destination = root.appendingPathComponent("Garden.zip")
        let ticket = services.beginInsertion()
        services.backUp(to: destination)
        XCTAssertFalse(services.storageJob.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(services.banner?.message.contains("finish") == true)
        services.finishInsertion(ticket)
        services.backUp(to: destination)
        XCTAssertTrue(services.storageJob.isRunning)
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !self.services.storageJob.isRunning }
        }, object: nil)
        wait(for: [completed], timeout: 12)
        XCTAssertEqual(model.saveState, .saved)
        XCTAssertEqual(services.storageJob.result?.isError, false)
        XCTAssertTrue(services.storageJob.result?.message.contains("1 note, 0 boards, 0 attachments") == true)
        services.banner = nil
        XCTAssertNotNil(services.storageJob.result, "Dismissing the notice must not lose the result in Settings")
        let copy = try Store(paths: WorkspacePaths(root: root.appendingPathComponent("copy"),
                                                  caches: root.appendingPathComponent("copy-cache")))
        defer { copy.close() }
        XCTAssertEqual(try copy.importArchive(from: destination, collisions: .skip).notes, 1)
        XCTAssertEqual(try copy.note(note.id).blocks.first?.plainText, "Fresh draft")
    }

    func testBackupAndRestoreWorkCannotBeAbandonedByQuit() throws {
        let app = NSApplication.shared
        let previous = AppDelegate.activeServices
        AppDelegate.activeServices = services
        defer { AppDelegate.activeServices = previous }
        let delegate = AppDelegate()
        let released = DispatchSemaphore(value: 0)
        let finished = expectation(description: "Storage job completed")
        let job = services.storageJob
        job.run("Checking and restoring…", work: { progress, _ in
            progress(0.4)
            guard released.wait(timeout: .now() + 10) == .success else { throw CocoaError(.userCancelled) }
            progress(0.95)
        }, done: { outcome in
            if case .failure(let error) = outcome { XCTFail(error.localizedDescription) }
            finished.fulfill()
        })
        XCTAssertTrue(job.isRunning)
        XCTAssertEqual(delegate.applicationShouldTerminate(app), .terminateCancel)
        XCTAssertTrue(services.banner?.message.contains("finish") == true)
        job.run("Second operation", work: { _, _ in XCTFail("Overlapped storage jobs") },
                done: { _ in XCTFail("Second completion") })
        released.signal()
        wait(for: [finished], timeout: 10)
        XCTAssertFalse(job.isRunning)
        XCTAssertEqual(delegate.applicationShouldTerminate(app), .terminateNow)
    }

    func testDeletedImportDestinationFailsClosedAndReleasesOnlyItsCopy() throws {
        let book = try store.createNotebook(name: "Temporary")
        let importFile = root.appendingPathComponent("Orphan.txt")
        try Data("Keep this source".utf8).write(to: importFile)
        let model = AppModel(services: services)
        model.sidebar = .scope(.notebook(book.id))
        model.fileDropReceiver()([importFile])
        try store.deleteNotebook(book.id)
        model.sidebar = .scope(.inbox)
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { self.services.banner != nil || !self.store.items(in: .allNotes).isEmpty }
        }, object: nil)
        wait(for: [finished], timeout: 5)
        XCTAssertTrue(store.items(in: .allNotes).isEmpty)
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(try store.db.first("SELECT count(*) AS n FROM attachments") { $0.int("n") }, 0)
        XCTAssertEqual(try Data(contentsOf: importFile), Data("Keep this source".utf8))
    }

    func testMovingTheOriginalNotebookKeepsTheDropOnItsIdentity() throws {
        let book = try store.createNotebook(name: "Notes")
        let parent = try store.createNotebook(name: "Other")
        let importFile = root.appendingPathComponent("Record.txt")
        try Data("Keep with original notebook".utf8).write(to: importFile)
        let model = AppModel(services: services)
        model.sidebar = .scope(.notebook(book.id))
        model.fileDropReceiver()([importFile])
        try store.moveNotebook(book.id, toParent: parent.id)
        model.sidebar = .scope(.notebook(parent.id))
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !self.store.items(in: .allNotes).isEmpty }
        }, object: nil)
        wait(for: [finished], timeout: 5)
        let id = try XCTUnwrap(store.items(in: .allNotes).first?.id)
        XCTAssertEqual(store.item(id)?.notebookID, book.id)
        XCTAssertEqual(model.sidebar, .scope(.notebook(parent.id)))
    }

    func testBackgroundFileDropKeepsOriginalDestinationAndLeavesCurrentDraftAlone() throws {
        let privateBook = try store.createNotebook(name: "Private")
        let sharedBook = try store.createNotebook(name: "Shared")
        let draft = try store.createNote(in: sharedBook.id, title: "Unrelated")
        let importFile = root.appendingPathComponent("Private draft.txt")
        try Data("Private source".utf8).write(to: importFile)
        let model = AppModel(services: services)
        model.sidebar = .scope(.notebook(privateBook.id))
        let receive = model.fileDropReceiver()
        model.sidebar = .scope(.notebook(sharedBook.id))
        receive([importFile])
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { self.store.items(in: .allNotes).count == 2 }
        }, object: nil)
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(store.items(in: .notebook(privateBook.id)).map(\.title), ["Private draft"])
        XCTAssertEqual(store.items(in: .notebook(sharedBook.id)).map(\.id), [draft.id])
        XCTAssertEqual(model.sidebar, .scope(.notebook(sharedBook.id)))
        XCTAssertEqual(model.openID, draft.id)
    }

    func testSearchingFromTrashDoesNotLeaveDeletedItemAsActiveTarget() throws {
        let deleted = try store.createNote(in: nil, title: "Meadow")
        let active = try store.createNote(in: nil, title: "Stream")
        XCTAssertTrue(store.trashItems([deleted.id]))
        let model = AppModel(services: services)
        model.sidebar = .scope(.trash)
        XCTAssertEqual(model.openID, deleted.id)
        model.searchText = "Stream"
        model.runSearch()
        let result = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { model.hits?.map(\.id) == [active.id] }
        }, object: nil)
        wait(for: [result], timeout: 5)
        XCTAssertFalse(model.selection.contains(deleted.id))
        XCTAssertNotEqual(model.openID, deleted.id)
        model.openSearchResult()
        XCTAssertEqual(model.openID, active.id)
        model.open(deleted.id)
        XCTAssertFalse(model.isSearching)
        XCTAssertEqual(model.displayedIDs, [deleted.id])
        XCTAssertEqual(model.openID, deleted.id)
    }

    func testCaptureKeepsTextOnFailureAndCommitsExactlyOnceToInbox() throws {
        var draft = CaptureDraft(text: "  \r\n  ")
        XCTAssertNil(try draft.commit(to: store))
        XCTAssertEqual(store.items(in: .inbox).count, 0)
        let source = "    A thought\r\n\r\nGarden 🍐  "
        draft.text = source
        try store.db.exec("PRAGMA query_only = ON")
        XCTAssertThrowsError(try draft.commit(to: store))
        XCTAssertEqual(draft.text, source)
        XCTAssertEqual(store.items(in: .inbox).count, 0)
        try store.db.exec("PRAGMA query_only = OFF")
        let id = try XCTUnwrap(draft.commit(to: store))
        XCTAssertEqual(try store.note(id).blocks.map(\.plainText), ["    A thought", "", "Garden 🍐  "])
        XCTAssertNil(try draft.commit(to: store))
        XCTAssertTrue(draft.isEmpty)
        XCTAssertEqual(store.items(in: .inbox).map(\.id), [id])
    }

    func testMovingTheDisplayedSearchResultShowsItsDestinationAndKeepsItSelected() throws {
        let book = try store.createNotebook(name: "Fieldwork")
        let moved = try store.createNote(in: nil, title: "Orchard")
        let other = try store.createNote(in: book.id, title: "Other notes")
        let model = AppModel(services: services)
        model.open(moved.id)
        model.searchText = "Orchard"
        model.move([moved.id], to: book.id)
        XCTAssertEqual(store.item(moved.id)?.notebookID, book.id)
        XCTAssertEqual(model.sidebar, .scope(.notebook(book.id)))
        XCTAssertFalse(model.isSearching)
        XCTAssertEqual(model.openID, moved.id)
        XCTAssertEqual(Set(model.displayedIDs), [moved.id, other.id])
    }

    func testResumePrefersVisitOverImportAndIgnoresDeletedItems() throws {
        let original = try store.createNote(in: nil, title: "Still writing")
        store.markOpened(original.id)
        let other = try store.createNote(in: nil, title: "Imported later")
        let model = AppModel(services: services)
        model.resumeWriting(savedID: nil, launchID: nil)
        XCTAssertEqual(model.openID, original.id)
        XCTAssertEqual(model.writingRequest, original.id)
        model.selection = [other.id]
        XCTAssertNil(model.writingRequest, "Selecting by pointer or arrow must keep list focus")
        model.resumeWriting(savedID: other.id, launchID: original.id)
        XCTAssertEqual(model.openID, original.id, "Recovery takes priority over stale scene restoration")
        try store.changeItems([original.id], action: .trash)
        let next = AppModel(services: services)
        next.resumeWriting(savedID: original.id, launchID: nil)
        XCTAssertEqual(next.openID, other.id)
        XCTAssertEqual(next.writingRequest, other.id)
    }

    func testResumeBoardInAnotherNotebookWithoutFocusingAnEditor() throws {
        let book = try store.createNotebook(name: "Plans")
        let note = try store.createNote(in: nil)
        let board = try store.createBoard(in: book.id)
        let current = AppModel(services: services)
        current.open(board.id)
        XCTAssertEqual(store.lastOpenedItemID, board.id)
        let next = AppModel(services: services)
        next.resumeWriting(savedID: nil, launchID: nil)
        XCTAssertEqual(next.openID, board.id)
        XCTAssertEqual(next.sidebar, .scope(.notebook(book.id)))
        XCTAssertNil(next.writingRequest)
        XCTAssertEqual(next.canvasRequest, board.id)
        next.requestWritingFocus(on: note.id)
        XCTAssertEqual(next.canvasRequest, board.id)
        next.focusItems()
        XCTAssertNil(next.canvasRequest)
        next.requestWritingFocus(on: board.id)
        XCTAssertEqual(next.canvasRequest, board.id)
        XCTAssertNil(next.writingRequest)
        next.newNote()
        XCTAssertEqual(next.openKind, .note)
        XCTAssertNil(next.canvasRequest)
        XCTAssertEqual(next.writingRequest, next.openID)
    }

    func testPathAndPinnedNavigationDisambiguateDuplicateNames() throws {
        let top = try store.createNotebook(name: "Research")
        let other = try store.createNotebook(name: "Fiction")
        let a = try store.createNotebook(name: "Drafts", parentID: top.id)
        let b = try store.createNotebook(name: "Drafts", parentID: other.id)
        let model = AppModel(services: services)
        XCTAssertEqual(model.notebookPath(a.id), "Research › Drafts")
        XCTAssertEqual(model.notebookPath(b.id), "Fiction › Drafts")
        model.moveNotebook(b.id, to: top.id)
        XCTAssertNotEqual(model.notebookPath(a.id), model.notebookPath(b.id))
        model.moveNotebook(top.id, to: b.id)
        XCTAssertNil(store.notebook(top.id)?.parentID)
        XCTAssertEqual(services.banner?.isError, true)
        model.sidebar = .scope(.pinned)
        model.newNote()
        XCTAssertEqual(model.displayedItems.first?.isPinned, true)
        XCTAssertEqual(SidebarSelection(restorationKey: model.sidebar.restorationKey), .scope(.pinned))
        model.searchEverywhere = false
        XCTAssertEqual(model.buildQuery().pinnedOnly, true)
    }

    func testChangingScopeClearsUnrelatedSearchAndSelection() throws {
        let a = try store.createNotebook(name: "A")
        let b = try store.createNotebook(name: "B")
        let original = try store.createNote(in: a.id, title: "Same")
        let other = try store.createNote(in: b.id, title: "Same")
        let model = AppModel(services: services)
        model.open(original.id)
        model.searchText = "Same"
        model.sidebar = .scope(.notebook(b.id))
        XCTAssertEqual(model.searchText, "")
        XCTAssertEqual(model.displayedIDs, [other.id])
        XCTAssertEqual(model.openID, other.id)
        model.sidebar = .scope(.inbox)
        XCTAssertTrue(model.displayedIDs.isEmpty)
        XCTAssertNil(model.openID)
        XCTAssertTrue(model.selection.isEmpty)
    }

    func testFailedFlushKeepsBothScopeAndSelection() throws {
        let notebook = try store.createNotebook(name: "B")
        let note = try store.createNote(in: nil, title: "A")
        let model = AppModel(services: services)
        model.open(note.id)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        editor.title = "New A"
        try store.db.exec("PRAGMA query_only=ON")
        model.sidebar = .scope(.notebook(notebook.id))
        XCTAssertEqual(model.sidebar, .scope(.allNotes))
        XCTAssertEqual(model.openID, note.id)
        XCTAssertEqual(model.selection, [note.id])
        try store.db.exec("PRAGMA query_only=OFF")
        model.sidebar = .scope(.notebook(notebook.id))
        XCTAssertNil(model.openID)
        XCTAssertEqual(store.item(note.id)?.title, "New A")
    }

    func testRapidSearchDoesNotResurrectAnOlderQueryOrClosedSearch() throws {
        let target = try store.createNote(in: nil, title: "Orchard")
        _ = try store.createNote(in: nil, title: "Park")
        let model = AppModel(services: services)
        for i in 0..<100 {
            model.searchText = i % 2 == 0 ? "orchard" : "park"
            model.runSearch()
        }
        model.searchText = "orchard"
        model.runSearch()
        let final = XCTNSPredicateExpectation(predicate: NSPredicate { _,_ in
            MainActor.assumeIsolated { model.hits?.map(\.id) == [target.id] }
        }, object: nil)
        wait(for: [final], timeout: 5)
        model.searchText = "NothingMatches"
        model.runSearch()
        let empty = XCTNSPredicateExpectation(predicate: NSPredicate { _,_ in
            MainActor.assumeIsolated { model.hits?.isEmpty == true }
        }, object: nil)
        wait(for: [empty], timeout: 5)
        model.searchText = "park"
        model.runSearch()
        model.clearSearch()
        XCTAssertNil(model.hits)
        XCTAssertEqual(model.displayedIDs.count, 2)
    }
}

extension NoteEditorModelTests {
    func testEscapeInEmptySearchPreservesSmartCollectionAndResult() throws {
        let note = try store.createNote(in: nil, title: "Mendocino")
        let collection = SmartCollection(name: "Coast", query: SearchQuery(text: "Mendocino"))
        try store.saveSmartCollection(collection)
        let model = AppModel(services: services)
        model.sidebar = .smart(collection.id)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { model.openID == note.id && !model.searching }
        }, object: nil)
        wait(for: [loaded], timeout: 5)
        XCTAssertFalse(model.isSearching)
        model.clearSearch()
        XCTAssertEqual(model.sidebar, .smart(collection.id))
        XCTAssertEqual(model.openID, note.id)
        XCTAssertEqual(model.displayedIDs, [note.id])
        XCTAssertFalse(model.searching)
    }

    func testClearingGlobalSearchKeepsTheChosenNoteAcrossNotebooks() throws {
        let travel = try store.createNotebook(name: "Travel")
        let home = try store.createNotebook(name: "Home")
        _ = try store.createNote(in: home.id, title: "Packing")
        let match = try store.createNote(in: travel.id, title: "Mendocino")
        let model = AppModel(services: services)
        model.sidebar = .scope(.notebook(home.id))
        model.searchText = "Mendocino"
        model.openSearchResult()
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { model.openID == match.id && !model.searching }
        }, object: nil)
        wait(for: [opened], timeout: 5)
        XCTAssertEqual(model.displayedItems.map(\.id), [match.id])
        XCTAssertEqual(model.snippets[match.id], model.hits?.first?.snippet)
        model.clearSearch()
        XCTAssertTrue(model.snippets.isEmpty)
        XCTAssertEqual(model.openID, match.id)
        XCTAssertEqual(model.sidebar, .scope(.notebook(travel.id)))
        XCTAssertEqual(model.displayedIDs, [match.id])
        XCTAssertNil(model.hits)
    }

    func testReturningToAListReflectsExternalAndLocalChanges() throws {
        let book = try store.createNotebook(name: "Trips")
        let note = try store.createNote(in: book.id, title: "Old name")
        let model = AppModel(services: services)
        model.sidebar = .scope(.notebook(book.id))
        model.sidebar = .scope(.boards)
        let second = try Store(paths: store.paths)
        defer { second.close() }
        try second.renameItem(note.id, to: "Renamed")
        model.sidebar = .scope(.notebook(book.id))
        XCTAssertEqual(model.items.first?.title, "Renamed")
        model.sidebar = .scope(.boards)
        try store.moveItems([note.id], toNotebook: nil)
        store.markOpened(note.id)
        model.sidebar = .scope(.notebook(book.id))
        XCTAssertTrue(model.items.isEmpty)
        model.sidebar = .scope(.inbox)
        XCTAssertEqual(model.openID, note.id)
        model.sidebar = .scope(.boards)
        try store.changeItems([note.id], action: .trash)
        model.sidebar = .scope(.inbox)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertNil(model.openID)
    }
}
