import AppKit
import XCTest
import ShadowNotesCore
import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testBackupGuidanceDistinguishesCopiedBytesFromLinksOnRestore() throws {
        let bytes = Data("Copy me".utf8)
        let copied = try store.importData(bytes, filename: "inside.txt")
        let source = root.appendingPathComponent("outside.txt")
        let phrase = "Marigoldfield"
        try Data(phrase.utf8).write(to: source)
        let linked = try store.importFile(at: source, mode: .link)
        let note = try store.createNote(in: nil, blocks: [
            ContentBlock(kind: .file, attachmentID: copied.id),
            ContentBlock(kind: .file, attachmentID: linked.id)
        ])
        let resolved = try XCTUnwrap(store.resolve(linked).url)
        XCTAssertTrue(store.setExtractedText(phrase, status: .done, for: linked.id, source: resolved))
        XCTAssertEqual(store.search(SearchQuery(text: phrase)).map(\.id), [note.id])
        let zip = root.appendingPathComponent("mixed.zip")
        let manifest = try store.exportArchive(to: zip)
        XCTAssertEqual(manifest.externalFiles, [source.lastPathComponent])
        XCTAssertTrue(BackupGuidance.linkedOriginals.contains("outside the ZIP"))
        XCTAssertTrue(BackupGuidance.linkedOriginals.contains("extracted text"))
        let message = BackupGuidance.summary(manifest)
        XCTAssertTrue(message.contains("1 copied attachment"))
        XCTAssertTrue(message.contains("1 linked original separately"))

        let restored = try Store(paths: WorkspacePaths(root: root.appendingPathComponent("rehearsal")))
        defer { restored.close() }
        let result = try restored.importArchive(from: zip)
        XCTAssertEqual(result.missingMedia, [source.lastPathComponent])
        let ids = try restored.note(note.id).blocks.compactMap(\.attachmentID)
        XCTAssertEqual(ids, [copied.id, linked.id])
        let copy = try XCTUnwrap(restored.attachment(copied.id))
        let reference = try XCTUnwrap(restored.attachment(linked.id))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.resolve(copy).url)), bytes)
        XCTAssertNil(restored.resolve(reference).url)
        XCTAssertEqual(reference.extractedText, phrase)
        XCTAssertEqual(restored.search(SearchQuery(text: phrase)).map(\.id), [note.id])
        try restored.relink(reference.id, to: source)
        XCTAssertNotNil(restored.resolve(try XCTUnwrap(restored.attachment(reference.id))).url)
    }

    func testBackupChecksEachCaptureAfterChoosingDestinationAndHonorsCancel() throws {
        let destination = root.appendingPathComponent("existing.zip")
        let original = Data("Keep the previous backup".utf8)
        try original.write(to: destination)
        let drafts = services.quickCapture
        for (panel, menu) in [("Private panel", ""), ("", "Private menu"), ("Private panel", "Private menu")] {
            drafts.panel.discard()
            drafts.menu.discard()
            XCTAssertTrue(services.prepareArchive())
            drafts.panel.draft.text = panel
            drafts.menu.draft.text = menu
            var asked = false
            drafts.presentAlert = { alert in
                asked = true
                XCTAssertEqual(alert.informativeText.contains("panel"), !panel.isEmpty)
                XCTAssertEqual(alert.informativeText.contains("menu bar"), !menu.isEmpty)
                XCTAssertFalse(alert.informativeText.contains("Private"))
                XCTAssertEqual(alert.buttons.first?.title, "Cancel")
                return .alertFirstButtonReturn
            }
            services.backUp(to: destination)
            XCTAssertTrue(asked)
            XCTAssertFalse(services.storageJob.isRunning)
            XCTAssertEqual(try Data(contentsOf: destination), original)
            XCTAssertEqual(drafts.panel.draft.text, panel)
            XCTAssertEqual(drafts.menu.draft.text, menu)
            XCTAssertTrue(store.items(in: .inbox).isEmpty)
        }
    }

    func testBackupRechecksChangedCaptureAndExcludesDraftsOnlyAfterConfirmation() throws {
        let destination = root.appendingPathComponent("saved.zip")
        let note = try store.createNote(in: nil, title: "Saved note")
        let drafts = services.quickCapture
        drafts.panel.draft.text = "Panel text"
        drafts.presentAlert = { [unowned drafts] _ in
            drafts.menu.draft.text = "New menu text"
            return .alertSecondButtonReturn
        }
        services.backUp(to: destination)
        XCTAssertFalse(services.storageJob.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(services.banner?.message.contains("Quick Capture changed") == true)

        drafts.presentAlert = { alert in
            XCTAssertEqual(alert.buttons.last?.title, "Back Up Without Drafts")
            return .alertSecondButtonReturn
        }
        services.backUp(to: destination)
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !self.services.storageJob.isRunning }
        }, object: nil)
        wait(for: [completed], timeout: 12)
        XCTAssertEqual(services.storageJob.result?.isError, false)
        let restored = try Store(paths: WorkspacePaths(root: root.appendingPathComponent("restored")))
        defer { restored.close() }
        XCTAssertEqual(try restored.importArchive(from: destination).notes, 1)
        XCTAssertEqual(restored.items(in: .inbox).map(\.id), [note.id])
        XCTAssertEqual(drafts.panel.draft.text, "Panel text")
        XCTAssertEqual(drafts.menu.draft.text, "New menu text")
    }

    func testSampleSetupFindsRenamedNotebookAndAllowsReinstallation() throws {
        let starter = try XCTUnwrap(store.bootstrapIfNeeded(includeSample: false))
        XCTAssertFalse(store.notebooks().contains(where: \.isSample))
        services.addSampleNotebook()
        let sample = try XCTUnwrap(store.notebooks().first(where: \.isSample))
        XCTAssertTrue(services.banner?.message.contains(sample.name) == true)
        try store.renameNotebook(sample.id, to: "Walkthrough")
        services.addSampleNotebook()
        XCTAssertEqual(store.notebooks().filter(\.isSample).map(\.id), [sample.id])
        XCTAssertTrue(services.banner?.message.contains("Walkthrough") == true)
        try store.deleteNotebook(sample.id)
        services.addSampleNotebook()
        let replacement = try XCTUnwrap(store.notebooks().first(where: \.isSample))
        XCTAssertNotEqual(replacement.id, sample.id)
        XCTAssertTrue(services.banner?.message.contains(replacement.name) == true)
        XCTAssertNil(try XCTUnwrap(store.item(starter)).trashedAt)
    }
}
