import XCTest
import Compression
import zlib
@testable import ShadowNotesCore
@testable import ShadowNotesStorage

final class CrucibleStorageTests: XCTestCase {
    private var root: URL!
    private var store: Store!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sn-crucible-storage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try Store(paths: WorkspacePaths(root: root))
    }

    override func tearDownWithError() throws {
        store?.close()
        store = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - Minimal ZIP writer for adversarial archive tests

    private struct RawZipEntry {
        var localName: String
        var centralName: String?
        var data: Data
        var compress: Bool = false
        var externalAttr: UInt32 = 0o100644 << 16
        var spoofUncompressedSize: UInt32?
    }

    private func buildZip(_ entries: [RawZipEntry]) -> Data {
        func u16(_ v: UInt16) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 2) }
        func u32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }
        var out = Data()
        var central = Data()
        for e in entries {
            let localOffset = UInt32(out.count)
            let localNameBytes = Data(e.localName.utf8)
            let centralNameBytes = Data((e.centralName ?? e.localName).utf8)
            let crc = e.data.withUnsafeBytes { raw -> UInt32 in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: Bytef.self) else { return 0 }
                return UInt32(crc32(0, base, uInt(raw.count)))
            }
            let payload: Data
            let method: UInt16
            if e.compress {
                var dst = [UInt8](repeating: 0, count: max(e.data.count + 1024, 1024))
                let written = e.data.withUnsafeBytes { raw -> Int in
                    guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                    return compression_encode_buffer(&dst, dst.count, src, raw.count, nil, COMPRESSION_ZLIB)
                }
                payload = Data(dst.prefix(written))
                method = 8
            } else {
                payload = e.data
                method = 0
            }
            let uncompSize = e.spoofUncompressedSize ?? UInt32(e.data.count)
            let compSize = UInt32(payload.count)

            out.append(u32(0x04034b50))
            out.append(u16(20))
            out.append(u16(0))
            out.append(u16(method))
            out.append(u16(0)); out.append(u16(0))
            out.append(u32(crc))
            out.append(u32(compSize))
            out.append(u32(uncompSize))
            out.append(u16(UInt16(localNameBytes.count)))
            out.append(u16(0))
            out.append(localNameBytes)
            out.append(payload)

            central.append(u32(0x02014b50))
            central.append(u16((3 << 8) | 20))   // UNIX creator
            central.append(u16(20))
            central.append(u16(0))
            central.append(u16(method))
            central.append(u16(0)); central.append(u16(0))
            central.append(u32(crc))
            central.append(u32(compSize))
            central.append(u32(uncompSize))
            central.append(u16(UInt16(centralNameBytes.count)))
            central.append(u16(0)); central.append(u16(0)); central.append(u16(0)); central.append(u16(0))
            central.append(u32(e.externalAttr))
            central.append(u32(localOffset))
            central.append(centralNameBytes)
        }
        let cdOffset = UInt32(out.count)
        let cdSize = UInt32(central.count)
        out.append(central)
        out.append(u32(0x06054b50))
        out.append(u16(0)); out.append(u16(0))
        out.append(u16(UInt16(entries.count))); out.append(u16(UInt16(entries.count)))
        out.append(u32(cdSize))
        out.append(u32(cdOffset))
        out.append(u16(0))
        return out
    }

    func testBackupZipPermissionsAreOwnerOnly() throws {
        _ = try store.createNote(in: nil, title: "Private Backup", blocks: [ContentBlock(.paragraph, "secret")])
        let zip = root.appendingPathComponent("backup.zip")
        _ = try store.exportArchive(to: zip)
        var st = stat()
        XCTAssertEqual(stat(zip.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o077, 0, "exported backup ZIP must be 0600, not world-readable")
    }

    func testBackupArchiveRejectsSymlinkTraversalLocalMismatchAndForgedSize() throws {
        // 1. Symlink entry
        let symZip = root.appendingPathComponent("symlink.zip")
        try buildZip([RawZipEntry(localName: "manifest.json", data: Data("/etc/passwd".utf8), externalAttr: 0o120777 << 16)]).write(to: symZip)
        XCTAssertThrowsError(try store.importArchive(from: symZip)) { err in
            XCTAssertEqual((err as? StorageError)?.code, "archive_unsafe")
        }

        // 2. Path traversal entry
        let travZip = root.appendingPathComponent("trav.zip")
        try buildZip([RawZipEntry(localName: "../escape.json", data: Data("{}".utf8))]).write(to: travZip)
        XCTAssertThrowsError(try store.importArchive(from: travZip)) { err in
            XCTAssertEqual((err as? StorageError)?.code, "archive_unsafe")
        }

        // 3. Central-vs-Local header name differential
        let diffZip = root.appendingPathComponent("diff.zip")
        try buildZip([RawZipEntry(localName: "../evil.json", centralName: "manifest.json", data: Data("{}".utf8))]).write(to: diffZip)
        XCTAssertThrowsError(try store.importArchive(from: diffZip))

        // 4. Forged uncompressed size (declared 32 bytes, actually inflates to 2 MB of zeros)
        let bombZip = root.appendingPathComponent("bomb.zip")
        try buildZip([RawZipEntry(localName: "manifest.json", data: Data(repeating: 0x41, count: 2 * 1024 * 1024), compress: true, spoofUncompressedSize: 32)]).write(to: bombZip)
        XCTAssertThrowsError(try store.importArchive(from: bombZip))
    }

    func testBackupFilenameWithGlobCharactersRoundTrips() throws {
        let attachment = try store.importData(Data("bracket-payload".utf8), filename: "photo[1].txt")
        _ = try store.createNote(in: nil, title: "Brackets", blocks: [ContentBlock(kind: .file, attachmentID: attachment.id)])
        let zip = root.appendingPathComponent("brackets.zip")
        _ = try store.exportArchive(to: zip)

        let freshRoot = root.appendingPathComponent("fresh-brackets", isDirectory: true)
        let fresh = try Store(paths: WorkspacePaths(root: freshRoot))
        defer { fresh.close() }
        let summary = try fresh.importArchive(from: zip)
        XCTAssertEqual(summary.notes, 1)
        XCTAssertEqual(summary.attachments, 1)
    }

    func testImportArchiveKeepBothHandlesSecondBlockCollisionAndAttachmentUUIDMismatchAndReplaceKindMismatch() throws {
        let b1 = ContentBlock(.paragraph, "first")
        let b2 = ContentBlock(.paragraph, "second")
        let attA = try store.importData(Data("content-A".utf8), filename: "a.txt")
        let note = try store.createNote(in: nil, title: "Orig", blocks: [b1, b2, ContentBlock(kind: .file, attachmentID: attA.id)])
        let zip = root.appendingPathComponent("round.zip")
        _ = try store.exportArchive(to: zip)

        // Second workspace has an existing note reusing b2.id (second block!) and same attachment UUID with different bytes.
        let otherRoot = root.appendingPathComponent("other", isDirectory: true)
        let other = try Store(paths: WorkspacePaths(root: otherRoot))
        defer { other.close() }
        _ = try other.createNote(in: nil, title: "Existing", blocks: [ContentBlock(.paragraph, "other"), ContentBlock(id: b2.id, kind: .paragraph, runs: [InlineRun("collide")])])
        // Also test keepBoth importing the archive directly into the SAME store (blocks[0], blocks[1], and attachment all collide).
        let kept = try store.importArchive(from: zip, collisions: .keepBoth)
        XCTAssertEqual(kept.notes, 1)
        XCTAssertEqual(kept.duplicated, 1)
        let importedOther = try other.importArchive(from: zip, collisions: .keepBoth)
        XCTAssertEqual(importedOther.notes, 1)

        // Replace kind mismatch: archive has a note with `note.id`, target workspace has a BOARD with `note.id`.
        let mismatchRoot = root.appendingPathComponent("mismatch", isDirectory: true)
        let mismatch = try Store(paths: WorkspacePaths(root: mismatchRoot))
        defer { mismatch.close() }
        let board = try mismatch.createBoard(in: nil, title: "Existing Board")
        // Export board, then tamper or reuse ID by exporting note and swapping id in manifest? Simpler: export board, change kind in backup zip's items.json, re-verify?
        // Actually even cleaner: export note -> import into mismatch -> convert mismatch's item row kind to 'board' -> try .replace import!
        _ = try mismatch.importArchive(from: zip)
        _ = board
        try mismatch.db.run("UPDATE items SET kind = 'board' WHERE id = ?", [note.id.uuidString])
        XCTAssertThrowsError(try mismatch.importArchive(from: zip, collisions: .replace)) { err in
            XCTAssertEqual((err as? StorageError)?.code, "invalid_state")
        }
    }

    func testCreateNoteWithTagsAndAttachmentIndexesAttachmentTextImmediately() throws {
        let att = try store.importData(Data("hello".utf8), filename: "needle.txt")
        store.setExtractedText("bioluminescent squid", status: .done, for: att.id)
        let note = try store.createNote(in: nil, title: "Marine", blocks: [ContentBlock(kind: .file, attachmentID: att.id)], tags: ["ocean"])
        let hits = store.search(SearchQuery(text: "bioluminescent"))
        XCTAssertEqual(hits.map(\.item.id), [note.id])
    }

    func testDeleteNotebookRemovesTrashedItemsFromSearchIndex() throws {
        let nb = try store.createNotebook(name: "Temp")
        _ = try store.createNote(in: nb.id, title: "Ephemeral", blocks: [ContentBlock(.paragraph, "quasar_unique_token")])
        XCTAssertEqual(store.search(SearchQuery(text: "quasar_unique_token")).count, 1)
        try store.deleteNotebook(nb.id)
        XCTAssertEqual(store.search(SearchQuery(text: "quasar_unique_token")).count, 0)
        XCTAssertEqual(store.indexedItemCount, 0)
    }

    func testStoreCloseUnderConcurrentSearchesDoesNotCrash() throws {
        for i in 0..<40 {
            _ = try store.createNote(in: nil, title: "Note \(i)", blocks: [ContentBlock(.paragraph, "concurrent harbor token \(i)")])
        }
        let group = DispatchGroup()
        let activeStore = store!
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for _ in 0..<30 { _ = activeStore.search(SearchQuery(text: "harbor")) }
                group.leave()
            }
        }
        Thread.sleep(forTimeInterval: 0.01)
        activeStore.close()
        group.wait()
        // Closing twice is also safe.
        activeStore.close()
    }

    func testDraftRecoveryRecoversWhenPIDMatchesButProcessStartTimeDiffers() throws {
        let fakeDraft: [String: Any] = [
            "process": Int(getpid()),
            "processStartSec": 12345,   // Different start time than current process -> simulates OS PID reuse!
            "processStartUsec": 0,
            "noteID": UUID().uuidString,
            "title": "PID Reused Draft",
            "blocks": [],
        ]
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: fakeDraft), as: UTF8.self)
        try store.db.run("INSERT OR REPLACE INTO meta(key,value) VALUES(?,?)", ["draft:" + UUID().uuidString, encoded])

        let result = try store.recoverInterruptedDrafts()
        XCTAssertEqual(result.recovered.count, 1, "draft with reused PID but different start time must be recovered")
        XCTAssertEqual(store.item(result.recovered[0])?.title, "PID Reused Draft")
    }

    func testCollectGarbagePreservesConflictProposalAttachments() throws {
        let old = Date().addingTimeInterval(-30 * 86_400)
        let (client, _) = try store.createAgentClient(AgentClient(name: "A", preset: .test, permission: .propose))
        let att = try store.importData(Data("precious-conflict-file".utf8), filename: "keep.txt")
        let note = try store.createNote(in: nil, title: "Target", blocks: [ContentBlock(.paragraph, "v1")])
        let prop = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .attachment, targetItemID: note.id, payload: ProposalPayload(attachmentID: att.id, filename: "keep.txt")))
        store.trashItems([note.id])
        XCTAssertThrowsError(try store.acceptProposal(prop.id))
        XCTAssertEqual(store.proposal(prop.id)?.status, .conflict)

        // Backdate attachment creation so it would be eligible for GC if unreferenced.
        try store.db.run("UPDATE attachments SET created_at = ?", [old.timeIntervalSince1970])
        _ = store.collectGarbage(retention: 86_400)
        XCTAssertNotNil(store.attachment(att.id), "attachment referenced by conflict proposal must not be garbage-collected")
    }

    func testRelinkRejectsNonRegularFileAndResetsOCRStatus() throws {
        let orig = root.appendingPathComponent("orig.txt")
        let replacement = root.appendingPathComponent("replacement.txt")
        let dir = root.appendingPathComponent("not-a-file", isDirectory: true)
        try Data("original text".utf8).write(to: orig)
        try Data("replacement text".utf8).write(to: replacement)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let att = try store.importFile(at: orig, mode: .link)
        store.setExtractedText("original text", status: .done, for: att.id)
        XCTAssertThrowsError(try store.relink(att.id, to: dir)) { err in
            XCTAssertEqual((err as? StorageError)?.code, "unsupported_file")
        }

        try store.relink(att.id, to: replacement)
        let updated = try XCTUnwrap(store.attachment(att.id))
        XCTAssertEqual(updated.textStatus, .none, "relink must reset OCR/text extraction status")
        XCTAssertNil(updated.extractedText)
    }

    func testPurgeCachesRemovesOpenMaterializedDirectory() throws {
        let openFile = store.paths.caches.appendingPathComponent("Open/\(UUID().uuidString)/doc.txt")
        try FileManager.default.createDirectory(at: openFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("cached".utf8).write(to: openFile)
        store.purgeCaches()
        XCTAssertFalse(FileManager.default.fileExists(atPath: openFile.path))
    }

    func testQuickIntegrityCheckPassesHealthyWorkspace() throws {
        _ = try store.createNote(in: nil, title: "OK", blocks: [ContentBlock(.paragraph, "healthy")])
        XCTAssertNil(store.quickIntegrityProblem())
    }
}
