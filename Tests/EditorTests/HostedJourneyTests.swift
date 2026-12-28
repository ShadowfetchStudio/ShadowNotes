import AppKit
import SwiftUI
import XCTest
import ShadowNotesCore
import ShadowNotesStorage
@testable import ShadowNotesUI

@MainActor
final class HostedJourneyTests: XCTestCase {
    func findEditor(_ view: NSView) -> NoteTextView? {
        if let editor = view as? NoteTextView { return editor }
        for sub in view.subviews { if let editor = findEditor(sub) { return editor } }
        return nil
    }

    // Check the composited glyphs in the fixed-size, English, offscreen fixtures.
    // A sidebar or a borderless button can dim an otherwise compliant color.
    private func checkTextInk(_ image: NSBitmapImageRep, in bounds: CGRect, label: String) throws {
        let sx = CGFloat(image.pixelsWide) / image.size.width
        let sy = CGFloat(image.pixelsHigh) / image.size.height
        func luminance(_ x: Int, _ y: Int) throws -> Double {
            let color = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            func linear(_ value: CGFloat) -> Double {
                let c = Double(value)
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
                + 0.0722 * linear(color.blueComponent)
        }
        var samples = [Double]()
        for y in Int(bounds.minY * sy)..<Int(bounds.maxY * sy) {
            for x in Int(bounds.minX * sx)..<Int(bounds.maxX * sx) {
                samples.append(try luminance(x, y))
            }
        }
        // Most pixels in each padded label are paper. Require at least ten
        // interior ink pixels to clear the threshold, ignoring antialiased edges.
        samples.sort()
        guard samples.count >= 10 else { return XCTFail("Too few pixels in " + label) }
        let paper = samples[samples.count / 2]
        let contrasts = samples.map { (max($0, paper) + 0.05) / (min($0, paper) + 0.05) }.sorted(by: >)
        let ink = contrasts[9]
        print("Rendered ink", label, ink)
        XCTAssertGreaterThanOrEqual(ink, 4.5, label)
    }

    func render<V: View>(_ view: V, size: NSSize, name: String, dark: Bool = false,
                                 highContrast: Bool = false) throws -> NSHostingView<V> {
        let host = NSHostingView(rootView: view)
        let style: NSAppearance.Name = highContrast
            ? (dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
            : (dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -6000, y: -6000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let appearance = try XCTUnwrap(NSAppearance(named: style))
        window.appearance = appearance
        window.contentView = host
        window.orderBack(nil)
        addTeardownBlock { @MainActor in window.orderOut(nil); window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        let actual = window.effectiveAppearance
        XCTAssertEqual(actual.name, appearance.name)
        XCTAssertEqual(host.effectiveAppearance.name, actual.name)
        XCTAssertEqual(actual.bestMatch(from: [.aqua, .darkAqua]), dark ? .darkAqua : .aqua)
        if highContrast {
            print("Requested \(style.rawValue), effective \(actual.name.rawValue)")
            if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
                XCTAssertEqual(actual.name, style)
            }
        }
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        XCTAssertGreaterThan(rep.pixelsWide, 300)
        switch name {
        case "writing-light", "writing-dark":
            try checkTextInk(rep, in: CGRect(x: 454, y: 426, width: 28, height: 24), label: name + " image description")
        case "inbox":
            try checkTextInk(rep, in: CGRect(x: 10, y: 9, width: 118, height: 18), label: "Pending agent suggestions")
        case "10-review":
            try checkTextInk(rep, in: CGRect(x: 15, y: 86, width: 130, height: 18), label: "Selected suggestion sender")
            try checkTextInk(rep, in: CGRect(x: 216, y: 46, width: 70, height: 18), label: "Selected suggestion time")
        case "regular-light", "compact-dark":
            let sidebarWidth: CGFloat = dark ? 190 : 210
            try checkTextInk(rep, in: CGRect(x: sidebarWidth + 19, y: 145, width: 175, height: 15), label: name + " selected metadata")
            // The system can fade native badges while the window is inactive.
            for (label, midY) in [("All Notes", CGFloat(25)), ("Inbox", CGFloat(55)), ("Notebook", CGFloat(257))] {
                try checkTextInk(rep, in: CGRect(x: sidebarWidth - 43, y: midY - 10, width: 32, height: 20),
                                 label: "\(name) \(label) count")
            }
        case "04-organize":
            try checkTextInk(rep, in: CGRect(x: 45, y: 16, width: 76, height: 16), label: "Selected All Notes")
        case "photo-search-light", "photo-search-dark":
            // The idle 232pt list must show a filter between scope and sort.
            // The filter-only list swaps sort for Save Search in the same row.
            try checkTextInk(rep, in: CGRect(x: 144, y: 43, width: 20, height: 22), label: name + " idle filter")
            try checkTextInk(rep, in: CGRect(x: 404, y: 43, width: 20, height: 22), label: name + " save search")
            // Third pane starts at 466. Sample inside the card, excluding its
            // border, the sun in the photo and the title below the preview.
            let scale = CGFloat(rep.pixelsWide) / rep.size.width
            var imagePixels = 0, highlighted = 0
            for y in 105..<203 {
                for x in 493..<671 {
                    let color = try XCTUnwrap(rep.colorAt(x: Int(CGFloat(x) * scale), y: Int(CGFloat(y) * scale))?.usingColorSpace(.sRGB))
                    if y < 150, color.blueComponent - color.redComponent > 0.15 { imagePixels += 1 }
                    if y > 165, color.redComponent - color.blueComponent > 0.20 { highlighted += 1 }
                }
            }
            XCTAssertGreaterThan(imagePixels, 1_000, name + " decoded thumbnail")
            XCTAssertGreaterThan(highlighted, 60, name + " highlighted excerpt below photo")
        case "search-light", "search-dark":
            // Look for the warm match background inside each text region,
            // excluding the selected card's border and the toolbar.
            let scale = CGFloat(rep.pixelsWide) / rep.size.width
            for (label, area) in [
                ("list heading", CGRect(x: 16, y: 90, width: 115, height: 20)),
                ("list preview", CGRect(x: 16, y: 198, width: 180, height: 26)),
                ("grid heading", CGRect(x: 252, y: 208, width: 155, height: 21)),
                ("grid preview", CGRect(x: 454, y: 98, width: 150, height: 36))
            ] {
                var highlighted = 0
                for y in Int(area.minY * scale)..<Int(area.maxY * scale) {
                    for x in Int(area.minX * scale)..<Int(area.maxX * scale) {
                        let color = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                        if color.redComponent - color.blueComponent > 0.20 { highlighted += 1 }
                    }
                }
                XCTAssertGreaterThan(highlighted, 60, "\(name) \(label)")
            }
        case "06-gallery":
            // A loaded landscape thumbnail used to expand its grid cell into
            // the gutter. Both margins must still be list paper after decoding.
            let scale = CGFloat(rep.pixelsWide) / rep.size.width
            func sample(_ x: Int, _ y: Int) throws -> NSColor {
                try XCTUnwrap(rep.colorAt(x: Int(CGFloat(x) * scale), y: Int(CGFloat(y) * scale))?.usingColorSpace(.sRGB))
            }
            for y in [140, 325] {
                let left = try sample(6, y)
                let right = try sample(398, y)
                XCTAssertEqual(left.redComponent, right.redComponent, accuracy: 0.08, "Thumbnail exceeded the gutter")
            }
        default: break
        }
        if let folder = ProcessInfo.processInfo.environment["SN_RENDER_DIR"] {
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath:folder).appendingPathComponent(name+".png"))
        }
        return host
    }

    func testWritingAndOpaqueMediaControlsInBothAppearances() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        let services = AppServices(store: store)
        let image = try store.importData(Data(contentsOf: MediaFixtures.still(in: root)), filename: "Range.png")
        let block = ContentBlock(kind: .image, attachmentID: image.id)
        let note = try store.createNote(in: nil, title: "Ridge walk", blocks: [
            ContentBlock(.heading1, "Morning light"), ContentBlock(.task, "Bring a map"), block
        ])
        for dark in [false, true] {
            let suffix = dark ? "dark" : "light"
            let host = try render(NoteEditorView(noteID: note.id).environmentObject(services),
                                  size: NSSize(width: 560, height: 500), name: "writing-" + suffix,
                                  dark: dark, highContrast: true)
            let view = try XCTUnwrap(findEditor(host))
            XCTAssertEqual(view.accessibilityLabel(), "Note body")
            XCTAssertTrue(view.isEditable)
            XCTAssertTrue(view.isAccessibilityEnabled())
            view.isEditable = false
            XCTAssertFalse(view.isAccessibilityEnabled())
            view.isEditable = true
            XCTAssertTrue(view.isAccessibilityEnabled())
            XCTAssertTrue(view.string.contains("Bring a map"))
            let model = EmbedModel(block: block, textView: view, services: services)
            let overlay = MediaHoverToolbar(model: model, attachmentID: image.id)
            let increased = MediaControlAppearance(reduceTransparency: false, contrast: .increased)
            _ = try render(overlay.bar(appearance: increased).frame(width: 330, height: 88).background(Theme.canvas),
                           size: NSSize(width: 330, height: 88), name: "media-opaque-" + suffix,
                           dark: dark, highContrast: true)
        }
        XCTAssertEqual(AttachmentSize.allCases.map(\.fraction), [0.4, 0.6, 0.8, 1])
        for option in AttachmentSize.allCases {
            XCTAssertTrue(option.matches(option.fraction))
            XCTAssertEqual(AttachmentSize.allCases.filter { $0.matches(option.fraction) }.count, 1)
        }
        for reduced in [true, false] {
            for level in [ColorSchemeContrast.increased, .standard] {
                let style = MediaControlAppearance(reduceTransparency: reduced, contrast: level)
                XCTAssertEqual(style.opaque, reduced || level == .increased)
                XCTAssertEqual(style.playButtonOpacity, style.opaque ? 1 : 0.68)
            }
        }
        print("Host accessibility flags: transparency=\(NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency) motion=\(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) contrast=\(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)")
    }

    func testLiveEditorImportAndReopen() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        let services = AppServices(store: store)
        let note = try store.createNote(in: nil, title: "Tide journal")
        let host = try render(NoteEditorView(noteID: note.id).environmentObject(services), size: NSSize(width: 620,height: 480),name:"editor")
        let editor = try XCTUnwrap(findEditor(host))
        editor.insertText("Low tide at sunrise", replacementRange: editor.selectedRange())
        let url = root.appendingPathComponent("survey.txt")
        try Data("Synthetic field survey".utf8).write(to: url)
        editor.insertFiles([url], at: nil)
        let limit = Date().addingTimeInterval(10)
        while !editor.currentBlocks().contains(where: { $0.attachmentID != nil }) && Date() < limit {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        NotificationCenter.default.post(name: .flushEditors, object:nil)
        let saved = try store.note(note.id)
        XCTAssertTrue(saved.blocks.plainText.contains("Low tide"))
        XCTAssertEqual(saved.blocks.compactMap(\.attachmentID).count,1)
        let reload = try render(NoteEditorView(noteID: note.id).environmentObject(services), size: NSSize(width: 620,height: 480), name:"editor-dark",dark:true)
        XCTAssertTrue(try XCTUnwrap(findEditor(reload)).string.contains("Low tide"))
    }

    func testConnectedSettingsAndPopulatedInbox() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        let services = AppServices(store: store)
        let nb = try store.createNotebook(name:"Field research")
        let c = try store.createAgentClient(AgentClient(name:"Example client",preset:.test,permission:.propose,notebookIDs:[nb.id]))
        let payload = ProposalPayload(title:"Coastal observations",blocks:[ContentBlock(.paragraph,"Survey the tide pools after sunrise.")])
        let proposal = try store.submitProposal(Proposal(clientID:c.client.id,clientName:c.client.name,kind:.newNote,targetNotebookID:nb.id,payload:payload))
        _ = try render(AgentsSettings().environmentObject(services),size:NSSize(width:660,height:540),name:"agents")
        let inbox = try render(AgentInboxView().environmentObject(services),size:NSSize(width:920,height:600),name:"inbox",dark:true)
        XCTAssertEqual(store.proposal(proposal.id)?.status,.pending)
        let window = try XCTUnwrap(inbox.window)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(window.performKeyEquivalent(with: enter))
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(store.proposal(proposal.id)?.status,.accepted)
        XCTAssertEqual(store.items(in: .notebook(nb.id)).first?.title, "Coastal observations")
    }
}

extension HostedJourneyTests {
    func testTallSampleStartsWithWholeTitleVisible() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root:root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        _ = try store.bootstrapIfNeeded()
        let sample = try XCTUnwrap(store.items(in:.allNotes).first { $0.title.contains("Lemon") })
        let services = AppServices(store:store)
        let host = try render(NoteEditorView(noteID:sample.id).environmentObject(services),size:NSSize(width:620,height:510),name:"sample",dark:true)
        let editor = try XCTUnwrap(findEditor(host))
        let clip = try XCTUnwrap(editor.enclosingScrollView?.contentView)
        XCTAssertEqual(clip.bounds.minY,0,accuracy:1)
        clip.scroll(to: NSPoint(x:0,y:110))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertGreaterThan(clip.bounds.minY, 60)
    }
}

extension HostedJourneyTests {
    func testNotebookListAndEditorInCompactAndRegularWidths() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        let services = AppServices(store: store)
        let coast = try store.createNotebook(name: "Field journal")
        _ = try store.createNotebook(name: "Reading")
        _ = try store.createNote(in: coast.id, title: "Packing list", blocks: [ContentBlock(.task, "Bring a map")])
        _ = try store.createNote(in: nil, title: "Books for the train", blocks: [ContentBlock(.paragraph, "Essays and short stories")])
        let selected = try store.createNote(in: coast.id, title: "The coastal path", blocks: [
            ContentBlock(.paragraph, "Follow the bluff north until the trail reaches the old orchard."),
            ContentBlock(.heading2, "Along the way"), ContentBlock(.task, "Sketch the headland"),
            ContentBlock(.task, "Look for tide pools")
        ], tags: ["walks"])
        try store.changeItems([selected.id], action: .pin(true))
        let model = AppModel(services: services)
        model.open(selected.id)
        for dark in [false, true] {
            let panes = HStack(spacing: 0) {
                SidebarView(model: model).frame(width: dark ? 190 : 210)
                Divider()
                ItemListView(model: model).frame(width: dark ? 246 : 304)
                Divider()
                NoteEditorView(noteID: selected.id)
            }.environmentObject(services)
            let host = try render(panes, size: NSSize(width: dark ? 840 : 1100, height: 540),
                                  name: dark ? "compact-dark" : "regular-light", dark: dark)
            let editor = try XCTUnwrap(findEditor(host))
            XCTAssertEqual(model.openID, selected.id)
            XCTAssertTrue(editor.string.contains("Sketch the headland"))
            XCTAssertGreaterThan(editor.enclosingScrollView?.contentSize.width ?? 0, 354)
            XCTAssertEqual(model.items.first?.id, selected.id)
        }
    }
}

extension HostedJourneyTests {
    func testSearchKeepsTheListAtTheSameHeightInANarrowNotebook() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        let services = AppServices(store: store)
        let book = try store.createNotebook(name: "Field journal · Northern California")
        let note = try store.createNote(in: book.id, title: "Coastal path", blocks: [
            ContentBlock(.paragraph, "Follow the bluff north until the trail reaches the old orchard."),
            ContentBlock(.heading2, "Along the way"), ContentBlock(.task, "Sketch the headland")
        ])
        _ = try store.createNote(in: book.id, title: "Bird sightings", blocks: [ContentBlock(.paragraph, "A heron in the reeds")])
        let model = AppModel(services: services)
        model.sidebar = .scope(.notebook(book.id))
        model.open(note.id)
        func table(in view: NSView) -> NSTableView? {
            if let found = view as? NSTableView { return found }
            for subview in view.subviews {
                if let found = table(in: subview) { return found }
            }
            return nil
        }
        let columns = HStack(spacing: 0) {
            ItemListView(model: model).frame(width: 232)
            Divider()
            NoteEditorView(noteID: note.id)
        }.environmentObject(services)
        let host = try render(columns, size: NSSize(width: 620, height: 450), name: "narrow-list")
        let first = try XCTUnwrap(table(in: host)?.enclosingScrollView)
        let original = first.frame.height
        XCTAssertGreaterThan(original, 300)
        model.searchText = "Coastal"
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { model.hits?.map(\.id) == [note.id] && !model.searching }
        }, object: nil)
        wait(for: [completed], timeout: 5)
        host.layoutSubtreeIfNeeded()
        let filtered = try XCTUnwrap(table(in: host)?.enclosingScrollView)
        XCTAssertEqual(filtered.frame.height, original, accuracy: 1)
        XCTAssertLessThanOrEqual(filtered.frame.width, 232)
        XCTAssertEqual(model.openID, note.id)
        if let folder = ProcessInfo.processInfo.environment["SN_RENDER_DIR"] {
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("narrow-search.png"))
        }
    }
}

extension HostedJourneyTests {
    func testWelcomeFitsInAnInactiveCompactWindowInBothAppearances() throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            let card = WelcomeCard { XCTFail("Presentation must not dismiss itself") }
            let host = try render(card, size: NSSize(width: 370, height: 330),
                                  name: dark ? "welcome-dark" : "welcome-light", dark: dark)
            XCTAssertFalse(try XCTUnwrap(host.window).isKeyWindow)
            XCTAssertLessThanOrEqual(host.fittingSize.height, 330)
            XCTAssertLessThanOrEqual(host.fittingSize.width, 370)
        }
    }

    func testKeywordFreeFiltersAndPhotoSearchKeepContextInCompactColumns() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        let services = AppServices(store: store)
        let book = try store.createNotebook(name: "Fieldwork")
        let image = try store.importData(Data(contentsOf: MediaFixtures.still(in: root)), filename: "Ridge.png")
        let block = ContentBlock(kind: .image, attachmentID: image.id)
        let photo = try store.createNote(in: book.id, title: "Morning hike", blocks: [
            ContentBlock(.paragraph, "Beyond the winding trail through the forest we saw alpenglow on the ridge."), block
        ])
        let plain = try store.createNote(in: book.id, title: "Packing list")
        let outsidePhoto = try store.createNote(in: nil, title: "Outside the notebook", blocks: [
            ContentBlock(kind: .image, attachmentID: image.id)
        ])
        let idle = AppModel(services: services), filtered = AppModel(services: services), grid = AppModel(services: services)
        for model in [idle, filtered, grid] {
            model.sidebar = .scope(.notebook(book.id))
            model.searchEverywhere = false
        }
        filtered.filterHasMedia = true
        grid.viewMode = .grid
        grid.searchText = "alpenglow"
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !filtered.searching && !grid.searching }
        }, object: nil)
        wait(for: [ready], timeout: 5)
        XCTAssertFalse(idle.isSearching)
        XCTAssertTrue(filtered.searchText.isEmpty)
        XCTAssertEqual(filtered.displayedIDs, [photo.id])
        XCTAssertEqual(grid.displayedIDs, [photo.id])
        XCTAssertEqual(grid.hits?.first?.matchedField, "body")
        XCTAssertEqual(grid.displayedItems.first?.thumbnailAttachmentID, image.id)
        let columns = HStack(spacing: 0) {
            ItemListView(model: idle).frame(width: 232)
            Divider()
            ItemListView(model: filtered).frame(width: 232)
            Divider()
            ItemListView(model: grid).frame(width: 232)
        }.environmentObject(services)
        for dark in [false, true] {
            let host = try render(columns, size: NSSize(width: 698, height: 320),
                                  name: dark ? "photo-search-dark" : "photo-search-light", dark: dark)
            XCTAssertEqual(host.bounds.width, 698, accuracy: 1)
            XCTAssertFalse(try XCTUnwrap(host.window).isKeyWindow)
        }
        filtered.resetFilters()
        XCTAssertFalse(filtered.isSearching)
        XCTAssertEqual(Set(filtered.displayedIDs), [photo.id, plain.id])
        filtered.filterHasMedia = true
        filtered.saveSearchAsCollection(named: "Field photos")
        let saved = try XCTUnwrap(store.smartCollections().first { $0.name == "Field photos" })
        XCTAssertTrue(saved.query.text.isEmpty)
        XCTAssertEqual(saved.query.hasMedia, true)
        XCTAssertEqual(saved.query.notebookID, book.id)
        XCTAssertEqual(filtered.sidebar, .smart(saved.id))
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !filtered.searching && filtered.displayedIDs == [photo.id] }
        }, object: nil)
        wait(for: [restored], timeout: 5)
        filtered.filterHasMedia = true
        let global = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !filtered.searching && Set(filtered.displayedIDs) == [photo.id, outsidePhoto.id] }
        }, object: nil)
        wait(for: [global], timeout: 5)
        filtered.resetFilters()
        let reset = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !filtered.searching && filtered.displayedIDs == [photo.id] }
        }, object: nil)
        wait(for: [reset], timeout: 5)
        XCTAssertEqual(filtered.sidebar, .smart(saved.id))
        XCTAssertEqual(filtered.openID, photo.id)
        XCTAssertEqual(store.smartCollections().first { $0.id == saved.id }?.query, saved.query)
    }

    func testSearchMatchesAreVisibleInBothLayouts() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try Store(root: root)
        defer { store.close(); try? FileManager.default.removeItem(at: root) }
        let services = AppServices(store: store)
        let title = try store.createNote(in: nil, title: "Coastal path", blocks: [
            ContentBlock(.paragraph, "Sketch the headland before the tide turns.")
        ])
        let body = try store.createNote(in: nil, title: "Field journal", blocks: [
            ContentBlock(.paragraph, "Take the coastal trail to the lighthouse.")
        ])
        let list = AppModel(services: services), grid = AppModel(services: services)
        grid.viewMode = .grid
        for model in [list, grid] {
            model.open(title.id)
            model.searchText = "Coastal"
        }
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { !list.searching && !grid.searching }
        }, object: nil)
        wait(for: [ready], timeout: 5)
        for model in [list, grid] {
            XCTAssertEqual(Set(model.displayedIDs), [title.id, body.id])
            XCTAssertEqual(model.openID, title.id)
        }
        let views = HStack(spacing: 0) {
            ItemListView(model: list).frame(width: 232)
            Divider()
            ItemListView(model: grid).frame(width: 404)
        }.environmentObject(services)
        for dark in [false, true] {
            _ = try render(views, size: NSSize(width: 637, height: 350),
                           name: dark ? "search-dark" : "search-light", dark: dark)
        }
    }
}
