import XCTest
import ShadowNotesMedia
import ShadowNotesStorage
@testable import ShadowNotesUI

extension HostedJourneyTests {
    func testExplicitEmptyRehearsalPathCannotFallBackToDefaultWorkspace() throws {
        XCTAssertThrowsError(try AppEnvironment.checkOverride(""))
        XCTAssertThrowsError(try AppEnvironment.checkOverride("  "))
        XCTAssertNoThrow(try AppEnvironment.checkOverride(nil))
        XCTAssertNoThrow(try AppEnvironment.checkOverride("/fixture/library"))
        let unused = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let blocked = AppEnvironment(paths: WorkspacePaths(root: unused), workspaceOverride: "")
        XCTAssertNil(blocked.services)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path))
    }

    func testLaunchFailureAvoidsMisleadingUpgradeAndSettingsInstructions() {
        let newer = AppEnvironment.launchFailure(StorageError("database_too_new", "nothing was changed"))
        XCTAssertTrue(newer.contains("Update"))
        XCTAssertFalse(newer.contains("nothing was changed"))
        XCTAssertFalse(AppEnvironment.launchFailure(StorageError.diskFull).contains("nothing was lost"))
    }
}

extension NoteEditorModelTests {
    func testFailedLaunchRecoveryCancellationAndExplicitSessionOpen() throws {
        let original = WorkspacePaths(root: root.appendingPathComponent("unreadable"))
        try FileManager.default.createDirectory(at: original.root, withIntermediateDirectories: false)
        let damaged = Data(repeating: 0x41, count: 4096)
        try damaged.write(to: original.database)
        let environment = AppEnvironment(paths: original, workspaceOverride: original.root.path)
        XCTAssertNil(environment.services)
        XCTAssertFalse(try XCTUnwrap(environment.failure).contains("Settings"))
        let note = try store.createNote(in: nil, title: "Before damage")
        let archive = root.appendingPathComponent("recovery.zip")
        try store.exportArchive(to: archive)
        let before = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        environment.restore(archive: nil, parent: root)
        environment.restore(archive: archive, parent: nil)
        XCTAssertFalse(environment.restoring)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), before)

        let previous = AppDelegate.activeServices
        defer {
            AppDelegate.activeServices = previous
            environment.services?.indexer.cancel()
            environment.services?.store.close()
        }
        environment.restore(archive: archive, parent: root)
        XCTAssertTrue(AppDelegate.restoringLibrary)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !environment.restoring }
        }, object: nil)
        wait(for: [ready], timeout: 12)
        XCTAssertFalse(AppDelegate.restoringLibrary)
        XCTAssertNil(environment.recoveryError)
        XCTAssertNil(environment.services)
        let restored = try XCTUnwrap(environment.restored)
        environment.openRecoveredLibrary()
        let session = try XCTUnwrap(environment.services)
        XCTAssertFalse(session.agentsEnabled)
        XCTAssertEqual(session.store.paths.root, restored.paths.root)
        XCTAssertEqual(try session.store.note(note.id).item.title, "Before damage")
        XCTAssertEqual(try Data(contentsOf: original.database), damaged)
    }
}
