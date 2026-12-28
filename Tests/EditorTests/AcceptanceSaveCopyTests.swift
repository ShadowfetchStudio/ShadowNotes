import AppKit
import XCTest
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testReopeningEditedPreviewPreservesEditsAndShowsOriginal() async throws {
        let original = Data("Blue".utf8)
        let edited = Data("Gold".utf8)
        let attachment = try store.importData(original, filename: "Color.txt")
        let first = try XCTUnwrap(services.materialize(attachment))
        try edited.write(to: first)
        var delivered: [URL] = []
        await services.withPreparedFile(attachment) { delivered.append($0) }.value
        await services.withPreparedFile(attachment) { delivered.append($0) }.value
        XCTAssertNil(services.banner)
        let fresh = try XCTUnwrap(delivered.first)
        XCTAssertEqual(delivered, [fresh, fresh])
        XCTAssertEqual(try Data(contentsOf: fresh), original)
        XCTAssertEqual(try Data(contentsOf: first), edited)
        XCTAssertEqual(services.materialize(attachment), fresh)
    }

    func testConcurrentOpenAndRevealShareOneIndependentPreview() async throws {
        let bytes = Data(repeating: 79, count: 3 * 1024 * 1024)
        let attachment = try store.importData(bytes, filename: "Film.mov")
        let original = try XCTUnwrap(store.resolve(attachment).url)
        // A previous lifetime of this ID left a same-name preview.
        let old = store.paths.caches.appendingPathComponent("Open/\(attachment.id.uuidString)/Film.mov")
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: old)
        var delivered: [URL] = []
        let open = services.withPreparedFile(attachment) { delivered.append($0) }
        let reveal = services.withPreparedFile(attachment) { delivered.append($0) }
        XCTAssertTrue(delivered.isEmpty)
        XCTAssertEqual(services.exportJobs.count, 1)
        await open.value
        await reveal.value
        XCTAssertTrue(services.exportJobs.isEmpty)
        let preview = try XCTUnwrap(delivered.first)
        XCTAssertEqual(delivered, [preview, preview])
        XCTAssertEqual(preview.lastPathComponent, attachment.filename)
        XCTAssertNotEqual(preview, original)
        XCTAssertEqual(try Data(contentsOf: preview), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: preview.deletingLastPathComponent().path), [attachment.filename])
        let handle = try FileHandle(forWritingTo: preview)
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testCancelledOrInvalidatedPreparationCannotLaunchAndAllowsRetry() async throws {
        let attachment = try store.importData(Data("Map".utf8), filename: "Map.txt")
        let cancelled = services.withPreparedFile(attachment) { _ in XCTFail("Cancelled action ran") }
        let job = try XCTUnwrap(services.exportJobs.first)
        job.cancellation.value = true
        let invalidated = services.withPreparedFile(attachment) { _ in XCTFail("Obsolete action ran") }
        services.notifyAttachmentFileChanged(attachment.id)
        var opened: URL?
        let retry = services.withPreparedFile(attachment) { opened = $0 }
        await cancelled.value
        await invalidated.value
        await retry.value
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(opened)), Data("Map".utf8))
        XCTAssertTrue(services.exportJobs.isEmpty)
        XCTAssertNil(services.banner)
    }

    func testLinkedPreparationUsesOriginalAndReportsMissingFile() async throws {
        let original = root.appendingPathComponent("Reference.txt")
        try Data("Reference".utf8).write(to: original)
        let attachment = try store.importFile(at: original, mode: .link)
        var opened: URL?
        await services.withPreparedFile(attachment) { opened = $0 }.value
        XCTAssertEqual(opened?.resolvingSymlinksInPath(), original.resolvingSymlinksInPath())
        try FileManager.default.removeItem(at: original)
        await services.withPreparedFile(attachment) { _ in XCTFail("Missing file opened") }.value
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertTrue(services.exportJobs.isEmpty)
    }

    func testPeerRelinkDuringPreparationBlocksOldPathAndRetrySharesNewTarget() async throws {
        let first = root.appendingPathComponent("Reference.txt")
        let next = root.appendingPathComponent("Other/Reference.txt")
        try FileManager.default.createDirectory(at: next.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: first)
        try Data("new".utf8).write(to: next)
        let attachment = try store.importFile(at: first, mode: .link)
        let peer = try Store(paths: store.paths)
        defer { peer.close() }
        let stale = services.withPreparedFile(attachment, prepare: { item, library, cancel in
            let prepared = try AppServices.prepareFile(item, store: library, cancellation: cancel)
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(prepared.resolvingSymlinksInPath(), first.resolvingSymlinksInPath())
            try peer.relink(item.id, to: next)
            return prepared
        }) { _ in XCTFail("The earlier link must not open") }
        await stale.value
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(services.attachmentRevision(for: attachment.id), 0)
        let start = DispatchTime.now().uptimeNanoseconds
        var delivered: [URL] = []
        let open = services.withPreparedFile(attachment) { delivered.append($0.resolvingSymlinksInPath()) }
        let reveal = services.withPreparedFile(attachment) { delivered.append($0.resolvingSymlinksInPath()) }
        XCTAssertEqual(services.exportJobs.count, 1)
        await open.value
        await reveal.value
        print("Peer relink shared retry ms", Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        XCTAssertEqual(delivered, Array(repeating: next.resolvingSymlinksInPath(), count: 2))
        XCTAssertTrue(services.exportJobs.isEmpty)
    }

    func testFileExportPreservesACompetingSaveAndProtectsWorkspace() throws {
        let dest = root.appendingPathComponent("Competing.pdf")
        let newer = Data("second writer".utf8)
        XCTAssertThrowsError(try SingleFileExport.write(to: dest) { staged in
            try Data("staged".utf8).write(to: staged)
            try newer.write(to: dest)
        })
        XCTAssertEqual(try Data(contentsOf: dest), newer)
        XCTAssertThrowsError(try SingleFileExport.checkDestination(store.paths.database, outside: store.paths))
        let alias = root.appendingPathComponent("Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: store.paths.objects)
        XCTAssertThrowsError(try SingleFileExport.checkDestination(alias.appendingPathComponent("file"), outside: store.paths))
        XCTAssertNoThrow(try SingleFileExport.checkDestination(dest, outside: store.paths))
    }

    func testSaveCopyCannotRemoveOriginalWhenDestinationIsSameFile() throws {
        let original = root.appendingPathComponent("Map.png")
        let bytes = Data("irreplaceable fixture".utf8)
        try bytes.write(to: original)
        XCTAssertThrowsError(try AppServices.saveCopy(original, to: original))
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testSaveCopyFailureKeepsEarlierDestinationAndItsMetadata() throws {
        let dest = root.appendingPathComponent("Previous.png")
        let prior = Data("earlier edition".utf8)
        try prior.write(to: dest)
        let before = try dest.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let source = root.appendingPathComponent("Moved.png")
        XCTAssertThrowsError(try AppServices.saveCopy(source, to: dest))
        XCTAssertEqual(try Data(contentsOf: dest), prior)
        XCTAssertEqual(try dest.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, before)
    }

    func testSaveCopyRefusesDirectoryAndSymlinkDestinations() throws {
        let source = root.appendingPathComponent("Source.txt")
        try Data("new".utf8).write(to: source)
        let destination = root.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let child = destination.appendingPathComponent("Keep.txt")
        try Data("preserved".utf8).write(to: child)
        let link = root.appendingPathComponent("Alias.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: child)
        XCTAssertThrowsError(try AppServices.saveCopy(source, to: link))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), child.path)
        XCTAssertThrowsError(try AppServices.saveCopy(source, to: destination))
        XCTAssertEqual(try Data(contentsOf: child), Data("preserved".utf8))
    }

    func testSaveCopyCancellationOrChangedSourceKeepsEarlierFileAndCleansStaging() throws {
        let source = root.appendingPathComponent("Big.bin")
        let bytes = Data(repeating: 71, count: 3 * 1024 * 1024)
        try bytes.write(to: source)
        let dest = root.appendingPathComponent("Existing.bin")
        let prior = Data("independent".utf8)
        try prior.write(to: dest)
        let expected = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        var checks = 0
        XCTAssertThrowsError(try AppServices.saveCopy(source, to: dest, cancelled: { checks += 1; return checks >= 2 }))
        XCTAssertEqual(try Data(contentsOf: dest), prior)
        XCTAssertThrowsError(try AppServices.saveCopy(source, to: dest, checksum: String(repeating: "0", count: 64)))
        XCTAssertEqual(try Data(contentsOf: dest), prior)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), expected)
        try AppServices.saveCopy(source, to: dest)
        XCTAssertEqual(try Data(contentsOf: dest), bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }
}
