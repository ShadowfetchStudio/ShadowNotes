import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
import Combine
import ShadowNotesCore
import ShadowNotesMedia
@testable import ShadowNotesStorage
@testable import ShadowNotesUI

extension NoteEditorModelTests {
    func testFilePasteRetainsPNGRAWAnd4KMovieOrderAndIdentity() async throws {
        let files = [try MediaFixtures.still(in: root), try MediaFixtures.raw(in: root),
                     try await MediaFixtures.movie(in: root, type: .mov), try await MediaFixtures.movie(in: root, type: .mp4)]
        let original = try files.map { try Data(contentsOf: $0) }
        let note = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "West")])
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let paste = NSPasteboard.withUniqueName()
        defer { paste.releaseGlobally() }
        XCTAssertTrue(paste.writeObjects(files.map { $0 as NSURL }))
        editor.textView.pasteContents(of: paste, plainOnly: false)
        XCTAssertTrue(services.hasPendingInsertions)
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while services.hasPendingInsertions && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(services.hasPendingInsertions)
        let blocks = try store.note(note.id).blocks.filter { $0.attachmentID != nil }
        XCTAssertEqual(blocks.map(\.kind), [.image, .image, .video, .video])
        let saved = try blocks.map { block in try XCTUnwrap(block.attachmentID.flatMap(store.attachment)) }
        XCTAssertEqual(saved.map(\.filename), files.map(\.lastPathComponent))
        for url in files { try FileManager.default.removeItem(at: url) }
        for (attachment, bytes) in zip(saved, original) {
            let stored = try Data(contentsOf: XCTUnwrap(store.resolve(attachment).url))
            XCTAssertTrue(bytes == stored)
        }
        XCTAssertEqual(Set(saved.map(\.id)).count, 4)
        XCTAssertEqual(editor.saveState, .saved)
    }

    func testOversizePasteKeepsTheSelectionAndOriginalDocumentEditable() throws {
        let note = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "Keep the original")])
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let paste = NSPasteboard.withUniqueName()
        defer { paste.releaseGlobally() }
        for (text, selection) in [(String(repeating: "x", count: Limits.maxBlockTextLength + 1), NSRange(location: 0, length: 4)),
                                  (String(repeating: "a", count: Limits.maxBlockTextLength - 1), NSRange(location: 3, length: 0))] {
            paste.clearContents()
            XCTAssertTrue(paste.setString(text, forType: .string))
            editor.textView.setSelectedRange(selection)
            editor.textView.pasteContents(of: paste, plainOnly: true)
            XCTAssertTrue(editor.textView.string == "Keep the original\n")
            XCTAssertEqual(editor.textView.selectedRange(), selection)
            editor.flush()
            XCTAssertTrue(editor.saveState == .saved)
            XCTAssertEqual(services.banner?.isError, true)
            XCTAssertEqual(try store.note(note.id).blocks.first?.plainText, "Keep the original")
        }
    }

    func testParagraphLimitMarkdownAndMissingPasteReferencesDoNotCreateBrokenContent() throws {
        let note = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "Kept")])
        let model = NoteEditorModel(noteID: note.id, services: services)
        let view = model.textView
        view.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertNil(view.checkedPaste(Array(repeating: ContentBlock(.paragraph, "row"), count: Limits.maxBlocksPerNote - 1)))
        XCTAssertEqual(services.banner?.isError, true)
        services.banner = nil
        view.pasteMarkdown(String(repeating: "x\n", count: 200_001))
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(view.string, "Kept\n")
        services.banner = nil
        let paste = NSPasteboard.withUniqueName()
        defer { paste.releaseGlobally() }
        let missing = ContentBlock(kind: .image, attachmentID: UUID())
        XCTAssertTrue(paste.setData(try JSONEncoder().encode([missing]), forType: .shadowNotesBlocks))
        view.pasteContents(of: paste, plainOnly: false)
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(view.string, "Kept\n")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 2, length: 0))
        XCTAssertTrue(store.attachments(of: note.id).isEmpty)
        XCTAssertEqual(model.saveState, .saved)
        view.pasteMarkdown("## A valid heading")
        model.flush()
        XCTAssertEqual(try store.note(note.id).blocks.map(\.plainText), ["Kept", "A valid heading"])
    }

    func testImagePreviewCentersAtFitAndPreservesPanningWhenZoomed() throws {
        let clip = PreviewClipView(frame: NSRect(x: 0, y: 0, width: 640, height: 560))
        let photo = NSImageView(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        clip.documentView = photo
        let wide = clip.constrainBoundsRect(NSRect(x: 0, y: 0, width: 960, height: 840))
        XCTAssertEqual(wide.midY, photo.frame.midY, accuracy: 1)
        photo.frame.size = NSSize(width: 320, height: 480)
        let portrait = clip.constrainBoundsRect(NSRect(x: 0, y: 0, width: 640, height: 560))
        XCTAssertEqual(portrait.midX, photo.frame.midX, accuracy: 1)
        XCTAssertEqual(portrait.midY, photo.frame.midY, accuracy: 1)
        let zoomed = clip.constrainBoundsRect(NSRect(x: 50, y: 60, width: 190, height: 240))
        XCTAssertEqual(zoomed.origin.x, 50, accuracy: 1)
        XCTAssertEqual(zoomed.origin.y, 60, accuracy: 1)
    }

    func testPreviewFailuresDistinguishAnUnavailableLinkFromMalformedData() throws {
        let malformed = root.appendingPathComponent("Bad.pdf")
        try Data("%PDF-1.7\nno pages".utf8).write(to: malformed)
        let copied = try store.importFile(at: malformed, mode: .copy)
        let linked = try store.importFile(at: malformed, mode: .link)
        XCTAssertEqual(AttachmentProblem(attachment: copied, hasFile: true), .previewUnavailable)
        XCTAssertEqual(AttachmentProblem(attachment: linked, hasFile: true), .previewUnavailable)
        XCTAssertEqual(AttachmentProblem(attachment: copied, hasFile: false), .missingCopy)
        XCTAssertEqual(AttachmentProblem(attachment: linked, hasFile: false), .missingOriginal)
        XCTAssertEqual(AttachmentProblem(attachment: nil, hasFile: false), .removed)
        let note = try store.createNote(in: nil, title: "One")
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let pdf = root.appendingPathComponent("Good.pdf")
        XCTAssertTrue(NoteExporter.writePDF(editor, to: pdf))
        let viewer = PDFController()
        viewer.load(pdf)
        XCTAssertNotNil(viewer.view.document)
        XCTAssertGreaterThan(viewer.pageCount, 0)
        viewer.load(malformed)
        XCTAssertTrue(viewer.failed)
        XCTAssertNil(viewer.view.document)
        XCTAssertEqual(viewer.pageCount, 0)
        viewer.load(pdf)
        XCTAssertFalse(viewer.failed)
        XCTAssertNotNil(viewer.view.document)
    }

    func testCompletedCopyWaitsForMarkedTextAndCommitsInOriginalNote() async throws {
        let picture = try MediaFixtures.still(in: root)
        let item = try store.createNote(in: nil, blocks: [ContentBlock(.paragraph, "Coast")])
        let model = NoteEditorModel(noteID: item.id, services: services)
        let text = model.textView
        text.setSelectedRange(NSRange(location: 5, length: 0))
        let copying = model.addFiles([picture], near: text.importAnchor(), name: "Add Files", mode: .copy)
        text.setMarkedText("にほん", selectedRange: .init(location: 3, length: 0), replacementRange: text.selectedRange())
        await copying.value
        XCTAssertTrue(text.hasMarkedText())
        XCTAssertTrue(services.hasPendingInsertions)
        XCTAssertTrue(store.attachments(of: item.id).isEmpty)
        XCTAssertFalse(services.flushForTransition())
        text.insertText("日本語", replacementRange: text.markedRange())
        XCTAssertTrue(services.flushForTransition())
        XCTAssertFalse(services.hasPendingInsertions)
        let saved = try store.note(item.id)
        XCTAssertEqual(saved.blocks.first?.plainText, "Coast日本語")
        XCTAssertEqual(saved.blocks.last?.kind, .image)
        XCTAssertEqual(saved.blocks.count, 2)
        XCTAssertEqual(text.selectedRange(), NSRange(location: 8, length: 0))
    }

    func testCancellingTaskBeforeExpansionCannotCreateAttachments() async throws {
        let file = try MediaFixtures.still(in: root)
        let task = Task { @MainActor in await services.importFiles([file]) }
        task.cancel()
        let results = await task.value
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(try store.db.scalarInt("SELECT count(*) FROM attachments"), 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.staging.path).isEmpty)
        XCTAssertFalse(services.isImporting)
    }

    func testCancelDuringLargeCopyLeavesNoPartialBatchAndAllowsImmediateRestart() async throws {
        let small = root.appendingPathComponent("First.txt")
        let shared = Data("immutable".utf8)
        try shared.write(to: small)
        let kept = try store.importFile(at: small)
        let original = try store.createNote(in: nil, blocks: [ContentBlock(kind: .file, attachmentID: kept.id)])
        let large = root.appendingPathComponent("Large.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: large.path, contents: nil))
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: 128 * 1024 * 1024)
        try handle.close()
        var progress: [Double] = []
        let services = try XCTUnwrap(services)
        let cancellable = services.$importJobs.sink { jobs in
            if let current = jobs.first(where: { $0.filename == large.lastPathComponent && !$0.isFinished }),
               current.progress > 0, current.progress < 1 {
                progress.append(current.progress)
                services.cancelImports()
            }
        }
        let results = await services.importFiles([small, large], mode: .copy)
        cancellable.cancel()
        XCTAssertFalse(progress.isEmpty, "Cancellation occurred during copying, not before enqueue")
        XCTAssertTrue(results.isEmpty)
        XCTAssertFalse(services.isImporting)
        XCTAssertFalse(services.hasPendingInsertions)
        XCTAssertEqual(try store.db.scalarInt("SELECT count(*) FROM attachments"), 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.paths.staging.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.resolve(kept).url)), shared)
        XCTAssertEqual(store.attachments(of: original.id).map(\.id), [kept.id])
        let restarted = await services.importFiles([small], mode: .copy)
        XCTAssertEqual(restarted.count, 1)
        XCTAssertEqual(try Data(contentsOf: small), shared)
        XCTAssertEqual(try large.resourceValues(forKeys: [.fileSizeKey]).fileSize, 128 * 1024 * 1024)
    }

    func testKeyboardAttachmentSelectionSkipsNonFileBlocksAndValidatesSize() throws {
        let a = try store.importFile(at: MediaFixtures.still(in: root))
        let b = try store.importData(Data("text".utf8), filename: "Letter.txt")
        let blocks = [ContentBlock(kind: .code, code: "A"), ContentBlock(kind: .image, attachmentID: a.id),
                      ContentBlock(.paragraph, "B"), ContentBlock(kind: .file, attachmentID: b.id)]
        let note = try store.createNote(in: nil, blocks: blocks)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let view = editor.textView
        view.setSelectedRange(.init(location: 0, length: 0))
        XCTAssertTrue(view.attachmentMenuState.enabled)
        XCTAssertNil(view.attachmentMenuState.selected)
        XCTAssertEqual(view.selectAttachment()?.attachmentID, a.id)
        XCTAssertEqual(view.attachmentMenuState.selected?.id, blocks[1].id)
        view.resizeAttachment(to: 0.6)
        XCTAssertEqual(view.attachmentMenuState.selected?.widthFraction, 0.6)
        XCTAssertEqual(view.selectAttachment()?.attachmentID, b.id)
        view.resizeAttachment(to: 0.8)
        XCTAssertEqual(view.attachmentMenuState.selected?.widthFraction, 1)
        XCTAssertEqual(view.selectAttachment()?.attachmentID, a.id)
        XCTAssertEqual(view.selectAttachment(backwards: true)?.attachmentID, b.id)
        XCTAssertEqual(view.selectAttachment(backwards: true)?.attachmentID, a.id)
        editor.flush()
        XCTAssertEqual(try store.note(note.id).blocks[1].widthFraction, 0.6)
        view.isEditable = false
        view.resizeAttachment(to: 0.4)
        XCTAssertEqual(view.attachmentMenuState.selected?.widthFraction, 0.6)
        XCTAssertEqual(view.selectAttachment()?.attachmentID, b.id)
    }

    func test4KMP4ClockFramesSeekAndReopen() async throws { try await exerciseMovie(.mp4) }
    func test4KMOVClockFramesSeekAndReopen() async throws { try await exerciseMovie(.mov) }

    private func exerciseMovie(_ container: AVFileType) async throws {
        let file = try await MediaFixtures.movie(in: root, type: container)
        let original = try Data(contentsOf: file)
        let note = try store.createNote(in: nil)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        await editor.addFiles([file], near: editor.textView.importAnchor(), name: "Insert Media", mode: .copy).value
        let copied = try XCTUnwrap(store.attachments(of: note.id).first)
        XCTAssertEqual(copied.storage, .copied)
        XCTAssertEqual(copied.category, .video)
        XCTAssertEqual(copied.pixelWidth, 3840)
        XCTAssertEqual(copied.pixelHeight, 2160)
        var block = try XCTUnwrap(editor.textView.currentBlocks().first { $0.attachmentID == copied.id })
        block.widthFraction = 0.5
        block.caption = "Seaward"
        editor.textView.updateEmbed(block, actionName: "Resize Video")
        editor.flush()
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("Camera moved"))
        let reopened = try Store(paths: store.paths)
        defer { reopened.close() }
        let result = try XCTUnwrap(reopened.note(note.id).blocks.first { $0.attachmentID == copied.id })
        XCTAssertEqual(result.widthFraction, 0.5)
        XCTAssertEqual(result.caption, "Seaward")
        let object = try XCTUnwrap(reopened.resolve(copied).url)
        XCTAssertEqual(try Data(contentsOf: object), original)
        let asset = MediaAsset.make(for: copied, at: object)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 4, accuracy: 0.1)
        let item = AVPlayerItem(asset: asset)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        player.play()
        let cutoff = ContinuousClock.now + .seconds(15)
        while player.currentTime().seconds < 0.25 && item.status != .failed && ContinuousClock.now < cutoff {
            try await Task.sleep(for: .milliseconds(20))
        }
        player.pause()
        XCTAssertEqual(item.status, .readyToPlay)
        XCTAssertEqual(player.rate, 0)
        let stopped = player.currentTime()
        XCTAssertGreaterThanOrEqual(stopped.seconds, 0.2)
        XCTAssertLessThan(stopped.seconds, 2)
        let first = try await decodedFrame(output, at: stopped)
        XCTAssertEqual(player.currentTime().seconds, stopped.seconds, accuracy: 0.04)
        let sought = await player.seek(to: CMTime(value: 3, timescale: 1), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(sought)
        XCTAssertEqual(player.currentTime().seconds, 3, accuracy: 0.04)
        let last = try await decodedFrame(output, at: player.currentTime())
        XCTAssertGreaterThan(Int(last) - Int(first), 50, "Sky color must change with the decoded time")
        print("VIDEO \(file.pathExtension) \(copied.pixelWidth ?? 0)x\(copied.pixelHeight ?? 0) pause=\(stopped.seconds) seek=\(player.currentTime().seconds) red=\(first)→\(last)")
    }

    private func decodedFrame(_ output: AVPlayerItemVideoOutput, at time: CMTime) async throws -> UInt8 {
        let cutoff = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < cutoff {
            if output.hasNewPixelBuffer(forItemTime: time),
               let frame = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                XCTAssertEqual(CVPixelBufferGetWidth(frame), 3840)
                XCTAssertEqual(CVPixelBufferGetHeight(frame), 2160)
                XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame), kCVPixelFormatType_32BGRA)
                guard CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { throw MediaFixtures.Failure.frame }
                defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
                let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
                return bytes[40 * CVPixelBufferGetBytesPerRow(frame) + 40 * 4 + 2]
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw MediaFixtures.Failure.frame
    }

    func testDNGImportAndPreviewAfterOriginalIsRemoved() async throws {
        let file = try MediaFixtures.raw(in: root)
        let bytes = try Data(contentsOf: file)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        let type = try XCTUnwrap(CGImageSourceGetType(source) as String?)
        XCTAssertTrue(UTType(type)?.conforms(to: .rawImage) == true, type)
        let copy = try store.importFile(at: file)
        XCTAssertEqual(copy.category, .image)
        try FileManager.default.removeItem(at: file)
        let url = try XCTUnwrap(store.resolve(copy).url)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let info = await MediaInspector.inspect(copy, at: url)
        XCTAssertEqual(info.pixelWidth, 640)
        XCTAssertEqual(info.pixelHeight, 480)
        let thumb = await services.thumbnails.thumbnail(for: copy, maxPixel: 320)
        XCTAssertNotNil(thumb)
    }

    func testPastedTIFFDoesNotSilentlyReencodeTheSource() throws {
        let original = try Data(contentsOf: MediaFixtures.still(in: root, type: .tiff))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setData(original, forType: .tiff))
        let note = try store.createNote(in: nil)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        editor.textView.pasteContents(of: board, plainOnly: false)
        editor.flush()
        let copy = try XCTUnwrap(store.attachments(of: note.id).first)
        XCTAssertEqual(copy.contentType, UTType.tiff.identifier)
        let stored = try Data(contentsOf: XCTUnwrap(store.resolve(copy).url))
        XCTAssertTrue(stored == original)
    }

    func testPasteMalformedBitmapRespectsNoteAndReportsError() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setData(Data([137, 80, 78, 71, 13, 10, 26, 10, 0]), forType: .png))
        let note = try store.createNote(in: nil)
        let editor = NoteEditorModel(noteID: note.id, services: services)
        let before = editor.textView.currentBlocks()
        editor.textView.pasteContents(of: board, plainOnly: false)
        editor.flush()
        XCTAssertEqual(editor.textView.currentBlocks(), before)
        XCTAssertTrue(store.attachments(of: note.id).isEmpty)
        XCTAssertEqual(services.banner?.isError, true)
    }
}
