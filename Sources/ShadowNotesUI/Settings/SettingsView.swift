import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia

/// The Settings window: General, Appearance, Storage & Backups, Connected Agents, Privacy.
public struct SettingsView: View {
    public enum Tab: String, Hashable { case general, appearance, pet, storage, agents, privacy }
    @AppStorage("settingsTab") private var tab: String = Tab.general.rawValue

    public init() {}

    public var body: some View {
        TabView(selection: $tab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag(Tab.general.rawValue)
            AppearanceSettings().tabItem { Label("Appearance", systemImage: "circle.lefthalf.filled") }.tag(Tab.appearance.rawValue)
            PetSettings().tabItem { Label("Desktop Pet", systemImage: "pawprint") }.tag(Tab.pet.rawValue)
            StorageSettings().tabItem { Label("Storage & Backups", systemImage: "externaldrive") }.tag(Tab.storage.rawValue)
            AgentsSettings().tabItem { Label("Connected Agents", systemImage: "sparkles") }.tag(Tab.agents.rawValue)
            PrivacySettings().tabItem { Label("Privacy", systemImage: "hand.raised") }.tag(Tab.privacy.rawValue)
        }
        .frame(width: 660, height: 540)
        .overlay(alignment: .top) { BannerView().padding(.top, 8) }
    }

    /// Opens Settings on a given tab the next time it appears.
    public static func select(_ tab: Tab) { UserDefaults.standard.set(tab.rawValue, forKey: "settingsTab") }

    /// Applies the saved light/dark choice while preserving macOS Increase Contrast.
    @MainActor public static func applyAppearance() {
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        switch Preferences.appearance {
        case "light": NSApp.appearance = NSAppearance(named: highContrast ? .accessibilityHighContrastAqua : .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: highContrast ? .accessibilityHighContrastDarkAqua : .darkAqua)
        default: NSApp.appearance = nil
        }
    }
}

public extension Notification.Name {
    /// Posted when the menu bar icon preference changes.
    static let menuBarPreferenceDidChange = Notification.Name("ShadowNotesMenuBarPreferenceDidChange")
    /// Posted when the user asks to see the welcome panel again.
    static let showWelcomeAgain = Notification.Name("ShadowNotesShowWelcomeAgain")
}

/// Shared layout for a settings pane: a scrolling column of titled groups.
struct SettingsPane<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
        }
        .background(Theme.paper)
    }
}

struct SettingsGroup<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).sectionLabelStyle()
            VStack(alignment: .leading, spacing: 10) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.card))
                .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius).stroke(Theme.separator))
        }
    }
}

extension Text {
    func settingsCaption() -> some View {
        self.font(.system(size: 11.5)).foregroundStyle(Theme.secondaryInk).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - General

private struct GeneralSettings: View {
    @EnvironmentObject private var services: AppServices
    @State private var importMode = Preferences.importMode
    @State private var menuBar = Preferences.showMenuBarIcon
    @State private var ocr = Preferences.recognizeTextInImages

    var body: some View {
        SettingsPane {
            SettingsGroup(title: "Adding files") {
                Picker("When you add a file", selection: $importMode) {
                    Text("Copy into notebook").tag(ImportMode.copy)
                    Text("Link to original").tag(ImportMode.link)
                }
                .pickerStyle(.radioGroup)
                .onChange(of: importMode) { _, v in Preferences.importMode = v }
                Text(importMode == .copy
                     ? "A copy is kept inside ShadowNotes, so the note still works if the original is moved or deleted. This is the default."
                     : "ShadowNotes remembers where the file is and uses no extra space. If the original is moved or deleted, the note shows it as missing until you relink it.")
                    .settingsCaption()
            }
            SettingsGroup(title: "Quick capture") {
                Toggle("Show ShadowNotes in the menu bar", isOn: $menuBar)
                    .onChange(of: menuBar) { _, v in
                        Preferences.showMenuBarIcon = v
                        NotificationCenter.default.post(name: .menuBarPreferenceDidChange, object: nil)
                    }
                Text("Jot a thought from anywhere. It lands in your Inbox.").settingsCaption()
            }
            SettingsGroup(title: "Search") {
                Toggle("Recognize text in images (on this Mac)", isOn: $ocr)
                    .onChange(of: ocr) { _, v in
                        Preferences.recognizeTextInImages = v
                        services.indexer.recognizesTextInImages = v
                        if v { services.store.resetTextExtraction() }
                        services.indexer.kick()
                    }
                Text("Lets search find words inside photos and screenshots. Recognition runs on this Mac using Apple’s Vision framework; images are never uploaded.")
                    .settingsCaption()
            }
            SettingsGroup(title: "Getting started") {
                HStack {
                    Button("Add Sample Notebook") {
                        do { _ = try services.store.installSampleNotebook(); services.notice("Sample Notebook added. You can delete it any time.") }
                        catch { services.report(error) }
                    }
                    Button("Show Welcome Again") {
                        Preferences.welcomeDismissed = false
                        NotificationCenter.default.post(name: .showWelcomeAgain, object: nil)
                    }
                }
                Text("The sample notebook contains made-up example notes and a board.").settingsCaption()
            }
        }
    }
}

// MARK: - Appearance

private struct AppearanceSettings: View {
    @State private var appearance = Preferences.appearance
    @State private var scale = Preferences.textScale

    var body: some View {
        SettingsPane {
            SettingsGroup(title: "Theme") {
                Picker("Appearance", selection: $appearance) {
                    Text("Match System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 320)
                .onChange(of: appearance) { _, v in Preferences.appearance = v; SettingsView.applyAppearance() }
                Text("Light is ivory paper with dark ink. Dark is graphite with warm gold.").settingsCaption()
            }
            SettingsGroup(title: "Note text size") {
                HStack(spacing: 10) {
                    Image(systemName: "textformat.size.smaller").foregroundStyle(Theme.secondaryInk).accessibilityHidden(true)
                    Slider(value: $scale, in: 0.8...1.6, step: 0.1)
                        .accessibilityLabel("Note text size")
                        .accessibilityValue("\(Int((scale * 100).rounded())) percent")
                    Image(systemName: "textformat.size.larger").foregroundStyle(Theme.secondaryInk).accessibilityHidden(true)
                    Text("\(Int((scale * 100).rounded()))%").font(.system(size: 12).monospacedDigit()).frame(width: 44, alignment: .trailing)
                }
                .onChange(of: scale) { _, v in
                    Preferences.textScale = v
                    NotificationCenter.default.post(name: .textScaleDidChange, object: nil)
                }
                Text("The quick brown fox jumps over the lazy dog.")
                    .font(.system(size: Theme.Font.bodySize * scale)).foregroundStyle(Theme.ink)
                Button("Reset to Default") { scale = 1 }.disabled(abs(scale - 1) < 0.01)
            }
        }
    }
}

// MARK: - Desktop Pet

private struct PetSettings: View {
    @State private var enabled = Preferences.petEnabled
    @State private var species = PetSpecies(rawValue: Preferences.petSpecies) ?? .cat
    @State private var palette = PetPalette(rawValue: Preferences.petColor) ?? .obsidian
    @State private var size = PetSize(rawValue: Preferences.petSize) ?? .medium
    @State private var speed = PetSpeed(rawValue: Preferences.petSpeed) ?? .normal
    @State private var name = Preferences.petName
    @State private var previewFrame = 0
    @State private var previewState: PetState = .walk

    private let previewTimer = Timer.publish(every: 0.22, on: .main, in: .common).autoconnect()

    private func syncPet() {
        Preferences.petEnabled = enabled
        Preferences.petSpecies = species.rawValue
        Preferences.petColor = palette.rawValue
        Preferences.petSize = size.rawValue
        Preferences.petSpeed = speed.rawValue
        Preferences.petName = name
        NotificationCenter.default.post(name: .desktopPetConfigDidChange, object: nil)
    }

    var body: some View {
        SettingsPane {
            SettingsGroup(title: "Companion") {
                HStack(spacing: 16) {
                    VStack(spacing: 6) {
                        PetSpriteView(
                            species: species,
                            palette: palette,
                            state: previewState,
                            frame: previewFrame,
                            facingRight: true,
                            size: 64
                        )
                        .frame(width: 84, height: 76)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.paper))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.separator))
                        .onTapGesture {
                            previewState = .hop
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { previewState = .walk }
                        }
                        Text(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Shadow" : name)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.secondaryInk)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Show desktop pet along the bottom of the screen", isOn: $enabled)
                            .onChange(of: enabled) { _, _ in syncPet() }
                        Text("Your pixel-art companion walks along the bottom edge of your screen. Click it anytime to open ShadowNotes, drag to move it, or right-click for quick actions.")
                            .settingsCaption()
                    }
                }
            }

            SettingsGroup(title: "Customize") {
                Picker("Species", selection: $species) {
                    ForEach(PetSpecies.allCases) { s in Text(s.displayName).tag(s) }
                }
                .onChange(of: species) { _, _ in syncPet() }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Color palette").font(.system(size: 12.5))
                    HStack(spacing: 10) {
                        ForEach(PetPalette.allCases) { p in
                            Button {
                                palette = p
                                syncPet()
                            } label: {
                                Circle()
                                    .fill(p.swatchColor)
                                    .frame(width: 24, height: 24)
                                    .overlay(
                                        Circle().strokeBorder(palette == p ? Theme.accent : Theme.separator, lineWidth: palette == p ? 2.5 : 1)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(p.displayName)
                            .accessibilityLabel(p.displayName)
                        }
                    }
                }

                Picker("Size", selection: $size) {
                    ForEach(PetSize.allCases) { s in Text(s.displayName).tag(s) }
                }
                .pickerStyle(.segmented).frame(maxWidth: 260)
                .onChange(of: size) { _, _ in syncPet() }

                Picker("Walk speed", selection: $speed) {
                    ForEach(PetSpeed.allCases) { s in Text(s.displayName).tag(s) }
                }
                .pickerStyle(.segmented).frame(maxWidth: 260)
                .onChange(of: speed) { _, _ in syncPet() }

                HStack {
                    Text("Name").font(.system(size: 12.5))
                    TextField("Shadow", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 200)
                        .onChange(of: name) { _, _ in syncPet() }
                }
            }
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.55)
        }
        .onReceive(previewTimer) { _ in
            previewFrame = (previewFrame + 1) % 4
        }
    }
}

// MARK: - Privacy

private struct PrivacySettings: View {
    @EnvironmentObject private var services: AppServices

    var body: some View {
        SettingsPane {
            SettingsGroup(title: "What ShadowNotes does not do") {
                fact("person.crop.circle.badge.xmark", "No account", "There is nothing to sign in to, and no subscription.")
                fact("chart.bar.xaxis", "No telemetry", "ShadowNotes collects no analytics, crash reports or usage data, and shows no ads.")
                fact("icloud.slash", "No cloud", "Your notes are not synced or uploaded anywhere by ShadowNotes.")
            }
            SettingsGroup(title: "When ShadowNotes uses the network") {
                fact("link", "Link cards, only when you ask", "Pasting a web address fetches nothing. A link card looks up the page title only when you click Get Title on that card.")
                fact("sparkles", "Agents you connect", "An agent can read only the notebooks you share with it. What that agent then does with the text — including sending it to its own service — is up to that agent, not ShadowNotes.")
                Text("Nothing else in ShadowNotes makes network requests.").settingsCaption()
            }
            SettingsGroup(title: "Permissions") {
                fact("mic", "Microphone", "Asked for the first time you record a voice memo, and used only while you are recording.")
                fact("folder", "Files", "ShadowNotes reads only the files you add or drop in. It does not ask for Full Disk Access.")
            }
            SettingsGroup(title: "Where your data lives") {
                Text(services.store.paths.root.path).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                Text("Everything is in this folder on your Mac. Back it up from Storage & Backups.").settingsCaption()
            }
            SettingsGroup(title: "Agents") {
                Text("To stop an agent, open Connected Agents, choose it, and click Revoke. Its token stops working immediately. Switching Connected Agents off stops every agent at once.")
                    .settingsCaption()
                Button("Open Connected Agents") { SettingsView.select(.agents) }
            }
        }
    }

    private func fact(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).frame(width: 20).foregroundStyle(Theme.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
                Text(text).settingsCaption()
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Storage & Backups

/// A long-running storage job shown with a progress bar.
@MainActor
private final class StorageJob: ObservableObject {
    @Published var title: String?
    @Published var progress: Double = 0
    @Published var canCancel = false
    let cancelFlag = SettingsFlag()
    var isRunning: Bool { title != nil }

    func run<T: Sendable>(_ title: String, cancellable: Bool = false,
                          work: @escaping @Sendable (_ progress: @escaping @Sendable (Double) -> Void, _ cancelled: @escaping @Sendable () -> Bool) throws -> T,
                          done: @escaping @MainActor (Result<T, Error>) -> Void) {
        guard !isRunning else { return }
        self.title = title; progress = 0; canCancel = cancellable; cancelFlag.value = false
        let flag = cancelFlag
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let report: @Sendable (Double) -> Void = { p in DispatchQueue.main.async { self?.progress = max(self?.progress ?? 0, min(1, p)) } }
            let result = Result { try work(report, { flag.value }) }
            DispatchQueue.main.async {
                self?.title = nil
                done(result)
            }
        }
    }
}

final class SettingsFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

private struct StorageSettings: View {
    @EnvironmentObject private var services: AppServices
    @StateObject private var job = StorageJob()
    @State private var usage: StorageUsage?
    @State private var trashCount = 0
    @State private var result: String?
    @State private var resultIsProblem = false
    @State private var confirmEmptyTrash = false
    @State private var restoreURL: URL?
    @State private var collision: CollisionPolicy = .skip

    var body: some View {
        SettingsPane {
            SettingsGroup(title: "Workspace") {
                Text(services.store.paths.root.path).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled).lineLimit(2)
                HStack {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([services.store.paths.root]) }
                    Spacer()
                }
                if let usage {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 3) {
                        usageRow("Notes database", ByteFormat.string(usage.databaseBytes))
                        usageRow("Attached files", "\(ByteFormat.string(usage.objectBytes)) in \(usage.attachmentCount) file\(usage.attachmentCount == 1 ? "" : "s")")
                        usageRow("Caches (safe to clear)", ByteFormat.string(usage.cacheBytes))
                    }
                } else {
                    Text("Measuring…").settingsCaption()
                }
            }

            if let title = job.title {
                SettingsGroup(title: "Working") {
                    HStack {
                        ProgressView(value: job.progress).accessibilityLabel(title)
                        if job.canCancel { Button("Cancel") { job.cancelFlag.value = true } }
                    }
                    Text(title).settingsCaption()
                }
            }
            if let result {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: resultIsProblem ? "exclamationmark.triangle.fill" : "checkmark.circle")
                        .foregroundStyle(resultIsProblem ? Theme.danger : Theme.success).accessibilityHidden(true)
                    Text(result).font(.system(size: 12.5)).foregroundStyle(Theme.ink).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button { self.result = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Dismiss message")
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.list))
                .accessibilityElement(children: .contain)
            }

            SettingsGroup(title: "Backups") {
                HStack {
                    Button("Back Up Everything…") { backUp() }
                    Button("Restore from Backup…") { chooseRestore() }
                }
                .disabled(job.isRunning)
                Text("A backup is one .zip file with every notebook, note, board and copied attachment, plus a checksum for each file. Linked originals stay where they are and are listed in the backup. Agent connections and tokens are never included.")
                    .settingsCaption()
                Text("Restoring adds the backup’s contents to this workspace; nothing already here is removed. To restore into a brand-new, empty workspace instead, quit ShadowNotes, start it with the SHADOWNOTES_WORKSPACE environment variable set to a new folder, then restore there (see the Storage & Recovery guide).")
                    .settingsCaption()
            }

            SettingsGroup(title: "Maintenance") {
                HStack {
                    Button("Check Database") { checkDatabase() }
                    Button("Rebuild Search Index") { rebuildIndex() }
                }
                .disabled(job.isRunning)
                HStack {
                    Button("Clear Caches") { clearCaches() }
                    Button("Free Unused Storage") { collectGarbage() }
                }
                .disabled(job.isRunning)
                Text("Free Unused Storage removes attachment files that no note, board or earlier version has used for at least a week.")
                    .settingsCaption()
            }

            SettingsGroup(title: "Trash") {
                HStack {
                    Text(trashCount == 0 ? "The Trash is empty." : "\(trashCount) item\(trashCount == 1 ? "" : "s") in the Trash.")
                        .font(.system(size: 12.5))
                    Spacer()
                    Button("Empty Trash…", role: .destructive) { confirmEmptyTrash = true }.disabled(trashCount == 0 || job.isRunning)
                }
            }
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: Store.didChangeNotification, object: services.store).receive(on: DispatchQueue.main)) { _ in
            trashCount = services.store.counts().trash
        }
        .alert("Permanently delete \(trashCount) item\(trashCount == 1 ? "" : "s")?", isPresented: $confirmEmptyTrash) {
            Button("Delete Permanently", role: .destructive) { emptyTrash() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Everything in the Trash will be deleted. This cannot be undone.")
        }
        .sheet(item: Binding(get: { restoreURL.map(RestoreTarget.init) }, set: { restoreURL = $0?.url })) { target in
            restoreSheet(target.url)
        }
    }

    private struct RestoreTarget: Identifiable { let url: URL; var id: URL { url } }

    private func usageRow(_ label: String, _ value: String) -> some View {
        GridRow { Text(label).foregroundStyle(Theme.secondaryInk); Text(value).foregroundStyle(Theme.ink) }.font(.system(size: 12.5))
    }

    private func show(_ message: String, problem: Bool = false) { result = message; resultIsProblem = problem }
    private func describe(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }

    private func refresh() {
        trashCount = services.store.counts().trash
        let store = services.store
        DispatchQueue.global(qos: .utility).async {
            let u = store.storageUsage()
            DispatchQueue.main.async { usage = u }
        }
    }

    private func backUp() {
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        panel.nameFieldStringValue = "ShadowNotes Backup \(f.string(from: Date())).zip"
        panel.message = "Choose where to save the backup."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let store = services.store
        job.run("Backing up…", work: { progress, _ in
            try store.exportArchive(to: url, progress: progress)
        }, done: { outcome in
            switch outcome {
            case .success(let m):
                var text = "Backup saved: \(m.noteCount) note\(m.noteCount == 1 ? "" : "s"), \(m.boardCount) board\(m.boardCount == 1 ? "" : "s"), \(m.attachmentCount) attachment\(m.attachmentCount == 1 ? "" : "s")."
                if !m.externalFiles.isEmpty { text += " \(m.externalFiles.count) linked file\(m.externalFiles.count == 1 ? " is" : "s are") referenced but not inside the backup." }
                show(text)
            case .failure(let e): show("The backup was not saved. \(describe(e))", problem: true)
            }
        })
    }

    private func chooseRestore() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.message = "Choose a ShadowNotes backup (.zip)."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        collision = .skip
        restoreURL = url
    }

    private func restoreSheet(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Restore from Backup").font(.system(size: 18, weight: .semibold, design: .serif))
            Text(url.lastPathComponent).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.secondaryInk)
            Text("The backup is checked first. Its contents are then added to this workspace; nothing here is removed.")
                .settingsCaption()
            Picker("If an item is already here", selection: $collision) {
                Text("Keep what’s here, skip the backup’s copy").tag(CollisionPolicy.skip)
                Text("Keep both").tag(CollisionPolicy.keepBoth)
                Text("Replace with the backup’s copy").tag(CollisionPolicy.replace)
            }
            .pickerStyle(.radioGroup)
            if collision == .replace {
                Text("Before a note is replaced, its current text is saved as an earlier version you can restore.").settingsCaption()
            }
            HStack {
                Spacer()
                Button("Cancel") { restoreURL = nil }.keyboardShortcut(.cancelAction)
                Button("Restore") { let policy = collision; restoreURL = nil; restore(url, policy) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 460)
    }

    private func restore(_ url: URL, _ policy: CollisionPolicy) {
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        let store = services.store
        job.run("Checking and restoring…", work: { progress, _ in
            try store.importArchive(from: url, collisions: policy, progress: progress)
        }, done: { outcome in
            switch outcome {
            case .success(let s):
                var parts = ["Restored \(s.notes) note\(s.notes == 1 ? "" : "s"), \(s.boards) board\(s.boards == 1 ? "" : "s"), \(s.notebooks) notebook\(s.notebooks == 1 ? "" : "s") and \(s.attachments) attachment\(s.attachments == 1 ? "" : "s")."]
                if s.skipped > 0 { parts.append("\(s.skipped) already here and skipped.") }
                if s.replaced > 0 { parts.append("\(s.replaced) replaced.") }
                if s.duplicated > 0 { parts.append("\(s.duplicated) kept alongside the existing copy.") }
                if !s.missingMedia.isEmpty {
                    let names = s.missingMedia.prefix(5).joined(separator: ", ")
                    parts.append("\(s.missingMedia.count) file\(s.missingMedia.count == 1 ? " was" : "s were") not in the backup and will show as missing: \(names)\(s.missingMedia.count > 5 ? "…" : "").")
                }
                show(parts.joined(separator: " "), problem: !s.missingMedia.isEmpty)
                services.thumbnails.purgeMemory()
                services.indexer.kick()
            case .failure(let e): show("Nothing was restored. \(describe(e))", problem: true)
            }
            refresh()
        })
    }

    private func checkDatabase() {
        let store = services.store
        job.run("Checking the database…", work: { _, _ in store.integrityProblem() }, done: { outcome in
            if case .success(let problem) = outcome {
                if let problem { show("The database reported a problem: \(problem). Make a backup now, then see the Storage & Recovery guide.", problem: true) }
                else { show("The database is healthy.") }
            }
        })
    }

    private func rebuildIndex() {
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        let store = services.store
        job.run("Rebuilding the search index…", cancellable: true, work: { progress, cancelled -> Bool in
            try store.rebuildSearchIndex(progress: progress, isCancelled: cancelled)
            return cancelled()
        }, done: { outcome in
            switch outcome {
            case .success(let cancelled):
                show(cancelled ? "Rebuilding was cancelled. Search may be incomplete until you rebuild again." : "Search index rebuilt: \(services.store.indexedItemCount) items.", problem: cancelled)
            case .failure(let e): show("The search index could not be rebuilt. \(describe(e))", problem: true)
            }
        })
    }

    private func clearCaches() {
        let store = services.store
        services.thumbnails.purgeMemory()
        job.run("Clearing caches…", work: { _, _ in store.purgeCaches() }, done: { _ in
            show("Caches cleared. Thumbnails are recreated as you browse.")
            refresh()
        })
    }

    private func collectGarbage() {
        let store = services.store
        job.run("Looking for unused files…", work: { _, _ in store.collectGarbage() }, done: { outcome in
            if case .success(let bytes) = outcome {
                show(bytes > 0 ? "Freed \(ByteFormat.string(bytes))." : "Nothing to free. Every stored file is still in use or was used in the last week.")
            }
            refresh()
        })
    }

    private func emptyTrash() {
        NotificationCenter.default.post(name: .flushEditors, object: nil)
        do { try services.store.emptyTrash(); show("Trash emptied.") } catch { show("The Trash could not be emptied. \(describe(error))", problem: true) }
        refresh()
    }
}
