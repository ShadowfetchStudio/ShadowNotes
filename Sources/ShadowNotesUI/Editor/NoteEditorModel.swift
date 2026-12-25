import SwiftUI
import AppKit
import UniformTypeIdentifiers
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
    var isUnmounted = false
    // A write's result becomes visible after its queue barrier or main-queue completion.
    private final class PendingWrite: @unchecked Sendable {
        var result: Result<ItemSummary, Error>?
    }
    private var pendingWrite: PendingWrite?
    private var baseRevision = 0
    private var saveWork: DispatchWorkItem?
    private let draftSession = UUID()
    private var checkpointWork: DispatchWorkItem?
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
        textView.isExpandedWidth = Preferences.expandedNoteWidth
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
        observers.append(center.addObserver(forName: .noteWidthDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.textView.isExpandedWidth = Preferences.expandedNoteWidth }
        })
    }

    deinit { for o in observers { NotificationCenter.default.removeObserver(o) } }

    // MARK: Loading

    private func load(keepSelection: Bool = false) {
        isLoading = true
        defer { isLoading = false }
        guard let note = try? services.store.note(noteID) else { missing = true; return }
        let selection = textView.selectedRange()
        baseRevision = note.item.revision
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
            textView.initialScrollOffset = saved.scroll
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
        guard !dirty, pendingWrite == nil else { return }
        guard let fresh = services.store.item(noteID) else { missing = true; return }
        if fresh.revision != baseRevision {
            load(keepSelection: true)
        } else {
            item = fresh
        }
    }

    // MARK: Saving

    public func noteTextDidChange() { markDirty() }

    private func markDirty() {
        dirty = true
        // Coalesce rapid typing without waiting for a pause. Serialization and disk I/O
        // share the autosave queue, so an older checkpoint never follows a newer save.
        if checkpointWork == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.checkpointWork = nil
                guard self.dirty, !self.missing else { return }
                let content = self.snapshot(), store = self.services.store, session = self.draftSession, id = self.noteID
                Self.saveQueue.async { [weak self] in
                    do {
                        try store.checkpointDraft(session, noteID: id, title: content.title, blocks: content.blocks)
                    } catch {
                        DispatchQueue.main.async {
                            if let self, self.dirty { self.saveState = .failed(error.localizedDescription) }
                        }
                    }
                }
            }
            checkpointWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
        }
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
        guard pendingWrite == nil else { return }
        dirty = false
        saveState = .saving
        let content = snapshot()
        wordCount = Self.countWords(content.blocks)
        let store = services.store, id = noteID, token = token, expected = baseRevision
        let session = draftSession
        let write = PendingWrite()
        pendingWrite = write
        Self.saveQueue.async { [weak self] in
            write.result = Result { try store.commitDraft(session, noteID: id, title: content.title, blocks: content.blocks, expectedRevision: expected, source: token) }
            DispatchQueue.main.async {
                guard let self, self.pendingWrite === write else { return }
                self.complete(write)
                if self.dirty, self.saveWork == nil, self.saveState == .editing { self.save() }
            }
        }
    }

    private func complete(_ write: PendingWrite) {
        guard let result = write.result else { return }
        pendingWrite = nil
        switch result {
        case .success(let saved):
            item = saved
            baseRevision = saved.revision
            saveState = dirty ? .editing : .saved
            if !dirty, let current = services.store.item(noteID), current.revision != baseRevision {
                load(keepSelection: true)
            }
        case .failure(let error):
            handleWriteFailure(error)
        }
    }

    private func handleWriteFailure(_ error: Error) {
        dirty = true
        if (error as? StorageError)?.code == "revision_conflict" {
            // A second editor or an accepted proposal won the race. Preserve both versions.
            do {
                let content = snapshot()
                Self.saveQueue.sync {}
                let copy = try services.store.preserveConflictingDraft(draftSession, noteID: noteID, title: content.title, blocks: content.blocks)
                dirty = false
                saveState = .saved
                load(keepSelection: true)
                services.notice("The original changed elsewhere. Your edits were saved in a separate note.",
                                actionTitle: "Open Copy") { [weak services] in services?.openItem(copy.id) }
                return
            } catch {
                saveState = .failed(error.localizedDescription)
                services.report(error)
                return
            }
        }
        saveState = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        services.report(error)
    }

    /// Writes pending edits immediately (switching notes, quitting, before applying an agent change).
    public func flush() {
        saveWork?.cancel(); saveWork = nil
        checkpointWork?.cancel(); checkpointWork = nil
        rememberPosition()
        if dirty || pendingWrite != nil { Self.saveQueue.sync {} }
        if let write = pendingWrite {
            complete(write)
        }
        guard dirty, !missing else { return }
        let content = snapshot()
        do {
            let saved = try services.store.commitDraft(draftSession, noteID: noteID, title: content.title, blocks: content.blocks,
                                                   expectedRevision: baseRevision, source: token)
            item = saved
            baseRevision = saved.revision
            dirty = false
            saveState = .saved
        } catch {
            handleWriteFailure(error)
        }
    }

    // MARK: NoteTextViewHost

    public func embedView(for attachment: BlockAttachment, in textView: NoteTextView) -> NSView {
        let model = embedModels[attachment.block.id] ?? EmbedModel(block: attachment.block, textView: textView, services: services)
        model.block = attachment.block
        embedModels[attachment.block.id] = model
        let host = NSHostingView(rootView: EmbedContainerView(model: model))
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

    /// Persists imported blocks directly into `Store` when the user navigated away from this note before an async import finished.
    static func appendBlocksDirectly(_ blocks: [ContentBlock], to noteID: UUID, in services: AppServices) {
        guard !blocks.isEmpty else { return }
        do {
            let note = try services.store.note(noteID)
            guard note.item.trashedAt == nil else { return }
            _ = try services.store.saveNote(noteID, title: note.item.title, blocks: note.blocks + blocks, expectedRevision: note.item.revision)
        } catch {
            services.report(error)
        }
    }

    public func attachMedia() {
        guard item?.trashedAt == nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .movie, .mpeg4Movie, .quickTimeMovie, .svg, .pdf, .audio]
        panel.message = "Choose graphics, 4K videos, photos, audio, or PDFs to embed in this note."
        panel.prompt = "Insert"
        let mode = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26), pullsDown: false)
        mode.addItems(withTitles: ["Copy into notebook (portable)", "Link to original (saves space)"])
        mode.selectItem(at: Preferences.importMode == .copy ? 0 : 1)
        let label = NSTextField(labelWithString: "When inserting:")
        let stack = NSStackView(views: [label, mode])
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        panel.accessoryView = stack
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK else { return }
        let chosen: ImportMode = mode.indexOfSelectedItem == 0 ? .copy : .link
        let anchor = textView.selectedRange().location
        let targetNoteID = noteID
        let services = self.services
        Task { @MainActor [weak self] in
            let attachments = await services.importFiles(panel.urls, mode: chosen)
            let blocks = attachments.map { ContentBlock(kind: $0.category.blockKind, attachmentID: $0.id) }
            guard !blocks.isEmpty else { return }
            if let self, !self.isUnmounted, self.textView.window != nil {
                self.textView.insertBlocks(blocks, at: min(anchor, self.textView.textStorage?.length ?? 0), actionName: "Insert Media")
            } else {
                Self.appendBlocksDirectly(blocks, to: targetNoteID, in: services)
            }
        }
    }

    public func attachFiles() {
        guard item?.trashedAt == nil else { return }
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
        let targetNoteID = noteID
        let services = self.services
        Task { @MainActor [weak self] in
            let attachments = await services.importFiles(panel.urls, mode: chosen)
            let blocks = attachments.map { ContentBlock(kind: $0.category.blockKind, attachmentID: $0.id) }
            guard !blocks.isEmpty else { return }
            if let self, !self.isUnmounted, self.textView.window != nil {
                self.textView.insertBlocks(blocks, at: min(anchor, self.textView.textStorage?.length ?? 0), actionName: "Add Files")
            } else {
                Self.appendBlocksDirectly(blocks, to: targetNoteID, in: services)
            }
        }
    }

    public func insertTable() {
        guard item?.trashedAt == nil else { return }
        textView.insertBlocks([ContentBlock(kind: .table, table: [["", "", ""], ["", "", ""], ["", "", ""]]), ContentBlock(kind: .paragraph)], actionName: "Insert Table")
    }
    public func insertCode() {
        guard item?.trashedAt == nil else { return }
        textView.insertBlocks([ContentBlock(kind: .code), ContentBlock(kind: .paragraph)], actionName: "Insert Code Block")
    }
    public func insertDivider() {
        guard item?.trashedAt == nil else { return }
        textView.insertBlocks([ContentBlock(kind: .divider), ContentBlock(kind: .paragraph)], actionName: "Insert Divider")
    }
    public func insertLinkCard(_ url: String) {
        guard item?.trashedAt == nil else { return }
        guard let safe = Validation.safeLink(url) else { services.notice("That doesn't look like a web address."); return }
        textView.insertBlocks([ContentBlock(kind: .link, url: safe), ContentBlock(kind: .paragraph)], actionName: "Insert Link Card")
    }

    public func setTags(_ tags: [String]) {
        guard item?.trashedAt == nil else { return }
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
    static let noteWidthDidChange = Notification.Name("ShadowNotesNoteWidthDidChange")
}

/// Records a voice memo to a temporary file. The microphone is requested only when the user starts recording.
@MainActor
final class VoiceRecorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var elapsed: TimeInterval = 0
    @Published var denied = false
    @Published var errorMessage: String?

    private final class Resources {
        var recorder: AVAudioRecorder?
        var timer: Timer?
        var url: URL?
        deinit {
            timer?.invalidate()
            recorder?.stop()
            if let url { try? FileManager.default.removeItem(at: url) }
        }
    }
    private let resources = Resources()

    func refreshPermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        denied = (status == .denied || status == .restricted)
        if !denied { errorMessage = nil }
    }

    func start() {
        errorMessage = nil
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            denied = false
            begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    if granted { self.denied = false; self.begin() } else { self.denied = true }
                }
            }
        default:
            denied = true
        }
    }

    private func begin() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Voice Memo \(Self.stamp()).m4a")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]
        do {
            let r = try AVAudioRecorder(url: url, settings: settings)
            guard r.record() else {
                try? FileManager.default.removeItem(at: url)
                errorMessage = "Could not start recording. Check that a microphone is connected and try again."
                return
            }
            resources.recorder = r; resources.url = url; isRecording = true; elapsed = 0
            resources.timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.elapsed = self?.resources.recorder?.currentTime ?? 0 }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            errorMessage = "Could not start recording: \(error.localizedDescription)"
        }
    }

    /// Stops and returns the recorded file, or nil when nothing usable was recorded.
    func stop() -> URL? {
        resources.timer?.invalidate(); resources.timer = nil
        resources.recorder?.stop(); resources.recorder = nil
        isRecording = false
        let url = resources.url
        resources.url = nil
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
