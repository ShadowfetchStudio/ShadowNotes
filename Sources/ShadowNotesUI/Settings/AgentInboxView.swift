import SwiftUI
import AppKit
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia

/// Agent Inbox: every suggestion from a connected agent waits here until the user decides.
public struct AgentInboxView: View {
    @EnvironmentObject private var services: AppServices
    @State private var notebooks: [Notebook] = []
    @State private var proposals: [Proposal] = []
    @State private var selection: UUID?
    @State private var visibleLimit = 100
    @State private var hasMore = false
    @State private var loaded = false

    public init() {}

    private var pending: [Proposal] { proposals.filter { $0.status == .pending || $0.status == .conflict } }
    private var history: [Proposal] { proposals.filter { $0.status != .pending && $0.status != .conflict } }

    public var body: some View {
        Group {
            if proposals.isEmpty {
                EmptyStateView(symbol: "tray", title: "No suggestions",
                               message: "Suggestions from connected agents appear here. Your notes and boards stay unchanged until you accept a suggestion.")
            } else {
                HSplitView {
                    list.frame(minWidth: 230, idealWidth: 260, maxWidth: 300)
                    Group {
                        if let p = proposals.first(where: { $0.id == selection }) {
                            ProposalDetailView(proposal: p, notebooks: notebooks).id("\(p.id)-\(p.status.rawValue)")
                        } else {
                            EmptyStateView(symbol: "sparkles", title: "Choose a suggestion", message: "Select one on the left to see exactly what would change.")
                        }
                    }
                    .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background(Theme.paper)
        .safeAreaInset(edge: .bottom, spacing: 0) { BannerView() }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: Store.didChangeNotification, object: services.store).receive(on: DispatchQueue.main)) { note in
            if let change = note.userInfo?["change"] as? StoreChange, !change.scopes.isDisjoint(with: [.proposals, .notebooks]) { reload() }
        }
    }

    private var list: some View {
        List(selection: $selection) {
            if !pending.isEmpty {
                Section {
                    ForEach(pending) { row($0).tag($0.id) }
                } header: {
                    Text("Waiting for you").foregroundStyle(Theme.secondaryInk)
                }
            }
            if !history.isEmpty {
                Section {
                    ForEach(history) { row($0).tag($0.id) }
                } header: {
                    Text("History").foregroundStyle(Theme.secondaryInk)
                }
            }
            if hasMore {
                Button("Show More Suggestions") {
                    visibleLimit += 100
                    reload()
                }
                .buttonStyle(.link)
            }
        }
        .listStyle(.inset)
        .accessibilityLabel("Agent suggestions")
        .scrollContentBackground(.hidden)
        .background(Theme.list)
    }

    private func row(_ p: Proposal) -> some View {
        let style = ProposalStyle.status(p.status)
        let target = ProposalStyle.target(p, store: services.store, notebooks: notebooks)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: ProposalStyle.symbol(p.kind)).accessibilityHidden(true)
                Text(p.kind.label).font(.callout.weight(.medium))
                Spacer(minLength: 0)
                Text(p.createdAt.formatted(.relative(presentation: .named))).font(.caption)
            }
            Text(target).lineLimit(2)
            HStack(spacing: 4) {
                Text("From \(p.clientName)").lineLimit(1)
                if p.status != .pending {
                    Spacer(minLength: 0)
                    Label(p.status.label, systemImage: style.symbol).fixedSize()
                }
            }
            .font(.caption)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(p.kind.label), \(target), from \(p.clientName), \(p.status.label)")
    }

    private func reload() {
        do {
            let rows = try services.store.proposalsForReview(limit: visibleLimit + 1)
            notebooks = services.store.notebooks()
            hasMore = rows.count > visibleLimit
            proposals = Array(rows.prefix(visibleLimit))
            // A second Return must never accept an unseen neighbour after
            // history removal, a new arrival or a change of status.
            if !loaded { selection = proposals.first?.id }
            else if !proposals.contains(where: { $0.id == selection }) { selection = nil }
            loaded = true
        } catch {
            services.report(error)
        }
    }
}

/// Small toolbar control showing how many suggestions are waiting.
public struct AgentInboxButton: View {
    @EnvironmentObject private var services: AppServices
    private let action: () -> Void
    public init(action: @escaping () -> Void) { self.action = action }
    public var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: services.pendingProposals > 0 ? "tray.full" : "tray")
                if services.pendingProposals > 0 { Text("\(services.pendingProposals)").font(.system(size: 11, weight: .semibold).monospacedDigit()) }
            }
        }
        .help(services.pendingProposals == 0 ? "Agent Suggestions (⇧⌘A)" : "Agent Suggestions: \(services.pendingProposals) waiting for review (⇧⌘A)")
        .accessibilityLabel(services.pendingProposals == 0 ? "Agent Suggestions, nothing waiting" : "Agent Suggestions, \(services.pendingProposals) waiting")
    }
}

enum ProposalStyle {
    static func availableEdges(_ edges: [BoardEdge], existing: Set<UUID>, selected: Set<UUID>) -> Set<UUID> {
        let cards = existing.union(selected)
        return Set(edges.lazy.filter { $0.from != $0.to && cards.contains($0.from) && cards.contains($0.to) }.map(\.id))
    }

    static func symbol(_ kind: ProposalKind) -> String {
        switch kind {
        case .newNote: return "doc.badge.plus"
        case .editNote: return "pencil.line"
        case .boardChanges: return "rectangle.connected.to.line.below"
        case .attachment: return "paperclip"
        }
    }

    static func status(_ status: ProposalStatus) -> (symbol: String, tint: Color) {
        switch status {
        case .pending: return ("clock", Theme.accent)
        case .accepted: return ("checkmark.circle", Theme.success)
        case .partiallyAccepted: return ("checkmark.circle.badge.questionmark", Theme.success)
        case .rejected: return ("xmark.circle", Theme.secondaryInk)
        case .conflict: return ("exclamationmark.triangle", Theme.danger)
        case .undone: return ("arrow.uturn.backward.circle", Theme.secondaryInk)
        }
    }

    static func destination(_ p: Proposal, store: Store, notebooks: [Notebook]? = nil) -> String {
        guard let id = p.targetNotebookID else { return "Inbox" }
        return Notebook.displayPath(id, in: notebooks ?? store.notebooks())
    }

    static func target(_ p: Proposal, store: Store, notebooks: [Notebook]? = nil) -> String {
        if p.kind == .newNote || (p.kind == .attachment && p.targetItemID == nil) {
            return "\(p.summaryLine) → \(destination(p, store: store, notebooks: notebooks))"
        }
        let title = p.targetItemID.flatMap { store.item($0)?.displayTitle }
        return "\(p.summaryLine) for \(title.map { "“\($0)”" } ?? "an item that no longer exists")"
    }
}

// MARK: - Detail

private struct ProposalDetailView: View {
    @EnvironmentObject private var services: AppServices
    let proposal: Proposal
    let notebooks: [Notebook]

    @State private var patchSelection: Set<Int> = []
    @State private var nodeSelection: Set<UUID> = []
    @State private var edgeSelection: Set<UUID> = []
    @State private var currentBlocks: [ContentBlock] = []
    @State private var boardNodeTitles: [UUID: String] = [:]
    @State private var editing = false
    @State private var editTitle = ""
    @State private var editText = ""
    @State private var error: String?
    @State private var confirmReject = false

    private var isPending: Bool { proposal.status == .pending }
    private var ops: [NotePatchOp] { proposal.payload.patch ?? [] }
    private var nodes: [BoardNode] { proposal.payload.nodes ?? [] }
    private var edges: [BoardEdge] { proposal.payload.edges ?? [] }

    private var totalParts: Int {
        switch proposal.kind {
        case .editNote: return ops.count
        case .boardChanges: return nodes.count + edges.count
        default: return 1
        }
    }
    private var availableEdgeIDs: Set<UUID> {
        ProposalStyle.availableEdges(edges, existing: Set(boardNodeTitles.keys), selected: nodeSelection)
    }

    private var selectedParts: Int {
        switch proposal.kind {
        case .editNote: return patchSelection.count
        case .boardChanges: return nodeSelection.count + edgeSelection.intersection(availableEdgeIDs).count
        default: return 1
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(Theme.separator)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let detail = statusMessage {
                        Label(detail, systemImage: ProposalStyle.status(proposal.status).symbol)
                            .font(.system(size: 12.5)).foregroundStyle(proposal.status == .conflict ? Theme.danger : Theme.secondaryInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let why = proposal.payload.rationale, !why.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("The agent’s note").sectionLabelStyle()
                            Text(why).font(.system(size: 12.5)).foregroundStyle(Theme.secondaryInk).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            Divider().overlay(Theme.separator)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20).padding(.top, 10)
            }
            actions
        }
        .onAppear { prepare() }
        .alert("Reject this suggestion?", isPresented: $confirmReject) {
            Button("Reject", role: .destructive) { reject() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Nothing will be added. The suggestion stays in History.") }
    }

    private var header: some View {
        let style = ProposalStyle.status(proposal.status)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(proposal.kind.label).font(.system(size: 18, weight: .semibold, design: .serif)).foregroundStyle(Theme.ink)
                Spacer()
                StatusPill(symbol: style.symbol, text: proposal.status.label, tint: style.tint)
            }
            Text("From \(proposal.clientName) · \(proposal.createdAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.system(size: 12)).foregroundStyle(Theme.secondaryInk)
            if proposal.kind == .newNote || (proposal.kind == .attachment && proposal.targetItemID == nil) {
                Label(ProposalStyle.destination(proposal, store: services.store, notebooks: notebooks), systemImage: "folder")
                    .font(.callout).foregroundStyle(Theme.secondaryInk)
            } else {
                Text(ProposalStyle.target(proposal, store: services.store)).font(.callout).foregroundStyle(Theme.secondaryInk)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    private var statusMessage: String? {
        switch proposal.status {
        case .conflict:
            let detail = proposal.statusDetail ?? "This suggestion couldn’t be applied."
            if canSaveAsNew {
                return detail + " Saving a copy includes all suggested changes, even those you unchecked. The original stays unchanged."
            }
            return detail
        case .pending: return nil
        default: return proposal.statusDetail
        }
    }

    private var canSaveAsNew: Bool {
        proposal.kind == .editNote && proposal.targetItemID.flatMap { services.store.item($0) } != nil
    }

    // MARK: Content per kind

    @ViewBuilder private var content: some View {
        switch proposal.kind {
        case .newNote: newNoteContent
        case .editNote: editContent
        case .boardChanges: boardContent
        case .attachment: attachmentContent
        }
    }

    @ViewBuilder private var newNoteContent: some View {
        if editing {
            Text("Edit before accepting").sectionLabelStyle()
            TextField("Title", text: $editTitle).textFieldStyle(.roundedBorder).accessibilityLabel("Note title")
            TextEditor(text: $editText)
                .font(.system(size: 12.5, design: .monospaced))
                .frame(minHeight: 260)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.codeBackground))
                .accessibilityLabel("Note text in Markdown")
            Text("Markdown: # headings, - lists, - [ ] tasks, > quotes.").font(.system(size: 11)).foregroundStyle(Theme.tertiaryInk)
        } else {
            Text("Preview").sectionLabelStyle()
            VStack(alignment: .leading, spacing: 6) {
                Text(proposal.payload.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled")
                    .font(.system(size: 20, weight: .semibold, design: .serif)).foregroundStyle(Theme.ink)
                ForEach(proposal.payload.blocks ?? []) { BlockPreview(block: $0) }
                if let tags = proposal.payload.tags, !tags.isEmpty {
                    Text(tags.map { "#\($0)" }.joined(separator: "  ")).font(.system(size: 11.5)).foregroundStyle(Theme.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius).stroke(Theme.separator))
            .textSelection(.enabled)
        }
    }

    @ViewBuilder private var editContent: some View {
        Text(isPending ? "Choose the changes to apply" : "Changes").sectionLabelStyle()
        ForEach(Array(ops.enumerated()), id: \.offset) { index, op in
            let d = NotePatch.describe(op, in: currentBlocks)
            HStack(alignment: .top, spacing: 8) {
                if isPending {
                    Toggle("", isOn: Binding(get: { patchSelection.contains(index) },
                                             set: { on in if on { patchSelection.insert(index) } else { patchSelection.remove(index) } }))
                        .labelsHidden().accessibilityLabel("Apply change \(index + 1): \(d.label)")
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(d.label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.ink)
                    if !d.before.isEmpty { DiffText(prefix: "−", label: "Removed", text: d.before, tint: Theme.danger, struck: true) }
                    if !d.after.isEmpty { DiffText(prefix: "+", label: "Added", text: d.after, tint: Theme.success, struck: false) }
                    if op.blockID != nil, d.before.isEmpty, op.op == .replace || op.op == .delete {
                        Text("The text this change refers to is no longer in the note.").font(.system(size: 11.5)).foregroundStyle(Theme.danger)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.separator))
        }
        if ops.isEmpty { Text("This suggestion contains no changes.").font(.system(size: 12)).foregroundStyle(Theme.tertiaryInk) }
    }

    @ViewBuilder private var boardContent: some View {
        if !nodes.isEmpty {
            Text("Cards").sectionLabelStyle()
            ForEach(nodes) { node in
                checkRow(isOn: Binding(get: { nodeSelection.contains(node.id) },
                                       set: { on in if on { nodeSelection.insert(node.id) } else { nodeSelection.remove(node.id) } }),
                         symbol: node.kind == .checklist ? "checklist" : (node.kind == .frame ? "rectangle.dashed" : "note.text"),
                         text: nodeText(node))
            }
        }
        if !edges.isEmpty {
            Text("Connections").sectionLabelStyle()
            let available = availableEdgeIDs
            ForEach(edges) { edge in
                checkRow(isOn: Binding(get: { available.contains(edge.id) && edgeSelection.contains(edge.id) },
                                       set: { on in if on { edgeSelection.insert(edge.id) } else { edgeSelection.remove(edge.id) } }),
                         symbol: edge.directed ? "arrow.right" : "line.diagonal",
                         text: "\(nodeName(edge.from)) \(edge.directed ? "→" : "—") \(nodeName(edge.to))\(edge.label.isEmpty ? "" : "  (\(edge.label))")")
                .disabled(isPending && !available.contains(edge.id))
            }
            if isPending { Text("A connection is added only if both of its cards exist.").font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryInk) }
        }
        if nodes.isEmpty && edges.isEmpty { Text("This suggestion contains no ideas.").font(.system(size: 12)).foregroundStyle(Theme.tertiaryInk) }
    }

    private func checkRow(isOn: Binding<Bool>, symbol: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if isPending { Toggle("", isOn: isOn).labelsHidden().accessibilityLabel("Include: \(text)") }
            Image(systemName: symbol).foregroundStyle(Theme.accent).frame(width: 18).accessibilityHidden(true)
            Text(text).font(.system(size: 12.5)).foregroundStyle(Theme.ink).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.separator))
    }

    private func nodeText(_ node: BoardNode) -> String {
        var text = node.text.isEmpty ? (node.url.isEmpty ? "(empty card)" : node.url) : node.text
        if !node.checklist.isEmpty { text += "\n" + node.checklist.map { "\($0.done ? "☑" : "☐") \($0.text)" }.joined(separator: "\n") }
        return text
    }

    private func nodeName(_ id: UUID) -> String {
        if let n = nodes.first(where: { $0.id == id }) { return "“\(String(n.text.prefix(30)))”" }
        if let title = boardNodeTitles[id] { return "“\(title)”" }
        return "a card that no longer exists"
    }

    @ViewBuilder private var attachmentContent: some View {
        let attachment = proposal.payload.attachmentID.flatMap { services.store.attachment($0) }
        HStack(spacing: 10) {
            Image(systemName: "doc").font(.system(size: 22)).foregroundStyle(Theme.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(proposal.payload.filename ?? attachment?.filename ?? "File").font(.system(size: 13, weight: .medium)).textSelection(.enabled)
                if let attachment {
                    Text("\(ByteFormat.string(attachment.byteSize)) · \(attachment.contentType)").font(.system(size: 11.5)).foregroundStyle(Theme.secondaryInk)
                } else {
                    Text("The file is no longer available.").font(.system(size: 11.5)).foregroundStyle(Theme.danger)
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.cornerRadius).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius).stroke(Theme.separator))
        if isPending {
            Text(proposal.targetItemID == nil
                 ? "Accepting creates a new note containing this file. ShadowNotes won’t open or run the file."
                 : "Accepting adds this file to the end of the note. ShadowNotes won’t open or run the file.")
                .font(.callout).foregroundStyle(Theme.secondaryInk).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Actions

    private var actions: some View {
        HStack {
            switch proposal.status {
            case .pending:
                Button("Reject…", role: .destructive) { confirmReject = true }
                Spacer()
                if proposal.kind == .newNote {
                    if editing {
                        Button("Cancel Editing") { editing = false }
                        Button("Accept Edited") { acceptEdited() }.keyboardShortcut(.defaultAction)
                    } else {
                        Button("Edit Before Accepting") { beginEditing() }
                        Button("Accept") { accept(all: true) }.keyboardShortcut(.defaultAction)
                    }
                } else {
                    ProposalApprovalButtons(selected: selectedParts, total: totalParts, accept: accept)
                }
            case .conflict:
                Button("Reject…", role: .destructive) { confirmReject = true }
                Spacer()
                // A repeated Return after a partial approval must not create a full copy.
                if canSaveAsNew { Button("Save All as New Note") { saveAsNew() } }
            case .accepted, .partiallyAccepted:
                Button("Undo") { undo() }.help("Take back what accepting this suggestion added or changed")
                Spacer()
                if let id = openTarget { Button("Open") { services.openItem(id) }.keyboardShortcut(.defaultAction) }
            case .rejected, .undone:
                Button("Remove from History") {
                    if !services.store.deleteProposal(proposal.id) { error = "Couldn’t remove this suggestion. Check its status and try again." }
                }
                Spacer()
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private var openTarget: UUID? {
        let id = proposal.result?.createdItemID ?? proposal.targetItemID
        guard let id, let item = services.store.item(id), item.trashedAt == nil else { return nil }
        return id
    }

    private func prepare() {
        patchSelection = Set(ops.indices)
        nodeSelection = Set(nodes.map(\.id))
        edgeSelection = Set(edges.map(\.id))
        if proposal.kind == .editNote, let target = proposal.targetItemID {
            guard services.flushForTransition() else { return }
            currentBlocks = (try? services.store.note(target).blocks) ?? []
        } else if proposal.kind == .boardChanges, let target = proposal.targetItemID {
            let doc = (try? services.store.board(target).document) ?? BoardDocument()
            boardNodeTitles = Dictionary(doc.nodes.map { ($0.id, String($0.text.prefix(30))) }, uniquingKeysWith: { a, _ in a })
        }
    }

    private func beginEditing() {
        editTitle = proposal.payload.title ?? ""
        editText = Markdown.export(title: "", blocks: proposal.payload.blocks ?? [])
        editing = true
    }

    private func describe(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }

    private func finish(_ result: Proposal) {
        error = nil
        switch result.status {
        case .accepted, .partiallyAccepted:
            let target = result.result?.createdItemID ?? result.targetItemID
            if let target, services.store.item(target) != nil {
                services.notice(result.status == .accepted ? "Suggestion accepted." : "Selected parts accepted.", actionTitle: "Open") { services.openItem(target) }
            } else { services.notice("Suggestion accepted.") }
        case .conflict:
            services.notice("Nothing was changed: the note was edited after the agent read it.")
        default: break
        }
    }

    private func accept(all: Bool) {
        guard services.flushForTransition() else { return }
        var selection = ProposalSelection()
        if !all {
            switch proposal.kind {
            case .editNote: selection.patchIndices = patchSelection
            case .boardChanges: selection.nodeIDs = nodeSelection; selection.edgeIDs = edgeSelection.intersection(availableEdgeIDs)
            default: break
            }
        }
        do { finish(try services.store.acceptProposal(proposal.id, selection: selection)) } catch { self.error = describe(error) }
    }

    private func acceptEdited() {
        var payload = proposal.payload
        payload.title = editTitle
        payload.blocks = Markdown.parse(editText, extractTitle: false).blocks
        do { finish(try services.store.acceptProposal(proposal.id, edited: payload)); editing = false } catch { self.error = describe(error) }
    }

    private func reject() {
        do { try services.store.rejectProposal(proposal.id); error = nil } catch { self.error = describe(error) }
    }

    private func saveAsNew() {
        guard services.flushForTransition() else { return }
        do { finish(try services.store.acceptConflictAsNewNote(proposal.id)) } catch { self.error = describe(error) }
    }

    private func undo() {
        guard services.flushForTransition() else { return }
        do { try services.store.undoProposal(proposal.id); error = nil; services.notice("Undone.") } catch { self.error = describe(error) }
    }
}

/// Return must never approve a change the writer unchecked.
struct ProposalApprovalButtons: View {
    let selected: Int
    let total: Int
    let accept: (Bool) -> Void

    var body: some View {
        if total <= 1 {
            Button("Accept") { accept(true) }
                .keyboardShortcut(.defaultAction)
                .disabled(selected == 0)
        } else if selected == total {
            Button("Accept All") { accept(true) }.keyboardShortcut(.defaultAction)
        } else {
            if selected > 0 {
                Button("Accept All") { accept(true) }
            }
            Button("Accept Selected (\(selected))") { accept(false) }
                .keyboardShortcut(.defaultAction)
                .disabled(selected == 0)
        }
    }
}

private struct DiffText: View {
    let prefix: String, label: String, text: String
    let tint: Color
    let struck: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(prefix).font(.system(size: 12.5, weight: .bold, design: .monospaced)).foregroundStyle(tint).accessibilityHidden(true)
            Text(text).font(.system(size: 12.5)).strikethrough(struck, color: tint).foregroundStyle(Theme.ink)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(tint.opacity(0.10)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label): \(text)")
    }
}

/// Read-only rendering of one proposed block.
private struct BlockPreview: View {
    let block: ContentBlock
    var body: some View {
        let text = block.plainText
        switch block.kind {
        case .heading1: Text(text).font(.system(size: 17, weight: .semibold, design: .serif)).padding(.top, 4)
        case .heading2: Text(text).font(.system(size: 15, weight: .semibold, design: .serif)).padding(.top, 2)
        case .heading3: Text(text).font(.system(size: 13.5, weight: .semibold))
        case .bullet: line("•", text)
        case .numbered: line("–", text)
        case .task: line(block.checked ? "☑" : "☐", text)
        case .quote:
            Text(text).font(.system(size: 13)).foregroundStyle(Theme.secondaryInk).padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(Theme.separator).frame(width: 3) }
        case .divider: Divider()
        case .code:
            Text(block.code).font(.system(size: 11.5, design: .monospaced)).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.codeBackground))
        case .table:
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(block.table.enumerated()), id: \.offset) { i, row in
                    Text(row.joined(separator: "  |  ")).font(.system(size: 12, weight: i == 0 ? .semibold : .regular))
                }
            }
        case .link:
            Label(block.linkTitle.isEmpty ? block.url : "\(block.linkTitle) — \(block.url)", systemImage: "link").font(.system(size: 12.5))
        case .image, .video, .audio, .pdf, .file:
            Label(block.caption.isEmpty ? "Attached \(block.kind.rawValue)" : block.caption, systemImage: "paperclip").font(.system(size: 12.5))
                .foregroundStyle(Theme.secondaryInk)
        case .paragraph:
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func line(_ marker: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(marker).foregroundStyle(Theme.secondaryInk)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 13)).padding(.leading, CGFloat(block.indent) * 14)
    }
}
