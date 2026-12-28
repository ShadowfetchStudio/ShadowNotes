import SwiftUI
import AppKit
import Darwin
import ImageIO
import Combine
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia
import ShadowNotesAgentService

public struct ImportJob: Identifiable, Equatable {
    public let id = UUID()
    public var filename: String
    public var position = 0
    public var count = 0
    public var progress: Double = 0
    public var isFinished = false
}

struct ExportJob: Identifiable {
    let id = UUID()
    let label: String
    let cancellation = AtomicFlag()
}

public struct Banner: Identifiable, Equatable {
    public let id = UUID()
    public var message: String
    public var isError: Bool
    public var actionTitle: String?
}

/// Shared, window-independent services: the store, media helpers, the import pipeline and user-facing messages.
@MainActor
public final class AppServices: ObservableObject {
    public let store: Store
    public let thumbnails: ThumbnailService
    public let indexer: MediaIndexer
    let storageJob = StorageJob()
    let quickCapture = QuickCaptureDrafts()
    /// Local agent transports. Started only while Connected Agents is switched on.
    public let bridge: AgentBridge
    @Published public private(set) var agentsEnabled = false
    @Published public private(set) var httpPort: UInt16?
    /// Why the bridge could not start, in plain words.
    @Published public var bridgeError: String?
    @Published public private(set) var pendingProposals = 0

    @Published public var importJobs: [ImportJob] = []
    @Published private(set) var exportJobs: [ExportJob] = []
    private var preparingFiles: [UUID: (job: ExportJob, task: Task<URL, Error>)] = [:]
    @Published public var banner: Banner? {
        didSet {
            guard let banner else { messageAction = nil; return }
            guard banner.id != oldValue?.id else { return }
            let message = [banner.isError ? "Problem." : nil, banner.message, banner.actionTitle].compactMap { $0 }.joined(separator: " ")
            announce(message, banner.isError ? .high : .medium)
        }
    }
    @Published public var previewAttachmentID: UUID?
    @Published public var indexingRemaining = 0
    /// Bumped only when an attachment's underlying file changes (relink, convert, restore), never during background OCR.
    @Published public var attachmentGeneration = 0
    @Published public private(set) var attachmentRevisions: [UUID: Int] = [:]

    /// Set by the main window: navigates to an item.
    public var openItem: (UUID) -> Void = { _ in }
    var openNewWindow: (() -> Void)?
    // The pet's standalone NSPanel is outside SwiftUI's Settings scene.
    var openSettingsWindow: (() -> Void)?

    private var pendingCommands: [AppCommand] = []
    private var openingWindow = false

    /// Handles menu and pet actions even with all main windows closed. Do not
    /// guess how long rebuilding a window and loading the library will take.
    func presentMain(_ command: AppCommand? = nil) {
        if let command { pendingCommands.append(command) }
        NSApp.activate()
        if let window = NSApp.orderedWindows.first(where: {
            ($0.isVisible || $0.isMiniaturized) && $0.identifier?.rawValue.hasPrefix("main-") == true
        }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            if window.isKeyWindow { mainWindowReady(window) }
        } else if !openingWindow, let openNewWindow {
            openingWindow = true
            openNewWindow()
        }
    }

    func mainWindowReady(_ window: NSWindow) {
        guard window.isKeyWindow else { return }
        openingWindow = false
        let commands = pendingCommands
        pendingCommands.removeAll()
        for command in commands { command.post() }
    }
    private var messageAction: (() -> Void)?
    /// Bind to a particular message. A click from another window must never
    /// activate a replacement action or erase an error raised by this one.
    public var bannerAction: (() -> Void)? {
        get {
            guard let id = banner?.id, messageAction != nil else { return nil }
            return { [weak self] in
                guard let self, self.banner?.id == id else { return }
                let action = self.messageAction
                self.banner = nil
                action?()
            }
        }
        set { messageAction = newValue }
    }

    var announce: (String, NSAccessibilityPriorityLevel) -> Void = { message, priority in
        guard NSApp?.isActive == true, let window = NSApp.keyWindow else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: priority.rawValue])
    }
    private var activeImportCancels: [UUID: AtomicFlag] = [:]
    private var observers: [NSObjectProtocol] = []
    private let editors = NSHashTable<NoteEditorModel>.weakObjects()
    // A window can be closed while its volume is unavailable. Keep the actual editor,
    // including its undo history, alive until retry succeeds or it is shown again.
    private var unsavedEditors: [ObjectIdentifier: NoteEditorModel] = [:]
    /// Card text can outlive the floating text field and its window if a
    /// volume stops accepting writes. A failed recovery blocks normal quit.
    private var pendingBoardTexts: [UUID: BoardTextDraft] = [:]

    func preserveBoardText(_ draft: BoardTextDraft) {
        pendingBoardTexts[draft.id] = draft
        retryBoardText(draft)
    }

    private func retryBoardText(_ draft: BoardTextDraft) {
        do {
            let copy = try store.preserveConflictingDraft(draft.id, noteID: draft.boardID,
                                                         title: draft.title, blocks: draft.blocks)
            pendingBoardTexts[draft.id] = nil
            notice("The board couldn’t accept this edit. The full text is in Recovered Drafts.",
                   actionTitle: "Open Copy") { [weak self] in self?.openItem(copy.id) }
        } catch {
            bannerAction = { [weak self] in
                if let pending = self?.pendingBoardTexts[draft.id] { self?.retryBoardText(pending) }
            }
            banner = Banner(message: "Board text is still unsaved. Check the available space and try again.",
                            isError: true, actionTitle: "Retry")
        }
    }

    func register(_ editor: NoteEditorModel) { editors.add(editor) }

    func mountedEditor(for id: UUID) -> NoteEditorModel? {
        editors.allObjects.first { !$0.isUnmounted && $0.noteID == id && $0.textView.window != nil }
    }

    private var insertionTickets = Set<UUID>()
    func beginInsertion() -> UUID {
        let id = UUID()
        insertionTickets.insert(id)
        return id
    }
    func finishInsertion(_ id: UUID) { insertionTickets.remove(id) }
    var hasPendingInsertions: Bool { !insertionTickets.isEmpty || !activeImportCancels.isEmpty }
    var isRecording: Bool { editors.allObjects.contains { $0.voiceRecorder.isRecording } }

    var pendingMemos: URL { store.paths.root.appendingPathComponent("Unfinished Voice Memos", isDirectory: true) }

    func showPendingMemosIfNeeded() {
        guard banner == nil, let files = try? FileManager.default.contentsOfDirectory(at: pendingMemos,
              includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
              let memo = files.first(where: { $0.pathExtension == "m4a" }) else { return }
        finishMemo(memo, saved: false)
    }

    func finishMemo(_ url: URL, saved: Bool) {
        guard url.deletingLastPathComponent().standardizedFileURL == pendingMemos.standardizedFileURL,
              url.pathExtension == "m4a", FileManager.default.fileExists(atPath: url.path) else { return }
        if saved {
            do { try FileManager.default.removeItem(at: url); return }
            catch { /* Keep the original reachable. */ }
        }
        bannerAction = { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        banner = Banner(message: saved ? "The note was saved. An extra voice memo copy remains." :
                        "A voice memo wasn’t added. It’s in Unfinished Voice Memos. Use Insert Media to try again.",
                        isError: true, actionTitle: "Show in Finder")
    }

    func editor(for id: UUID) -> NoteEditorModel {
        if let pending = unsavedEditors.values.first(where: { $0.noteID == id && $0.isUnmounted }) {
            pending.isUnmounted = false
            return pending
        }
        return NoteEditorModel(noteID: id, services: self)
    }

    func retainUntilSaved(_ editor: NoteEditorModel) {
        let key = ObjectIdentifier(editor)
        if case .failed = editor.saveState { unsavedEditors[key] = editor }
        else if editor.saveState == .saved { unsavedEditors[key] = nil }
    }

    /// Commit embedded controls before inspecting the final note state. A notification
    /// alone cannot tell its sender that a store write failed.
    func flushForTransition() -> Bool {
        if isRecording {
            notice("Stop and add the voice memo or cancel recording before leaving the note.")
            return false
        }
        if let composing = editors.allObjects.first(where: { $0.textView.hasMarkedText() }) {
            composing.focusBody()
            notice("Finish composing text before leaving this note.")
            return false
        }
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        for draft in Array(pendingBoardTexts.values) { retryBoardText(draft) }
        guard pendingBoardTexts.isEmpty else { return false }
        for editor in editors.allObjects {
            if editor.saveState == .editing || editor.saveState == .saving { editor.flush() }
            if case .failed(let reason) = editor.saveState {
                let id = editor.noteID
                bannerAction = { [weak self] in self?.openItem(id) }
                banner = Banner(message: "Changes couldn’t be saved. \(reason)", isError: true, actionTitle: "Show Note")
                return false
            }
        }
        return true
    }

    @discardableResult
    func changeItems(_ ids: [UUID], _ action: Store.ItemAction) -> Bool {
        do { try store.changeItems(ids, action: action); return true }
        catch { report(error); return false }
    }

    public init(store: Store) {
        self.store = store
        thumbnails = ThumbnailService(store: store)
        indexer = MediaIndexer(store: store)
        bridge = AgentBridge(store: store, appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")
        pendingProposals = store.reviewProposalCount
        indexer.recognizesTextInImages = Preferences.recognizeTextInImages
        indexer.onProgress = { [weak self] p in
            Task { @MainActor in
                let remaining = p.isRunning ? p.remaining : 0
                if self?.indexingRemaining != remaining { self?.indexingRemaining = remaining }
            }
        }
        observers.append(NotificationCenter.default.addObserver(forName: Store.didChangeNotification, object: store, queue: .main) { [weak self] note in
            guard let change = note.userInfo?["change"] as? StoreChange else { return }
            guard change.scopes.contains(.proposals) else { return }
            Task { @MainActor in
                guard let self else { return }
                let next = self.store.reviewProposalCount
                if self.pendingProposals != next { self.pendingProposals = next }
            }
        })
    }

    deinit { for o in observers { NotificationCenter.default.removeObserver(o) } }

    public func attachmentRevision(for id: UUID) -> Int {
        attachmentRevisions[id] ?? 0
    }

    public func notifyAttachmentFileChanged(_ id: UUID) {
        preparingFiles.removeValue(forKey: id)?.job.cancellation.value = true
        thumbnails.invalidate(id)
        try? FileManager.default.removeItem(at: store.paths.caches.appendingPathComponent("Open/\(id.uuidString)", isDirectory: true))
        attachmentRevisions[id, default: 0] += 1
        attachmentGeneration += 1
    }

    /// Opens the attachment preview sheet only in the originating window.
    public func openPreview(_ attachmentID: UUID, from window: NSWindow? = nil) {
        let target = window ?? NSApp.keyWindow
        NotificationCenter.default.post(name: .openAttachmentPreview, object: self, userInfo: ["attachmentID": attachmentID, "window": target as Any])
    }

    // MARK: Agents

    /// Path of the bundled `shadownotes-agent` helper that agent clients launch.
    public var helperPath: String {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/shadownotes-agent")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled.path }
        return Bundle.main.url(forAuxiliaryExecutable: "shadownotes-agent")?.path ?? bundled.path
    }

    /// Applies the saved Connected Agents switches. Called once at launch.
    public func startAgentBridgeIfEnabled() {
        if Preferences.agentsEnabled { setAgentsEnabled(true) }
    }

    public func setAgentsEnabled(_ on: Bool) {
        Preferences.agentsEnabled = on
        bridgeError = nil
        if on {
            do { try bridge.start(); agentsEnabled = true } catch {
                agentsEnabled = false
                bridgeError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            if agentsEnabled, Preferences.agentHTTPEnabled { setHTTPEnabled(true) }
        } else {
            bridge.stopHTTP(); bridge.stop()
            agentsEnabled = false; httpPort = nil
        }
    }

    /// The loopback HTTP listener (127.0.0.1 only). Off unless the user switches it on.
    public func setHTTPEnabled(_ on: Bool) {
        Preferences.agentHTTPEnabled = on
        bridgeError = nil
        if on, agentsEnabled {
            do { try bridge.startHTTP(port: UInt16(Preferences.agentHTTPPort)); httpPort = bridge.httpPort } catch {
                httpPort = nil
                bridgeError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        } else { bridge.stopHTTP(); httpPort = nil }
    }

    // MARK: Messages

    public func report(_ error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        if (error as? StorageError)?.code == "cancelled" { return }
        bannerAction = nil
        banner = Banner(message: message, isError: true)
    }

    public func notice(_ message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        bannerAction = action
        let b = Banner(message: message, isError: false, actionTitle: actionTitle)
        banner = b
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: actionTitle == nil ? 4_000_000_000 : 9_000_000_000)
            if self?.banner?.id == b.id { self?.banner = nil }
        }
    }

    /// Reading and verifying full-size attachments must not block typing.
    @discardableResult
    func exportItems(_ ids: [UUID], to directory: URL, format: Store.TextExportFormat) -> Task<Void, Never> {
        let job = ExportJob(label: format == .markdown ? "Exporting Markdown" : "Exporting plain text")
        exportJobs.append(job)
        let store = self.store
        return Task {
            defer { exportJobs.removeAll { $0.id == job.id } }
            do {
                let urls = try await withTaskCancellationHandler {
                    try await Task.detached(priority: .userInitiated) {
                        try store.exportNotes(ids, to: directory, format: format, isCancelled: { job.cancellation.value })
                    }.value
                } onCancel: { job.cancellation.value = true }
                let name = urls.count == 1 ? "1 item" : "\(urls.count) items"
                notice("Exported \(name).", actionTitle: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            } catch let failure as StorageError where failure.code == "cancelled" {
                notice("Export cancelled.")
            } catch { report(error) }
        }
    }

    // MARK: Importing

    /// Never start a UI test file panel in the user's Documents folder.
    /// Only its starting directory is set. Selection and confirmation stay native.
    func preparePanel(_ panel: NSSavePanel) {
        #if DEBUG
        if Bundle.main.bundleIdentifier?.hasPrefix("studio.shadowfetch.ShadowNotes.QA") == true,
           ProcessInfo.processInfo.environment["SHADOWNOTES_WORKSPACE"] == store.paths.root.path {
            panel.directoryURL = store.paths.root.deletingLastPathComponent().appendingPathComponent("Fixtures", isDirectory: true)
        }
        #endif
    }

    public var isImporting: Bool { !activeImportCancels.isEmpty }

    public func cancelImports() {
        for flag in activeImportCancels.values { flag.value = true }
    }

    /// Expand regular files only. Let callers detect overflow by asking for
    /// one extra entry instead of silently truncating a selected folder.
    nonisolated static func expand(_ urls: [URL], limit: Int = 2_000, cancelled: () -> Bool = { false }) -> [URL] {
        var out: [URL] = []
        let fm = FileManager.default
        for url in urls {
            guard !cancelled(), out.count < limit else { break }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { out.append(url); continue }
            if !isDir.boolValue || url.pathExtension == "app" { out.append(url); continue }
            if (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true { continue }
            let e = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while !cancelled(), out.count < limit, let file = e?.nextObject() as? URL {
                let v = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if v?.isRegularFile == true, v?.isSymbolicLink != true { out.append(file) }
            }
        }
        return out
    }

    /// User cancellation and task cancellation invalidate the entire batch.
    /// An unreadable individual file still permits other files to be inserted.
    @discardableResult
    public func importFiles(_ urls: [URL], mode: ImportMode? = nil) async -> [Attachment] {
        guard !urls.isEmpty, !Task.isCancelled else { return [] }
        let job = ImportJob(filename: "Preparing files…")
        let cancel = AtomicFlag()
        activeImportCancels[job.id] = cancel
        importJobs.append(job)
        defer {
            activeImportCancels.removeValue(forKey: job.id)
            importJobs.removeAll { $0.id == job.id }
        }
        return await withTaskCancellationHandler {
            await importBatch(urls, mode: mode ?? Preferences.importMode, job: job, cancel: cancel)
        } onCancel: { cancel.value = true }
    }

    private func importBatch(_ urls: [URL], mode: ImportMode, job: ImportJob, cancel: AtomicFlag) async -> [Attachment] {
        let store = self.store
        let files = await Task.detached { Self.expand(urls, limit: 2_001) { cancel.value } }.value
        guard !cancel.value else { return [] }
        guard files.count <= 2_000 else {
            report(StorageError("too_many_files", "Choose up to 2,000 files at once. No files were added."))
            return []
        }
        guard !files.isEmpty else {
            report(StorageError("no_files", "There are no readable files in this selection. Hidden files and packages are skipped."))
            return []
        }
        var imported: [Attachment] = []
        var failures: [String] = []
        for (index, file) in files.enumerated() {
            if cancel.value { break }
            let filename = file.lastPathComponent
            update(job.id) {
                $0.filename = filename
                $0.position = index + 1
                $0.count = files.count
                $0.progress = 0
            }
            let result: Result<Attachment, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
                var last = Date.distantPast
                do {
                    let a = try store.importFile(at: file, mode: mode, progress: { p in
                        guard p >= 1 || Date().timeIntervalSince(last) > 0.1 else { return }
                        last = Date()
                        Task { @MainActor in
                            self?.update(job.id) {
                                if $0.position == index + 1 { $0.progress = max($0.progress, p) }
                            }
                        }
                    }, isCancelled: { cancel.value })
                    if !cancel.value, let url = store.resolve(a).url,
                       a.category == .video || a.category == .audio || a.category == .image {
                        let info = await MediaInspector.inspect(a, at: url)
                        if !cancel.value {
                            store.updateAttachmentMetadata(a.id, pixelWidth: info.pixelWidth, pixelHeight: info.pixelHeight, duration: info.duration)
                        }
                    }
                    return .success(store.attachment(a.id) ?? a)
                } catch { return .failure(error) }
            }.value
            switch result {
            case .success(let a): imported.append(a)
            case .failure(let error):
                if (error as? StorageError)?.code != "cancelled" { failures.append((error as? LocalizedError)?.errorDescription ?? error.localizedDescription) }
            }
        }
        if cancel.value {
            let unclaimed = imported
            do {
                try await Task.detached { try store.abandonImports(unclaimed) }.value
                notice("Import cancelled. No files were added.")
            } catch { report(error) }
            return []
        }
        if let first = failures.first {
            report(StorageError("partial_import", failures.count == 1 ? first : "\(failures.count) files could not be imported. First problem: \(first)"))
        }
        if !imported.isEmpty { indexer.kick() }
        return imported
    }

    private func update(_ id: UUID, _ change: (inout ImportJob) -> Void) {
        if let i = importJobs.firstIndex(where: { $0.id == id }) { change(&importJobs[i]) }
    }

    func discardUnusedImports(_ attachments: [Attachment]) {
        do { try store.abandonImports(attachments) }
        catch { report(error) }
    }

    // Decode a small thumbnail before accepting pasteboard bytes. Preserve
    // the source file, including its bit depth and any additional TIFF pages.
    nonisolated static func bitmapSize(_ data: Data) -> (Int, Int)? {
        let preferences = [kCGImageSourceShouldCache: false] as CFDictionary
        guard data.count <= 256 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, preferences),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, preferences) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0,
              CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 32,
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) != nil else { return nil }
        return (width, height)
    }

    private nonisolated static func importBitmap(_ bytes: Data, filename: String, store: Store) throws -> Attachment {
        guard let dimensions = bitmapSize(bytes) else {
            throw StorageError("invalid_image", "The copied image couldn’t be read. Copy it again or insert the original file.")
        }
        let copy = try store.importData(bytes, filename: filename)
        store.updateAttachmentMetadata(copy.id, pixelWidth: dimensions.0, pixelHeight: dimensions.1, duration: nil)
        return store.attachment(copy.id) ?? copy
    }

    func pastedImage(_ bytes: Data, filename: String) -> Attachment? {
        do {
            let image = try Self.importBitmap(bytes, filename: filename, store: store)
            indexer.kick()
            return image
        } catch { report(error); return nil }
    }

    func largePastedImage(_ bytes: Data, filename: String) async -> [Attachment] {
        let store = store
        do {
            let image = try await Task.detached(priority: .userInitiated) {
                try Self.importBitmap(bytes, filename: filename, store: store)
            }.value
            guard !Task.isCancelled else { discardUnusedImports([image]); return [] }
            indexer.kick()
            return [image]
        } catch { report(error); return [] }
    }

    public func importData(_ data: Data, filename: String) -> Attachment? {
        do {
            let a = try store.importData(data, filename: filename)
            indexer.kick()
            return a
        } catch { report(error); return nil }
    }

    // MARK: Opening attachments

    /// Synchronous compatibility entry point. UI actions use withPreparedFile.
    public func materialize(_ a: Attachment) -> URL? {
        try? Self.prepareFile(a, store: store, cancellation: AtomicFlag())
    }

    nonisolated static func prepareFile(_ a: Attachment, store: Store, cancellation: AtomicFlag) throws -> URL {
        guard !cancellation.value else { throw CancellationError() }
        guard let source = store.resolve(a).url else {
            throw StorageError("file_missing", "“\(a.filename)” is not available. If it was linked, use Relink to point to it again.")
        }
        if a.storage == .linked { return source }
        guard let digest = a.sha256, digest.utf8.count == 64, digest.allSatisfy(\.isHexDigit) else {
            throw StorageError("invalid_copy", "This copy has no valid file identifier. Restore it from a backup.")
        }
        let dir = store.paths.caches.appendingPathComponent("Open/\(a.id.uuidString)/\(digest)", isDirectory: true)
        let file = dir.appendingPathComponent(Validation.sanitizeFilename(a.filename))
        let (dest, verified) = try SingleFileExport.previewDestination(
            file, size: a.byteSize, digest: digest, cancelled: { cancellation.value })
        let fm = FileManager.default
        if !verified {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try SingleFileExport.write(to: dest) { staged in
                guard !cancellation.value else { throw CancellationError() }
                guard !fm.fileExists(atPath: dest.path) else {
                    throw StorageError("file_changed", "This attachment changed. Try opening it again.")
                }
                // Keep same-volume previews cheap. On other volumes stream
                // cancellable chunks to a private file before publishing.
                if clonefile(source.path, staged.path, UInt32(CLONE_NOFOLLOW)) != 0 {
                    try Self.saveCopy(source, to: staged, checksum: a.sha256, cancelled: { cancellation.value })
                }
                guard !cancellation.value else { throw CancellationError() }
            }
        }
        return dest
    }

    /// Open and Show in Finder can overlap across windows. Share the I/O,
    /// then deliver each requested action only for the original file revision.
    @discardableResult
    func withPreparedFile(_ a: Attachment,
                          prepare: @escaping @Sendable (Attachment, Store, AtomicFlag) throws -> URL = {
                              try AppServices.prepareFile($0, store: $1, cancellation: $2)
                          },
                          perform: @escaping (URL) -> Void) -> Task<Void, Never> {
        let revision = attachmentRevision(for: a.id)
        let preparation: (job: ExportJob, task: Task<URL, Error>)
        if let existing = preparingFiles[a.id], !existing.job.cancellation.value {
            preparation = existing
        } else {
            let job = ExportJob(label: "Preparing \(a.filename)")
            let store = self.store
            let task = Task.detached(priority: .userInitiated) {
                try prepare(a, store, job.cancellation)
            }
            preparation = (job, task)
            preparingFiles[a.id] = preparation
            exportJobs.append(job)
        }
        return Task {
            defer {
                if preparingFiles[a.id]?.job.id == preparation.job.id { preparingFiles[a.id] = nil }
                exportJobs.removeAll { $0.id == preparation.job.id }
            }
            do {
                let url = try await preparation.task.value
                guard !Task.isCancelled, !preparation.job.cancellation.value else { return }
                // A second Store can relink without touching this window's
                // revision or changing the stored name. Check each handoff.
                let store = self.store
                let current = await Task.detached(priority: .userInitiated) {
                    guard let live = store.attachment(a.id), live.storage == a.storage,
                          live.sha256 == a.sha256, live.filename == a.filename else { return false }
                    guard FileManager.default.fileExists(atPath: url.path) else { return false }
                    if live.storage == .copied {
                        return url.deletingLastPathComponent().lastPathComponent == live.sha256
                    }
                    return store.resolve(live).url?.standardizedFileURL == url.standardizedFileURL
                }.value
                guard current else { throw StorageError("file_changed", "This attachment changed. Try opening it again.") }
                guard !Task.isCancelled, !preparation.job.cancellation.value, revision == attachmentRevision(for: a.id) else { return }
                perform(url)
            } catch {
                if !Task.isCancelled, !preparation.job.cancellation.value { report(error) }
            }
        }
    }

    static func mayOpenExternally(_ url: URL, category: MediaCategory) -> Bool {
        guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else { return false }
        let ext = url.pathExtension.lowercased()
        switch category {
        case .image: return ["jpg","jpeg","png","heic","heif","gif","webp","tiff","tif","bmp","avif","svg","psd","jxl","ico","icns","jp2","j2k","jpf","exr","hdr","tga","ppm","pgm","pbm","pnm","eps","dng","cr2","cr3","nef","arw","orf","rw2","raf","pef","srw"].contains(ext)
        case .video: return ["mov","mp4","m4v","webm","mkv","ts","m2ts"].contains(ext)
        case .audio: return ["wav","mp3","m4a","flac","aiff","aif","ogg","caf"].contains(ext)
        case .pdf: return ext == "pdf"
        case .text: return ["txt","md","markdown","csv","tsv"].contains(ext)
        case .other: return false
        }
    }

    /// Opens in the default app. Files that could run code (scripts, apps, unknown binaries) are never launched; they are revealed instead.
    public func openExternally(_ a: Attachment) {
        withPreparedFile(a) { [self] url in
            if Self.mayOpenExternally(url, category: a.category) {
                NSWorkspace.shared.open(url)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                notice("“\(a.filename)” was revealed in Finder. ShadowNotes does not open files that could run code.")
            }
        }
    }

    public func reveal(_ a: Attachment) {
        withPreparedFile(a) { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    }

    public func export(_ a: Attachment) {
        guard let source = store.resolve(a).url else { report(StorageError("file_missing", "“\(a.filename)” is not available.")); return }
        let panel = NSSavePanel()
        preparePanel(panel)
        panel.nameFieldStringValue = a.filename
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let job = ExportJob(label: "Saving a copy")
        let paths = store.paths
        exportJobs.append(job)
        Task {
            defer { exportJobs.removeAll { $0.id == job.id } }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try SingleFileExport.checkDestination(dest, outside: paths)
                    try Self.saveCopy(source, to: dest, checksum: a.sha256, cancelled: { job.cancellation.value })
                }.value
                notice("Saved a copy.", actionTitle: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([dest]) }
            } catch let failure as StorageError where failure.code == "cancelled" {
                notice("Export cancelled.")
            } catch { report(error) }
        }
    }

    nonisolated static func saveCopy(_ source: URL, to dest: URL, checksum: String? = nil,
                                     cancelled: () -> Bool = { false }) throws {
        try SingleFileExport.copy(source, to: dest, checksum: checksum, cancelled: cancelled)
    }

    public func relink(_ a: Attachment) {
        let panel = NSOpenPanel()
        preparePanel(panel)
        panel.message = "Choose the file “\(a.filename)” now points to."
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.relink(a.id, to: url)
            notifyAttachmentFileChanged(a.id)
            indexer.kick()
        } catch { report(error) }
    }

    public func convertLinkedToCopied(_ a: Attachment) {
        let store = store
        let job = ExportJob(label: "Copying into notebook")
        exportJobs.append(job)
        Task {
            defer { exportJobs.removeAll { $0.id == job.id } }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try store.convertLinkedToCopied(a.id, isCancelled: { job.cancellation.value })
                }.value
                notifyAttachmentFileChanged(a.id)
                indexer.kick()
                notice("Stored in the notebook. The original file is unchanged.")
            } catch let failure as StorageError where failure.code == "cancelled" {
                notice("Copy cancelled. The original link is unchanged.")
            } catch { report(error) }
        }
    }
}

public extension Notification.Name {
    static let openAttachmentPreview = Notification.Name("ShadowNotesOpenAttachmentPreview")
}

/// A lock-protected boolean shared between the main actor and background import work.
final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// User preferences stored in UserDefaults. Only plain settings live here, never content or secrets.
public enum Preferences {
    static var defaults: UserDefaults { .standard }

    public static var importMode: ImportMode {
        get { ImportMode(rawValue: defaults.string(forKey: "importMode") ?? "") ?? .copy }
        set { defaults.set(newValue.rawValue, forKey: "importMode") }
    }
    public static var recognizeTextInImages: Bool {
        get { defaults.object(forKey: "recognizeTextInImages") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "recognizeTextInImages") }
    }
    public static var welcomeDismissed: Bool {
        get { defaults.bool(forKey: "welcomeDismissed") }
        set { defaults.set(newValue, forKey: "welcomeDismissed") }
    }
    public static var agentsEnabled: Bool {
        get { defaults.bool(forKey: "agentsEnabled") }
        set { defaults.set(newValue, forKey: "agentsEnabled") }
    }
    public static var agentHTTPEnabled: Bool {
        get { defaults.bool(forKey: "agentHTTPEnabled") }
        set { defaults.set(newValue, forKey: "agentHTTPEnabled") }
    }
    public static var agentHTTPPort: Int {
        get { let v = defaults.integer(forKey: "agentHTTPPort"); return (1024...65535).contains(v) ? v : 47_800 }
        set { defaults.set(newValue, forKey: "agentHTTPPort") }
    }
    /// "system", "light" or "dark".
    public static var appearance: String {
        get { defaults.string(forKey: "appearance") ?? "system" }
        set { defaults.set(newValue, forKey: "appearance") }
    }
    public static var captureShortcutEnabled: Bool {
        get { defaults.object(forKey: "captureShortcutEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "captureShortcutEnabled") }
    }
    public static var showMenuBarIcon: Bool {
        get { defaults.object(forKey: "showMenuBarIcon") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "showMenuBarIcon") }
    }
    public static var textScale: Double {
        get { let v = defaults.double(forKey: "textScale"); return v == 0 ? 1 : min(max(v, 0.8), 1.6) }
        set { defaults.set(newValue, forKey: "textScale") }
    }
    public static var expandedNoteWidth: Bool {
        get { defaults.bool(forKey: "expandedNoteWidth") }
        set { defaults.set(newValue, forKey: "expandedNoteWidth") }
    }
    public static var petEnabled: Bool {
        get { defaults.bool(forKey: "petEnabled") }
        set { defaults.set(newValue, forKey: "petEnabled") }
    }
    public static var petSpecies: String {
        get { defaults.string(forKey: "petSpecies") ?? "cat" }
        set { defaults.set(newValue, forKey: "petSpecies") }
    }
    public static var petColor: String {
        get { defaults.string(forKey: "petColor") ?? "obsidian" }
        set { defaults.set(newValue, forKey: "petColor") }
    }
    public static var petSize: String {
        get { defaults.string(forKey: "petSize") ?? "medium" }
        set { defaults.set(newValue, forKey: "petSize") }
    }
    public static var petSpeed: String {
        get { defaults.string(forKey: "petSpeed") ?? "normal" }
        set { defaults.set(newValue, forKey: "petSpeed") }
    }
    public static var petName: String {
        get { defaults.string(forKey: "petName") ?? "Shadow" }
        set { defaults.set(newValue, forKey: "petName") }
    }
}
