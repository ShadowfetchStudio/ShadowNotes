import AppKit
import AVFoundation
import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

private final class StubMemo: MemoRecording {
    var isRecording = true
    let url: URL
    var currentTime = 0.41
    var stops = 0
    var accepts = true

    init(_ url: URL) { self.url = url }

    func record() -> Bool {
        guard accepts else { return false }
        return FileManager.default.createFile(atPath: url.path, contents: Data("memo bytes".utf8))
    }

    func stop() { stops += 1 }
}

extension NoteEditorModelTests {
    func testDeviceOrPermissionLossStopsAndRetainsUnfinishedFile() throws {
        for deviceLost in [false, true] {
            var allowed = true
            var stub: StubMemo?
            let memo = VoiceRecorder(directory: root, authorization: { allowed ? .authorized : .denied }, makeRecorder: { url, _ in
                stub = StubMemo(url)
                return stub!
            })
            memo.start()
            if deviceLost { stub?.isRecording = false; memo.updateClock() }
            else { allowed = false; memo.refreshPermission() }
            XCTAssertFalse(memo.isRecording)
            XCTAssertEqual(memo.denied, !deviceLost)
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(memo.interrupted).path))
            XCTAssertEqual(stub?.stops, 1)
        }
    }

    func testDeniedAndRestrictedNeverReadAudio() {
        for status in [AVAuthorizationStatus.denied, .restricted] {
            let memo = VoiceRecorder(directory: root, authorization: { status }, request: { _ in
                XCTFail("Already denied")
            }, makeRecorder: { url, _ in XCTFail("No access"); return StubMemo(url) })
            memo.refreshPermission()
            XCTAssertTrue(memo.denied)
            memo.start()
            XCTAssertFalse(memo.isRecording)
            XCTAssertNil(memo.stop())
        }
    }

    func testDismissingPendingPermissionAndReopeningCannotRecordOnLateGrant() {
        var requests: [@MainActor (Bool) -> Void] = []
        var captures = [StubMemo]()
        let memo = VoiceRecorder(directory: root, authorization: { .notDetermined }, request: { requests.append($0) }) { url, _ in
            captures.append(StubMemo(url))
            return captures.last!
        }
        defer { memo.cancel() }
        memo.start()
        memo.start()
        XCTAssertEqual(requests.count, 1, "Repeated Return while permission is pending")
        memo.cancel()
        memo.start()
        requests.first?(true)
        XCTAssertTrue(captures.isEmpty)
        XCTAssertFalse(memo.isRecording)
        requests.last?(false)
        XCTAssertTrue(memo.denied)
        XCTAssertFalse(memo.isRecording)
    }

    func testShortValidMemoUsesRecorderClockAndRepeatedStartDoesNotOverwrite() throws {
        var captures = [StubMemo]()
        let memo = VoiceRecorder(directory: root, authorization: { .authorized }, makeRecorder: { url, _ in
            captures.append(StubMemo(url))
            return captures.last!
        })
        memo.start()
        memo.start()
        XCTAssertEqual(captures.count, 1)
        let first = try XCTUnwrap(memo.stop(), "Use the recorder clock even if the display timer has not fired")
        XCTAssertEqual(captures[0].stops, 1)
        let original = try Data(contentsOf: first)
        memo.start()
        XCTAssertNotEqual(first, captures.last?.url)
        memo.cancel()
        XCTAssertEqual(try Data(contentsOf: first), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(captures.last).url.path))
    }

    func testInterruptingRecordingStopsHardwareAndPreservesOnlyUnfinishedMemo() throws {
        var capture: StubMemo?
        var recorder: VoiceRecorder? = VoiceRecorder(directory: root, authorization: { .authorized }, makeRecorder: { url, _ in
            capture = StubMemo(url)
            return capture!
        })
        recorder?.start()
        recorder = nil
        let interrupted = try XCTUnwrap(capture)
        XCTAssertEqual(interrupted.stops, 1)
        XCTAssertEqual(try Data(contentsOf: interrupted.url), Data("memo bytes".utf8))
    }

    func testFailedMemoCopyPersistsUntilSuccessfulRetryAndReopen() async throws {
        let note = try store.createNote(in: nil)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let dir = services.pendingMemos
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("Voice Memo.m4a")
        let sample = Data("synthetic audio, no device input".utf8)
        try sample.write(to: file)
        try store.db.exec("CREATE TRIGGER denied_memo BEFORE INSERT ON attachments BEGIN SELECT RAISE(ABORT,'write denied'); END")
        let attempt = editor.addFiles([file], near: editor.textView.importAnchor(), name: "Voice Memo", mode: .copy, memo: file)
        XCTAssertTrue(services.hasPendingInsertions)
        await attempt.value
        XCTAssertFalse(services.hasPendingInsertions)
        XCTAssertEqual(try Data(contentsOf: file), sample)
        XCTAssertTrue(store.attachments(of: note.id).isEmpty)
        XCTAssertEqual(services.banner?.actionTitle, "Show in Finder")
        let restarted = AppServices(store: store)
        restarted.showPendingMemosIfNeeded()
        XCTAssertTrue(restarted.banner?.isError == true)
        try store.db.exec("DROP TRIGGER denied_memo")
        await editor.addFiles([file], near: editor.textView.importAnchor(), name: "Voice Memo", mode: .copy, memo: file).value
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let saved = try XCTUnwrap(store.attachments(of: note.id).first)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.resolve(saved).url)), sample)
        XCTAssertEqual(try store.note(note.id).blocks.compactMap(\.attachmentID), [saved.id])
        XCTAssertEqual(try store.note(note.id).blocks.first?.kind, .audio)
        let unrelated = root.appendingPathComponent("Outside.m4a")
        try sample.write(to: unrelated)
        services.finishMemo(unrelated, saved: true)
        XCTAssertEqual(try Data(contentsOf: unrelated), sample)
    }

    func testMemoSaveDenialPreservesOriginalEvenWhenCopySucceeded() async throws {
        let note = try store.createNote(in: nil)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        try FileManager.default.createDirectory(at: services.pendingMemos, withIntermediateDirectories: true)
        let file = services.pendingMemos.appendingPathComponent("Voice Memo.m4a")
        try Data("second sample".utf8).write(to: file)
        try store.db.exec("CREATE TRIGGER reject_draft BEFORE INSERT ON meta WHEN new.key GLOB 'draft:*' BEGIN SELECT RAISE(ABORT,'write failed'); END")
        try store.db.exec("CREATE TRIGGER deny_save BEFORE UPDATE ON items BEGIN SELECT RAISE(ABORT,'write failed'); END")
        await editor.addFiles([file], near: editor.textView.importAnchor(), name: "Voice Memo", mode: .copy, memo: file).value
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(store.attachments(of: note.id).isEmpty)
        XCTAssertFalse(services.flushForTransition())
        try store.db.exec("DROP TRIGGER reject_draft; DROP TRIGGER deny_save")
        editor.flush()
        XCTAssertEqual(store.attachments(of: note.id).count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(services.flushForTransition())
    }
}
