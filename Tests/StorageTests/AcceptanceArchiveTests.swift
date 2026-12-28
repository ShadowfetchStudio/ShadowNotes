import XCTest
import ShadowNotesCore
@testable import ShadowNotesStorage

final class AcceptanceArchiveTests: StoreTestCase {
    func testReplacingAnEditedBoardPreservesItsConnectedLayoutInAPrivateNotebook() throws {
        let room = try store.createNotebook(name: "Team")
        let original = BoardNode(x: 5, y: 1, text: "At backup")
        let board = try store.createBoard(in: room.id, title: "Map", document: BoardDocument(nodes: [original]))
        let archive = root.appendingPathComponent("map.zip")
        try store.exportArchive(to: archive)
        let image = try store.importData(Self.pngData, filename: "clearing.png")
        let second = BoardNode(kind: .image, x: -270, y: 301, attachmentID: image.id)
        var modified = original
        modified.text = "New plan"
        modified.x = 718
        let arrow = BoardEdge(from: second.id, to: modified.id, label: "path", directed: false)
        let viewport = BoardViewport(x: -40, y: 388, zoom: 1.35)
        try store.applyBoardChange(BoardChange(upsertNodes: [modified, second], upsertEdges: [arrow]), to: board.id)
        store.saveViewport(viewport, for: board.id)
        try store.setTags(["ideas"], for: board.id)
        let decoy = try store.createNotebook(name: "Recovered Drafts")
        let restored = try store.importArchive(from: archive, collisions: .replace)
        XCTAssertEqual(restored.preservedBoards, 1)
        try reopen()
        XCTAssertEqual(try store.board(board.id).document.nodes, [original])
        let kept = try XCTUnwrap(store.items(in: .boards).first { $0.id != board.id }, "Save a restorable copy before replacing a board")
        let book = try XCTUnwrap(kept.notebookID)
        XCTAssertNotEqual(book, room.id)
        XCTAssertNotEqual(book, decoy.id)
        XCTAssertEqual(store.notebook(book)?.name, "Recovered Drafts")
        XCTAssertEqual(kept.tags, ["ideas"])
        let saved = try store.board(kept.id).document
        let plan = try XCTUnwrap(saved.nodes.first { $0.text == "New plan" })
        let photo = try XCTUnwrap(saved.nodes.first { $0.attachmentID == image.id })
        XCTAssertEqual(plan.x, 718)
        XCTAssertEqual(photo.y, 301)
        XCTAssertEqual(saved.viewport, viewport)
        XCTAssertNotEqual(plan.id, original.id)
        XCTAssertEqual(saved.edges.count, 1)
        XCTAssertEqual(saved.edges.first?.from, photo.id)
        XCTAssertEqual(saved.edges.first?.to, plan.id)
        XCTAssertEqual(saved.edges.first?.label, "path")
        XCTAssertEqual(saved.edges.first?.directed, false)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.resolve(image).url)), Self.pngData)
        let retry = try store.importArchive(from: archive, collisions: .replace)
        XCTAssertEqual(retry.preservedBoards, 0)
        XCTAssertEqual(store.items(in: .boards).count, 2, "An unchanged restore must not multiply recovery copies")
        XCTAssertNil(store.integrityProblem())
    }

    func testFailedBoardReplacementRollsBackTheRecoveryCopyAndLeavesTrashPrivate() throws {
        let board = try store.createBoard(in: nil, title: "Map")
        let archive = root.appendingPathComponent("restore.zip")
        try store.exportArchive(to: archive)
        let node = BoardNode(x: 34, y: -30, text: "Discarded location")
        try store.applyBoardChange(BoardChange(upsertNodes: [node]), to: board.id)
        try store.changeItems([board.id], action: .trash)
        try store.db.run("""
            CREATE TRIGGER stop_restore BEFORE DELETE ON items WHEN OLD.id = '\(board.id.uuidString)'
            BEGIN SELECT RAISE(ABORT, 'synthetic failure replacing item'); END
            """)
        XCTAssertThrowsError(try store.importArchive(from: archive, collisions: .replace))
        XCTAssertTrue(store.notebooks().isEmpty)
        XCTAssertEqual(store.items(in: .trash).map(\.id), [board.id])
        XCTAssertEqual(try store.board(board.id).document.nodes, [node])
        try store.db.run("DROP TRIGGER stop_restore")
        let restored = try store.importArchive(from: archive, collisions: .replace)
        XCTAssertEqual(restored.preservedBoards, 1)
        try reopen()
        XCTAssertEqual(store.items(in: .boards).map(\.id), [board.id])
        let previous = try XCTUnwrap(store.items(in: .trash).first)
        XCTAssertNotEqual(previous.id, board.id)
        XCTAssertEqual(try store.board(previous.id).document.nodes.first?.text, node.text)
        XCTAssertTrue(store.search(SearchQuery(text: "Discarded location")).isEmpty)
    }

    func testKeepBothRestoresInternalRelationshipsWithinTheCopy() throws {
        let target = try store.createNote(in: nil, title: "Target")
        let link = ItemLink.url(for: target.id)
        let reference = try store.createNote(in: nil, title: "Source", blocks: [
            ContentBlock(runs: [InlineRun("Custom label", link: link)]),
            ContentBlock(kind: .link, url: link, linkTitle: "Target")])
        let card = BoardNode(kind: .noteRef, x: 20, y: 24, targetItemID: reference.id)
        let web = BoardNode(kind: .link, x: 240, y: 24, url: link)
        let board = try store.createBoard(in: nil, title: "Board", document: BoardDocument(nodes: [card,web], edges: [BoardEdge(from: card.id, to: web.id)]))
        let archive = root.appendingPathComponent("copy.zip")
        try store.exportArchive(to: archive)
        try store.renameItem(target.id, to: "Newer version")
        let result = try store.importArchive(from: archive, collisions: .keepBoth)
        XCTAssertEqual(result.duplicated, 3)
        try reopen()
        let restoredTarget = try XCTUnwrap(store.items(in: .allNotes).first { $0.title == "Target (restored)" })
        let restoredSource = try XCTUnwrap(store.items(in: .allNotes).first { $0.title == "Source (restored)" })
        let restoredBoard = try XCTUnwrap(store.items(in: .boards).first { $0.id != board.id })
        let blocks = try store.note(restoredSource.id).blocks
        XCTAssertEqual(blocks.first?.runs.first?.text, "Custom label")
        XCTAssertEqual(blocks.first?.runs.first?.link, ItemLink.url(for: restoredTarget.id))
        XCTAssertEqual(blocks.last?.url, ItemLink.url(for: restoredTarget.id))
        let doc = try store.board(restoredBoard.id).document
        XCTAssertEqual(doc.nodes.first?.targetItemID, restoredSource.id)
        XCTAssertEqual(doc.nodes.last?.url, ItemLink.url(for: restoredTarget.id))
        XCTAssertEqual(doc.edges.first?.from, doc.nodes.first?.id)
        XCTAssertEqual(doc.edges.first?.to, doc.nodes.last?.id)
        XCTAssertNotEqual(doc.nodes.first?.id, card.id)
        XCTAssertEqual(try store.note(reference.id).blocks.last?.url, link)
        XCTAssertEqual(store.item(target.id)?.title, "Newer version")
    }

    func testLinkedExtractedTextRestoresWithoutOriginalAndHonorsLocalImagePreference() throws {
        try store.setImageTextEnabled(true)
        let file = try store.importFile(at: tempFile("linked.txt", Data("orchardtext".utf8)), mode: .link)
        let image = try store.importFile(at: tempFile("picture.png", Self.pngData), mode: .link)
        let note = try store.createNote(in: nil, blocks: [ContentBlock(kind: .file, attachmentID: file.id),
                                                         ContentBlock(kind: .image, attachmentID: image.id)])
        XCTAssertTrue(store.setExtractedText("orchardtext", status: .done, for: file.id))
        XCTAssertTrue(store.setExtractedText("orchardimage", status: .done, for: image.id))
        let zip = root.appendingPathComponent("indexed.zip")
        try store.exportArchive(to: zip)
        for enabled in [false, true] {
            let target = try Store(root: root.appendingPathComponent(UUID().uuidString))
            defer { target.close() }
            try target.setImageTextEnabled(enabled)
            try target.importArchive(from: zip)
            for id in [file.id, image.id] { XCTAssertNil(target.resolve(try XCTUnwrap(target.attachment(id))).url) }
            XCTAssertEqual(target.search(SearchQuery(text: "orchardtext")).map(\.id), [note.id])
            XCTAssertEqual(target.search(SearchQuery(text: "orchardimage")).map(\.id), enabled ? [note.id] : [])
        }
    }

    func testRestoredLinkedFileNeverReusesLocalBookmarkOrExposesItsContents() throws {
        let source = try tempFile("source.txt", Data("Original".utf8))
        let file = try store.importFile(at: source, mode: .link)
        let note = try store.createNote(in: nil, title: "Linked", blocks: [ContentBlock(kind: .file, attachmentID: file.id)])
        let zip = root.appendingPathComponent("link.zip")
        try store.exportArchive(to: zip)
        try Data("Private replacement".utf8).write(to: source)
        let result = try store.importArchive(from: zip, collisions: .keepBoth)
        XCTAssertEqual(result.missingMedia, ["source.txt"])
        let copy = try XCTUnwrap(store.items(in: .allNotes).first { $0.id != note.id })
        let id = try XCTUnwrap(store.note(copy.id).blocks.first?.attachmentID)
        XCTAssertNotEqual(id, file.id)
        XCTAssertNil(store.resolve(try XCTUnwrap(store.attachment(id))).url)
        XCTAssertNotNil(store.resolve(file).url)
        try store.relink(id, to: source)
        XCTAssertNotNil(store.resolve(try XCTUnwrap(store.attachment(id))).url)
    }

    func testSameSizeDamageIsDetectedAndRestoringCanRetryCleanly() throws {
        let image = try store.importData(Self.pngData, filename: "pixel.png")
        let note = try store.createNote(in: nil, title: "Picture", blocks: [ContentBlock(kind: .image, attachmentID: image.id)])
        let zip = root.appendingPathComponent("images.zip")
        try store.exportArchive(to: zip)
        let kept = try Data(contentsOf: zip)
        let object = try XCTUnwrap(store.resolve(image).url)
        let changed = Data(repeating: 0x41, count: Self.pngData.count)
        try changed.write(to: object)
        XCTAssertThrowsError(try store.exportArchive(to: zip))
        XCTAssertEqual(try Data(contentsOf: zip), kept)
        XCTAssertThrowsError(try store.importArchive(from: zip, collisions: .replace))
        XCTAssertEqual(store.item(note.id)?.title, "Picture")
        XCTAssertEqual(try Data(contentsOf: object), changed)
        let other = try Store(root: root.appendingPathComponent("retry"))
        defer { other.close() }
        try other.importArchive(from: zip)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(other.resolve(image).url)), Self.pngData)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: other.paths.staging.path).isEmpty)
    }

    func testSharedWorkspaceDoesNotRemoveOtherWritersInProgressCopy() throws {
        let source = try tempFile("stream.bin", Data(repeating: 7, count: 4_000_000))
        var reopened = false
        let file = try store.importFile(at: source, progress: { progress in
            if progress > 0 && progress < 1 && !reopened {
                reopened = true
                do { try Store(paths: self.store.paths).close() }
                catch { XCTFail("Second reader could not open the fixture \(error)") }
            }
        })
        XCTAssertTrue(reopened)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.resolve(file).url)), try Data(contentsOf: source))
    }

    func testMissingMediaCannotMasqueradeAsPortableMarkdown() throws {
        let source = try tempFile("linked.png", Self.pngData)
        let file = try store.importFile(at: source, mode: .link)
        let note = try store.createNote(in: nil, title: "Paper", blocks: [ContentBlock(kind: .image, attachmentID: file.id)])
        try FileManager.default.removeItem(at: source)
        let destination = root.appendingPathComponent("out")
        XCTAssertThrowsError(try store.exportNotes([note.id], to: destination, format: .markdown))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("Paper.md").path))
    }

    func testFailedBatchExportLeavesNoPartialNotesOrCopiedFiles() throws {
        let image = try store.importFile(at: tempFile("photo(1).png", Self.pngData))
        let source = try tempFile("missing.png", Self.pngData)
        let link = try store.importFile(at: source, mode: .link)
        let first = try store.createNote(in: nil, title: "Paper", blocks: [ContentBlock(kind: .image, attachmentID: image.id)])
        let last = try store.createNote(in: nil, title: "Diary", blocks: [ContentBlock(kind: .image, attachmentID: link.id)])
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        let own = out.appendingPathComponent("Paper.md")
        try Data("unchanged".utf8).write(to: own)
        try FileManager.default.removeItem(at: source)
        XCTAssertThrowsError(try store.exportNotes([first.id, last.id], to: out, format: .markdown))
        XCTAssertEqual(try Data(contentsOf: own), Data("unchanged".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), ["Paper.md"])
        try Self.pngData.write(to: source)
        let urls = try store.exportNotes([first.id, last.id], to: out, format: .markdown)
        XCTAssertEqual(urls.map(\.lastPathComponent), ["Paper 2.md", "Diary.md"])
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("attachments/photo(1).png")), Self.pngData)
        XCTAssertTrue(try String(contentsOf: urls[0], encoding: .utf8).contains("photo%281%29.png"))
    }

    func testPlainBoardExportIsAnOutlineWithoutMarkdownSyntax() throws {
        let a = BoardNode(x: 0, y: 0, text: "Head")
        let b = BoardNode(x: 200, y: 0, text: "Leaf")
        let doc = BoardDocument(nodes: [a, b], edges: [BoardEdge(from: a.id, to: b.id, label: "leads to")])
        let board = try store.createBoard(in: nil, title: "Places", document: doc)
        let out = root.appendingPathComponent("out")
        let url = try XCTUnwrap(store.exportNotes([board.id], to: out, format: .plainText).first)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(url.pathExtension, "txt")
        XCTAssertTrue(text.hasPrefix("Places\n"))
        XCTAssertTrue(text.contains("Head"))
        XCTAssertTrue(text.contains("Leaf"))
        XCTAssertTrue(text.contains("leads to"))
        XCTAssertFalse(text.contains("# Places"))
    }

    func testCancelledPortableCopyCanBeRestartedWithoutResidue() throws {
        let data = Data(repeating: 84, count: (5 << 20) + 3)
        let image = try store.importFile(at: tempFile("lake.bin", data))
        let note = try store.createNote(in: nil, title: "Lake", blocks: [ContentBlock(kind: .file, attachmentID: image.id)])
        let out = root.appendingPathComponent("out")
        var sawPartial = false
        XCTAssertThrowsError(try store.exportNotes([note.id], to: out, format: .markdown, isCancelled: {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: out.path),
                  let folder = names.first(where: { $0.hasSuffix(".partial") }) else { return false }
            let path = out.appendingPathComponent(folder + "/attachments/lake.bin").path
            let count = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
            sawPartial = count > 0 && count < data.count
            return sawPartial
        })) { XCTAssertEqual(($0 as? StorageError)?.code, "cancelled") }
        XCTAssertTrue(sawPartial)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [])
        XCTAssertEqual(try store.exportNotes([note.id], to: out, format: .markdown).count, 1)
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("attachments/lake.bin")), data)
    }

    func testCancelledLinkAndChangedSourceLeaveNothingBehind() throws {
        let url = try tempFile("live.mov", Data(repeating: 23, count: 3 << 20))
        XCTAssertThrowsError(try store.importFile(at: url, mode: .link, isCancelled: { true })) {
            XCTAssertEqual(($0 as? StorageError)?.code, "cancelled")
        }
        var truncated = false
        XCTAssertThrowsError(try store.importFile(at: url, progress: { fraction in
            if !truncated, fraction > 0, fraction < 1 {
                truncated = true
                do {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    try handle.truncate(atOffset: 17)
                } catch { XCTFail("Failed to truncate fixture \(error)") }
            }
        })) { XCTAssertEqual(($0 as? StorageError)?.code, "source_changed") }
        XCTAssertTrue(truncated)
        XCTAssertEqual(store.storageUsage().attachmentCount, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.staging.path).isEmpty)
    }

    func testRepeatedPasteVerifiesTheStoredObjectWithoutNeedingAnotherStagedCopy() throws {
        let first = try store.importData(Self.pngData, filename: "a.png")
        let fm = FileManager.default
        let staging = store.paths.staging.path
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: staging)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging) }

        XCTAssertThrowsError(try store.importData(Data("new".utf8), filename: "new.txt"))
        let second = try store.importData(Self.pngData, filename: "b.png")
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(second.filename, "b.png")
        let original = try XCTUnwrap(store.resolve(first).url)
        XCTAssertEqual(store.resolve(second).url, original)
        XCTAssertEqual(try Data(contentsOf: original), Self.pngData)
        XCTAssertEqual(store.storageUsage().attachmentCount, 2)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: staging).isEmpty)
    }

    func testDamagedDuplicateIsNotAcknowledgedAsANewCopy() throws {
        let original = try store.importData(Self.pngData, filename: "source.png")
        let destination = try XCTUnwrap(store.resolve(original).url)
        let damage = Data(repeating: 0x33, count: Self.pngData.count)
        try damage.write(to: destination)
        let file = try tempFile("retry.png", Self.pngData)
        XCTAssertThrowsError(try store.importFile(at: file))
        XCTAssertThrowsError(try store.importData(Self.pngData, filename: "retry.png"))
        XCTAssertEqual(try Data(contentsOf: destination), damage)
        XCTAssertEqual(store.storageUsage().attachmentCount, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.staging.path).isEmpty)
    }

    func testPortableNamesFitTheVolumeAndNeverWriteThroughAnAttachmentsAlias() throws {
        let image = try store.importData(Self.pngData, filename: String(repeating: "🌻", count: 180) + ".png")
        let note = try store.createNote(in: nil, title: String(repeating: "🌻", count: 180),
                                        blocks: [ContentBlock(kind: .image, attachmentID: image.id)])
        let fm = FileManager.default
        let out = root.appendingPathComponent("safe export")
        let files = try store.exportNotes([note.id], to: out, format: .markdown)
        XCTAssertEqual(files.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: out.appendingPathComponent("attachments").appendingPathComponent(image.filename).path))
        let aliased = root.appendingPathComponent("export through alias")
        let other = root.appendingPathComponent("unrelated")
        try fm.createDirectory(at: aliased, withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: aliased.appendingPathComponent("attachments"), withDestinationURL: other)
        XCTAssertThrowsError(try store.exportNotes([note.id], to: aliased, format: .markdown))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: other.path).isEmpty)
    }

    func testSkippedRestoreDoesNotAccumulateUnreferencedLinkedFiles() throws {
        let file = try store.importFile(at: tempFile("file.txt", Data("pending".utf8)), mode: .link)
        _ = try store.createNote(in: nil, title: "Skip", blocks: [ContentBlock(kind: .file, attachmentID: file.id)])
        let zip = root.appendingPathComponent("skip.zip")
        try store.exportArchive(to: zip)
        for _ in 0..<2 {
            let result = try store.importArchive(from: zip, collisions: .skip)
            XCTAssertEqual(result.skipped, 1)
            XCTAssertTrue(result.missingMedia.isEmpty)
            XCTAssertEqual(store.storageUsage().attachmentCount, 1)
        }
    }
}

extension AcceptanceArchiveTests {
    func testBackupRefusesManagedDataAndAliases() throws {
        _ = try store.createNote(in: nil, title: "Keep inside")
        let link = root.appendingPathComponent("Alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: store.paths.caches)
        for directory in [store.paths.objects, link, store.paths.staging] {
            let path = directory.appendingPathComponent("book.zip")
            XCTAssertThrowsError(try store.exportArchive(to: path)) { error in
                XCTAssertEqual((error as? StorageError)?.code, "workspace_destination")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        }
        XCTAssertNil(store.integrityProblem())
    }

    func testBackupDoesNotReplaceAFileSavedByAnotherWriterDuringCollection() throws {
        _ = try store.createNote(in: nil, title: "Freshly typed")
        let destination = try tempFile("book.zip", Data("older archive".utf8))
        let other = Data("a newer backup".utf8)
        var reports = [Double]()
        XCTAssertThrowsError(try store.exportArchive(to: destination) { fraction in
            if reports.isEmpty {
                do { try other.write(to: destination, options: .atomic) }
                catch { XCTFail(error.localizedDescription) }
            }
            reports.append(fraction)
        }) { error in
            XCTAssertEqual((error as? StorageError)?.code, "destination_changed")
        }
        XCTAssertFalse(reports.isEmpty)
        XCTAssertFalse(reports.contains(1))
        XCTAssertEqual(try Data(contentsOf: destination), other)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path), ["book.zip"])
    }
}

extension AcceptanceArchiveTests {
    func testRestoredIdentityRejectsEarlierNoteAndBoardWriters() throws {
        let note = try store.createNote(in: nil, title: "Original")
        let board = try store.createBoard(in: nil, title: "Map")
        let zip = root.appendingPathComponent("original.zip")
        try store.exportArchive(to: zip)
        let peer = try Store(root: store.paths.root)
        defer { peer.close() }
        let stale = try peer.saveNote(note.id, title: "Earlier writer")
        try peer.applyBoardChange(BoardChange(upsertNodes: [BoardNode(x: 1, y: 1)]), to: board.id)
        let oldBoard = try peer.board(board.id).item
        try store.changeItems([note.id, board.id], action: .trash)
        try store.deletePermanently([note.id, board.id])
        try reopen()
        try store.importArchive(from: zip)
        try store.saveNote(note.id, title: "After restore")
        let fresh = BoardNode(x: 3, y: 3, text: "After restore")
        try store.applyBoardChange(BoardChange(upsertNodes: [fresh]), to: board.id)
        XCTAssertThrowsError(try peer.saveNote(note.id, title: "Stale", expectedRevision: stale.revision))
        XCTAssertThrowsError(try peer.applyBoardChange(BoardChange(deleteNodeIDs: [fresh.id]), to: board.id, expectedRevision: oldBoard.revision))
        XCTAssertEqual(store.item(note.id)?.title, "After restore")
        XCTAssertEqual(try store.board(board.id).document.nodes, [fresh])
    }

    func testFullBackupPreservesPreviousZIPOnSavedSearchReadFailure() throws {
        let zip = root.appendingPathComponent("safe.zip")
        let a = SmartCollection(name: "First", query: SearchQuery(text: "first"))
        let b = SmartCollection(name: "Last", query: SearchQuery(text: "last"))
        try store.saveSmartCollection(a)
        try store.saveSmartCollection(b)
        try store.exportArchive(to: zip)
        let prior = try Data(contentsOf: zip)
        func checkFailure() throws {
            var finished = false
            XCTAssertThrowsError(try store.exportArchive(to: zip, progress: { if $0 == 1 { finished = true } }))
            XCTAssertFalse(finished)
            XCTAssertEqual(try Data(contentsOf: zip), prior)
        }
        try store.db.run("UPDATE smart_collections SET query = 'broken' WHERE id = ?", [a.id])
        try checkFailure()
        try store.saveSmartCollection(a)
        try store.db.run("UPDATE smart_collections SET id = 'broken' WHERE id = ?", [a.id])
        try checkFailure()
        try store.db.run("UPDATE smart_collections SET id = ? WHERE id = 'broken'", [a.id])
        try store.db.run("UPDATE smart_collections SET name = '  ' WHERE id = ?", [a.id])
        try checkFailure()
        try store.saveSmartCollection(a)
        try store.db.exec("ALTER TABLE smart_collections RENAME TO temporarily_missing")
        try checkFailure()
        try store.db.exec("ALTER TABLE temporarily_missing RENAME TO smart_collections")
        try store.exportArchive(to: zip)
        store.deleteSmartCollection(a.id)
        store.deleteSmartCollection(b.id)
        try store.importArchive(from: zip)
        XCTAssertEqual(store.smartCollections(), [a,b])
    }

    func testReplaceRestoresTrashWithoutDiscardingLiveNoteOrganization() throws {
        let note = try store.createNote(in: nil, title: "Idea")
        try store.changeItems([note.id], action: .trash)
        let zip = root.appendingPathComponent("trash.zip")
        try store.exportArchive(to: zip)
        try store.changeItems([note.id], action: .restore)
        let book = try store.createNotebook(name: "Plans")
        try store.moveItems([note.id], toNotebook: book.id)
        try store.setTags(["keep"], for: note.id)
        try store.changeItems([note.id], action: .pin(true))
        try store.changeItems([note.id], action: .favorite(true))
        try store.saveNote(note.id, title: "Idea", blocks: [ContentBlock(.paragraph, "Morning")])
        XCTAssertEqual(try store.importArchive(from: zip, collisions: .replace).preservedNotes, 1)
        try reopen()
        XCTAssertNotNil(store.item(note.id)?.trashedAt)
        let kept = try XCTUnwrap(store.items(in: .allNotes).first)
        XCTAssertTrue(kept.title.contains("Plans"))
        XCTAssertEqual(store.notebook(try XCTUnwrap(kept.notebookID))?.name, "Recovered Drafts")
        XCTAssertTrue(kept.isFavorite && kept.isPinned)
        XCTAssertEqual(kept.tags, ["keep"])
        XCTAssertEqual(try store.note(kept.id).blocks.first?.plainText, "Morning")
        XCTAssertTrue(store.search(SearchQuery(text: "Morning"), access: AccessScope(notebookIDs: [book.id])).isEmpty)
        XCTAssertEqual(try store.importArchive(from: zip, collisions: .replace).preservedNotes, 0)
    }

    func testChangedMediaDuringRestoreRequiresRetry() throws {
        let file = try store.importData(Data("real".utf8), filename: "notes.txt")
        let twin = try store.importData(Data("real".utf8), filename: "other.txt")
        XCTAssertNotEqual(file.id, twin.id)
        let note = try store.createNote(in: nil, blocks: [file, twin].map { ContentBlock(kind: .file, attachmentID: $0.id) })
        let zip = root.appendingPathComponent("file.zip")
        try store.exportArchive(to: zip)
        for existing in [false, true] {
            let target = try Store(root: root.appendingPathComponent(UUID().uuidString))
            defer { target.close() }
            let url = target.objectURL(sha: try XCTUnwrap(file.sha256))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if existing { try Data("real".utf8).write(to: url) }
            var changed = false
            XCTAssertThrowsError(try target.importArchive(from: zip, progress: { fraction in
                if fraction == 0.6 && !changed {
                    do { try Data("fake".utf8).write(to: url, options: .atomic); changed = true }
                    catch { XCTFail(error.localizedDescription) }
                }
            }))
            XCTAssertTrue(changed)
            XCTAssertNil(target.item(note.id))
            XCTAssertNil(target.attachment(file.id))
            XCTAssertEqual(try Data(contentsOf: url), Data("fake".utf8))
            try FileManager.default.removeItem(at: url)
            try target.importArchive(from: zip)
            XCTAssertNotNil(target.item(note.id))
            XCTAssertEqual(target.attachment(file.id)?.filename, "notes.txt")
            XCTAssertEqual(target.attachment(twin.id)?.filename, "other.txt")
            XCTAssertEqual(target.attachment(twin.id)?.sha256, file.sha256)
            XCTAssertEqual(try Data(contentsOf: url), Data("real".utf8))
        }
    }
}
