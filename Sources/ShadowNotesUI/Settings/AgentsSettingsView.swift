import SwiftUI
import AppKit
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesAgentService

/// Settings → Connected Agents.
struct AgentsSettings: View {
    @EnvironmentObject private var services: AppServices
    @State private var clients: [AgentClient] = []
    @State private var detections: [AgentPreset: AgentSetup.Detection] = [:]
    @State private var wizardPreset: AgentPreset?
    @State private var detailID: UUID?
    @State private var showAdvanced = false
    @State private var httpOn = Preferences.agentHTTPEnabled
    @State private var portText = String(Preferences.agentHTTPPort)
    @State private var now = Date()

    private static let presets: [AgentPreset] = [.muse, .grokBot, .hermes, .other]

    var body: some View {
        SettingsPane {
            SettingsGroup(title: "Connected Agents") {
                Toggle("Let agents on this Mac connect to ShadowNotes", isOn: Binding(get: { services.agentsEnabled }, set: { services.setAgentsEnabled($0) }))
                    .toggleStyle(.switch)
                Text("Off by default. When on, an agent you add here can search and read only the notebooks you share with it, and can suggest changes that wait for your approval. Agents can never delete anything, change their own permissions or reach other files. Switching this off disconnects every agent at once.")
                    .settingsCaption()
                if let error = services.bridgeError {
                    Label(error, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !services.agentsEnabled, clients.contains(where: { !$0.isRevoked }) {
                    Label("Agents can’t connect while this is off.", systemImage: "pause.circle").font(.system(size: 12)).foregroundStyle(Theme.secondaryInk)
                }
            }

            HStack {
                Text("Agents").sectionLabelStyle()
                Spacer()
                Menu {
                    ForEach(Self.presets, id: \.self) { preset in Button(preset.displayName) { wizardPreset = preset } }
                } label: { Label("Add Agent…", systemImage: "plus") }
                .fixedSize()
            }
            ForEach(Self.presets, id: \.self) { preset in presetCard(preset) }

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
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { now = $0 }
        .sheet(item: Binding(get: { wizardPreset.map(PresetBox.init) }, set: { wizardPreset = $0?.preset })) { box in
            AddAgentWizard(preset: box.preset, detection: detections[box.preset])
        }
        .sheet(item: Binding(get: { detailID.map(IDBox.init) }, set: { detailID = $0?.id })) { box in
            AgentDetailView(clientID: box.id)
        }
    }

    private struct PresetBox: Identifiable { let preset: AgentPreset; var id: String { preset.rawValue } }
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
        let mine = clients.filter { $0.preset == preset }
        let detection = detections[preset]
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(preset.displayName).font(.system(size: 15, weight: .semibold, design: .serif)).foregroundStyle(Theme.ink)
                if let d = detection, preset != .other {
                    if preset == .grokBot && d.installed {
                        let desktop = d.components.first { $0.name == "Grok Bot app" }
                        StatusPill(symbol: "desktopcomputer", text: desktop.map { "App " + ($0.version ?? "installed") } ?? "App not installed")
                    } else {
                        StatusPill(symbol: AgentStatusStyle.symbol(d.support), text: d.installed ? (d.version.map { "Installed · \($0)" } ?? "Installed") : "Not installed")
                    }
                    StatusPill(symbol: AgentStatusStyle.symbol(d.support), text: d.connectorLabel, tint: d.support == .verifiedMCP ? Theme.success : Theme.secondaryInk)
                }
                Spacer()
                Button("Add…") { wizardPreset = preset }.controlSize(.small).accessibilityLabel("Add \(preset.displayName)")
            }
            if let d = detection { Text(d.detail).settingsCaption() }
            else { Text("Checking what’s installed…").settingsCaption() }
            if mine.isEmpty {
                StatusPill(symbol: AgentConnectionState.notConnected.symbol, text: AgentConnectionState.notConnected.label)
            }
            ForEach(mine) { client in
                Button { detailID = client.id } label: {
                    HStack(spacing: 8) {
                        let state = AgentStatusStyle.state(client, now: now)
                        Image(systemName: state.symbol).foregroundStyle(state.tint).frame(width: 18).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(client.name).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
                            Text("\(state.label) · \(client.permission.label)").font(.system(size: 11.5)).foregroundStyle(Theme.secondaryInk)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(Theme.tertiaryInk).accessibilityHidden(true)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.list))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(client.name), \(AgentStatusStyle.state(client, now: now).label), \(client.permission.label)")
                .accessibilityHint("Opens this agent’s details")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius).stroke(Theme.separator))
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

    static func state(_ client: AgentClient, now: Date = Date()) -> (label: String, symbol: String, tint: Color) {
        if client.isRevoked { return ("Revoked", "xmark.circle", Theme.secondaryInk) }
        if client.isExpired(at: now) { return ("Expired", "clock.badge.xmark", Theme.secondaryInk) }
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
            Toggle("Inbox (notes not in any notebook)", isOn: $includesInbox)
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
        if n == 0 && !includesInbox { return "Nothing is shared. The agent can connect but will find no notes." }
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
    @State private var snippets: [AgentSetup.Snippet] = []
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
                Label("This is the only time the token is shown. ShadowNotes keeps a scrambled check value, not the token itself. If you lose it, use Rotate Token to get a new one.",
                      systemImage: "eye.slash").font(.system(size: 11.5)).foregroundStyle(Theme.secondaryInk).fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Save the token in my Keychain instead of putting it in the agent’s settings", isOn: $useKeychain)
                .onChange(of: useKeychain) { _, on in setKeychain(on) }
            Text(useKeychain
                 ? "The setup below now tells the helper to read the token from your Keychain. macOS will ask you to allow that the first time the agent connects."
                 : "The setup below contains the token. Treat any file you paste it into like a password.")
                .settingsCaption()
            if let keychainError { Label(keychainError, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.danger) }

            Text("Setup").sectionLabelStyle()
            Text("ShadowNotes does not change any other app’s settings. Copy what fits your agent and paste it yourself.").settingsCaption()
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
        .onAppear { rebuild() }
    }

    private func copyButton(_ id: String, _ text: String) -> some View {
        Button {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            copied = id
        } label: { Label(copied == id ? "Copied" : "Copy", systemImage: copied == id ? "checkmark" : "doc.on.doc") }
        .controlSize(.small)
    }

    private func setKeychain(_ on: Bool) {
        keychainError = nil
        let account = client.id.uuidString
        if on {
            do { try KeychainStore.save(token: token, account: account) } catch {
                keychainError = "The token couldn’t be saved in the Keychain. \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
                useKeychain = false
            }
        } else { _ = KeychainStore.delete(account: account) }
        rebuild()
    }

    private func rebuild() {
        let preset = client.preset, name = client.name, helper = services.helperPath
        let account = useKeychain ? client.id.uuidString : nil
        let defaultSocket = WorkspacePaths.default().agentSocket.path
        let socket = services.bridge.socketPath == defaultSocket ? nil : services.bridge.socketPath
        let token = token
        DispatchQueue.global(qos: .userInitiated).async {
            let built = AgentSetup.snippets(for: preset, token: token, helperPath: helper, clientName: name, keychainAccount: account, socketPath: socket)
            DispatchQueue.main.async { snippets = built }
        }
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
            Text("Whatever you choose, nothing an agent suggests is saved until you accept it, and no agent can delete notes.").settingsCaption()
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
                 ? "Most assistants process text on their maker’s servers. Anything this agent reads from the shared notebooks may leave this Mac. ShadowNotes cannot control what happens to it after that."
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

struct AgentDetailView: View {
    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss
    let clientID: UUID
    @State private var client: AgentClient?
    @State private var name = ""
    @State private var permission: AgentPermission = .readOnly
    @State private var allowsBinary = false
    @State private var includesInbox = false
    @State private var notebookIDs: Set<UUID> = []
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
                            SettingsGroup(title: "Permission") { PermissionPicker(permission: $permission, allowsBinary: $allowsBinary) }
                            SettingsGroup(title: "What it can read") { AgentScopeEditor(includesInbox: $includesInbox, notebookIDs: $notebookIDs) }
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
                footer(client)
            } else {
                EmptyStateView(symbol: "questionmark.circle", title: "This agent is gone", message: "It may have been deleted.")
                HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.defaultAction) }.padding(14)
            }
        }
        .frame(width: 580, height: 600)
        .background(Theme.paper)
        .onAppear { load(resetFields: true) }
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
            Button("Delete", role: .destructive) { services.store.deleteAgentClient(clientID); dismiss() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This removes the revoked connection from the list. Its past suggestions and activity log entries are kept.") }
    }

    private func header(_ client: AgentClient) -> some View {
        let state = AgentStatusStyle.state(client)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            if client.isRevoked {
                Text(client.name).font(.system(size: 18, weight: .semibold, design: .serif))
            } else {
                TextField("Name", text: $name).textFieldStyle(.plain).font(.system(size: 18, weight: .semibold, design: .serif))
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
            if activity.isEmpty { Text("No requests from this agent yet.").settingsCaption() }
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
                Button("Clear Activity for All Agents") { services.store.clearAgentActivity(); load(resetFields: false) }.controlSize(.small)
            }
        }
    }

    private func footer(_ client: AgentClient) -> some View {
        HStack {
            if client.isRevoked {
                Button("Delete…", role: .destructive) { confirmDelete = true }
            } else {
                Button(client.isPaused ? "Resume" : "Pause") { togglePause() }
                    .help(client.isPaused ? "Let this agent connect again" : "Temporarily refuse this agent without revoking its token")
                Button("Rotate Token…") { confirmRotate = true }
                Button("Revoke…", role: .destructive) { confirmRevoke = true }
            }
            Spacer()
            if !client.isRevoked, hasEdits(client) { Button("Save Changes") { save() } }
            Button("Done") {
                if let c = self.client, !c.isRevoked, hasEdits(c) {
                    guard save() else { return }
                }
                dismiss()
            }.keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 22).padding(.vertical, 14)
    }

    private func hasEdits(_ c: AgentClient) -> Bool {
        name.trimmingCharacters(in: .whitespaces) != c.name || permission != c.permission || allowsBinary != c.allowsBinary || includesInbox != c.includesInbox || notebookIDs != Set(c.notebookIDs)
    }

    private func load(resetFields: Bool) {
        client = services.store.agentClient(clientID)
        activity = services.store.agentActivity(clientID: clientID, limit: 60)
        if resetFields, let c = client {
            name = c.name; permission = c.permission; allowsBinary = c.allowsBinary; includesInbox = c.includesInbox; notebookIDs = Set(c.notebookIDs)
        }
    }

    @discardableResult
    private func save() -> Bool {
        guard var c = services.store.agentClient(clientID) else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { c.name = trimmed }
        c.permission = permission; c.allowsBinary = allowsBinary; c.includesInbox = includesInbox; c.notebookIDs = Array(notebookIDs)
        do { try services.store.updateAgentClient(c); error = nil; load(resetFields: true); return true }
        catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription; return false }
    }

    private func togglePause() {
        guard var c = services.store.agentClient(clientID) else { return }
        c.isPaused.toggle()
        do { try services.store.updateAgentClient(c); load(resetFields: false) }
        catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }

    private func rotate() {
        do {
            _ = KeychainStore.delete(account: clientID.uuidString)
            newToken = try services.store.rotateAgentToken(clientID)
            load(resetFields: false)
        } catch { self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
    }

    private func revoke() {
        services.store.revokeAgentClient(clientID)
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
