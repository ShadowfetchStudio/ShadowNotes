import SwiftUI
import AppKit
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesAgentService

/// Both the menu and the card route by preset, even before detection completes.
enum AgentSetupRoute: Hashable, Identifiable {
    case manualMuse
    case connection(AgentPreset)

    init(_ preset: AgentPreset) {
        self = preset == .muse ? .manualMuse : .connection(preset)
    }

    var id: Self { self }
    static let museInstructions = """
    1. Open an editable note. Choose Item → Send to an Agent…

    2. Leave “Any assistant” selected. Choose an action, review the text and click Copy Packet.

    3. Paste the packet into Muse. To keep the reply, copy it back into a note.
    """
}

private struct MuseCopyGuide: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Copy a note to Muse").font(.title2.bold())
            Text("You can leave agent connections off. Manual copy needs no token or notebook access.")
            Text(AgentSetupRoute.museInstructions).textSelection(.enabled)
            Text("Muse may send pasted text online. Revoking a connection cannot recall a copy.").settingsCaption()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 440)
    }
}

private struct ClearAgentActivityButton: View {
    @EnvironmentObject private var services: AppServices
    @State private var confirming = false
    @State private var cleared: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Clear Activity for All Agents…", role: .destructive) { confirming = true }
                .controlSize(.small)
            if let cleared {
                if cleared {
                    Text("Previous activity cleared.").settingsCaption()
                } else {
                    Label("Couldn’t clear activity. Check that the library is writable and try again.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .alert("Clear activity for all agents?", isPresented: $confirming) {
            Button("Clear Activity", role: .destructive) {
                do {
                    try services.store.clearAgentActivity()
                    cleared = true
                } catch { cleared = false }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes all local activity log entries, including those for deleted connections. Connections and suggestions stay in place.")
        }
    }
}

/// Settings → Connected Agents.
struct AgentsSettings: View {
    @EnvironmentObject private var services: AppServices
    @State private var clients: [AgentClient] = []
    @State private var detections: [AgentPreset: AgentSetup.Detection] = [:]
    @State private var setup: AgentSetupRoute?
    @State private var detailID: UUID?
    @State private var showAdvanced = false
    @State private var httpOn = Preferences.agentHTTPEnabled
    @State private var portText = String(Preferences.agentHTTPPort)

    private static let presets: [AgentPreset] = [.muse, .grokBot, .hermes, .other]

    var body: some View {
        SettingsPane {
            SettingsGroup(title: "Connected Agents") {
                Toggle(isOn: Binding(get: { services.agentsEnabled }, set: { services.setAgentsEnabled($0) })) {
                    Text("Allow agent connections on this Mac")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                Text("Off by default. Agents can read only what you share. They can’t delete notes or change their permissions. You review every suggested change. Turning this off disconnects all agents.")
                    .settingsCaption()
                if let error = services.bridgeError {
                    Label(error, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Text(clients.isEmpty ? "Connection options" : "Your agents").sectionLabelStyle()
                Spacer()
                Menu {
                    ForEach(Self.presets, id: \.self) { preset in
                        Button(preset == .muse ? "Muse — Manual Copy…" : preset.displayName) {
                            setup = AgentSetupRoute(preset)
                        }
                    }
                } label: { Label("Add Agent…", systemImage: "plus") }
                .fixedSize()
            }
            if !clients.isEmpty {
                TimelineView(.periodic(from: .now, by: 30)) { clock in
                    VStack(spacing: 0) {
                        ForEach(clients) { client in
                            if client.id != clients.first?.id { Divider().padding(.leading, 40) }
                            Button { detailID = client.id } label: {
                                AgentConnectionRow(client: client, enabled: services.agentsEnabled, now: clock.date)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Opens this agent’s details")
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.card))
                    .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius).stroke(Theme.separator))
                }
                Text("Connection options").sectionLabelStyle()
            }
            ForEach(Self.presets, id: \.self) { preset in presetCard(preset) }

            SettingsGroup(title: "Activity log") {
                Text("The local log keeps up to 5,000 entries, including activity from deleted connections. It records the client, time, tool and outcome without note text.").settingsCaption()
                ClearAgentActivityButton()
            }

            DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Local HTTP access for agents that can’t launch a helper", isOn: $httpOn)
                        .onChange(of: httpOn) { _, on in services.setHTTPEnabled(on) }
                        .disabled(!services.agentsEnabled)
                    HStack {
                        Text("Port")
                        TextField("47800", text: $portText).frame(width: 80).textFieldStyle(.roundedBorder)
                            .onSubmit { applyPort() }
                            .accessibilityLabel("HTTP port")
                        Button("Apply") { applyPort() }.disabled(Int(portText).map { !(1024...65535).contains($0) } ?? true)
                    }
                    Text("Off by default. Listens on 127.0.0.1 only, so other devices on your network cannot reach it, and every request still needs an agent’s token.")
                        .settingsCaption()
                    if let port = services.httpPort {
                        Label("Listening on http://127.0.0.1:\(String(port))", systemImage: "dot.radiowaves.left.and.right").font(.system(size: 12))
                            .foregroundStyle(Theme.secondaryInk).textSelection(.enabled)
                    } else if httpOn {
                        Label("Not listening.", systemImage: "moon.zzz").font(.system(size: 12)).foregroundStyle(Theme.secondaryInk)
                    }
                }
                .padding(.top, 8)
            }
            .font(.system(size: 13))
        }
        .onAppear { reload(); detect() }
        .onReceive(NotificationCenter.default.publisher(for: Store.didChangeNotification, object: services.store).receive(on: DispatchQueue.main)) { note in
            if let change = note.userInfo?["change"] as? StoreChange, change.scopes.contains(.agents) { reload() }
        }
        .sheet(item: $setup) { route in
            switch route {
            case .manualMuse: MuseCopyGuide()
            case .connection(let preset): AddAgentWizard(preset: preset, detection: detections[preset])
            }
        }
        .sheet(item: Binding(get: { detailID.map(IDBox.init) }, set: { detailID = $0?.id })) { box in
            AgentDetailView(clientID: box.id)
        }
    }

    private struct IDBox: Identifiable { let id: UUID }

    private func reload() { clients = services.store.agentClients(includeRevoked: true) }

    private func detect() {
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [AgentPreset: AgentSetup.Detection] = [:]
            for preset in Self.presets { found[preset] = AgentSetup.detect(preset) }
            DispatchQueue.main.async { detections = found }
        }
    }

    private func applyPort() {
        guard let port = Int(portText), (1024...65535).contains(port) else { return }
        Preferences.agentHTTPPort = port
        if httpOn { services.setHTTPEnabled(true) }
    }

    private func presetCard(_ preset: AgentPreset) -> some View {
        let detection = detections[preset]
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(preset.displayName).font(.system(size: 15, weight: .semibold, design: .serif)).foregroundStyle(Theme.ink)
                if let d = detection, preset != .other {
                    if preset == .grokBot && d.installed {
                        let desktop = d.components.first { $0.name == "Grok Bot app" }
                        StatusPill(symbol: "desktopcomputer", text: desktop.map { "App " + ($0.version ?? "installed") } ?? "App not installed")
                    } else if d.installed {
                        StatusPill(symbol: "desktopcomputer", text: d.version.map { "Installed · \($0)" } ?? "Installed")
                    }
                    StatusPill(symbol: AgentStatusStyle.symbol(d.support), text: d.connectorLabel, tint: d.support == .verifiedMCP ? Theme.success : Theme.secondaryInk)
                }
                Spacer()
                Button(preset == .muse ? "How to Copy…" : "Add…") { setup = AgentSetupRoute(preset) }
                    .controlSize(.small)
                    .accessibilityLabel(preset == .muse ? "How to copy a note to Muse" : "Add \(preset.displayName)")
            }
            if preset == .muse { Text("Copy a note to Muse manually. You can leave agent connections off.").settingsCaption() }
            else if let d = detection { Text(d.detail).settingsCaption() }
            else { Text("Checking what’s installed…").settingsCaption() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius).stroke(Theme.separator))
    }
}

private struct AgentConnectionRow: View {
    let client: AgentClient
    let enabled: Bool
    let now: Date

    var body: some View {
        let state = AgentStatusStyle.state(client, enabled: enabled, now: now)
        HStack(spacing: 10) {
            Image(systemName: state.symbol).foregroundStyle(state.tint).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(client.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(state.label).font(.callout).foregroundStyle(state.tint).fixedSize()
                }
                if !client.isRevoked && !client.isExpired(at: now) {
                    Text(AgentStatusStyle.scope(client)).font(.callout).foregroundStyle(Theme.secondaryInk)
                    Text(client.sendsDataOffDevice ? "Shared content may leave this Mac" : "Marked as on-device by you")
                        .font(.caption).foregroundStyle(Theme.secondaryInk)
                }
            }
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.tertiaryInk).accessibilityHidden(true)
        }
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Maps real store state to a label, icon and tint. Nothing here invents a status.
enum AgentStatusStyle {
    static func symbol(_ support: AgentSetup.Support) -> String {
        switch support {
        case .verifiedMCP: return "checkmark.seal"
        case .mcpUnverified: return "questionmark.circle"
        case .manualOnly: return "doc.on.clipboard"
        case .notInstalled: return "circle.dashed"
        }
    }

    static func scope(_ client: AgentClient) -> String {
        var parts = [client.permission.label]
        if client.includesInbox { parts.append("Inbox") }
        let notebooks = client.notebookIDs.count, items = client.itemIDs.count
        if notebooks > 0 { parts.append(notebooks == 1 ? "1 notebook" : "\(notebooks) notebooks") }
        if items > 0 { parts.append(items == 1 ? "1 individual item" : "\(items) individual items") }
        if parts.count == 1 { parts.append("Nothing shared") }
        if client.allowsBinary { parts.append("File downloads allowed") }
        return parts.joined(separator: " · ")
    }

    static func state(_ client: AgentClient, enabled: Bool, now: Date = Date()) -> (label: String, symbol: String, tint: Color) {
        if client.isRevoked { return ("Revoked", "xmark.circle", Theme.secondaryInk) }
        if client.isExpired(at: now) { return ("Expired", "clock.badge.xmark", Theme.secondaryInk) }
        if client.isPaused { return ("Paused", "pause.circle", Theme.secondaryInk) }
        if !enabled { return ("Connections off", "power", Theme.secondaryInk) }
        let s = client.connectionState(now: now)
        let tint: Color
        switch s {
        case .connected: tint = Theme.success
        case .setupNeeded: tint = Theme.accent
        default: tint = Theme.secondaryInk
        }
        return (s.label, s.symbol, tint)
    }
}

// MARK: - Scope editor (shared by the wizard and the detail view)

struct AgentScopeEditor: View {
    @EnvironmentObject private var services: AppServices
    @Binding var includesInbox: Bool
    @Binding var notebookIDs: Set<UUID>
    @State private var notebooks: [Notebook] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Inbox (notes and boards outside notebooks)", isOn: $includesInbox)
            ForEach(ordered(), id: \.notebook.id) { entry in
                Toggle(entry.notebook.name, isOn: Binding(
                    get: { notebookIDs.contains(entry.notebook.id) },
                    set: { on in if on { notebookIDs.insert(entry.notebook.id) } else { notebookIDs.remove(entry.notebook.id) } }))
                    .padding(.leading, CGFloat(entry.depth) * 18)
            }
            if notebooks.isEmpty { Text("You have no notebooks yet.").settingsCaption() }
            Text(summary).settingsCaption()
        }
        .onAppear { notebooks = services.store.notebooks() }
    }

    private var summary: String {
        let n = notebookIDs.count
        if n == 0 && !includesInbox { return "No notebooks or Inbox selected." }
        var parts: [String] = []
        if n > 0 { parts.append("\(n) notebook\(n == 1 ? "" : "s")") }
        if includesInbox { parts.append("the Inbox") }
        return "Sharing \(parts.joined(separator: " and ")). A notebook inside a shared notebook is shared only if it is ticked too. Items in the Trash are never shared."
    }

    private func ordered() -> [(notebook: Notebook, depth: Int)] {
        var out: [(Notebook, Int)] = []
        let ids = Set(notebooks.map(\.id))
        func visit(_ parent: UUID?, _ depth: Int) {
            guard depth < 8 else { return }
            for nb in notebooks.filter({ $0.parentID == parent }).sorted(by: { ($0.sortIndex, $0.name) < ($1.sortIndex, $1.name) }) {
                out.append((nb, depth)); visit(nb.id, depth + 1)
            }
        }
        visit(nil, 0)
        // Orphans (parent missing) still appear.
        for nb in notebooks where nb.parentID.map({ !ids.contains($0) }) ?? false { out.append((nb, 0)) }
        return out.map { (notebook: $0.0, depth: $0.1) }
    }
}

struct PermissionPicker: View {
    @Binding var permission: AgentPermission
    @Binding var allowsBinary: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Permission", selection: $permission) {
                ForEach(AgentPermission.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.radioGroup).labelsHidden()
            Text(permission.explanation).settingsCaption()
            if permission >= .propose {
                Text("Suggestions are saved locally for review. Rejected suggestions stay in History until removed. Only you can approve changes or delete notes.").settingsCaption()
                Toggle("Allow downloads of copied files", isOn: $allowsBinary)
                Text("The agent can read entire copied files in the shared scope without asking again. Linked originals stay private.").settingsCaption()
            }
            Text("All permission levels include extracted text from shared attachments.")
                .settingsCaption()
                .onChange(of: permission) { _, value in if value == .readOnly { allowsBinary = false } }
        }
    }
}

// MARK: - Token and setup snippets

/// Shows a freshly issued token once, with the setup text for the chosen client.
struct TokenSetupView: View {
    @EnvironmentObject private var services: AppServices
    let client: AgentClient
    let token: String
    @State private var useKeychain = false
    @State private var keychainError: String?
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Connection token").sectionLabelStyle()
                HStack {
                    Text(token).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    copyButton("token", token)
                }
                .padding(10).background(RoundedRectangle(cornerRadius: 8).fill(Theme.codeBackground))
                Label("This is the only time the token is shown. The workspace stores a check value. If you lose the token, use Rotate Token to get a new one.",
                      systemImage: "eye.slash").font(.system(size: 11.5)).foregroundStyle(Theme.secondaryInk).fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Save the token in my Keychain instead of putting it in the agent’s settings",
                   isOn: Binding(get: { useKeychain }, set: setKeychain))
            Text(useKeychain
                 ? "The helper reads the token from your Keychain. macOS may ask you to allow access. Remove any earlier copies from the agent’s settings."
                 : "The configuration contains your token. Keep it private and out of version control. Use Keychain for terminal commands.")
                .settingsCaption()
            if let keychainError { Label(keychainError, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.danger) }

            Text("Setup").sectionLabelStyle()
            if client.preset == .muse {
                Text("This older connection uses generic setup. Muse only supports manual copy here. Never paste this token into Muse.").settingsCaption()
            } else {
                Text("ShadowNotes does not change any other app’s settings. Copy what fits your agent and paste it yourself.").settingsCaption()
            }
            if !FileManager.default.isExecutableFile(atPath: services.helperPath) {
                Label("The helper program wasn’t found at the path below. This happens when ShadowNotes is run outside its app bundle; setup copied now will not work until it is run from the app.",
                      systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(snippets) { snippet in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(snippet.title).font(.system(size: 13, weight: .medium))
                        StatusPill(symbol: snippet.verified ? "checkmark.seal" : "questionmark.circle",
                                   text: snippet.verified ? "Tested" : "Not verified",
                                   tint: snippet.verified ? Theme.success : Theme.secondaryInk)
                        Spacer()
                        if snippet.language != "text" { copyButton(snippet.id, snippet.text) }
                    }
                    ScrollView(.horizontal) {
                        Text(snippet.text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).padding(8)
                    }
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.codeBackground))
                    Text("Where it goes: \(snippet.destinationHint)").settingsCaption()
                    Text(snippet.note).settingsCaption()
                }
                .padding(.vertical, 4)
            }
            Label("This agent will show “Connected” only after it really reaches ShadowNotes. Until then it stays “Setup needed”.",
                  systemImage: "info.circle").font(.system(size: 11.5)).foregroundStyle(Theme.secondaryInk).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func copyButton(_ id: String, _ text: String) -> some View {
        Button {
            let pasteboard = NSPasteboard.general
            _ = pasteboard.prepareForNewContents(with: .currentHostOnly)
            copied = pasteboard.setString(text, forType: .string) ? id : nil
        } label: { Label(copied == id ? "Copied" : "Copy", systemImage: copied == id ? "checkmark" : "doc.on.doc") }
        .controlSize(.small)
    }

    private func setKeychain(_ on: Bool) {
        keychainError = nil
        let account = client.id.uuidString
        if on {
            do { try KeychainStore.save(token: token, account: account) } catch {
                keychainError = "The token couldn’t be saved in the Keychain. \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
                return
            }
        } else if !KeychainStore.delete(account: account) {
            keychainError = "The token couldn’t be removed from your Keychain. Check Keychain access and try again."
            return
        }
        copied = nil
        useKeychain = on
    }

    private var snippets: [AgentSetup.Snippet] {
        let defaultSocket = WorkspacePaths.default().agentSocket.path
        let socket = services.bridge.socketPath == defaultSocket ? nil : services.bridge.socketPath
        return AgentSetup.settingsSnippets(for: client, token: token, useKeychain: useKeychain,
                                           helperPath: services.helperPath, socketPath: socket)
            .filter { $0.id != "muse-manual" }
    }
}

// MARK: - Add Agent wizard

struct AddAgentWizard: View {
    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss
    let preset: AgentPreset
    let detection: AgentSetup.Detection?
    @State private var step = 0
    @State private var name = ""
    @State private var permission: AgentPermission = .readOnly
    @State private var allowsBinary = false
    @State private var includesInbox = false
    @State private var notebookIDs: Set<UUID> = []
    @State private var offDevice = true
    @State private var created: (client: AgentClient, token: String)?
    @State private var error: String?

    private let titles = ["Name", "Permission", "What to share", "Review"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(created == nil ? "Add \(preset.displayName)" : "\(created!.client.name) is ready to set up")
                    .font(.system(size: 18, weight: .semibold, design: .serif))
                if created == nil {
                    Text("Step \(step + 1) of \(titles.count) · \(titles[step])").font(.system(size: 12)).foregroundStyle(Theme.secondaryInk)
                }
            }
            .padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let created { TokenSetupView(client: created.client, token: created.token) } else { stepBody }
                    if let error { Label(error, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.danger) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(22)
            }
            Divider()
            HStack {
                if created == nil {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if step > 0 { Button("Back") { step -= 1 } }
                    if step < titles.count - 1 {
                        Button("Continue") { step += 1 }.keyboardShortcut(.defaultAction)
                            .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                    } else {
                        Button("Create Connection") { create() }.keyboardShortcut(.defaultAction)
                    }
                } else {
                    Text("Copied what you need? The token won’t be shown again.").font(.system(size: 11.5)).foregroundStyle(Theme.secondaryInk)
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 22).padding(.vertical, 14)
        }
        .frame(width: 580, height: 560)
        .background(Theme.paper)
        .onAppear { if name.isEmpty { name = preset == .other ? "My Agent" : preset.displayName } }
        .interactiveDismissDisabled(created != nil)
    }

    @ViewBuilder private var stepBody: some View {
        switch step {
        case 0:
            if let detection {
                HStack(spacing: 6) {
                    StatusPill(symbol: AgentStatusStyle.symbol(detection.support), text: detection.connectorLabel,
                               tint: detection.support == .verifiedMCP ? Theme.success : Theme.secondaryInk)
                }
                Text(detection.detail).settingsCaption()
            }
            TextField("Name", text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
                .accessibilityLabel("Agent name")
            Text("A name for you to recognise it by. It appears next to anything this agent suggests.").settingsCaption()
        case 1:
            PermissionPicker(permission: $permission, allowsBinary: $allowsBinary)
        case 2:
            Text("Choose what \(name) may search and read. Nothing is shared unless you tick it.").font(.system(size: 13))
            AgentScopeEditor(includesInbox: $includesInbox, notebookIDs: $notebookIDs)
        default:
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow { Text("Agent").foregroundStyle(Theme.secondaryInk); Text("\(name) (\(preset.displayName))") }
                GridRow { Text("Permission").foregroundStyle(Theme.secondaryInk); Text(permission.label) }
                GridRow { Text("File downloads").foregroundStyle(Theme.secondaryInk); Text(allowsBinary && permission >= .propose ? "Allowed" : "Off") }
                GridRow { Text("Shares").foregroundStyle(Theme.secondaryInk); Text(shareSummary) }
            }
            .font(.system(size: 13))
            Divider()
            Toggle("This agent may send what it reads to an online service", isOn: $offDevice)
            Text(offDevice
                 ? "Most assistants process text on their maker’s servers. Anything this agent reads, including shared Inbox items and attachment text, may leave this Mac."
                 : "You’re noting that this agent runs entirely on this Mac. ShadowNotes cannot verify that; this setting is only a label for you.")
                .settingsCaption()
            if !services.agentsEnabled {
                Label("Connected Agents is switched off. You can create this connection now, but the agent can’t connect until you switch it on.",
                      systemImage: "pause.circle").font(.system(size: 12)).foregroundStyle(Theme.secondaryInk).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var shareSummary: String {
        var parts: [String] = []
        if !notebookIDs.isEmpty { parts.append("\(notebookIDs.count) notebook\(notebookIDs.count == 1 ? "" : "s")") }
        if includesInbox { parts.append("Inbox") }
        return parts.isEmpty ? "Nothing yet" : parts.joined(separator: ", ")
    }

    private func create() {
        error = nil
        let client = AgentClient(name: name, preset: preset, permission: permission, sendsDataOffDevice: offDevice,
                                 includesInbox: includesInbox, allowsBinary: allowsBinary, notebookIDs: Array(notebookIDs))
        do { created = try services.store.createAgentClient(client) }
        catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }
}

// MARK: - Agent detail

/// Keep the permissions actually shown to the user independent of activity refreshes.
struct AgentSettingsDraft {
    private(set) var original: AgentClient?
    var name = ""
    var permission: AgentPermission = .readOnly
    var allowsBinary = false
    var includesInbox = false
    var notebookIDs: Set<UUID> = []

    init(_ client: AgentClient? = nil) {
        guard let client else { return }
        original = client
        name = client.name
        permission = client.permission
        allowsBinary = client.allowsBinary
        includesInbox = client.includesInbox
        notebookIDs = Set(client.notebookIDs)
    }

    func conflicts(with current: AgentClient) -> Bool {
        original?.hasSameSettings(as: current) == false
    }

    var hasEdits: Bool {
        guard let original else { return false }
        return name.trimmingCharacters(in: .whitespaces) != original.name || permission != original.permission ||
            allowsBinary != original.allowsBinary || includesInbox != original.includesInbox ||
            notebookIDs != Set(original.notebookIDs)
    }

    func save(in store: Store) throws {
        guard let original else { throw StorageError.notFound("That agent") }
        var updated = original
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { updated.name = trimmed }
        updated.permission = permission
        updated.allowsBinary = allowsBinary
        updated.includesInbox = includesInbox
        updated.notebookIDs = Array(notebookIDs)
        try store.updateAgentClient(updated, expected: original)
    }

    mutating func togglePause(in store: Store) throws {
        guard let original else { throw StorageError.notFound("That agent") }
        var paused = original
        paused.isPaused.toggle()
        try store.updateAgentClient(paused, expected: original)
        self.original = paused
    }
}

struct AgentDetailView: View {
    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss
    let clientID: UUID
    @State private var client: AgentClient?
    @State private var draft = AgentSettingsDraft()
    @State private var activity: [AgentActivity] = []
    @State private var newToken: String?
    @State private var confirmRevoke = false
    @State private var confirmRotate = false
    @State private var confirmDelete = false
    @State private var checkedAt: Date?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let client {
                header(client)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let newToken {
                            SettingsGroup(title: "New token") { TokenSetupView(client: client, token: newToken).id(newToken) }
                        }
                        connection(client)
                        if !client.isRevoked {
                            SettingsGroup(title: "Permission") { PermissionPicker(permission: $draft.permission, allowsBinary: $draft.allowsBinary) }
                            SettingsGroup(title: "What it can read") {
                                AgentScopeEditor(includesInbox: $draft.includesInbox, notebookIDs: $draft.notebookIDs)
                                    .id(draft.original?.notebookIDs)
                            }
                            if !client.itemIDs.isEmpty {
                                Text("\(client.itemIDs.count) individually shared item\(client.itemIDs.count == 1 ? "" : "s") also stay shared.").settingsCaption()
                            }
                        }
                        activityGroup(client)
                        if let error { Label(error, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.danger) }
                    }
                    .padding(22)
                }
                Divider()
                if !client.isRevoked, draft.conflicts(with: client) {
                    HStack {
                        Text("Settings changed elsewhere. Reload to discard unsaved edits and review the latest permissions.")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Reload") { load(resetFields: true) }
                    }.padding(.horizontal, 22).padding(.top, 12)
                }
                footer(client)
            } else {
                EmptyStateView(symbol: "questionmark.circle", title: "This agent is gone", message: "It may have been deleted.")
                HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.defaultAction) }.padding(14)
            }
        }
        .frame(width: 580, height: 600)
        .background(Theme.paper)
        .onAppear { load(resetFields: draft.original == nil) }
        .onReceive(NotificationCenter.default.publisher(for: Store.didChangeNotification, object: services.store).receive(on: DispatchQueue.main)) { note in
            if let change = note.userInfo?["change"] as? StoreChange, change.scopes.contains(.agents) { load(resetFields: false) }
        }
        .alert("Revoke \(client?.name ?? "this agent")?", isPresented: $confirmRevoke) {
            Button("Revoke", role: .destructive) { revoke() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Its token stops working immediately. Suggestions it already sent stay in the Agent Inbox. To reconnect it later you’ll need to add it again.") }
        .alert("Issue a new token?", isPresented: $confirmRotate) {
            Button("Rotate Token") { rotate() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The current token stops working immediately. You’ll need to paste the new one into the agent’s settings.") }
        .alert("Delete \(client?.name ?? "this agent")?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                if services.store.deleteAgentClient(clientID) { dismiss() }
                else { error = "The connection couldn’t be deleted. Check available space and try again." }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This removes the revoked connection from the list. Its past suggestions and activity log entries are kept.") }
    }

    private func header(_ client: AgentClient) -> some View {
        let state = AgentStatusStyle.state(client, enabled: services.agentsEnabled)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            if client.isRevoked {
                Text(client.name).font(.system(size: 18, weight: .semibold, design: .serif))
            } else {
                TextField("Name", text: $draft.name).textFieldStyle(.plain).font(.system(size: 18, weight: .semibold, design: .serif))
                    .accessibilityLabel("Agent name")
            }
            Spacer()
            StatusPill(symbol: state.symbol, text: state.label, tint: state.tint)
        }
        .padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 12)
    }

    private func connection(_ client: AgentClient) -> some View {
        SettingsGroup(title: "Connection") {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 4) {
                GridRow { Text("Kind").foregroundStyle(Theme.secondaryInk); Text(client.preset.displayName) }
                GridRow { Text("Added").foregroundStyle(Theme.secondaryInk); Text(client.createdAt.formatted(date: .abbreviated, time: .shortened)) }
                GridRow {
                    Text("Last handshake").foregroundStyle(Theme.secondaryInk)
                    Text(client.lastHandshakeAt.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "Never — this agent has not reached ShadowNotes yet")
                }
                GridRow {
                    Text("Last request").foregroundStyle(Theme.secondaryInk)
                    Text(client.lastSeenAt.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "Never")
                }
                if let info = client.lastClientInfo, !info.isEmpty {
                    GridRow { Text("Reported as").foregroundStyle(Theme.secondaryInk); Text(info).textSelection(.enabled) }
                }
                GridRow { Text("Data").foregroundStyle(Theme.secondaryInk); Text(client.sendsDataOffDevice ? "May leave this Mac" : "Marked as staying on this Mac") }
            }
            .font(.system(size: 12.5))
            if !client.isRevoked {
                HStack {
                    Button("Test Connection") { load(resetFields: false); checkedAt = Date() }
                    if let checkedAt {
                        Text(testResult(client, checkedAt)).font(.system(size: 11.5)).foregroundStyle(Theme.secondaryInk)
                    }
                }
                Text("Ask the agent to check ShadowNotes status and then list shared notebooks. Connected requires both a successful handshake and a successful list or search. Click Test Connection to check the latest activity.")
                    .settingsCaption()
                if !services.agentsEnabled {
                    Label("Connected Agents is switched off, so this agent can’t connect.", systemImage: "pause.circle")
                        .font(.system(size: 12)).foregroundStyle(Theme.secondaryInk)
                }
            }
        }
    }

    private func testResult(_ client: AgentClient, _ checked: Date) -> String {
        guard let handshake = client.lastHandshakeAt else { return "Checked \(checked.formatted(date: .omitted, time: .standard)): no handshake received yet." }
        let seconds = Int(checked.timeIntervalSince(handshake))
        if seconds < 120 { return "Checked: a handshake arrived \(max(0, seconds)) second\(seconds == 1 ? "" : "s") ago." }
        return "Checked: the last handshake was \(handshake.formatted(.relative(presentation: .named))). Nothing newer has arrived."
    }

    private func activityGroup(_ client: AgentClient) -> some View {
        SettingsGroup(title: "Recent activity") {
            if activity.isEmpty { Text("No activity to show for this agent.").settingsCaption() }
            ForEach(activity.prefix(40)) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: entry.succeeded ? "checkmark" : "xmark.octagon").font(.system(size: 10))
                        .foregroundStyle(entry.succeeded ? Theme.secondaryInk : Theme.danger)
                        .accessibilityLabel(entry.succeeded ? "Succeeded" : "Refused")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.summary).font(.system(size: 12)).foregroundStyle(Theme.ink)
                        Text("\(entry.at.formatted(date: .abbreviated, time: .standard)) · \(entry.tool)\(entry.errorCode.map { " · \($0)" } ?? "")")
                            .font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryInk)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            Text("The log records what was asked for and how much was returned, never the note text itself.").settingsCaption()
            if !activity.isEmpty {
                ClearAgentActivityButton()
            }
        }
    }

    private func footer(_ client: AgentClient) -> some View {
        HStack {
            if client.isRevoked {
                Button("Delete…", role: .destructive) { confirmDelete = true }
            } else {
                Button(client.isPaused ? "Resume" : "Pause") { togglePause() }
                    .disabled(draft.conflicts(with: client))
                    .help(client.isPaused ? "Let this agent connect again" : "Temporarily refuse this agent without revoking its token")
                Button("Rotate Token…") { confirmRotate = true }
                Button("Revoke…", role: .destructive) { confirmRevoke = true }
            }
            Spacer()
            if !client.isRevoked, draft.hasEdits, !draft.conflicts(with: client) {
                Button("Save Changes") { save() }
            }
            if draft.conflicts(with: client) && draft.hasEdits {
                Button("Discard and Close") { dismiss() }
            } else {
                Button("Done") {
                    if !client.isRevoked, draft.hasEdits, !save() { return }
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 14)
    }

    private func load(resetFields: Bool) {
        client = services.store.agentClient(clientID)
        activity = services.store.agentActivity(clientID: clientID, limit: 60)
        if resetFields {
            draft = AgentSettingsDraft(client)
            error = nil
        }
        if client?.isRevoked != false { newToken = nil }
    }

    @discardableResult
    private func save() -> Bool {
        do {
            try draft.save(in: services.store)
            load(resetFields: true)
            return true
        } catch {
            reportUpdateFailure(error)
            return false
        }
    }

    private func togglePause() {
        do {
            try draft.togglePause(in: services.store)
            error = nil
            load(resetFields: false)
        } catch { reportUpdateFailure(error) }
    }

    private func reportUpdateFailure(_ failure: Error) {
        error = failure.localizedDescription
        if (failure as? StorageError)?.code == "revision_conflict" { load(resetFields: false) }
    }

    private func rotate() {
        do {
            newToken = try services.store.rotateAgentToken(clientID)
            _ = KeychainStore.delete(account: clientID.uuidString)
            load(resetFields: false)
        } catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }

    private func revoke() {
        guard services.store.revokeAgentClient(clientID) else {
            services.setAgentsEnabled(false)
            error = "Revocation couldn’t be saved. All connections have been switched off. Retry before enabling them again."
            return
        }
        _ = KeychainStore.delete(account: clientID.uuidString)
        newToken = nil
        load(resetFields: false)
    }
}

private extension AgentSetup.Detection {
    var connectorLabel: String {
        if preset == .grokBot && support == .verifiedMCP { return "CLI verified only" }
        return support.label
    }
}
