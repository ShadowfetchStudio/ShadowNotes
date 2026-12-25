import SwiftUI
import AppKit
import Combine
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia
import ShadowNotesAgentService

public struct ImportJob: Identifiable, Equatable {
    public let id = UUID()
    public var filename: String
    public var progress: Double = 0
    public var isFinished = false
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
    /// Local agent transports. Started only while Connected Agents is switched on.
    public let bridge: AgentBridge
    @Published public private(set) var agentsEnabled = false
    @Published public private(set) var httpPort: UInt16?
    /// Why the bridge could not start, in plain words.
    @Published public var bridgeError: String?
    @Published public private(set) var pendingProposals = 0

    @Published public var importJobs: [ImportJob] = []
    @Published public var banner: Banner?
    @Published public var previewAttachmentID: UUID?
    @Published public var indexingRemaining = 0
    /// Bumped only when an attachment's underlying file changes (relink, convert, restore), never during background OCR.
    @Published public var attachmentGeneration = 0
    @Published public private(set) var attachmentRevisions: [UUID: Int] = [:]

    /// Set by the main window: navigates to an item.
    public var openItem: (UUID) -> Void = { _ in }
    public var bannerAction: (() -> Void)?
    private var activeImportCancels: [UUID: AtomicFlag] = [:]
    private var observers: [NSObjectProtocol] = []

    public init(store: Store) {
        self.store = store
        thumbnails = ThumbnailService(store: store)
        indexer = MediaIndexer(store: store)
        bridge = AgentBridge(store: store, appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")
        pendingProposals = store.pendingProposalCount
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
                let next = self.store.pendingProposalCount
                if self.pendingProposals != next { self.pendingProposals = next }
            }
        })
    }

    deinit { for o in observers { NotificationCenter.default.removeObserver(o) } }

    public func attachmentRevision(for id: UUID) -> Int {
        attachmentRevisions[id] ?? 0
    }

    public func notifyAttachmentFileChanged(_ id: UUID) {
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
        banner = Banner(message: message, isError: true)
    }

    public func notice(_ message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        bannerAction = action
        let b = Banner(message: message, isError: false, actionTitle: actionTitle)
        banner = b
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: actionTitle == nil ? 4_000_000_000 : 9_000_000_000)
            if self.banner?.id == b.id { self.banner = nil }
        }
    }

    // MARK: Importing

    public var isImporting: Bool { importJobs.contains { !$0.isFinished } }

    public func cancelImports() {
        for flag in activeImportCancels.values { flag.value = true }
    }

    /// Expands folders into their regular files (hidden files and links skipped, bounded).
    nonisolated static func expand(_ urls: [URL], limit: Int = 2_000) -> [URL] {
        var out: [URL] = []
        let fm = FileManager.default
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { out.append(url); continue }
            if !isDir.boolValue || url.pathExtension == "app" { out.append(url); continue }
            if (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true { continue }
            let e = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let file = e?.nextObject() as? URL, out.count < limit {
                let v = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if v?.isRegularFile == true, v?.isSymbolicLink != true { out.append(file) }
            }
        }
        return Array(out.prefix(limit))
    }

    /// Imports files off the main thread with visible progress. Failures are reported per file; the rest continue.
    @discardableResult
    public func importFiles(_ urls: [URL], mode: ImportMode? = nil) async -> [Attachment] {
        let mode = mode ?? Preferences.importMode
        let store = self.store
        let batchID = UUID()
        let cancel = AtomicFlag()
        activeImportCancels[batchID] = cancel
        defer { activeImportCancels.removeValue(forKey: batchID) }
        let files = await Task.detached { Self.expand(urls) }.value
        var imported: [Attachment] = []
        var failures: [String] = []
        for file in files {
            if cancel.value { break }
            let job = ImportJob(filename: file.lastPathComponent)
            importJobs.append(job)
            let result: Result<Attachment, Error> = await Task.detached(priority: .userInitiated) { [weak self] in
                var last = Date.distantPast
                do {
                    let a = try store.importFile(at: file, mode: mode, progress: { p in
                        guard p >= 1 || Date().timeIntervalSince(last) > 0.1 else { return }
                        last = Date()
                        Task { @MainActor in self?.update(job.id) { $0.progress = p } }
                    }, isCancelled: { cancel.value })
                    if let url = store.resolve(a).url, a.category == .video || a.category == .audio || a.category == .image {
                        let info = await MediaInspector.inspect(a, at: url)
                        store.updateAttachmentMetadata(a.id, pixelWidth: info.pixelWidth, pixelHeight: info.pixelHeight, duration: info.duration)
                    }
                    return .success(store.attachment(a.id) ?? a)
                } catch { return .failure(error) }
            }.value
            update(job.id) { $0.isFinished = true; $0.progress = 1 }
            switch result {
            case .success(let a): imported.append(a)
            case .failure(let error):
                if (error as? StorageError)?.code != "cancelled" { failures.append((error as? LocalizedError)?.errorDescription ?? error.localizedDescription) }
            }
        }
        let finished = importJobs.filter(\.isFinished).map(\.id)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            self.importJobs.removeAll { finished.contains($0.id) }
        }
        if let first = failures.first { banner = Banner(message: failures.count == 1 ? first : "\(failures.count) files could not be imported. First problem: \(first)", isError: true) }
        if !imported.isEmpty { indexer.kick() }
        return imported
    }

    private func update(_ id: UUID, _ change: (inout ImportJob) -> Void) {
        if let i = importJobs.firstIndex(where: { $0.id == id }) { change(&importJobs[i]) }
    }

    public func importData(_ data: Data, filename: String) -> Attachment? {
        do {
            let a = try store.importData(data, filename: filename)
            indexer.kick()
            return a
        } catch { report(error); return nil }
    }

    // MARK: Opening attachments

    /// A copy of the attachment under its real filename, for Quick Look, drag-out and "Open". Lives in the cache.
    public func materialize(_ a: Attachment) -> URL? {
        guard let source = store.resolve(a).url else { return nil }
        if a.storage == .linked { return source }
        let dir = store.paths.caches.appendingPathComponent("Open/\(a.id.uuidString)", isDirectory: true)
        let dest = dir.appendingPathComponent(a.filename)
        let fm = FileManager.default
        if !fm.fileExists(atPath: dest.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            do { try fm.copyItem(at: source, to: dest) } catch { return nil }
        }
        return dest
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
        guard let url = materialize(a) else { report(StorageError("file_missing", "“\(a.filename)” is not available. If it was linked, use Relink to point to it again.")); return }
        if Self.mayOpenExternally(url, category: a.category) {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            notice("“\(a.filename)” was revealed in Finder. ShadowNotes does not open files that could run code.")
        }
    }

    public func reveal(_ a: Attachment) {
        guard let url = a.storage == .linked ? store.resolve(a).url : materialize(a) else { report(StorageError("file_missing", "“\(a.filename)” is not available.")); return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func export(_ a: Attachment) {
        guard let source = store.resolve(a).url else { report(StorageError("file_missing", "“\(a.filename)” is not available.")); return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = a.filename
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: source, to: dest)
        } catch { report(error) }
    }

    public func relink(_ a: Attachment) {
        let panel = NSOpenPanel()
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
        do {
            try store.convertLinkedToCopied(a.id)
            notifyAttachmentFileChanged(a.id)
            indexer.kick()
        } catch { report(error) }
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
        get { defaults.object(forKey: "petEnabled") as? Bool ?? true }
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
