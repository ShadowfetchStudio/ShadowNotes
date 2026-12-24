import AppKit
import SwiftUI
import XCTest
import ShadowNotesCore
import ShadowNotesStorage
@testable import ShadowNotesUI

@MainActor
final class HostedJourneyTests: XCTestCase {
    private func findEditor(_ view: NSView) -> NoteTextView? {
        if let editor = view as? NoteTextView { return editor }
        for sub in view.subviews { if let editor = findEditor(sub) { return editor } }
        return nil
    }

    private func render<V: View>(_ view: V, size: NSSize, name: String, dark: Bool = false) throws -> NSHostingView<V> {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -6000, y: -6000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        addTeardownBlock { @MainActor in window.orderOut(nil); window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        XCTAssertGreaterThan(rep.pixelsWide, 300)
        if let folder = ProcessInfo.processInfo.environment["SN_RENDER_DIR"] {
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath:folder).appendingPathComponent(name+".png"))
        }
        return host
    }

    func testLiveEditorImportAndReopen() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        let services = AppServices(store: store)
        let note = try store.createNote(in: nil, title: "Tide journal")
        let host = try render(NoteEditorView(noteID: note.id).environmentObject(services), size: NSSize(width: 620,height: 480),name:"editor")
        let editor = try XCTUnwrap(findEditor(host))
        editor.insertText("Low tide at sunrise", replacementRange: editor.selectedRange())
        let url = root.appendingPathComponent("survey.txt")
        try Data("Synthetic field survey".utf8).write(to: url)
        editor.insertFiles([url], at: nil)
        let limit = Date().addingTimeInterval(10)
        while !editor.currentBlocks().contains(where: { $0.attachmentID != nil }) && Date() < limit {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        NotificationCenter.default.post(name: .flushEditors, object:nil)
        let saved = try store.note(note.id)
        XCTAssertTrue(saved.blocks.plainText.contains("Low tide"))
        XCTAssertEqual(saved.blocks.compactMap(\.attachmentID).count,1)
        let reload = try render(NoteEditorView(noteID: note.id).environmentObject(services), size: NSSize(width: 620,height: 480), name:"editor-dark",dark:true)
        XCTAssertTrue(try XCTUnwrap(findEditor(reload)).string.contains("Low tide"))
    }

    func testConnectedSettingsAndPopulatedInbox() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        let services = AppServices(store: store)
        let nb = try store.createNotebook(name:"Field research")
        let c = try store.createAgentClient(AgentClient(name:"Example client",preset:.test,permission:.propose,notebookIDs:[nb.id]))
        let payload = ProposalPayload(title:"Coastal observations",blocks:[ContentBlock(.paragraph,"Survey the tide pools after sunrise.")])
        let proposal = try store.submitProposal(Proposal(clientID:c.client.id,clientName:c.client.name,kind:.newNote,targetNotebookID:nb.id,payload:payload))
        _ = try render(AgentsSettings().environmentObject(services),size:NSSize(width:660,height:540),name:"agents")
        let inbox = try render(AgentInboxView().environmentObject(services),size:NSSize(width:920,height:600),name:"inbox",dark:true)
        XCTAssertEqual(store.proposal(proposal.id)?.status,.pending)
        let window = try XCTUnwrap(inbox.window)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(window.performKeyEquivalent(with: enter))
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(store.proposal(proposal.id)?.status,.accepted)
        XCTAssertEqual(store.items(in: .notebook(nb.id)).first?.title, "Coastal observations")
    }
}

extension HostedJourneyTests {
    func testTallSampleStartsWithWholeTitleVisible() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root:root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        _ = try store.bootstrapIfNeeded()
        let sample = try XCTUnwrap(store.items(in:.allNotes).first { $0.title.contains("Lemon") })
        let services = AppServices(store:store)
        let host = try render(NoteEditorView(noteID:sample.id).environmentObject(services),size:NSSize(width:620,height:510),name:"sample",dark:true)
        let editor = try XCTUnwrap(findEditor(host))
        let clip = try XCTUnwrap(editor.enclosingScrollView?.contentView)
        XCTAssertEqual(clip.bounds.minY,0,accuracy:1)
        clip.scroll(to: NSPoint(x:0,y:110))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertGreaterThan(clip.bounds.minY, 60)
    }
}
