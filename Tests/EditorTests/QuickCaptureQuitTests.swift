import AppKit
import SwiftUI
import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testCaptureViewsRebuildWithIndependentDrafts() throws {
        _ = NSApplication.shared
        func editor(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.isEditable { return text }
            for child in view.subviews {
                if let text = editor(in: child) { return text }
            }
            return nil
        }
        func rebuiltText(menu: Bool) throws -> String {
            let host = NSHostingView(rootView: QuickCaptureView(inMenuBar: menu).environmentObject(services!))
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 262),
                                styleMask: [.titled], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.contentView = host
            defer { panel.close() }
            host.layoutSubtreeIfNeeded()
            return try XCTUnwrap(editor(in: host)).string
        }
        services.quickCapture.panel.draft.text = "Panel draft"
        services.quickCapture.menu.draft.text = "Menu draft"
        for _ in 0..<2 {
            XCTAssertEqual(try rebuiltText(menu: false), "Panel draft")
            XCTAssertEqual(try rebuiltText(menu: true), "Menu draft")
        }
        services.quickCapture.panel.discard()
        XCTAssertEqual(try rebuiltText(menu: false), "")
        XCTAssertEqual(try rebuiltText(menu: true), "Menu draft")
    }

    /// Exercise the real quit gate without presenting a dialog or terminating the host.
    private func requestCaptureQuit(_ response: NSApplication.ModalResponse) -> NSApplication.TerminateReply {
        let previous = AppDelegate.activeServices
        AppDelegate.activeServices = services
        defer { AppDelegate.activeServices = previous }
        services.quickCapture.presentAlert = { alert in
            if alert.buttons.count == 1 {
                XCTAssertEqual(alert.buttons.first?.title, "Keep Editing")
                return .alertFirstButtonReturn
            }
            guard alert.buttons.count == 3 else {
                XCTFail("Unexpected capture prompt")
                return .alertSecondButtonReturn
            }
            XCTAssertEqual(alert.buttons[0].title, "Save to Inbox")
            XCTAssertEqual(alert.buttons[1].title, "Keep Editing")
            XCTAssertTrue(alert.buttons[2].hasDestructiveAction)
            return response
        }
        return AppDelegate().applicationShouldTerminate(.shared)
    }

    func testCaptureFailureBlocksQuitAndRetriesOnceOnEachSurface() throws {
        let drafts = services.quickCapture
        for (index, session) in [drafts.panel, drafts.menu].enumerated() {
            let text = "Unsaved \(index) 🍐"
            session.draft.text = text
            try store.db.exec("PRAGMA query_only = ON")
            XCTAssertFalse(session.save(to: store))
            XCTAssertEqual(requestCaptureQuit(.alertFirstButtonReturn), .terminateCancel)
            XCTAssertNotNil(session.failure)
            XCTAssertEqual(session.draft.text, text)
            XCTAssertEqual(store.items(in: .inbox).count, index)
            try store.db.exec("PRAGMA query_only = OFF")
            XCTAssertEqual(requestCaptureQuit(.alertSecondButtonReturn), .terminateCancel)
            XCTAssertEqual(session.draft.text, text)
            XCTAssertEqual(requestCaptureQuit(.alertFirstButtonReturn), .terminateNow)
            XCTAssertTrue(session.draft.isEmpty)
            XCTAssertNil(session.failure)
            XCTAssertFalse(session.save(to: store))
            XCTAssertEqual(requestCaptureQuit(.alertFirstButtonReturn), .terminateNow)
            XCTAssertEqual(store.items(in: .inbox).count, index + 1)
        }
        XCTAssertEqual(try store.items(in: .inbox).map { try store.note($0.id).blocks.plainText }.sorted(),
                       ["Unsaved 0 🍐", "Unsaved 1 🍐"])
    }

    func testCapturePartialSaveRetriesOnlyRemainingDraft() throws {
        let drafts = services.quickCapture
        drafts.panel.draft.text = "Panel"
        let tooLong = String(repeating: "x", count: Limits.maxBlockTextLength + 1)
        drafts.menu.draft.text = tooLong
        XCTAssertEqual(requestCaptureQuit(.alertFirstButtonReturn), .terminateCancel)
        XCTAssertTrue(drafts.panel.draft.isEmpty)
        XCTAssertEqual(drafts.menu.draft.text, tooLong)
        XCTAssertNotNil(drafts.menu.failure)
        XCTAssertEqual(store.items(in: .inbox).count, 1)
        drafts.menu.draft.text = "Menu"
        XCTAssertEqual(requestCaptureQuit(.alertFirstButtonReturn), .terminateNow)
        XCTAssertEqual(try store.items(in: .inbox).map { try store.note($0.id).blocks.plainText }.sorted(),
                       ["Menu", "Panel"])
    }

    func testCaptureDiscardRequiresCurrentConsent() {
        _ = NSApplication.shared
        let drafts = services.quickCapture
        drafts.panel.draft.text = "Panel"
        drafts.presentAlert = { [unowned drafts] _ in
            drafts.menu.draft.text = "New arrival"
            return .alertThirdButtonReturn
        }
        XCTAssertEqual(drafts.prepareToQuit(store: store), .terminateCancel)
        XCTAssertEqual(drafts.panel.draft.text, "Panel")
        XCTAssertEqual(drafts.menu.draft.text, "New arrival")
        XCTAssertEqual(requestCaptureQuit(.alertThirdButtonReturn), .terminateNow)
        XCTAssertTrue(drafts.panel.draft.isEmpty)
        XCTAssertTrue(drafts.menu.draft.isEmpty)
        XCTAssertTrue(store.items(in: .inbox).isEmpty)
    }

    func testMenuQuitWaitsForLibraryRestoreWithoutActiveServices() {
        let previous = AppDelegate.activeServices
        let restoring = AppDelegate.restoringLibrary
        defer {
            AppDelegate.activeServices = previous
            AppDelegate.restoringLibrary = restoring
        }
        AppDelegate.activeServices = nil
        AppDelegate.restoringLibrary = true
        XCTAssertEqual(AppDelegate().applicationShouldTerminate(.shared), .terminateCancel)
        AppDelegate.restoringLibrary = false
        XCTAssertEqual(AppDelegate().applicationShouldTerminate(.shared), .terminateNow)
    }
}
