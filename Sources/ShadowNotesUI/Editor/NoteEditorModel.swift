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
    let voiceRecorder: VoiceRecorder
    @Published public var title: String = "" { didSet { if title != oldValue, !isLoading { markDirty(); textView.relayoutHeader() } } }
    @Published public var item: ItemSummary?
    @Published public private(set) var saveState: SaveState = .saved {
        didSet { if oldValue != saveState { services.retainUntilSaved(self) } }
    }
    @Published public var selectionTick = 0
    /// Bumped to ask the header to take keyboard focus in the title field.
    @Published public var titleFocusRequest = 0
    @Published public var missing = false
    @Published public var wordCount = 0

    private let token = "editor-" + UUID().uuidString
    private var isLoading = false
    private var unacknowledgedMemos: [UUID: URL] = [:]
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
    private struct WritingPosition: Codable, Equatable {
        let selection: NSRange
        let scroll: CGFloat
    }
    private var lastPosition: WritingPosition?
    private var positionKey: String { "writingPosition:" + noteID.uuidString }

    public init(noteID: UUID, services: AppServices) {
        self.noteID = noteID
        self.services = services
        voiceRecorder = VoiceRecorder(directory: services.pendingMemos)
        textView = NoteTextView.make()
        textView.host = self
        textView.scale = CGFloat(Preferences.textScale)
        textView.isExpandedWidth = Preferences.expandedNoteWidth
        load()
        services.register(self)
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
        let note: NoteContent
        do { note = try services.store.note(noteID) }
        catch {
            missing = true
            textView.isEditable = false
            services.report(error)
            return
        }
        missing = false
        textView.isEditable = note.item.trashedAt == nil
        let selection = textView.selectedRange()
        baseRevision = note.item.revision
        item = note.item
        title = note.item.title
        embedModels.removeAll()
        textView.setBlocks(note.blocks)
        wordCount = Self.countWords(note.blocks)
        if keepSelection {
            restoreSelection(selection)
        } else if let raw = services.store.meta(positionKey),
                  let saved = try? JSONDecoder().decode(WritingPosition.self, from: Data(raw.utf8)) {
            lastPosition = saved
            restoreSelection(saved.selection)
            textView.initialScrollOffset = max(0, saved.scroll)
        }
        services.store.markOpened(noteID)
    }

    static func countWords(_ blocks: [ContentBlock]) -> Int {
        blocks.reduce(0) { $0 + $1.plainText.split(whereSeparator: { $0.isWhitespace || $0 == "\u{2028}" }).count }
    }

    public func rememberPosition() {
        guard !missing, !textView.hasMarkedText() else { return }
        let position = WritingPosition(selection: textView.selectedRange(),
                                       scroll: textView.enclosingScrollView?.contentView.bounds.origin.y ?? lastPosition?.scroll ?? 0)
        guard position != lastPosition, let data = try? JSONEncoder().encode(position) else { return }
        services.store.setMeta(positionKey, String(decoding: data, as: UTF8.self))
        lastPosition = position
    }

    private func restoreSelection(_ range: NSRange) {
        let text = textView.string as NSString
        let start = max(0, min(range.location, max(0, text.length - 1)))
        let count = max(0, min(range.length, text.length - start))
        if count > 0 {
            textView.setSelectedRange(text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: count)))
        } else {
            let caret = start < text.length ? text.rangeOfComposedCharacterSequence(at: start).location : start
            textView.setSelectedRange(NSRange(location: caret, length: 0))
        }
    }

    private func storeChanged(_ change: StoreChange) {
        guard change.itemIDs.contains(noteID) || change.scopes.contains(.tags) || change.scopes.contains(.notebooks) else { return }
        guard !dirty, pendingWrite == nil else { return }
        guard let fresh = services.store.item(noteID) else { missing = true; textView.isEditable = false; return }
        textView.isEditable = fresh.trashedAt == nil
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
                guard self.dirty, !self.missing, !self.textView.hasMarkedText() else { return }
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
        guard dirty, !missing, !textView.hasMarkedText() else { return }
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
            acknowledgeMemos()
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
        guard !textView.hasMarkedText() else { return }
        textView.finishDeferredInsertions()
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
            acknowledgeMemos()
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
        guard let image = services.pastedImage(data, filename: suggestedName) else { return nil }
        return ContentBlock(kind: image.category.blockKind, attachmentID: image.id)
    }

    func pasteLargeBitmap(_ bytes: Data, filename: String) {
        insertAttachments(near: textView.importAnchor(), name: "Paste Image", memo: nil) { [services] in
            await services.largePastedImage(bytes, filename: filename)
        }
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

    public func attachMedia() { chooseFiles(mediaOnly: true) }
    public func attachFiles() { chooseFiles(mediaOnly: false) }

    private func chooseFiles(mediaOnly: Bool) {
        guard item?.trashedAt == nil, textView.isEditable else { return }
        let panel = NSOpenPanel()
        services.preparePanel(panel)
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = !mediaOnly
        if mediaOnly {
            panel.allowedContentTypes = [.image, .movie, .mpeg4Movie, .quickTimeMovie, .svg, .pdf, .audio]
        }
        panel.message = mediaOnly ? "Choose photos, graphics, videos, audio or PDFs to insert." : "Choose files or folders to add to this note."
        panel.prompt = mediaOnly ? "Insert" : "Add"
        let mode = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26), pullsDown: false)
        mode.addItems(withTitles: ["Copy into notebook (portable)", "Link to original (saves space)"])
        mode.selectItem(at: Preferences.importMode == .copy ? 0 : 1)
        mode.setAccessibilityLabel("Attachment storage")
        let label = NSTextField(labelWithString: "When inserting:")
        let stack = NSStackView(views: [label, mode])
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        panel.accessoryView = stack
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK else { return }
        addFiles(panel.urls, near: textView.importAnchor(), name: mediaOnly ? "Insert Media" : "Add Files",
                 mode: mode.indexOfSelectedItem == 0 ? .copy : .link)
    }

    /// All entry points use the same stable target. Never redirect a slow
    /// import to whichever note happens to be selected when the copy ends.
    @discardableResult
    func addFiles(_ urls: [URL], near anchor: NoteTextView.ImportAnchor, name: String,
                  mode: ImportMode? = nil, memo: URL? = nil) -> Task<Void, Never> {
        insertAttachments(near: anchor, name: name, memo: memo) { [services] in
            await services.importFiles(urls, mode: mode)
        }
    }

    @discardableResult
    private func insertAttachments(near anchor: NoteTextView.ImportAnchor, name: String, memo: URL?,
                                   load: @escaping @MainActor () async -> [Attachment]) -> Task<Void, Never> {
        let services = services, id = noteID
        let ticket = services.beginInsertion()
        return Task { @MainActor [weak self] in
            let attachments = await load()
            let blocks = attachments.map { ContentBlock(kind: memo == nil ? $0.category.blockKind : .audio, attachmentID: $0.id) }
            let complete: (Bool) -> Void = { saved in
                services.finishInsertion(ticket)
                if let memo { services.finishMemo(memo, saved: saved) }
            }
            guard !blocks.isEmpty else { complete(false); return }
            let editor = self.flatMap { $0.isUnmounted ? nil : $0 } ?? services.mountedEditor(for: id)
            if let editor {
                editor.textView.insertImported(blocks, near: anchor, name: name) { [weak editor] inserted in
                    guard inserted, let editor else {
                        services.discardUnusedImports(attachments)
                        if services.banner?.isError != true {
                            services.notice("The note is no longer editable. Your original files are unchanged.")
                        }
                        complete(false)
                        return
                    }
                    editor.flush()
                    if let memo, let attachment = blocks.first?.attachmentID {
                        let saved = editor.saveState == .saved && editor.saveIncludes(blocks)
                        if !saved { editor.unacknowledgedMemos[attachment] = memo }
                        complete(saved)
                    } else { complete(editor.saveState == .saved) }
                }
                return
            }
            do {
                let note = try services.store.note(id)
                guard note.item.trashedAt == nil else {
                    services.discardUnusedImports(attachments)
                    services.notice("The note was moved to Trash before the files could be added.")
                    complete(false)
                    return
                }
                var content = note.blocks
                if let key = anchor.blockID, let index = content.firstIndex(where: { $0.id.uuidString == key }) {
                    if content[index].kind.isText && content[index].plainText.isEmpty {
                        content.replaceSubrange(index...index, with: blocks)
                    } else { content.insert(contentsOf: blocks, at: anchor.atStart ? index : index + 1) }
                } else { content.append(contentsOf: blocks) }
                _ = try services.store.saveNote(id, blocks: content, expectedRevision: note.item.revision)
                complete(true)
            } catch {
                services.discardUnusedImports(attachments)
                services.report(error)
                complete(false)
            }
        }
    }

    private func saveIncludes(_ blocks: [ContentBlock]) -> Bool {
        guard let saved = try? services.store.note(noteID) else { return false }
        let ids = Set(saved.blocks.compactMap(\.attachmentID))
        return blocks.allSatisfy { block in block.attachmentID.map { ids.contains($0) } ?? false }
    }

    private func acknowledgeMemos() {
        guard !unacknowledgedMemos.isEmpty, let saved = try? services.store.note(noteID) else { return }
        for id in saved.blocks.compactMap(\.attachmentID) {
            if let file = unacknowledgedMemos.removeValue(forKey: id) { services.finishMemo(file, saved: true) }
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

    func removeTag(_ tag: String) {
        // The chip can predate a refresh. Remove only the tag the writer clicked.
        guard let tags = item?.tags, tags.contains(tag) else { return }
        setTags(tags.filter { $0 != tag })
    }

    public func setTags(_ tags: [String]) {
        _ = writeTags(tags)
    }

    func commitTagEntry(_ entry: inout String) -> Bool {
        let parts = entry.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
        guard parts.isEmpty || writeTags((item?.tags ?? []) + parts) else { return false }
        entry = ""
        return true
    }

    private func writeTags(_ tags: [String]) -> Bool {
        guard let item, item.trashedAt == nil, !missing else { return false }
        do {
            for tag in tags { try Validation.validateTagEntry(tag) }
            try services.store.setTags(tags, for: noteID, replacing: item.tags)
            self.item = services.store.item(noteID)
            textView.relayoutHeader()
            return true
        } catch {
            services.report(error)
            return false
        }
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
