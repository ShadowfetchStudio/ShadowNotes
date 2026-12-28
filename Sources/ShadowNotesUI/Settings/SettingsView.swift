import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia

/// The Settings window: General, Appearance, Storage & Backups, Connected Agents, Privacy.
public struct SettingsView: View {
    @EnvironmentObject private var services: AppServices
    public enum Tab: String, Hashable { case general, appearance, pet, storage, agents, privacy }
    @AppStorage("settingsTab") private var tab: String = Tab.general.rawValue

    public init() {}

    public var body: some View {
        TabView(selection: $tab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag(Tab.general.rawValue)
            AppearanceSettings().tabItem { Label("Appearance", systemImage: "circle.lefthalf.filled") }.tag(Tab.appearance.rawValue)
            PetSettings().tabItem { Label("Desktop Pet", systemImage: "pawprint") }.tag(Tab.pet.rawValue)
            StorageSettings(job: services.storageJob).tabItem { Label("Storage & Backups", systemImage: "externaldrive") }.tag(Tab.storage.rawValue)
            AgentsSettings().tabItem { Label("Connected Agents", systemImage: "sparkles") }.tag(Tab.agents.rawValue)
            PrivacySettings().tabItem { Label("Privacy", systemImage: "hand.raised") }.tag(Tab.privacy.rawValue)
        }
        .frame(width: 660, height: 540)
        .safeAreaInset(edge: .bottom, spacing: 0) { BannerView() }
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

extension AppServices {
    func addSampleNotebook() {
        do {
            let id = try store.installSampleNotebook()
            guard let notebook = store.notebook(id) else { throw StorageError.notFound("The sample notebook") }
            notice("Find “\(notebook.name)” under Notebooks in the sidebar.")
        } catch { report(error) }
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject private var services: AppServices
    @State private var importMode = Preferences.importMode
    @State private var menuBar = Preferences.showMenuBarIcon
    @State private var captureShortcut = Preferences.captureShortcutEnabled
    @ObservedObject private var capture = QuickCaptureController.shared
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
                     : "ShadowNotes uses the original file. Back it up separately and relink it if it goes missing.")
                    .settingsCaption()
            }
            SettingsGroup(title: "Quick capture") {
                Toggle("Show ShadowNotes in the menu bar", isOn: $menuBar)
                    .onChange(of: menuBar) { _, v in
                        Preferences.showMenuBarIcon = v
                        NotificationCenter.default.post(name: .menuBarPreferenceDidChange, object: nil)
                    }
                Toggle("Use ⌃⌘N from other apps", isOn: $captureShortcut)
                    .onChange(of: captureShortcut) { _, enabled in
                        Preferences.captureShortcutEnabled = enabled
                        capture.configure(enabled: enabled)
                    }
                if let failure = capture.shortcutFailure {
                    Label(failure, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(Theme.danger)
                    Button("Try Again") { capture.configure(enabled: true) }
                } else {
                    Text("Save to Inbox with ⌘↩. Escape cancels and returns to your previous app.").settingsCaption()
                }
            }
            SettingsGroup(title: "Search") {
                Toggle("Recognize text in images (on this Mac)", isOn: $ocr)
                    .onChange(of: ocr) { _, v in
                        do {
                            try services.store.setImageTextEnabled(v)
                            Preferences.recognizeTextInImages = v
                            services.indexer.recognizesTextInImages = v
                            services.indexer.kick()
                        } catch {
                            ocr = services.store.imageTextEnabled
                            services.report(error)
                        }
                    }
                Text("Find words in photos and screenshots using on-device recognition. Turning this off removes recognized image text from this library and stops new scans. Original files and existing backups stay unchanged.")
                    .settingsCaption()
            }
            SettingsGroup(title: "Getting started") {
                HStack {
                    Button("Add Sample Notebook") { services.addSampleNotebook() }
                    Button("Show Welcome Again") {
                        Preferences.welcomeDismissed = false
                        NotificationCenter.default.post(name: .showWelcomeAgain, object: nil)
                    }
                }
                Text("Try example notes and a board. If you already have the sample notebook, this shows where to find it.").settingsCaption()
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
    @AppStorage("petEnabled") private var enabled = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var species = PetSpecies(rawValue: Preferences.petSpecies) ?? .cat
    @State private var palette = PetPalette(rawValue: Preferences.petColor) ?? .obsidian
    @State private var size = PetSize(rawValue: Preferences.petSize) ?? .medium
    @State private var speed = PetSpeed(rawValue: Preferences.petSpeed) ?? .normal
    @State private var name = Preferences.petName
    @State private var previewFrame = 0
    @State private var previewState: PetState = .walk

    private let previewTimer = Timer.publish(every: 0.22, on: .main, in: .common).autoconnect()

    private func syncPet() {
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
                            state: reduceMotion ? .idle : previewState,
                            frame: reduceMotion ? 0 : previewFrame,
                            facingRight: true,
                            size: 64
                        )
                        .frame(width: 84, height: 76)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.paper))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.separator))
                        .onTapGesture {
                            guard !reduceMotion else { return }
                            previewState = .hop
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { previewState = .walk }
                        }
                        Text(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Shadow" : name)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1).frame(maxWidth: 100)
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
                                    .overlay(Circle().strokeBorder(Theme.separator))
                                    .overlay {
                                        if palette == p {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.system(size: 15, weight: .bold))
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(.black, .white)
                                                .accessibilityHidden(true)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .help(p.displayName)
                            .accessibilityLabel(p.displayName)
                            .accessibilityAddTraits(palette == p ? .isSelected : [])
                        }
                    }
                }

                Picker("Size", selection: $size) {
                    ForEach(PetSize.allCases) { s in Text(s.displayName).tag(s) }
                }
                .pickerStyle(.segmented).frame(maxWidth: 260)
                .onChange(of: size) { _, _ in syncPet() }

                Picker("Speed", selection: $speed) {
                    ForEach(PetSpeed.allCases) { s in Text(s.displayName).tag(s) }
                }
                .pickerStyle(.segmented).frame(maxWidth: 260)
                .onChange(of: speed) { _, _ in syncPet() }

                HStack {
                    Text("Name").font(.system(size: 12.5))
                    TextField("Shadow", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Pet name")
                        .frame(maxWidth: 200)
                        .onChange(of: name) { _, _ in syncPet() }
                }
            }
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.55)
        }
        .onReceive(previewTimer) { _ in
            guard !reduceMotion else { return }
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
                fact("icloud.slash", "No automatic cloud sync", "ShadowNotes saves your library locally. Other apps may sync files you link or backups you save in a cloud folder.")
            }
            SettingsGroup(title: "When ShadowNotes uses the network") {
                fact("link", "Link cards, only when you ask", "Pasting a web address fetches nothing. A link card looks up the page title only when you click Get Title on that card.")
                fact("sparkles", "Agents you connect", "Agents can send shared content to online services. Even read-only access includes text extracted from shared attachments. Allowing downloads also shares copied file contents.")
            }
            SettingsGroup(title: "Permissions") {
                fact("mic", "Microphone", "Asked for the first time you record a voice memo, and used only while you are recording.")
                fact("folder", "Files", "ShadowNotes reads files you add, link or restore. It does not ask for Full Disk Access.")
            }
            SettingsGroup(title: "Where your data lives") {
                Text(services.store.paths.root.path).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                Text("This folder holds your library and copied attachments. Linked files remain in their original locations. Use Storage & Backups to make a ZIP. \(BackupGuidance.linkedOriginals)").settingsCaption()
            }
            SettingsGroup(title: "Agents") {
                Text("In Connected Agents, choose Revoke to end a connection or turn off access for all agents. This cannot recall content an agent has already read.")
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

private struct StorageSettings: View {
    @EnvironmentObject private var services: AppServices
    @ObservedObject var job: StorageJob
    @State private var usage: StorageUsage?
    @State private var trashCount = 0
    @State private var confirmEmptyTrash: Store.TrashSnapshot?
    @State private var restoreURL: URL?
    @State private var collision: CollisionPolicy = .skip
    @State private var showRecovery = false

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
                        usageRow("Caches and preview copies", ByteFormat.string(usage.cacheBytes))
                    }
                } else {
                    Text("Measuring…").settingsCaption()
                }
            }

            if job.isRunning {
                SettingsGroup(title: "Working") { StorageProgressView(job: job) }
            }
            if let result = job.result, services.banner?.message != result.message {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: result.isError ? "exclamationmark.triangle.fill" : "checkmark.circle")
                        .foregroundStyle(result.isError ? Theme.danger : Theme.success).accessibilityHidden(true)
                    Text(result.message).font(.system(size: 12.5)).foregroundStyle(Theme.ink).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button { job.result = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Dismiss message")
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.list))
                .accessibilityElement(children: .contain)
            }

            SettingsGroup(title: "Backups") {
                HStack {
                    BackupButton(services: services)
                    Button("Restore from Backup…") { chooseRestore() }
                }
                .disabled(job.isRunning)
                Text("The ZIP includes current notes and boards, Trash and copied attachments. \(BackupGuidance.linkedOriginals)").settingsCaption()
                Text("Restore adds items to this library and skips matches by default. You can also keep both copies or replace matches.").settingsCaption()
                DisclosureGroup("Storage & Recovery", isExpanded: $showRecovery) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Keep the ZIP private. It leaves out earlier versions, unfinished drafts, preferences and agent connections. Restore only backups you trust.")
                        Text("To test a backup separately, open ShadowNotes on another Mac or in a separate macOS user account. Continue only if you see just the starter note. In Settings → Storage & Backups, choose Restore from Backup and select the ZIP. Check notes, boards and attachments. Relink originals as needed.")
                        Text("If a database check fails, stop editing. Use Reveal in Finder above, quit ShadowNotes and copy the entire workspace folder somewhere safe. Keep your last good backup. Test it separately before replacing anything.")
                        Text("If ShadowNotes can’t open your library, choose Restore into New Folder on the recovery screen. Opening that copy lasts for the current session.")
                    }
                    .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }

            SettingsGroup(title: "Maintenance") {
                HStack {
                    Button("Check Database") { checkDatabase() }
                        .accessibilityHint("Checks database structure and search entries without changing notes.")
                    Button("Rebuild Search Index") { rebuildIndex() }
                        .accessibilityHint("Recreates search entries from your library. You can cancel and retry.")
                }
                .disabled(job.isRunning)
                Text("Missing results? Check Database first. Rebuild Search Index refreshes search without editing notes.")
                    .settingsCaption()
                HStack {
                    Button("Clear Caches") { clearCaches() }
                    Button("Free Unused Storage") { collectGarbage() }
                }
                .disabled(job.isRunning)
                Text("Clear Caches removes temporary previews, including any edits made to them in other apps. Save those edits elsewhere first.")
                    .settingsCaption()
                Text("Free Unused Storage can remove unused attachments seven days after the last note or board stops using them. Files needed by earlier versions are kept.")
                    .settingsCaption()
            }

            SettingsGroup(title: "Trash") {
                HStack {
                    Text(trashCount == 0 ? "The Trash is empty." : "\(trashCount) item\(trashCount == 1 ? "" : "s") in the Trash.")
                        .font(.system(size: 12.5))
                    Spacer()
                    Button("Empty Trash…", role: .destructive) { requestEmptyTrash() }.disabled(trashCount == 0 || job.isRunning)
                }
            }
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: Store.didChangeNotification, object: services.store).receive(on: DispatchQueue.main)) { _ in
            trashCount = services.store.counts().trash
        }
        .alert("Empty the Trash?", isPresented: Binding(get: { confirmEmptyTrash != nil },
                set: { if !$0 { confirmEmptyTrash = nil } }), presenting: confirmEmptyTrash) { snapshot in
            Button("Delete Permanently", role: .destructive) { emptyTrash(snapshot) }
            Button("Cancel", role: .cancel) {}
        } message: { snapshot in
            Text("\(snapshot.count) item\(snapshot.count == 1 ? "" : "s") will be permanently deleted. This cannot be undone.")
        }
        .sheet(item: Binding(get: { restoreURL.map(RestoreTarget.init) }, set: { restoreURL = $0?.url })) { target in
            restoreSheet(target.url)
        }
    }

    private struct RestoreTarget: Identifiable { let url: URL; var id: URL { url } }

    private func usageRow(_ label: String, _ value: String) -> some View {
        GridRow { Text(label).foregroundStyle(Theme.secondaryInk); Text(value).foregroundStyle(Theme.ink) }.font(.system(size: 12.5))
    }

    private func show(_ message: String, problem: Bool = false) {
        job.result = Banner(message: message, isError: problem)
        if problem {
            services.bannerAction = nil
            services.banner = job.result
        } else {
            services.notice(message)
        }
    }
    private func describe(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }

    private func refresh() {
        trashCount = services.store.counts().trash
        let store = services.store
        DispatchQueue.global(qos: .utility).async {
            let u = store.storageUsage()
            DispatchQueue.main.async { usage = u }
        }
    }

    private func chooseRestore() {
        let panel = NSOpenPanel()
        services.preparePanel(panel)
        panel.allowedContentTypes = [.zip]
        panel.message = "Choose a trusted ShadowNotes backup (.zip)."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        collision = .skip
        restoreURL = url
    }

    private func restoreSheet(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Restore from Backup").font(.system(size: 18, weight: .semibold, design: .serif))
            Text(url.lastPathComponent).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.secondaryInk)
            Text("ShadowNotes checks the backup before adding its contents. Choose how to handle items already in this workspace.")
                .settingsCaption()
            Picker("If an item is already here", selection: $collision) {
                Text("Keep what’s here, skip the backup’s copy").tag(CollisionPolicy.skip)
                Text("Keep both").tag(CollisionPolicy.keepBoth)
                Text("Replace with the backup’s copy").tag(CollisionPolicy.replace)
            }
            .pickerStyle(.radioGroup)
            if collision == .replace {
                Text("Replace uses the backup’s notebook, tags, favorites, pins and Trash status. Items can move into or out of Trash. Earlier note versions keep only the title and content. Changed boards and notes with different organization are copied to Recovered Drafts or kept in Trash. Choose Keep both to preserve your current items.").settingsCaption()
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
        guard services.prepareArchive() else { return }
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
                if s.preservedNotes > 0 { parts.append("Earlier notes kept in Recovered Drafts or Trash (\(s.preservedNotes)).") }
                if s.preservedBoards > 0 { parts.append("Earlier boards kept in Recovered Drafts or Trash (\(s.preservedBoards)).") }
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
        job.run("Checking database and search entries…", work: { _, _ -> (Bool, Bool) in
            guard store.integrityProblem() == nil else { return (false, false) }
            return (true, try store.searchIndexIsAligned())
        }, done: { outcome in
            switch outcome {
            case .success((false, _)):
                showRecovery = true
                show("Stop editing and keep your last good backup. See Storage & Recovery. The database check did not pass.", problem: true)
            case .success((true, false)):
                show("Choose Rebuild Search Index, then check again. Search entries are missing or out of sync.", problem: true)
            case .success((true, true)):
                show("Database structure and search entry counts and IDs match.")
            case .failure:
                show("Search entries couldn’t be checked. Retry Check Database. If this continues, keep your last good backup.", problem: true)
            }
        })
    }

    private func rebuildIndex() {
        guard services.flushForTransition() else { return }
        let store = services.store
        job.run("Rebuilding the search index…", cancellable: true, work: { progress, cancelled -> Bool in
            try store.rebuildSearchIndex(progress: progress, isCancelled: cancelled)
            if cancelled() { return true }
            guard try store.searchIndexIsAligned() else {
                throw StorageError("index_incomplete", "Run Check Database before trying again.")
            }
            return cancelled()
        }, done: { outcome in
            switch outcome {
            case .success(let cancelled):
                show(cancelled ? "Rebuilding was cancelled. Search may be incomplete until you rebuild again." : "Search index rebuilt and checked.", problem: cancelled)
            case .failure(let e): show("The search index could not be rebuilt. \(describe(e))", problem: true)
            }
        })
    }

    private func clearCaches() {
        let store = services.store
        services.thumbnails.purgeMemory()
        job.run("Clearing caches…", work: { _, _ in try store.purgeCachesReportingFailures() }, done: { outcome in
            switch outcome {
            case .success: show("Caches cleared. Thumbnails are recreated as you browse.")
            case .failure(let error): show(describe(error), problem: true)
            }
            refresh()
        })
    }

    private func collectGarbage() {
        let store = services.store
        job.run("Looking for unused files…", work: { _, _ in store.collectGarbageReportingFailures() }, done: { outcome in
            switch outcome {
            case .success(let result):
                let freed = result.freedBytes > 0 ? "Freed \(ByteFormat.string(result.freedBytes))." : ""
                if result.failed {
                    let warning = "Cleanup was incomplete. Check workspace permissions and try Free Unused Storage again."
                    show(freed.isEmpty ? warning : "\(freed) \(warning)", problem: true)
                } else {
                    show(freed.isEmpty ? "No unused files were eligible for removal." : freed)
                }
            case .failure(let error): show(describe(error), problem: true)
            }
            refresh()
        })
    }

    private func requestEmptyTrash() {
        do {
            let snapshot = try services.store.trashSnapshot()
            trashCount = snapshot.count
            guard snapshot.count > 0 else { show("Trash is already empty."); return }
            confirmEmptyTrash = snapshot
        } catch { show(describe(error), problem: true) }
    }

    private func emptyTrash(_ snapshot: Store.TrashSnapshot) {
        confirmEmptyTrash = nil
        guard services.flushForTransition() else { return }
        do { try services.store.emptyTrash(ifUnchanged: snapshot); show("Trash emptied.") }
        catch { show(describe(error), problem: true) }
        refresh()
    }
}
