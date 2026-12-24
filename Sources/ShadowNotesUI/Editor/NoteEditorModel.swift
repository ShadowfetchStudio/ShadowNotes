import SwiftUI
import AppKit
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia

public enum SaveState: Equatable {
    case saved, editing, saving
    case failed(String)
}

/// Owns one open note: loads it into the text view, autosaves with a debounce, and reconciles outside changes.
@MainActor
public final class NoteEditorModel: ObservableObject, NoteTextViewHost {
    public let noteID: UUID
    public let services: AppServices
    public let textView: NoteTextView
    @Published public var title: String = "" { didSet { if title != oldValue, !isLoading { markDirty(); textView.relayoutHeader() } } }
    @Published public var item: ItemSummary?
    @Published public var saveState: SaveState = .saved
    @Published public var selectionTick = 0
    /// Bumped to ask the header to take keyboard focus in the title field.
    @Published public var titleFocusRequest = 0
    @Published public var missing = false
    @Published public var wordCount = 0

    private let token = "editor-" + UUID().uuidString
    private var isLoading = false
    private var dirty = false
    private var saveWork: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    private var embedModels: [UUID: EmbedModel] = [:]
    private static let saveQueue = DispatchQueue(label: "shadownotes.autosave", qos: .userInitiated)
    private static var restore: [UUID: (selection: NSRange, scroll: CGFloat)] = [:]

    public init(noteID: UUID, services: AppServices) {
        self.noteID = noteID
        self.services = services
        textView = NoteTextView.make()
        textView.host = self
        textView.scale = CGFloat(Preferences.textScale)
        load()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: Store.didChangeNotification, object: services.store, queue: .main) { [weak self] note in
            guard let change = note.userInfo?["change"] as? StoreChange else { return }
            MainActor.assumeIsolated { self?.storeChanged(change) }
        })
        observers.append(center.addObserver(forName: .noteSelectionDidChange, object: textView, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.selectionTick &+= 1 } }
        })
        observers.append(center.addObserver(forName: .flushEditors, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        })
        observers.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        })
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        })
        observers.append(center.addObserver(forName: .textScaleDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.textView.scale = CGFloat(Preferences.textScale) }
        })
    }

    deinit { for o in observers { NotificationCenter.default.removeObserver(o) } }

    // MARK: Loading

    private func load(keepSelection: Bool = false) {
        isLoading = true
        defer { isLoading = false }
        guard let note = try? services.store.note(noteID) else { missing = true; return }
        let selection = textView.selectedRange()
        item = note.item
        title = note.item.title
        embedModels.removeAll()
        textView.setBlocks(note.blocks)
        wordCount = Self.countWords(note.blocks)
        if keepSelection {
            let length = textView.textStorage?.length ?? 0
            textView.setSelectedRange(NSRange(location: min(selection.location, length), length: 0))
        } else if let saved = Self.restore[noteID] {
            let length = textView.textStorage?.length ?? 0
            textView.setSelectedRange(NSRange(location: min(saved.selection.location, length), length: 0))
            DispatchQueue.main.async { [weak self] in self?.textView.enclosingScrollView?.contentView.scroll(to: NSPoint(x: 0, y: saved.scroll)); self?.textView.enclosingScrollView.map { $0.reflectScrolledClipView($0.contentView) } }
        }
        services.store.markOpened(noteID)
    }

    static func countWords(_ blocks: [ContentBlock]) -> Int {
        blocks.reduce(0) { $0 + $1.plainText.split(whereSeparator: { $0.isWhitespace || $0 == "\u{2028}" }).count }
    }

    public func rememberPosition() {
        Self.restore[noteID] = (textView.selectedRange(), textView.enclosingScrollView?.contentView.bounds.origin.y ?? 0)
    }

    private func storeChanged(_ change: StoreChange) {
        guard change.itemIDs.contains(noteID) || change.scopes.contains(.tags) else { return }
        let outside = !change.sources.subtracting([token]).isEmpty
        guard let fresh = services.store.item(noteID) else { missing = true; return }
        if outside, change.scopes.contains(.content), !dirty, fresh.revision != item?.revision {
            load(keepSelection: true)   // e.g. an accepted agent edit or a restored revision
        } else {
            item = fresh
            if !dirty, fresh.title != title { isLoading = true; title = fresh.title; isLoading = false }
        }
    }

    // MARK: Saving

    public func noteTextDidChange() { markDirty() }

    private func markDirty() {
        dirty = true
        if case .failed = saveState {} else { saveState = .editing }
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    private func snapshot() -> (title: String, blocks: [ContentBlock]) { (title, textView.currentBlocks()) }

    /// Debounced autosave: content is captured on the main thread, written on a background queue.
    public func save() {
        saveWork?.cancel(); saveWork = nil
        guard dirty, !missing else { return }
        dirty = false
        saveState = .saving
        let content = snapshot()
        wordCount = Self.countWords(content.blocks)
        let store = services.store, id = noteID, token = token
        Self.saveQueue.async { [weak self] in
            let result = Result { try store.saveNote(id, title: content.title, blocks: content.blocks, source: token) }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let item):
                    self.item = item
                    if !self.dirty { self.saveState = .saved }
                case .failure(let error):
                    self.dirty = true   // keep the edits in memory and try again on the next change or on Retry
                    self.saveState = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                }
            }
        }
    }

    /// Writes pending edits immediately (switching notes, quitting, before applying an agent change).
    public func flush() {
        saveWork?.cancel(); saveWork = nil
        rememberPosition()
        guard dirty, !missing else { return }
        let content = snapshot()
        Self.saveQueue.sync {}   // let an in-flight save finish first so writes stay ordered
        do {
            item = try services.store.saveNote(noteID, title: content.title, blocks: content.blocks, source: token)
            dirty = false
            saveState = .saved
        } catch {
            saveState = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    // MARK: NoteTextViewHost

    public func embedView(for attachment: BlockAttachment, in textView: NoteTextView) -> NSView {
        let model = embedModels[attachment.block.id] ?? EmbedModel(block: attachment.block, textView: textView, services: services)
        model.block = attachment.block
        embedModels[attachment.block.id] = model
        let host = NSHostingView(rootView: EmbedContainerView(model: model, services: services))
        host.sizingOptions = []
        return host
    }

    public func importFiles(_ urls: [URL]) async -> [ContentBlock] {
        let attachments = await services.importFiles(urls)
        return attachments.map { ContentBlock(kind: $0.category.blockKind, attachmentID: $0.id) }
    }

    public func importImageData(_ data: Data, suggestedName: String) -> ContentBlock? {
        guard let a = services.importData(data, filename: suggestedName) else { return nil }
        if let rep = NSBitmapImageRep(data: data) { services.store.updateAttachmentMetadata(a.id, pixelWidth: rep.pixelsWide, pixelHeight: rep.pixelsHigh, duration: nil) }
        return ContentBlock(kind: a.category.blockKind, attachmentID: a.id)
    }

    public func aspect(forAttachment id: UUID) -> CGFloat? {
        guard let a = services.store.attachment(id), let w = a.pixelWidth, let h = a.pixelHeight, w > 0, h > 0 else { return nil }
        return CGFloat(h) / CGFloat(w)
    }

    public func open(link url: URL) {
        if let id = ItemLink.itemID(from: url.absoluteString) {
            if services.store.item(id)?.trashedAt == nil, services.store.item(id) != nil { flush(); services.openItem(id) }
            else { services.notice("The linked note is in the Trash or no longer exists.") }
        } else if Validation.safeLink(url.absoluteString) != nil {
            NSWorkspace.shared.open(url)
        }
    }

    public func title(forItem id: UUID) -> String? { services.store.item(id)?.displayTitle }

    // MARK: Commands

    public func attachFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.message = "Choose files or folders to add to this note."
        panel.prompt = "Add"
        let mode = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26), pullsDown: false)
        mode.addItems(withTitles: ["Copy into notebook (portable)", "Link to original (saves space)"])
        mode.selectItem(at: Preferences.importMode == .copy ? 0 : 1)
        let label = NSTextField(labelWithString: "When adding:")
        let stack = NSStackView(views: [label, mode])
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        panel.accessoryView = stack
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK else { return }
        let chosen: ImportMode = mode.indexOfSelectedItem == 0 ? .copy : .link
        let anchor = textView.selectedRange().location
        Task { @MainActor in
            let attachments = await services.importFiles(panel.urls, mode: chosen)
            let blocks = attachments.map { ContentBlock(kind: $0.category.blockKind, attachmentID: $0.id) }
            textView.insertBlocks(blocks, at: min(anchor, textView.textStorage?.length ?? 0), actionName: "Add Files")
        }
    }

    public func insertTable() {
        textView.insertBlocks([ContentBlock(kind: .table, table: [["", "", ""], ["", "", ""], ["", "", ""]]), ContentBlock(kind: .paragraph)], actionName: "Insert Table")
    }
    public func insertCode() { textView.insertBlocks([ContentBlock(kind: .code), ContentBlock(kind: .paragraph)], actionName: "Insert Code Block") }
    public func insertDivider() { textView.insertBlocks([ContentBlock(kind: .divider), ContentBlock(kind: .paragraph)], actionName: "Insert Divider") }
    public func insertLinkCard(_ url: String) {
        guard let safe = Validation.safeLink(url) else { services.notice("That doesn't look like a web address."); return }
        textView.insertBlocks([ContentBlock(kind: .link, url: safe), ContentBlock(kind: .paragraph)], actionName: "Insert Link Card")
    }

    public func setTags(_ tags: [String]) {
        do { try services.store.setTags(tags, for: noteID); item = services.store.item(noteID) } catch { services.report(error) }
        textView.relayoutHeader()
    }

    /// Text of the current selection (or the whole note) for sending to an agent or copying.
    public func selectedPlainText() -> String {
        let range = textView.selectedRange()
        guard range.length > 0, let storage = textView.textStorage else { return textView.currentBlocks().plainText }
        return BlockTextConverter.blocks(from: storage.attributedSubstring(from: range)).blocks.plainText
    }

    public func focusBody() { textView.window?.makeFirstResponder(textView) }
    public func focusTitle() {
        guard item?.trashedAt == nil else { return }
        textView.scrollToBeginningOfDocument(nil)
        titleFocusRequest &+= 1
    }
}

public extension Notification.Name {
    /// Posted before an operation that needs every open editor's pending edits on disk.
    static let flushEditors = Notification.Name("ShadowNotesFlushEditors")
    static let textScaleDidChange = Notification.Name("ShadowNotesTextScaleDidChange")
}

/// Records a voice memo to a temporary file. The microphone is requested only when the user starts recording.
@MainActor
final class VoiceRecorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var elapsed: TimeInterval = 0
    @Published var denied = false
    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var url: URL?

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in Task { @MainActor in if granted { self.begin() } else { self.denied = true } } }
        default: denied = true
        }
    }

    private func begin() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Voice Memo \(Self.stamp()).m4a")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]
        guard let r = try? AVAudioRecorder(url: url, settings: settings), r.record() else { denied = true; return }
        recorder = r; self.url = url; isRecording = true; elapsed = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in Task { @MainActor in self?.elapsed = self?.recorder?.currentTime ?? 0 } }
    }

    /// Stops and returns the recorded file, or nil when nothing usable was recorded.
    func stop() -> URL? {
        timer?.invalidate(); timer = nil
        recorder?.stop(); recorder = nil
        isRecording = false
        defer { url = nil }
        guard let url, elapsed > 0.3 else { if let url { try? FileManager.default.removeItem(at: url) }; return nil }
        return url
    }

    func cancel() { if let u = stop() { try? FileManager.default.removeItem(at: u) } }

    static func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: Date())
    }
}

import AVFoundation
