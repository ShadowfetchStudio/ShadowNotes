import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ShadowNotesStorage

enum BackupGuidance {
    static let linkedOriginals = "Linked originals stay outside the ZIP. Back them up separately. The ZIP may include their filenames and extracted text."

    static func summary(_ manifest: ArchiveManifest) -> String {
        let linked = manifest.externalFiles.count
        let copied = manifest.attachmentCount - linked
        let prefix = "Backup saved: \(manifest.noteCount) note\(manifest.noteCount == 1 ? "" : "s"), \(manifest.boardCount) board\(manifest.boardCount == 1 ? "" : "s"), "
        guard linked > 0 else { return prefix + "\(copied) attachment\(copied == 1 ? "" : "s")." }
        return prefix + "\(copied) copied attachment\(copied == 1 ? "" : "s"). Back up \(linked) linked original\(linked == 1 ? "" : "s") separately."
    }
}

/// A long-running storage job shown with a progress bar.
@MainActor
final class StorageJob: ObservableObject {
    @Published var title: String?
    @Published var progress: Double = 0
    @Published var canCancel = false
    @Published var result: Banner?
    private var cancelFlag = AtomicFlag()
    var isRunning: Bool { title != nil }

    func cancel() {
        guard isRunning, canCancel else { return }
        cancelFlag.value = true
        canCancel = false
        title = "Cancelling…"
    }

    func run<T: Sendable>(_ title: String, cancellable: Bool = false,
                          work: @escaping @Sendable (_ progress: @escaping @Sendable (Double) -> Void, _ cancelled: @escaping @Sendable () -> Bool) throws -> T,
                          done: @escaping @MainActor (Result<T, Error>) -> Void) {
        guard !isRunning else { return }
        result = nil
        self.title = title
        progress = 0
        canCancel = cancellable
        cancelFlag = AtomicFlag()
        let flag = cancelFlag
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let report: @Sendable (Double) -> Void = { [weak self] p in
                DispatchQueue.main.async {
                    guard let self, self.isRunning, self.cancelFlag === flag, p.isFinite else { return }
                    self.progress = max(self.progress, min(1, p))
                }
            }
            let result = Result { try work(report, { flag.value }) }
            DispatchQueue.main.async {
                self?.canCancel = false
                self?.title = nil
                done(result)
            }
        }
    }
}

extension AppServices {
    /// Recheck after the native panel closes. Its event loop may have
    /// accepted another capture, file drop or recording in the meantime.
    func prepareArchive() -> Bool {
        guard !storageJob.isRunning else { return false }
        guard !hasPendingInsertions else {
            notice("Wait for files to finish importing before backing up or restoring.")
            return false
        }
        return flushForTransition()
    }

    func chooseBackupDestination() {
        guard prepareArchive() else { return }
        let panel = NSSavePanel()
        preparePanel(panel)
        panel.allowedContentTypes = [.zip]
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        panel.nameFieldStringValue = "ShadowNotes Backup \(f.string(from: Date())).zip"
        panel.message = "Choose a private location. " + BackupGuidance.linkedOriginals
        guard panel.runModal() == .OK, let url = panel.url else { return }
        backUp(to: url)
    }

    func backUp(to url: URL) {
        guard prepareArchive() else { return }
        // The save panel and the warning both run nested event loops. Check each
        // capture surface here, without silently saving private drafts to Inbox.
        let panel = quickCapture.panel.draft
        let menu = quickCapture.menu.draft
        if !panel.isEmpty || !menu.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Back up without unsaved Quick Capture text?"
            let location = !panel.isEmpty && !menu.isEmpty
                ? "The panel and menu bar drafts will stay out of the ZIP."
                : "The \(panel.isEmpty ? "menu bar" : "panel") draft will stay out of the ZIP."
            alert.informativeText = location + " To include this text, cancel and save it to Inbox first. Agents with Inbox access can read saved notes."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Back Up Without Drafts")
            guard quickCapture.presentAlert(alert) == .alertSecondButtonReturn else { return }
            guard panel.text == quickCapture.panel.draft.text, menu.text == quickCapture.menu.draft.text else {
                notice("Quick Capture changed. Review your drafts and start the backup again.")
                return
            }
            guard prepareArchive() else { return }
        }
        let store = self.store
        storageJob.run("Backing up…", work: { progress, _ in
            try SingleFileExport.checkDestination(url, outside: store.paths)
            return try store.exportArchive(to: url, progress: progress)
        }, done: { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .success(let m):
                let text = BackupGuidance.summary(m)
                self.storageJob.result = Banner(message: text, isError: false)
                self.notice(text, actionTitle: "Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            case .failure(let error):
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                let failure = Banner(message: "The backup was not saved. \(reason)", isError: true)
                self.storageJob.result = failure
                self.bannerAction = nil
                self.banner = failure
            }
        })
    }
}

struct BackupButton: View {
    let services: AppServices
    @ObservedObject private var job: StorageJob

    init(services: AppServices) {
        self.services = services
        self.job = services.storageJob
    }

    var body: some View {
        Button("Back Up Everything…") { services.chooseBackupDestination() }
            .disabled(job.isRunning)
    }
}

struct FloatingStorageProgress: View {
    @ObservedObject var job: StorageJob
    var body: some View {
        if job.isRunning {
            StorageProgressView(job: job)
                .frame(maxWidth: 280)
                .padding(12)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.separator))
        }
    }
}

struct StorageProgressView: View {
    @ObservedObject var job: StorageJob
    var body: some View {
        if let title = job.title {
            HStack(spacing: 10) {
                if job.progress > 0 {
                    ProgressView(value: job.progress)
                        .accessibilityLabel(title)
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel(title)
                }
                Text(title).font(.callout)
                if job.canCancel {
                    Button("Cancel") { job.cancel() }
                        .controlSize(.small)
                        .accessibilityLabel("Cancel search index rebuild")
                }
            }
        }
    }
}
