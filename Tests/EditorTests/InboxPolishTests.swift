import AppKit
import SwiftUI
import XCTest
import ShadowNotesCore
import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testAgentSettingsReflectDisconnectedAndIndividuallySharedStates() {
        let now = Date()
        var client = AgentClient(name: "Research", preset: .test, permission: .propose,
                                 lastSeenAt: now, queryVerified: true, lastHandshakeAt: now,
                                 allowsBinary: true, notebookIDs: [UUID()], itemIDs: [UUID()])
        XCTAssertEqual(AgentStatusStyle.state(client, enabled: true, now: now).label, "Connected")
        XCTAssertEqual(AgentStatusStyle.state(client, enabled: false, now: now).label, "Connections off")
        let scope = AgentStatusStyle.scope(client)
        XCTAssertTrue(scope.contains("1 notebook"))
        XCTAssertTrue(scope.contains("1 individual item"))
        XCTAssertTrue(scope.contains("File downloads allowed"))
        client.revokedAt = now
        XCTAssertEqual(AgentStatusStyle.state(client, enabled: false, now: now).label, "Revoked")
    }

    func testSuggestionFilePreviewNamesTheActualDestination() throws {
        let folder = try store.createNotebook(name: "Field research")
        var suggestion = Proposal(clientID: UUID(), clientName: "Research", kind: .attachment,
                                  targetNotebookID: folder.id, payload: ProposalPayload(filename: "tides.pdf"))
        let target = ProposalStyle.target(suggestion, store: store)
        XCTAssertTrue(target.contains("tides.pdf"))
        XCTAssertTrue(target.contains(folder.name))
        suggestion.targetNotebookID = nil
        XCTAssertTrue(ProposalStyle.target(suggestion, store: store).contains("Inbox"))
        let note = try store.createNote(in: nil, title: "Daily log")
        suggestion.targetItemID = note.id
        XCTAssertTrue(ProposalStyle.target(suggestion, store: store).contains(note.displayTitle))
    }

    func testSuggestionDestinationDistinguishesSameNamedFolders() throws {
        for name in ["Research", "Personal"] {
            let root = try store.createNotebook(name: name)
            let folder = try store.createNotebook(name: "Ideas", parentID: root.id)
            let suggestion = Proposal(clientID: UUID(), clientName: "Research", kind: .newNote,
                                      targetNotebookID: folder.id, payload: ProposalPayload(title: "Book"))
            XCTAssertEqual(ProposalStyle.destination(suggestion, store: store), name + " › Ideas")
        }
    }

    func testSuggestionLabelsDistinguishInboxAndDuplicateAncestors() throws {
        var suggestion = Proposal(clientID: UUID(), clientName: "Research", kind: .newNote,
                                  payload: ProposalPayload(title: "Review"))
        let inbox = ProposalStyle.destination(suggestion, store: store)
        suggestion.targetNotebookID = try store.createNotebook(name: "Inbox").id
        XCTAssertNotEqual(ProposalStyle.destination(suggestion, store: store), inbox)
        var folders: [UUID] = []
        for _ in 0..<2 {
            let parent = try store.createNotebook(name: "Research")
            for _ in 0..<2 {
                folders.append(try store.createNotebook(name: "Ideas", parentID: parent.id).id)
            }
        }
        let destinations = folders.map { id in
            suggestion.targetNotebookID = id
            return ProposalStyle.destination(suggestion, store: store)
        }
        XCTAssertEqual(destinations, ["Research (1) › Ideas (1)", "Research (1) › Ideas (2)",
                                      "Research (2) › Ideas (1)", "Research (2) › Ideas (2)"])
    }

    func testLiteralNotebookNamesCannotImpersonateGeneratedDestinations() throws {
        var suggestion = Proposal(clientID: UUID(), clientName: "Research", kind: .newNote,
                                  payload: ProposalPayload(title: "Review"))
        var labels = Set([ProposalStyle.destination(suggestion, store: store), "Notebook unavailable", "Top Level"])
        let names = ["Top Level", "Inbox", "Inbox (notebook)", "\"Inbox\"", "Notebook unavailable", "Research",
                     "Research", "Research (1)", "Research (2)", "A › B", "A"]
        var folders = try names.map { try store.createNotebook(name: $0) }
        let parent = try XCTUnwrap(folders.last)
        folders.append(try store.createNotebook(name: "B", parentID: parent.id))
        let model = AppModel(services: services)
        let detachedDestinations = store.notebooks()
        for folder in folders {
            suggestion.targetNotebookID = folder.id
            let preview = ProposalStyle.destination(suggestion, store: store)
            XCTAssertEqual(preview, model.notebookPath(folder.id))
            XCTAssertEqual(preview, Notebook.displayPath(folder.id, in: detachedDestinations))
            XCTAssertTrue(labels.insert(preview).inserted, "Ambiguous destination: \(preview)")
        }
        XCTAssertTrue(labels.contains("A › B"))
    }

    func testSuggestionPreviewCannotMistakeRemovedNotebookForInbox() throws {
        let folder = try store.createNotebook(name: "Field research")
        let suggestion = Proposal(clientID: UUID(), clientName: "Research", kind: .newNote,
                                  targetNotebookID: folder.id, payload: ProposalPayload(title: "Reading list"))
        XCTAssertTrue(ProposalStyle.target(suggestion, store: store).contains(folder.name))
        try store.deleteNotebook(folder.id)
        let target = ProposalStyle.target(suggestion, store: store)
        XCTAssertFalse(target.contains("Inbox"))
        XCTAssertFalse(target.contains(folder.name))
    }
}

extension HostedJourneyTests {
    /// Deliver only to the isolated window, even if another app owns focus.
    private func sendReturn(to window: NSWindow) throws {
        XCTAssertFalse(window.isKeyWindow)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        _ = window.performKeyEquivalent(with: event)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    }

    func testReturnAfterAConflictCannotAcceptUncheckedEditsInANewNote() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        let client = try store.createAgentClient(AgentClient(name: "Research", preset: .test, permission: .writeWithApproval)).client
        let note = try store.createNote(in: nil, title: "Interview", blocks: [ContentBlock(.paragraph, "First draft")])
        let changes = ["Checked edit", "Unchecked edit"].map {
            NotePatchOp(op: .append, blocks: [ContentBlock(.paragraph, $0)])
        }
        let proposal = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .editNote,
            targetItemID: note.id, baseRevision: note.revision, payload: ProposalPayload(patch: changes)))
        try store.saveNote(note.id, title: "My newer draft")
        XCTAssertThrowsError(try store.acceptProposal(proposal.id, selection: ProposalSelection(patchIndices: [0])))
        XCTAssertEqual(store.proposal(proposal.id)?.status, .conflict)

        let host = try render(AgentInboxView().environmentObject(AppServices(store: store)),
                              size: NSSize(width: 800, height: 490), name: "suggestion-conflict")
        try sendReturn(to: XCTUnwrap(host.window))
        XCTAssertEqual(store.proposal(proposal.id)?.status, .conflict)
        XCTAssertEqual(store.items(in: .allNotes).map(\.id), [note.id])
        XCTAssertEqual(store.item(note.id)?.title, "My newer draft")
    }

    func testSuggestionReturnHonorsPartialAndEmptySelection() throws {
        _ = NSApplication.shared
        for (selected, total, expected) in [(1, 3, [false]), (0, 3, []), (0, 1, []), (3, 3, [true])] {
            var approvals: [Bool] = []
            let size = NSSize(width: 380, height: 90)
            let host = try render(HStack {
                Spacer()
                ProposalApprovalButtons(selected: selected, total: total) { approvals.append($0) }
            }.padding(.horizontal, 20).frame(width: size.width, height: size.height).background(Theme.paper),
                size: size, name: "approval-\(selected)-of-\(total)")
            let window = try XCTUnwrap(host.window)
            XCTAssertFalse(window.isKeyWindow)
            XCTAssertEqual(host.bounds.width, size.width, accuracy: 1)
            try sendReturn(to: window)
            XCTAssertEqual(approvals, expected, "\(selected) of \(total) selected")
            window.orderOut(nil)
        }
    }
}

extension NoteEditorModelTests {
    func testBoardReviewCountsOnlyConnectionsWithBothEndpoints() {
        let a = UUID(), b = UUID(), c = UUID()
        let first = BoardEdge(from: a, to: b), second = BoardEdge(from: b, to: c)
        let edges = [first, second, BoardEdge(from: a, to: a)]
        XCTAssertEqual(ProposalStyle.availableEdges(edges, existing: [a], selected: [b, c]), [first.id, second.id])
        XCTAssertEqual(ProposalStyle.availableEdges(edges, existing: [a], selected: [c]), [])
        XCTAssertEqual(ProposalStyle.availableEdges(edges, existing: [a], selected: [b]), [first.id])
    }

    func testBoardConversionNamesMatchEffectiveScope() {
        for command in [BoardCommand.noteFromSelection, .tasksFromSelection] {
            XCTAssertTrue(command.menuTitle(hasSelectedCards: false).contains("Entire Board"))
            XCTAssertTrue(command.menuTitle(hasSelectedCards: true).contains("Selection"))
        }
    }
}
