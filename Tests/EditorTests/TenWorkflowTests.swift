import AppKit
import SwiftUI
import XCTest
import ShadowNotesCore
import ShadowNotesStorage
@testable import ShadowNotesUI

// Use the real controls and native layout with a disposable library. Never
// register the global shortcut or raise a key window to exercise these cases.
extension HostedJourneyTests {
    private func withLibrary(_ check: (Store, AppServices, URL) throws -> Void) throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        try check(store, AppServices(store: store), root)
    }

    @discardableResult
    private func capture<V: View>(_ view: V, _ services: AppServices, _ name: String,
                                  _ width: CGFloat, _ height: CGFloat, dark: Bool = false) throws -> NSView {
        let host = try render(view.environmentObject(services), size: NSSize(width: width, height: height),
                              name: name, dark: dark)
        XCTAssertFalse(try XCTUnwrap(host.window).isKeyWindow)
        XCTAssertEqual(host.bounds.width, width, accuracy: 1, name)
        XCTAssertEqual(host.bounds.height, height, accuracy: 1, name)
        return host
    }

    func testWorkflow01CaptureAnIdea() throws {
        try withLibrary { store, services, _ in
            try capture(QuickCaptureView(), services, "01-capture", 400, 244)
            try capture(QuickCaptureView(inMenuBar: true), services, "01-menu-capture", 380, 262, dark: true)
            var draft = CaptureDraft(text: "Pick up film before the ferry")
            let id = try XCTUnwrap(draft.commit(to: store))
            XCTAssertNil(try draft.commit(to: store))
            XCTAssertEqual(store.items(in: .inbox).map(\.id), [id])
            XCTAssertEqual(try store.note(id).blocks.plainText, "Pick up film before the ferry")
        }
    }

    func testWorkflow02WriteAChapter() throws {
        try withLibrary { store, services, _ in
            let note = try store.createNote(in: nil, title: "Where the river meets the ocean", blocks: [
                ContentBlock(.heading2, "Three days before the crossing"),
                ContentBlock(.paragraph, "Beneath the jetty, the water had turned the green of a bottle held against the sun."),
                ContentBlock(.paragraph, "When the fog cleared, the old lighthouse was gone."),
                ContentBlock(.task, "Check the name of the island")
            ])
            let host = try capture(NoteEditorView(noteID: note.id), services, "02-writing", 710, 460, dark: true)
            let editor = try XCTUnwrap(findEditor(host))
            XCTAssertTrue(editor.isEditable)
            XCTAssertTrue(editor.string.contains("lighthouse"))
            XCTAssertEqual(editor.accessibilityLabel(), "Note body")
            editor.insertText(" by nightfall", replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
            XCTAssertTrue(services.flushForTransition())
            let saved = try store.note(note.id)
            XCTAssertTrue(saved.blocks.plainText.contains("by nightfall"))
            XCTAssertEqual(saved.blocks.first?.kind, .heading2)
        }
    }

    func testWorkflow03ReviewFieldTagsInSmallEditor() throws {
        try withLibrary { store, services, _ in
            let book = try store.createNotebook(name: "Field recordings · Pacific Northwest and Vancouver Island")
            let tags = ["a-very-long-field-observation-identifier-for-the-expedition"] +
                (1...12).map { "field-study-\($0)" }
            let note = try store.createNote(in: book.id, title: "Low tide", blocks: [
                ContentBlock(.paragraph, "An otter passed between the boats.")
            ], tags: tags)
            let host = try capture(NoteEditorView(noteID: note.id), services, "03-field-tags", 380, 420)
            let editor = try XCTUnwrap(findEditor(host))
            XCTAssertEqual(store.item(note.id)?.tags.count, tags.count)
            XCTAssertTrue(editor.string.contains("otter"))
            XCTAssertLessThan(editor.textContainerInset.height, 260, "Leave the first paragraph visible")
            let active = try XCTUnwrap(editor.host as? NoteEditorModel)
            active.removeTag(tags[0])
            XCTAssertEqual(Set(store.item(note.id)?.tags ?? []), Set(tags.dropFirst()))
        }
    }

    func testWorkflow04OrganizeANestedLibrary() throws {
        try withLibrary { store, services, _ in
            let book = try store.createNotebook(name: "Studio")
            let child = try store.createNotebook(name: "Summer residency and exhibitions", parentID: book.id)
            let pinned = try store.createNote(in: child.id, title: "Opening night", blocks: [
                ContentBlock(.paragraph, "Confirm the gallery with the curator.")
            ], tags: ["exhibition", "production"], isFavorite: true, isPinned: true)
            _ = try store.createNote(in: nil, title: "Train times")
            let model = AppModel(services: services)
            model.open(pinned.id)
            let columns = HStack(spacing: 0) {
                SidebarView(model: model).frame(width: 190)
                Divider()
                ItemListView(model: model)
            }
            try capture(columns, services, "04-organize", 423, 550)
            XCTAssertEqual(model.openID, pinned.id)
            XCTAssertTrue(model.notebookPath(child.id).contains("Studio"))
            model.sidebar = .scope(.notebook(book.id))
            XCTAssertEqual(model.displayedIDs, [pinned.id])
            model.sidebar = .scope(.favorites)
            XCTAssertEqual(model.openID, pinned.id)
        }
    }

    func testWorkflow05RecoverFromAnEmptySearch() throws {
        try withLibrary { store, services, _ in
            let book = try store.createNotebook(name: "Fieldwork")
            let note = try store.createNote(in: book.id, title: "River crossing")
            let model = AppModel(services: services)
            model.sidebar = .scope(.notebook(book.id))
            model.searchEverywhere = false
            model.searchText = "River"
            model.filterHasMedia = true
            let columns = HStack(spacing: 0) {
                ItemListView(model: model).frame(width: 232)
                Divider()
                NoteEditorView(noteID: note.id)
            }
            try capture(columns, services, "05-no-results", 620, 425, dark: true)
            XCTAssertEqual(model.hits?.count, 0)
            XCTAssertFalse(model.searching)
            model.resetFilters()
            let found = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated { !model.searching && model.hits?.map(\.id) == [note.id] }
            }, object: nil)
            wait(for: [found], timeout: 5)
            XCTAssertEqual(model.searchText, "River")
            XCTAssertFalse(model.searchEverywhere)
            XCTAssertEqual(model.sidebar, .scope(.notebook(book.id)))
            model.clearSearch()
            XCTAssertFalse(model.isSearching)
            XCTAssertEqual(model.displayedIDs, [note.id])
        }
    }

    func testWorkflow06BrowseVisualReferenceGrid() throws {
        try withLibrary { store, services, root in
            let image = try store.importData(Data(contentsOf: MediaFixtures.still(in: root)), filename: "Sky.png")
            let title = "Dusk on the sound"
            let photo = try store.createNote(in: nil, title: title, blocks: [ContentBlock(kind: .image, attachmentID: image.id)])
            _ = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "Photography permits"), ContentBlock(.paragraph, "Bring the signed originals.")])
            _ = try store.createBoard(in: nil, title: "Exhibition wall")
            let model = AppModel(services: services)
            model.sidebar = .scope(.inbox)
            model.viewMode = .grid
            model.open(photo.id)
            try capture(ItemListView(model: model), services, "06-gallery", 405, 492)
            XCTAssertEqual(model.displayedIDs.count, 3)
            XCTAssertEqual(model.openID, photo.id)
            XCTAssertEqual(model.items.first { $0.id == photo.id }?.thumbnailAttachmentID, image.id)
        }
    }

    func testWorkflow07ManageSelectedFavorites() throws {
        try withLibrary { store, services, _ in
            let first = try store.createNote(in: nil, title: "Packing list", isFavorite: true)
            let second = try store.createNote(in: nil, title: "Train tickets", isFavorite: true)
            let model = AppModel(services: services)
            let ids = [first.id, second.id]
            model.selection = Set(ids)
            try capture(MultiSelectionView(model: model).background(Theme.paper), services, "07-selection", 354, 350, dark: true)
            XCTAssertEqual(model.selection.count, 2)
            let commands = SelectionCommands(rows: model.selectedRows)
            XCTAssertEqual(commands.favoriteTitle, "Remove from Favorites")
            XCTAssertEqual(commands.pinTitle, "Pin to Top")
            XCTAssertEqual(commands.ids, model.displayedIDs)
            commands.applyFavorite(to: services)
            XCTAssertTrue(store.items(in: .favorites).isEmpty)
            model.reloadItems()
            XCTAssertEqual(SelectionCommands(rows: model.selectedRows).favoriteTitle, "Favorite")
        }
    }

    func testWorkflow08RecoverATrashedNote() throws {
        try withLibrary { store, services, _ in
            let note = try store.createNote(in: nil, title: "Meeting minutes", blocks: [ContentBlock(.paragraph, "Revisit the timeline.")])
            try store.changeItems([note.id], action: .trash)
            let model = AppModel(services: services)
            model.sidebar = .scope(.trash)
            let host = try capture(NoteEditorView(noteID: note.id), services, "08-trash", 354, 410)
            XCTAssertFalse(try XCTUnwrap(findEditor(host)).isEditable)
            model.restore([note.id])
            XCTAssertEqual(try store.note(note.id).blocks.plainText, "Revisit the timeline.")
            XCTAssertTrue(store.items(in: .trash).isEmpty)
        }
    }

    func testWorkflow09PlanOnACompactCanvas() throws {
        try withLibrary { store, services, _ in
            let defaults = UserDefaults.standard
            let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
            let flags = ["boardShowOutline": true, "boardShowMinimap": true]
            defaults.setVolatileDomain(previous.merging(flags) { _, new in new }, forName: UserDefaults.argumentDomain)
            let plan = BoardTemplate.mindMap.document()
            let board = try store.createBoard(in: nil, title: "Weekend workshop", document: plan)
            try capture(BoardWorkspaceView(boardID: board.id), services, "09-canvas", 380, 470, dark: true)
            XCTAssertEqual(try store.board(board.id).document.nodes.count, plan.nodes.count)
            let blank = try store.createBoard(in: nil, title: "Old workshop")
            try store.changeItems([blank.id], action: .trash)
            try capture(BoardWorkspaceView(boardID: blank.id), services, "09-canvas-trash", 354, 390)
            XCTAssertNotNil(store.item(blank.id)?.trashedAt)
        }
    }

    func testWorkflow10ReviewAnOptionalSuggestion() throws {
        try withLibrary { store, services, _ in
            let book = try store.createNotebook(name: "Research")
            let client = try store.createAgentClient(AgentClient(name: "Local assistant", preset: .test, permission: .propose, notebookIDs: [book.id]))
            let payload = ProposalPayload(title: "Interview follow-up", blocks: [
                ContentBlock(.paragraph, "Ask the archivist about the ferry timetable.")
            ])
            let proposal = try store.submitProposal(Proposal(clientID: client.client.id, clientName: client.client.name,
                kind: .newNote, targetNotebookID: book.id, payload: payload))
            try capture(AgentInboxView(), services, "10-review", 800, 480)
            XCTAssertEqual(store.proposal(proposal.id)?.status, .pending)
            XCTAssertTrue(store.items(in: .notebook(book.id)).isEmpty)
        }
    }
}
