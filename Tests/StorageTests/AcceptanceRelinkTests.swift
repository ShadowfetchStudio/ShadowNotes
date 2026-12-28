import AppKit
import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesMedia

final class AcceptanceRelinkTests: StoreTestCase {
    func testRelinkDuringConversionNeverOverwritesTheNewTarget() throws {
        let first = try tempFile("First.txt", Data(repeating: 44, count: 2 * 1024 * 1024))
        let next = try tempFile("New.txt", Data("Latest target".utf8))
        let a = try store.importFile(at: first, mode: .link)
        let other = try Store(paths: store.paths)
        defer { other.close() }
        var changed = false
        XCTAssertThrowsError(try store.convertLinkedToCopied(a.id, progress: { progress in
            if progress > 0, !changed {
                do { try other.relink(a.id, to: next); changed = true }
                catch { XCTFail("The competing link must succeed: \(error)") }
            }
        }))
        XCTAssertTrue(changed)
        try reopen()
        let current = try XCTUnwrap(store.attachment(a.id))
        XCTAssertEqual(current.storage, .linked)
        XCTAssertEqual(store.resolve(current).url?.lastPathComponent, next.lastPathComponent)
        XCTAssertEqual(try store.db.scalarInt("SELECT count(*) FROM attachments"), 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.staging.path).isEmpty)
        let objects = FileManager.default.enumerator(at: store.paths.objects, includingPropertiesForKeys: nil)
        XCTAssertFalse((objects?.allObjects as? [URL] ?? []).contains { $0.lastPathComponent.count == 64 })
        try store.convertLinkedToCopied(a.id)
        let committed = try XCTUnwrap(store.attachment(a.id))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.resolve(committed).url)), Data("Latest target".utf8))
    }

    func testIncompatibleRelinkPreservesOriginalMediaKindAndData() throws {
        let first = try tempFile("Original.txt", Data("Transcript".utf8))
        let other = try tempFile("Photo.png", Data([137, 80, 78, 71, 13, 10, 26, 10]))
        let a = try store.importFile(at: first, mode: .link)
        XCTAssertThrowsError(try store.relink(a.id, to: other))
        let current = try XCTUnwrap(store.attachment(a.id))
        XCTAssertEqual(current.category, .text)
        XCTAssertEqual(store.resolve(current).url?.lastPathComponent, first.lastPathComponent)
    }

    func testObsoleteThumbnailCannotReachWaitersAfterRelink() async throws {
        let first = try tempFile("First.png", Data([137, 80, 78, 71, 13, 10, 26, 10]))
        let second = try tempFile("Second.png", Data([137, 80, 78, 71, 13, 10, 26, 10]))
        let a = try store.importFile(at: first, mode: .link)
        let waiting = expectation(description: "First decode started")
        let resume = DispatchSemaphore(value: 0)
        let service = ThumbnailService(store: store) { url, _, _ in
            let old = url.lastPathComponent == first.lastPathComponent
            if old {
                waiting.fulfill()
                guard resume.wait(timeout: .now() + 8) == .success else { return nil }
            }
            return CGContext(data: nil, width: old ? 37 : 81, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        }
        let firstTask = Task { await service.thumbnail(for: a) }
        await fulfillment(of: [waiting], timeout: 4)
        try store.relink(a.id, to: second)
        service.invalidate(a.id)
        let current = try XCTUnwrap(store.attachment(a.id))
        let next = Task { await service.thumbnail(for: current) }
        resume.signal()
        let stale = await firstTask.value
        let refreshed = await next.value
        XCTAssertNil(stale, "An invalidated render must not be displayed even by its original waiter.")
        XCTAssertEqual(refreshed?.size.width, 81)
        let hit = await service.thumbnail(for: current)
        XCTAssertEqual(hit?.size.width, 81)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.thumbnails.path).allSatisfy { !$0.hasSuffix(".tmp") })
    }
}
