import XCTest
import AppKit
import AVFoundation
@testable import ShadowNotesCore
@testable import ShadowNotesStorage
@testable import ShadowNotesMedia
@testable import ShadowNotesUI

@MainActor
final class CrucibleUITests: XCTestCase {
    private var root: URL!
    private var store: Store!
    private var services: AppServices!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sn-crucible-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try Store(paths: WorkspacePaths(root: root))
        services = AppServices(store: store)
    }

    override func tearDownWithError() throws {
        services?.indexer.cancel()
        store?.close()
        services = nil
        store = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - WCAG 2.1 AA contrast verification

    private func contrastRatio(_ fg: NSColor, on bg: NSColor, appearance: NSAppearance) -> Double {
        var fgRGB: NSColor!
        var bgRGB: NSColor!
        appearance.performAsCurrentDrawingAppearance {
            fgRGB = fg.usingColorSpace(.sRGB)
            bgRGB = bg.usingColorSpace(.sRGB)
        }
        func luminance(_ c: NSColor) -> Double {
            func ch(_ v: CGFloat) -> Double {
                let x = Double(v)
                return x <= 0.03928 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * ch(c.redComponent) + 0.7152 * ch(c.greenComponent) + 0.0722 * ch(c.blueComponent)
        }
        let l1 = max(luminance(fgRGB), luminance(bgRGB))
        let l2 = min(luminance(fgRGB), luminance(bgRGB))
        return (l1 + 0.05) / (l2 + 0.05)
    }

    func testWCAGContrastComplianceAcrossLightAndDarkSurfacesAndBoardCards() throws {
        let appearances = [try XCTUnwrap(NSAppearance(named: .aqua)), try XCTUnwrap(NSAppearance(named: .darkAqua)),
                           try XCTUnwrap(NSAppearance(named: .accessibilityHighContrastAqua)),
                           try XCTUnwrap(NSAppearance(named: .accessibilityHighContrastDarkAqua))]
        let surfaces: [(String, NSColor)] = [
            ("paper", Theme.NS.paper), ("sidebar", Theme.NS.sidebar), ("list", Theme.NS.list),
            ("card", Theme.NS.card), ("selection", Theme.NS.selection), ("codeBackground", Theme.NS.codeBackground),
        ]
        let textTokens: [(String, NSColor)] = [
            ("ink", Theme.NS.ink), ("secondaryInk", Theme.NS.secondaryInk), ("tertiaryInk", Theme.NS.tertiaryInk),
            ("accent", Theme.NS.accent), ("danger", Theme.NS.danger), ("success", Theme.NS.success),
        ]
        for app in appearances {
            for (sName, bg) in surfaces {
                for (tName, fg) in textTokens {
                    let ratio = contrastRatio(fg, on: bg, appearance: app)
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(app.name.rawValue): \(tName) on \(sName) contrast \(String(format: "%.2f", ratio)) < 4.5:1")
                }
                let goldRatio = contrastRatio(Theme.NS.gold, on: bg, appearance: app)
                XCTAssertGreaterThanOrEqual(goldRatio, 3.0, "\(app.name.rawValue): gold icon on \(sName) contrast \(String(format: "%.2f", goldRatio)) < 3.0:1")
            }
            for key in BoardPalette.keys {
                let style = Theme.cardStyle(key)
                XCTAssertGreaterThanOrEqual(contrastRatio(style.text, on: style.fill, appearance: app), 4.5, "\(app.name.rawValue): board \(key) text")
                XCTAssertGreaterThanOrEqual(contrastRatio(style.secondaryText, on: style.fill, appearance: app), 4.5, "\(app.name.rawValue): board \(key) secondaryText")
                XCTAssertGreaterThanOrEqual(contrastRatio(style.accent, on: style.fill, appearance: app), 4.5, "\(app.name.rawValue): board \(key) accent")
            }
        }
        // Some systems map a requested high contrast appearance back to
        // standard Aqua while Increase Contrast is off. Check the actual
        // increased contrast swatches independently of the window server.
        for isDark in [false, true] {
            let app = try XCTUnwrap(NSAppearance(named: isDark ? .darkAqua : .aqua))
            let tokens = [Theme.Variants.ink, Theme.Variants.secondaryInk,
                          Theme.Variants.tertiaryInk, Theme.Variants.accent]
            for token in tokens + [Theme.Variants.gold, Theme.Variants.separator] {
                XCTAssertNotEqual(token.resolve(isDark: isDark, increasedContrast: false),
                                  token.resolve(isDark: isDark, increasedContrast: true))
            }
            for (name, surface) in surfaces {
                for token in tokens {
                    let color = token.resolve(isDark: isDark, increasedContrast: true)
                    XCTAssertGreaterThanOrEqual(contrastRatio(color, on: surface, appearance: app), 4.5, name)
                }
                let gold = Theme.Variants.gold.resolve(isDark: isDark, increasedContrast: true)
                XCTAssertGreaterThanOrEqual(contrastRatio(gold, on: surface, appearance: app), 3, name)
            }
        }
    }

    func testHighlightedRunsKeepContrastAndFormattingAcrossAppearances() throws {
        let blocks = [
            ContentBlock(kind: .task, runs: [InlineRun("Done", highlight: true)], checked: true),
            ContentBlock(kind: .quote, runs: [InlineRun("Quote", highlight: true)]),
            ContentBlock(kind: .paragraph, runs: [InlineRun("Link", highlight: true, link: "https://example.org")])
        ]
        let text = BlockTextConverter.attributedString(from: blocks)
        for block in blocks {
            let start = (text.string as NSString).range(of: block.plainText).location
            let attributes = text.attributes(at: start, effectiveRange: nil)
            let ink = try XCTUnwrap(attributes[.foregroundColor] as? NSColor)
            let fill = try XCTUnwrap(attributes[.backgroundColor] as? NSColor)
            if block.checked { XCTAssertNotNil(attributes[.strikethroughStyle]) }
            if block.runs.first?.link != nil {
                XCTAssertNotNil(attributes[.link])
                XCTAssertNotNil(attributes[.underlineStyle])
            }
            for name in [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
                let appearance = try XCTUnwrap(NSAppearance(named: name))
                XCTAssertGreaterThanOrEqual(contrastRatio(ink, on: fill, appearance: appearance), 4.5, "\(name) \(block.kind)")
            }
        }
        // The host can downgrade requested high contrast. Check the actual swatches as well.
        for dark in [false, true] {
            let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
            for swatch in [Theme.Variants.ink, Theme.Variants.highlightedLink] {
                let color = swatch.resolve(isDark: dark, increasedContrast: true)
                XCTAssertGreaterThanOrEqual(contrastRatio(color, on: Theme.NS.highlight, appearance: appearance), 4.5)
            }
        }
        XCTAssertEqual(BlockTextConverter.blocks(from: text).blocks, blocks)
    }

    func testInactiveMessageCannotRunAnOldUndoAndANewFailureSurvives() throws {
        var messages: [String] = [], priorities: [NSAccessibilityPriorityLevel] = []
        services.announce = { messages.append($0); priorities.append($1) }
        var runs = 0
        services.notice("One item moved.", actionTitle: "Undo") { [unowned self] in
            runs += 1
            self.services.report(StorageError("denied", "Unable to restore this note."))
        }
        let undo = try XCTUnwrap(services.bannerAction)
        undo()
        XCTAssertEqual(services.banner?.isError, true)
        XCTAssertEqual(services.banner?.message, "Unable to restore this note.")
        undo()
        XCTAssertEqual(runs, 1)
        services.notice("A second note was moved.", actionTitle: "Undo") { runs += 1 }
        let stale = try XCTUnwrap(services.bannerAction)
        services.notice("Operation finished.")
        stale()
        XCTAssertEqual(services.banner?.message, "Operation finished.")
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(messages, ["One item moved. Undo", "Problem. Unable to restore this note.",
                                  "A second note was moved. Undo", "Operation finished."])
        XCTAssertEqual(priorities, [.medium, .high, .medium, .medium])
    }

    func testAttachmentRevisionIsTargetedAndOCRDoesNotResetEmbeds() throws {
        let a1 = try store.importData(Data("one".utf8), filename: "one.txt")
        let a2 = try store.importData(Data("two".utf8), filename: "two.txt")
        let genBefore = services.attachmentGeneration
        store.setExtractedText("recognized text", status: .done, for: a1.id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(services.attachmentGeneration, genBefore, "OCR completion must not reset all active embeds")
        XCTAssertEqual(services.attachmentRevision(for: a1.id), 0)

        services.notifyAttachmentFileChanged(a1.id)
        XCTAssertEqual(services.attachmentRevision(for: a1.id), 1)
        XCTAssertEqual(services.attachmentRevision(for: a2.id), 0)
    }

    func testAppModelClearSearchIsSynchronousAndIgnoresAttachmentOnlyStoreNoise() throws {
        _ = try store.createNote(in: nil, title: "Visible", blocks: [ContentBlock(.paragraph, "alpha")])
        let att = try store.importData(Data("img".utf8), filename: "img.txt")
        let model = AppModel(services: services)
        XCTAssertEqual(model.items.count, 1)

        model.searchText = "nonexistent"
        model.runSearch()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(model.hits?.count, 0)
        model.clearSearch()
        XCTAssertNil(model.hits, "clearSearch must synchronously drop stale hits")
        XCTAssertEqual(model.displayedItems.count, 1)

        // Background OCR notification (.attachments only) should not disturb AppModel state.
        store.setExtractedText("hello", status: .done, for: att.id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(model.items.count, 1)
    }

    func testBoardModelRenameFlushAndTrashedReadOnlyLock() throws {
        let board = try store.createBoard(in: nil, title: "Draft Board", document: BoardDocument(nodes: [BoardNode(x: 10, y: 10, text: "Card A")]))
        let model = BoardModel(boardID: board.id, services: services)
        model.setViewSize(CGSize(width: 900, height: 600))
        XCTAssertFalse(model.isReadOnly)
        XCTAssertEqual(model.outlineRows.count, 1)

        model.rename(to: "Renamed Board")
        XCTAssertEqual(store.item(board.id)?.title, "Renamed Board")

        // Trashing locks the board against mutations.
        store.trashItems([board.id])
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(model.isReadOnly)
        XCTAssertNil(model.addNode(.text, edit: false))
        XCTAssertFalse(model.isEnabled(.addCard))
        XCTAssertFalse(model.isEnabled(.delete))
        XCTAssertTrue(model.isEnabled(.zoomToFit))

        // Restoring re-enables editing and flushing makes edits searchable.
        store.restoreItems([board.id])
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(model.isReadOnly)
        XCTAssertNotNil(model.addNode(.text, edit: false) { $0.text = "flushed_board_token" })
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        XCTAssertEqual(store.search(SearchQuery(text: "flushed_board_token", kind: .board)).count, 1)
    }

    func testBoardCanvasAccessibilityExposesEdgesAndTabExitsAtBounds() throws {
        let a = BoardNode(x: 100, y: 100, text: "Alpha")
        let b = BoardNode(x: 400, y: 100, text: "Beta")
        let e = BoardEdge(from: a.id, to: b.id, label: "leads to")
        let board = try store.createBoard(in: nil, title: "Graph", document: BoardDocument(nodes: [a, b], edges: [e]))
        let model = BoardModel(boardID: board.id, services: services)
        let canvas = BoardCanvasNSView(model: model)
        canvas.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        model.canvas = canvas
        model.setViewSize(canvas.bounds.size)
        let win = NSWindow(contentRect: canvas.frame, styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = canvas
        defer { win.close() }

        let children = try XCTUnwrap(canvas.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertTrue(children.contains { ($0.accessibilityLabel() ?? "").contains("Connection from Alpha to Beta, labeled leads to") },
                      "board connections must be exposed to accessibility")

        // Tab through cards and verify Tab past the last card exits selection rather than looping forever.
        let tab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        canvas.keyDown(with: tab)
        XCTAssertEqual(model.selection, [a.id])
        canvas.keyDown(with: tab)
        XCTAssertEqual(model.selection, [b.id])
        canvas.keyDown(with: tab)
        XCTAssertTrue(model.selection.isEmpty, "Tab past the last card must exit canvas selection instead of trapping keyboard focus")
    }

    func testNoteTextViewTrashedBlocksMutationsAndMidParagraphPasteUndoesInOneStep() {
        let tv = NoteTextView.make()
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = tv
        defer { win.close() }
        tv.setBlocks([ContentBlock(.paragraph, "HelloWorld")])

        // Trashed / read-only guard.
        tv.isEditable = false
        tv.setSelectedRange(NSRange(location: 0, length: 5))
        tv.toggleInline(.snBold, actionName: "Bold")
        tv.setKind(.heading1)
        XCTAssertEqual(tv.currentBlocks()[0].kind, .paragraph)
        XCTAssertFalse(tv.currentBlocks()[0].runs[0].bold)

        // Multi-block mid-paragraph paste splits cleanly and undoes in one step.
        tv.isEditable = true
        tv.setSelectedRange(NSRange(location: 5, length: 0))
        tv.insertInline([ContentBlock(.paragraph, "First"), ContentBlock(.paragraph, "Second")])
        let texts = tv.currentBlocks().map(\.plainText)
        XCTAssertEqual(texts, ["Hello", "First", "Second", "World"])
        tv.undoManager?.undo()
        XCTAssertEqual(tv.currentBlocks().map(\.plainText), ["HelloWorld"])
    }

    func test4KMP4VideoImportInspectPosterAndPlayability() async throws {
        // Synthesize a real 3840x2160 (4K) MP4 file using AVAssetWriter.
        let mp4URL = root.appendingPathComponent("sample-4k.mp4")
        let writer = try AVAssetWriter(outputURL: mp4URL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 3840,
            AVVideoHeightKey: 2160,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 3840,
                kCVPixelBufferHeightKey as String: 2160,
            ]
        )
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 3840, 2160, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pixelBuffer)
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            memset(base, 0x55, CVPixelBufferGetBytesPerRow(pb) * 2160)
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(adaptor.append(pb, withPresentationTime: .zero))
        while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(adaptor.append(pb, withPresentationTime: CMTime(value: 1, timescale: 2)))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)

        let attachment = try store.importFile(at: mp4URL, mode: .copy)
        XCTAssertEqual(attachment.category, .video)
        let resolvedURL = try XCTUnwrap(store.resolve(attachment).url)
        let info = await MediaInspector.inspect(attachment, at: resolvedURL)
        XCTAssertTrue(info.isPlayable, "4K MP4 stored in content-addressed Objects must be playable")
        XCTAssertEqual(info.pixelWidth, 3840)
        XCTAssertEqual(info.pixelHeight, 2160)
        XCTAssertEqual(MediaInspector.resolutionBadge(width: info.pixelWidth, height: info.pixelHeight), "4K")
        XCTAssertEqual(MediaInspector.formatLabel(for: attachment), "MP4")
        let poster = await services.thumbnails.thumbnail(for: attachment, maxPixel: 1920)
        XCTAssertNotNil(poster, "4K MP4 must generate a crisp poster frame")
    }

    func testSVGAndProGraphicsAndHEVCVideoSniffing() async throws {
        // HEVC brand in an .mp4 file must classify as .video, not .heic image.
        let hevcMP4Header = Data([0x00, 0x00, 0x00, 0x18]) + Data("ftyphevc".utf8) + Data(repeating: 0, count: 16)
        XCTAssertEqual(ContentSniffer.sniff(header: hevcMP4Header, filename: "clip-4k.mp4").category, .video)
        XCTAssertEqual(ContentSniffer.sniff(header: hevcMP4Header, filename: "photo.heic").category, .image)

        // PSD & SVG detection.
        let psdHeader = Data("8BPS\0\u{1}".utf8) + Data(repeating: 0, count: 20)
        XCTAssertEqual(ContentSniffer.sniff(header: psdHeader, filename: "mockup.psd").category, .image)

        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="240" height="160" viewBox="0 0 240 160">
          <rect width="240" height="160" rx="20" fill="#1E2026"/>
          <circle cx="120" cy="80" r="46" fill="#E5BD76"/>
        </svg>
        """
        let svgURL = root.appendingPathComponent("badge.svg")
        try Data(svg.utf8).write(to: svgURL)
        let svgAttachment = try store.importFile(at: svgURL, mode: .copy)
        XCTAssertEqual(svgAttachment.category, .image)
        XCTAssertEqual(MediaInspector.formatLabel(for: svgAttachment), "SVG")
        let rendered = await services.thumbnails.thumbnail(for: svgAttachment, maxPixel: 480)
        XCTAssertNotNil(rendered, "SVG vector graphic must render inline via Quick Look fallback")
    }

    func testNoteExpansionWidthAndInlineNoteRenaming() throws {
        let tv = NoteTextView.make()
        tv.frame = NSRect(x: 0, y: 0, width: 1500, height: 800)
        tv.isExpandedWidth = false
        let standardInset = tv.textContainerInset.width
        tv.isExpandedWidth = true
        let expandedInset = tv.textContainerInset.width
        XCTAssertLessThan(expandedInset, standardInset, "expanded width must reduce side margins to widen the note canvas")

        let note = try store.createNote(in: nil, title: "", blocks: [ContentBlock(.paragraph, "Body")])
        let model = AppModel(services: services)
        model.renameItem(note.id, to: "Q4 Architecture Review")
        XCTAssertEqual(store.item(note.id)?.title, "Q4 Architecture Review")
        XCTAssertEqual(model.displayedItems.first(where: { $0.id == note.id })?.title, "Q4 Architecture Review")
    }
}
