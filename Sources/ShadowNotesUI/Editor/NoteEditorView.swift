import SwiftUI
import AppKit
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia
import ShadowNotesAgentService

/// The note workspace: a formatting bar above a single scrolling page of title, details and body.
public struct NoteEditorView: View {
    @EnvironmentObject private var services: AppServices
    private let noteID: UUID
    @Binding private var writingRequest: UUID?
    public init(noteID: UUID, writingRequest: Binding<UUID?> = .constant(nil)) {
        self.noteID = noteID
        _writingRequest = writingRequest
    }
    public var body: some View {
        NoteEditorContent(model: services.editor(for: noteID), writingRequest: $writingRequest).id(noteID)
    }
}

private struct NoteEditorContent: View {
    @StateObject private var model: NoteEditorModel
    @EnvironmentObject private var services: AppServices
    @Binding private var writingRequest: UUID?
    init(model: @autoclosure @escaping () -> NoteEditorModel, writingRequest: Binding<UUID?>) {
        _model = StateObject(wrappedValue: model())
        _writingRequest = writingRequest
    }

    var body: some View {
        Group {
            if model.missing {
                EmptyStateView(symbol: "doc.questionmark", title: "This note is no longer here", message: "It may have been deleted permanently.")
            } else {
                VStack(spacing: 0) {
                    if model.item?.trashedAt != nil {
                        TrashRestoreBar { services.changeItems([model.noteID], .restore) }
                    } else {
                        FormatBar(model: model)
                    }
                    Divider().overlay(Theme.separator)
                    if case .failed(let message) = model.saveState {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
                            Text("Your latest changes aren’t saved yet: \(message)").lineLimit(2)
                            Spacer()
                            Button("Try Again") { model.flush() }
                        }
                        .font(.system(size: 12.5)).padding(.horizontal, 16).padding(.vertical, 7).background(Theme.list)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Save error")
                    }
                    EditorScrollView(model: model)
                }
            }
        }
        .background(Theme.paper)
        .focusedSceneValue(\.writingView, model.textView)
        .focusedSceneValue(\.attachmentMenu, model.textView.attachmentMenuState)
        .onDisappear { model.flush(); model.isUnmounted = true }
        .onChange(of: model.item?.trashedAt) { _, trashed in model.textView.isEditable = trashed == nil }
        .onAppear { model.isUnmounted = false; model.textView.isEditable = model.item?.trashedAt == nil }
        .onChange(of: writingRequest, initial: true) { _, target in
            guard target == model.noteID else { return }
            writingRequest = nil
            model.textView.requestWritingFocus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .editorCommand)) { note in
            guard model.textView.window?.isKeyWindow == true else { return }
            guard let command = note.userInfo?["command"] as? String else { return }
            model.run(command)
        }
    }
}

/// A read-only page needs a way back to editing in the same space as the tools.
struct TrashRestoreBar: View {
    let restore: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Label("In Trash", systemImage: "trash").fontWeight(.medium)
            Text("Restore to edit.").foregroundStyle(Theme.secondaryInk)
            Spacer()
            Button("Restore", action: restore).help("Restore from Trash")
        }
        .font(.callout).padding(.horizontal, 16).frame(minHeight: 40).background(Theme.list)
    }
}

public extension Notification.Name {
    /// userInfo["command"]: an `EditorCommand` raw value, handled by the editor in the key window.
    static let editorCommand = Notification.Name("ShadowNotesEditorCommand")
}

public enum EditorCommand: String {
    case attach, media, table, code, divider, exportPDF, exportMarkdown, exportText, print
    case find, replace, findNext, findPrevious, focusTitle, link, record, send, pageWidth, addTag
    public static func post(raw: String) { NotificationCenter.default.post(name: .editorCommand, object: nil, userInfo: ["command": raw]) }
    public static func setKind(_ kind: BlockKind) { post(raw: "kind:" + kind.rawValue) }
    public func post() { NotificationCenter.default.post(name: .editorCommand, object: nil, userInfo: ["command": rawValue]) }
}

extension NoteEditorModel {
    func run(_ raw: String) {
        let canEdit = item?.trashedAt == nil
        if raw.hasPrefix("kind:"), let kind = BlockKind(rawValue: String(raw.dropFirst(5))) {
            guard canEdit else { return }
            textView.setKind(kind); focusBody(); return
        }
        if raw == "indent" { guard canEdit else { return }; textView.changeIndent(by: 1); return }
        if raw == "outdent" { guard canEdit else { return }; textView.changeIndent(by: -1); return }
        guard let command = EditorCommand(rawValue: raw) else { return }
        switch command {
        case .attach: guard canEdit else { return }; attachFiles()
        case .media: guard canEdit else { return }; attachMedia()
        case .table: guard canEdit else { return }; insertTable()
        case .code: guard canEdit else { return }; insertCode()
        case .divider: guard canEdit else { return }; insertDivider()
        case .exportPDF: NoteExporter.exportPDF(self)
        case .exportMarkdown: NoteExporter.exportText(self, format: .markdown)
        case .exportText: NoteExporter.exportText(self, format: .plainText)
        case .print: NoteExporter.print(self)
        case .find, .replace, .findNext, .findPrevious:
            guard canEdit || command != .replace else { return }
            let action: NSTextFinder.Action
            switch command {
            case .replace: action = .showReplaceInterface
            case .findNext: action = .nextMatch
            case .findPrevious: action = .previousMatch
            default: action = .showFindInterface
            }
            focusBody()
            let item = NSMenuItem()
            item.tag = Int(action.rawValue)
            textView.performFindPanelAction(item)
        case .focusTitle: guard canEdit else { return }; focusTitle()
        case .link, .record, .send, .pageWidth, .addTag: break
        }
    }
}

// MARK: - Scroll view

private struct EditorScrollView: NSViewRepresentable {
    @ObservedObject var model: NoteEditorModel

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = EditorNSScrollView()
        // The split view already reserves room for the window toolbar.
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        scroll.isFindBarVisible = false
        let textView = model.textView
        textView.frame = NSRect(origin: .zero, size: scroll.contentSize)
        scroll.documentView = textView
        let header = NSHostingView(rootView: NoteHeaderView(model: model))
        header.sizingOptions = []
        textView.headerView = header
        textView.headerHeight = 114 // Estimate until SwiftUI measures the header.
        // The header scrolls with the text, so it lives inside the text view; to assistive technology it is presented as
        // what it is to a reader: the title, details and tags that come before the note's text.
        header.setAccessibilityParent(scroll)
        header.setAccessibilityLabel("Note details")
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: ()) {
        guard let text = nsView.documentView as? NoteTextView else { return }
        // Break the ownership chain from the model through its text view and hosted header.
        text.headerView = nil
        nsView.documentView = nil
    }
}

/// Lists the note header ahead of the text area, so VoiceOver reads title, details, tags and then the body.
private final class EditorNSScrollView: NSScrollView {
    override func accessibilityChildren() -> [Any]? {
        var children = super.accessibilityChildren() ?? []
        if let header = (documentView as? NoteTextView)?.headerView {
            children.insert(contentsOf: NSAccessibility.unignoredChildren(from: [header]), at: 0)
        }
        return children
    }
}

// MARK: - Header (title, details, tags)

private struct HeaderHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct NoteTagDraft {
    var isPresented = false
    var text = ""
    private var rejectedText: String?

    // Submitting a TextField can also cause focus loss. Retry a failed
    // submission only after a correction or another explicit submission.
    @discardableResult
    mutating func commit(onBlur: Bool, save: (inout String) -> Bool) -> Bool {
        guard isPresented, !onBlur || text != rejectedText else { return false }
        guard save(&text) else {
            rejectedText = text
            return false
        }
        self = NoteTagDraft()
        return true
    }
}

struct NoteHeaderView: View {
    @ObservedObject var model: NoteEditorModel
    @State private var tagDraft = NoteTagDraft()
    @State private var titleHover = false
    @FocusState private var tagFocused: Bool
    @FocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Title", text: $model.title, axis: .vertical)
                .textFieldStyle(.plain)
                .font(Theme.titleFont)
                .foregroundStyle(Theme.ink)
                .lineLimit(1...4)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .padding(.horizontal, -6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(titleFocused ? Theme.selection.opacity(0.35) : (titleHover ? Theme.separator.opacity(0.28) : .clear))
                )
                .onHover { titleHover = $0 }
                .focused($titleFocused)
                .onSubmit { model.focusBody() }
                .onKeyPress(.tab) { model.focusBody(); return .handled }
                .onChange(of: model.titleFocusRequest) { _, _ in titleFocused = true }
                .disabled(model.item?.trashedAt != nil)
                .accessibilityLabel("Note title")
            HStack(spacing: 8) {
                if let item = model.item {
                    let timestamp = item.modifiedAt.formatted(date: .abbreviated, time: .shortened)
                    let name = notebookName(item)
                    ViewThatFits(in: .horizontal) {
                        location(timestamp, notebook: name)
                        location(ItemRow.dateText(item.modifiedAt), notebook: name)
                    }
                    .help(name.map { "\(timestamp) · \($0)" } ?? timestamp)
                    .accessibilityLabel(name.map { "\(timestamp), \($0)" } ?? timestamp)
                    if item.provenance == .agent {
                        Label(item.sourceName.map { "From \($0)" } ?? "From an agent", systemImage: "sparkles")
                            .help("This note was created from an agent suggestion you accepted.")
                    } else if item.provenance == .imported {
                        Label("Imported", systemImage: "square.and.arrow.down")
                    }
                    if item.trashedAt == nil {
                        Button { beginTag() } label: { Label("Add tag", systemImage: "tag") }
                            .buttonStyle(.borderless).fixedSize()
                            .help("Add a tag")
                    }
                }
            }
            .font(.callout).foregroundStyle(Theme.tertiaryInk).lineLimit(1)
            if let item = model.item {
                if item.trashedAt == nil, tagDraft.isPresented {
                    TextField("Tag name", text: $tagDraft.text)
                        .textFieldStyle(.roundedBorder).controlSize(.small).frame(maxWidth: 200)
                        .focused($tagFocused)
                        .onAppear { tagFocused = true }
                        .onSubmit {
                            if tagDraft.commit(onBlur: false, save: model.commitTagEntry) { model.focusBody() }
                            else { tagFocused = true }
                        }
                        .onExitCommand { tagDraft = NoteTagDraft(); model.focusBody() }
                        .onChange(of: tagFocused) { _, focused in
                            if !focused { tagDraft.commit(onBlur: true, save: model.commitTagEntry) }
                        }
                }
                if !item.tags.isEmpty {
                    NoteTags(tags: item.tags, canEdit: item.trashedAt == nil, remove: model.removeTag)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { Color.clear.preference(key: HeaderHeightKey.self, value: $0.size.height) })
        .onPreferenceChange(HeaderHeightKey.self) { height in model.textView.setHeaderContentHeight(height) }
        .onReceive(NotificationCenter.default.publisher(for: .editorCommand)) { note in
            if model.item?.trashedAt == nil, model.textView.window?.isKeyWindow == true,
               note.userInfo?["command"] as? String == EditorCommand.addTag.rawValue { beginTag() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func location(_ date: String, notebook: String?) -> some View {
        HStack(spacing: 10) {
            Text(date).fixedSize()
            if let notebook {
                HStack(spacing: 4) {
                    Image(systemName: "book.closed")
                    Text(notebook).lineLimit(1).truncationMode(.tail)
                }
                .help(notebook)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func notebookName(_ item: ItemSummary) -> String? {
        guard let id = item.notebookID else { return "Inbox" }
        return model.services.store.notebook(id)?.name
    }

    private func beginTag() {
        if tagDraft.isPresented { tagFocused = true }
        else { tagDraft.isPresented = true }
    }
}

/// Leave room for writing even when a research note has dozens of tags.
private struct NoteTags: View {
    let tags: [String]
    let canEdit: Bool
    let remove: (String) -> Void
    @State private var expanded = false

    var body: some View {
        if expanded || tags.count <= 3 {
            FlowRow {
                if tags.count > 3 {
                    disclosure(remaining: 0)
                }
                ForEach(tags, id: \.self) { tag in chip(tag) }
            }
        } else {
            ViewThatFits(in: .horizontal) {
                preview(showing: 3)
                preview(showing: 2)
                preview(showing: 1)
            }
        }
    }

    private func preview(showing count: Int) -> some View {
        let remaining = tags.count - count
        return HStack(spacing: 6) {
            ForEach(tags.prefix(count), id: \.self) { tag in chip(tag) }
            disclosure(remaining: remaining)
        }
    }

    private func disclosure(remaining: Int) -> some View {
        let open = remaining == 0
        return Button { expanded.toggle() } label: {
            HStack(spacing: 3) {
                if open { Text("Show fewer tags") } else { Text("+\(remaining)") }
                Image(systemName: open ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .font(.callout).foregroundStyle(Theme.accent)
            .frame(minHeight: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).fixedSize()
        .accessibilityLabel(open ? Text("Show fewer tags") : Text("Show \(remaining) more tags"))
        .help(open ? Text("Show fewer tags") : Text("Show all \(tags.count) tags"))
    }

    private func chip(_ tag: String) -> some View {
        HStack(spacing: 1) {
            Text("#\(tag)").lineLimit(1).truncationMode(.middle).help("#\(tag)")
            if canEdit {
                Button { remove(tag) } label: {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain).fixedSize()
                .accessibilityLabel("Remove tag \(tag)")
                .help("Remove tag \(tag)")
            }
        }
        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Theme.accent)
        .padding(.leading, 8).padding(.trailing, canEdit ? 3 : 8)
        .frame(minHeight: 20)
        .background(Capsule().fill(Theme.selection))
    }
}

/// A simple wrapping row for chips.
struct FlowRow: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? 600, subviews: subviews)
        return CGSize(width: proposal.width ?? rows.width, height: rows.height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (i, point) in result.points.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                              proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }
    private func arrange(width: CGFloat, subviews: Subviews) -> (points: [CGPoint], width: CGFloat, height: CGFloat) {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        var points: [CGPoint] = []
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (points, maxX, y + rowHeight)
    }
}

// MARK: - Format bar

private struct FormatBar: View {
    @ObservedObject var model: NoteEditorModel
    @EnvironmentObject private var services: AppServices
    @ObservedObject private var recorder: VoiceRecorder

    init(model: NoteEditorModel) {
        self.model = model
        recorder = model.voiceRecorder
    }
    @State private var showLink = false
    @State private var linkText = ""
    @State private var showInfo = false
    @State private var showChecklist = false
    @State private var showSend = false
    @State private var showRecorder = false
    @State private var expandedWidth = Preferences.expandedNoteWidth

    private var tv: NoteTextView { model.textView }
    private var currentKind: BlockKind { _ = model.selectionTick; return tv.paragraphInfo(at: tv.selectedRange().location).kind }

    private static let styles: [(BlockKind, String, String)] = [
        (.paragraph, "Text", "text.alignleft"), (.heading1, "Heading 1", "textformat.size.larger"), (.heading2, "Heading 2", "textformat.size"),
        (.heading3, "Heading 3", "textformat.size.smaller"), (.bullet, "Bulleted List", "list.bullet"), (.numbered, "Numbered List", "list.number"),
        (.task, "Checklist", "checklist"), (.quote, "Quote", "text.quote"),
    ]

    var body: some View {
        HStack(spacing: 4) {
            styleMenu
            BarButton(symbol: "checklist", help: "Checklist (⇧⌘L)", active: currentKind == .task) {
                tv.setKind(currentKind == .task ? .paragraph : .task)
                model.focusBody()
            }
            BarButton(symbol: "link", help: "Add or edit link (⌘K)", active: linkActive, action: beginLink)
                .popover(isPresented: $showLink, arrowEdge: .bottom) { linkPopover }
            insertMenu
            if recorder.isRecording {
                BarButton(symbol: "record.circle.fill", help: "Voice memo recording", tint: Theme.danger) { showRecorder = true }
            }
            Spacer(minLength: 4)
            SaveStatusView(state: model.saveState).lineLimit(1).frame(minWidth: 80, alignment: .trailing)
            BarButton(symbol: "info.circle", help: "Details, backlinks and history") { showInfo = true }
                .popover(isPresented: $showInfo, arrowEdge: .bottom) { NoteInfoView(model: model) }
            moreMenu
        }
        .padding(.horizontal, 14).frame(height: 40)
        .background(Theme.paper)
        .disabled(model.item?.trashedAt != nil)
        .sheet(isPresented: $showSend) {
            SendToAgentSheet(title: model.title, itemID: model.noteID, kind: .note, content: { model.selectedPlainText() })
        }
        .sheet(isPresented: $showChecklist) { NoteChecklist(model: model) }
        .onReceive(NotificationCenter.default.publisher(for: .editorCommand)) { note in
            guard model.item?.trashedAt == nil, tv.window?.isKeyWindow == true,
                  let raw = note.userInfo?["command"] as? String, let command = EditorCommand(rawValue: raw) else { return }
            switch command {
            case .link: beginLink()
            case .record: beginRecording()
            case .send: beginSend()
            case .pageWidth: toggleWidth()
            default: break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .noteWidthDidChange)) { _ in
            expandedWidth = Preferences.expandedNoteWidth
        }
    }

    private var linkActive: Bool { _ = model.selectionTick; return tv.currentLink() != nil }
    private func beginLink() { linkText = tv.currentLink() ?? ""; showLink = true }
    private func beginRecording() { recorder.refreshPermission(); showRecorder = true }
    private func beginSend() { if services.flushForTransition() { showSend = true } }
    private func toggleWidth() {
        expandedWidth.toggle()
        Preferences.expandedNoteWidth = expandedWidth
        NotificationCenter.default.post(name: .noteWidthDidChange, object: nil)
    }

    private var styleMenu: some View {
        Menu {
            Section("Paragraph") {
                Picker("Paragraph style", selection: Binding(get: { currentKind }, set: { kind in
                    tv.setKind(kind)
                    model.focusBody()
                })) {
                    ForEach(Self.styles, id: \.0) { kind, name, symbol in Label(name, systemImage: symbol).tag(kind) }
                }.pickerStyle(.inline).labelsHidden()
            }
            Section("Selection") {
                inline(.snBold, "bold", "Bold")
                inline(.snItalic, "italic", "Italic")
                inline(.snUnderline, "underline", "Underline")
                inline(.snStrike, "strikethrough", "Strikethrough")
                inline(.snHighlight, "highlighter", "Highlight")
                inline(.snCode, "chevron.left.forwardslash.chevron.right", "Inline Code")
            }
        } label: {
            Label("Format", systemImage: "textformat").labelStyle(.iconOnly).font(.system(size: 15))
        }
        .menuStyle(.borderlessButton).fixedSize().frame(width: 42)
        .help("Paragraph style and text formatting")
        .accessibilityLabel("Format text")
        .accessibilityValue(Self.styles.first { $0.0 == currentKind }?.1 ?? "Text")
    }

    private func inline(_ key: NSAttributedString.Key, _ symbol: String, _ name: String) -> some View {
        Toggle(isOn: Binding(get: { _ = model.selectionTick; return tv.isInlineActive(key) }, set: { _ in
            tv.toggleInline(key, actionName: name)
            model.selectionTick &+= 1
            model.focusBody()
        })) { Label(name, systemImage: symbol) }
    }

    private var insertMenu: some View {
        Menu {
            Button { model.attachFiles() } label: { Label("Files or Folders…", systemImage: "paperclip") }
            Button { model.attachMedia() } label: { Label("Images or Video…", systemImage: "photo.on.rectangle") }
            Button { beginRecording() } label: { Label("Voice Memo…", systemImage: "mic") }
            Divider()
            Button { model.insertTable() } label: { Label("Table", systemImage: "tablecells") }
            Button { model.insertCode() } label: { Label("Code Block", systemImage: "curlybraces") }
            Button { model.insertDivider() } label: { Label("Divider", systemImage: "minus") }
        } label: {
            Label("Insert", systemImage: "paperclip").labelStyle(.iconOnly).font(.system(size: 14))
        }
        .menuStyle(.borderlessButton).fixedSize().frame(width: 38)
        .help("Insert files, media or a table").accessibilityLabel("Insert")
        .popover(isPresented: $showRecorder, arrowEdge: .bottom) { recorderPopover }
        .onChange(of: recorder.interrupted) { _, file in
            if let file { services.finishMemo(file, saved: false) }
        }
        .onChange(of: showRecorder) { _, presented in
            if !presented && recorder.pendingPermission != nil { recorder.cancel() }
        }
        .onDisappear {
            if recorder.isRecording { finishRecording() }
            else if recorder.pendingPermission != nil { recorder.cancel() }
        }
    }

    private var moreMenu: some View {
        Menu {
            Button { toggleWidth() } label: {
                Label(expandedWidth ? "Standard Page Width" : "Wide Page", systemImage: "arrow.left.and.right")
            }
            Button { EditorCommand.addTag.post() } label: { Label("Add Tag", systemImage: "tag") }
            Button { showChecklist = true } label: { Label("Review Checklist…", systemImage: "checklist") }
            if services.agentsEnabled {
                Button { beginSend() } label: { Label("Send to an Agent…", systemImage: "sparkles") }
            }
            Divider()
            Button("Export as PDF…") { NoteExporter.exportPDF(model) }
            Button("Export as Markdown…") { NoteExporter.exportText(model, format: .markdown) }
            Button("Export as Plain Text…") { NoteExporter.exportText(model, format: .plainText) }
            Button("Print…") { NoteExporter.print(model) }
        } label: { Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly).font(.system(size: 14)) }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 28)
        .help("Page width, tags, checklist, export and printing").accessibilityLabel("More note actions")
    }

    private var linkPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Link").font(.headline)
            TextField("https://example.com", text: $linkText).textFieldStyle(.roundedBorder).frame(width: 300)
                .onSubmit { applyLink() }
            HStack {
                if tv.currentLink() != nil { Button("Remove Link") { tv.setLink(nil); showLink = false } }
                Spacer()
                Button("Add as Card") { model.insertLinkCard(normalized(linkText)); showLink = false }
                    .help("Insert a link card. Nothing is fetched until you ask.")
                    .disabled(linkText.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Apply") { applyLink() }.keyboardShortcut(.defaultAction)
                    .disabled(linkText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(14)
    }

    private func normalized(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.contains(":") ? t : "https://" + t
    }

    private func applyLink() {
        guard let safe = Validation.safeLink(normalized(linkText)) else { services.notice("That doesn’t look like a web address."); return }
        tv.setLink(safe, text: tv.selectedRange().length == 0 && tv.currentLink() == nil ? safe : nil)
        showLink = false
        model.focusBody()
    }

    private var recorderPopover: some View {
        VStack(spacing: 12) {
            if recorder.denied {
                Image(systemName: "mic.slash").font(.system(size: 24)).foregroundStyle(Theme.secondaryInk)
                Text("ShadowNotes can’t use the microphone.").font(.headline)
                Text("Allow it in System Settings › Privacy & Security › Microphone, then try again.")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondaryInk).multilineTextAlignment(.center)
                Button("Open System Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") { NSWorkspace.shared.open(url) }
                }
            } else if recorder.pendingPermission != nil {
                ProgressView("Waiting for microphone access…")
                Button("Cancel") { recorder.cancel(); showRecorder = false }.keyboardShortcut(.cancelAction)
            } else if recorder.isRecording {
                HStack(spacing: 8) {
                    Circle().fill(Theme.danger).frame(width: 10, height: 10)
                    Text("Recording  \(ByteFormat.duration(recorder.elapsed))").font(.system(size: 14, weight: .medium).monospacedDigit())
                }
                .accessibilityElement(children: .combine)
                HStack {
                    Button("Cancel") { recorder.cancel(); showRecorder = false }
                    Button("Stop & Add") { finishRecording() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Text("Voice Memo").font(.headline)
                Text("The recording is saved inside this note. The microphone is only used while you record.")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondaryInk).multilineTextAlignment(.center)
                if let errorMessage = recorder.errorMessage {
                    Text(errorMessage).font(.system(size: 11.5)).foregroundStyle(Theme.danger).multilineTextAlignment(.center)
                }
                Button { recorder.start() } label: { Label("Start Recording", systemImage: "record.circle") }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16).frame(width: 280)
        .onAppear { recorder.refreshPermission() }
    }

    private func finishRecording() {
        showRecorder = false
        guard let url = recorder.stop() else { services.notice("Nothing was recorded."); return }
        model.addFiles([url], near: tv.importAnchor(), name: "Add Voice Memo", mode: .copy, memo: url)
    }
}

struct BarButton: View {
    var symbol: String
    var help: String
    var active = false
    var tint: Color?
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: active ? .bold : .regular))
                .foregroundStyle(tint ?? (active ? Theme.accent : Theme.secondaryInk))
                .frame(width: 28, height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(active ? Theme.selection : (hovering ? Theme.separator.opacity(0.6) : .clear)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct SaveStatusView: View {
    var state: SaveState
    @EnvironmentObject private var services: AppServices
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.controlActiveState) private var activeState
    @State private var changed = false

    var body: some View {
        Group {
            switch state {
            case .saved: Label("Saved", systemImage: "checkmark")
            case .editing: Label("Editing", systemImage: "pencil")
            case .saving: Label("Saving…", systemImage: "arrow.triangle.2.circlepath")
            case .failed: Label("Not saved", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
            }
        }
        .font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryInk).labelStyle(.titleAndIcon)
        .padding(.trailing, 6)
        .accessibilityLabel("Save status")
        .accessibilityValue(statusLabel)
        .onChange(of: state) { _, value in
            if value != .saved { changed = true }
        }
        .task(id: state) {
            // Errors are announced by the persistent problem banner. Don't
            // read "Editing" and "Saving" over the user's dictation or keys.
            guard voiceOver, changed, state == .saved else { return }
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return }
            guard activeState == .key, services.banner == nil else { return }
            changed = false
            services.announce("Note saved.", .low)
        }
    }

    private var statusLabel: String {
        switch state {
        case .saved: return "Saved"
        case .saving: return "Saving"
        case .editing: return "Editing"
        case .failed: return "Not saved"
        }
    }
}

/// Native checkboxes expose the state and action of the text view's drawn marks.
private struct NoteChecklist: View {
    @ObservedObject var model: NoteEditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var tasks = [ContentBlock]()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Checklist").font(.headline)
            if tasks.isEmpty {
                Text("Choose Checklist in the formatting bar to add a task.").foregroundStyle(.secondary)
                Spacer()
            } else {
                List(tasks) { task in
                    Toggle(task.plainText.isEmpty ? "Untitled task" : task.plainText, isOn: Binding(
                        get: { task.checked },
                        set: { value in
                            model.textView.setTaskChecked(value, id: task.id)
                            reload()
                        }
                    ))
                    .toggleStyle(.checkbox)
                }
                .accessibilityLabel("Tasks in this note")
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380, height: 340)
        .onAppear { reload() }
        .onChange(of: model.item?.revision) { _, _ in reload() }
    }

    private func reload() {
        tasks = model.textView.currentBlocks().filter { $0.kind == .task }
    }
}

// MARK: - Info popover

extension NoteEditorModel {
    /// Restoring replaces the live page. Commit the text in every editor first,
    /// including another window editing this same note.
    func restoreEarlierVersion(_ revision: RevisionInfo) -> Bool {
        guard revision.itemID == noteID, services.flushForTransition(),
              !missing, item?.trashedAt == nil else { return false }
        do {
            try services.store.restoreRevision(revision.id)
            return true
        } catch {
            services.report(error)
            return false
        }
    }
}

private struct NoteInfoView: View {
    @ObservedObject var model: NoteEditorModel
    @EnvironmentObject private var services: AppServices
    @State private var revisions: [RevisionInfo] = []
    @State private var backlinks: [ItemSummary] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let item = model.item {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                    row("Words", model.wordCount.formatted())
                    row("Created", item.createdAt.formatted(date: .abbreviated, time: .shortened))
                    row("Edited", item.modifiedAt.formatted(date: .abbreviated, time: .shortened))
                }
            }
            Divider()
            Text("Linked from").sectionLabelStyle()
            if backlinks.isEmpty {
                Text("No other notes link here yet.").font(.system(size: 12)).foregroundStyle(Theme.tertiaryInk)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(backlinks) { link in
                            Button {
                                guard services.flushForTransition() else { return }
                                services.openItem(link.id)
                            } label: {
                                Label(link.displayTitle, systemImage: link.kind == .board ? "rectangle.connected.to.line.below" : "doc.text")
                                    .lineLimit(1).frame(height: 24)
                            }
                            .buttonStyle(.link).help(link.displayTitle)
                        }
                    }
                }
                .frame(height: CGFloat(min(4, backlinks.count)) * 24)
                .accessibilityLabel("Notes and boards linking here")
            }
            Divider()
            Text("Earlier versions").sectionLabelStyle()
            if revisions.isEmpty {
                Text("Versions appear here as you edit.").font(.system(size: 12)).foregroundStyle(Theme.tertiaryInk)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(revisions) { rev in
                            let timestamp = rev.createdAt.formatted(date: .abbreviated, time: .shortened)
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(timestamp).font(.system(size: 12))
                                    Text(rev.reason).font(.system(size: 10.5)).foregroundStyle(Theme.tertiaryInk)
                                }
                                Spacer()
                                Button("Restore") {
                                    if model.restoreEarlierVersion(rev) { reload() }
                                }
                                .controlSize(.small)
                                .accessibilityLabel("Restore version \(rev.revision) from \(timestamp)")
                                .help("Replace the note with this version. The current text is kept as a version too.")
                            }
                        }
                    }
                }
                .frame(maxHeight: 180)
            }
        }
        .padding(16).frame(width: 300)
        .onAppear { reload() }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow { Text(label).foregroundStyle(Theme.tertiaryInk); Text(value) }.font(.system(size: 12))
    }
    private func reload() {
        revisions = services.store.revisions(of: model.noteID)
        backlinks = services.store.backlinks(to: model.noteID)
    }
}

// MARK: - Send to agent

/// Builds a context packet for an agent. The packet is only copied to the clipboard; nothing is sent anywhere by ShadowNotes.
public struct SendToAgentSheet: View {
    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss
    let title: String
    let itemID: UUID?
    let kind: ItemKind
    let content: () -> String
    @State private var action: ContextPacket.Action = .brainstorm
    @State private var custom = ""
    @State private var clientID: UUID?
    @State private var text = ""
    @State private var copyFailure: String?

    public init(title: String, itemID: UUID?, kind: ItemKind, content: @escaping () -> String) {
        self.title = title; self.itemID = itemID; self.kind = kind; self.content = content
    }

    private var clients: [AgentClient] { services.store.agentClients() }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send to an Agent").font(.system(size: 18, weight: .semibold, design: .serif))
            Text("Review the text below, then copy it to the clipboard and paste it into your agent. ShadowNotes doesn’t send the packet to an agent.")
                .font(.system(size: 12.5)).foregroundStyle(Theme.secondaryInk).fixedSize(horizontal: false, vertical: true)
            HStack {
                Picker("Ask it to", selection: $action) { ForEach(ContextPacket.Action.allCases) { Text($0.label).tag($0) } }.frame(maxWidth: 280)
                Picker("For", selection: $clientID) {
                    Text("Any assistant").tag(UUID?.none)
                    ForEach(clients) { Text($0.name).tag(UUID?.some($0.id)) }
                }.frame(maxWidth: 220)
            }
            TextField("Anything to add? (optional)", text: $custom).textFieldStyle(.roundedBorder)
            ScrollView {
                Text(text).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .frame(height: 220).background(RoundedRectangle(cornerRadius: 8).fill(Theme.codeBackground))
            if let copyFailure {
                Label(copyFailure, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("\(text.count) characters").font(.system(size: 11.5)).foregroundStyle(Theme.tertiaryInk)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(copyFailure == nil ? "Copy Packet" : "Retry Copy") {
                    copyFailure = Self.copyPacket(text, services: services, write: { packet in
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        return pasteboard.setString(packet, forType: .string)
                    }, dismiss: { dismiss() })
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 560)
        .onAppear { rebuild() }
        .onChange(of: action) { _, _ in rebuild() }
        .onChange(of: custom) { _, _ in rebuild() }
        .onChange(of: clientID) { _, _ in rebuild() }
    }

    @MainActor
    static func copyPacket(_ packet: String, services: AppServices, write: (String) -> Bool,
                           dismiss: () -> Void) -> String? {
        guard write(packet) else {
            let message = "Couldn’t copy the packet. Retry or select and copy the preview text."
            services.announce(message, .high)
            return message
        }
        services.notice("Copied. Paste it into your agent.")
        dismiss()
        return nil
    }

    private func rebuild() {
        let client = clients.first { $0.id == clientID }
        let connected = client.map { $0.connectionState() == .connected || $0.connectionState() == .offline } ?? false
        text = ContextPacket.build(title: title, itemID: itemID, itemKind: kind, action: action, customInstruction: custom,
                                   content: content(), agentName: client?.name ?? "your assistant", connected: connected)
    }
}

// MARK: - Export and print

@MainActor
enum NoteExporter {
    static func exportText(_ model: NoteEditorModel, format: Store.TextExportFormat) {
        guard model.services.flushForTransition() else { return }
        let panel = NSOpenPanel()
        model.services.preparePanel(panel)
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.message = format.fidelityNotice
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        model.services.exportItems([model.noteID], to: dir, format: format)
    }

    static func printView(_ model: NoteEditorModel) -> NSTextView {
        let text = NotePrintRenderer.attributedString(title: model.title, blocks: model.textView.currentBlocks(), store: model.services.store)
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: NotePrintRenderer.pageWidth, height: 100))
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.backgroundColor = .white
        view.textStorage?.setAttributedString(text)
        view.layoutManager?.ensureLayout(for: view.textContainer!)
        view.sizeToFit()
        return view
    }

    static func printInfo() -> NSPrintInfo {
        let info = NSPrintInfo()
        info.topMargin = 54; info.bottomMargin = 54; info.leftMargin = 54; info.rightMargin = 54
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isVerticallyCentered = false
        return info
    }

    static func exportPDF(_ model: NoteEditorModel) {
        guard model.services.flushForTransition() else { return }
        let panel = NSSavePanel()
        model.services.preparePanel(panel)
        panel.allowedContentTypes = [.pdf]
        panel.message = "PDF keeps a print layout. Images appear inline. Other attachments appear by name and aren’t embedded."
        panel.nameFieldStringValue = Validation.sanitizeFilename((model.item?.displayTitle ?? "Note") + ".pdf")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        writePDF(model, to: url)
    }

    @discardableResult
    static func writePDF(_ model: NoteEditorModel, to url: URL) -> Bool {
        do {
            try SingleFileExport.checkDestination(url, outside: model.services.store.paths)
            try SingleFileExport.write(to: url) { staged in
                let info = printInfo()
                info.jobDisposition = .save
                info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = staged
                let op = NSPrintOperation(view: printView(model), printInfo: info)
                op.showsPrintPanel = false
                op.showsProgressPanel = false
                guard op.run(), let pdf = CGPDFDocument(staged as CFURL), pdf.numberOfPages > 0 else {
                    throw StorageError("pdf_failed", "No readable PDF was produced.")
                }
            }
            model.services.notice("Saved PDF.", actionTitle: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            return true
        } catch {
            model.services.report(StorageError("pdf_failed", "The PDF couldn’t be saved. \(error.localizedDescription)"))
            return false
        }
    }

    static func print(_ model: NoteEditorModel) {
        guard model.services.flushForTransition() else { return }
        let op = NSPrintOperation(view: printView(model), printInfo: printInfo())
        op.jobTitle = model.item?.displayTitle ?? "Note"
        if let window = model.textView.window { op.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil) } else { op.run() }
    }
}

/// Builds a print-oriented version of a note: fixed dark-on-white colors, explicit list markers, images inline, other media named.
enum NotePrintRenderer {
    static let pageWidth: CGFloat = 504   // US Letter minus 0.75" margins

    static func attributedString(title: String, blocks: [ContentBlock], store: Store) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let ink = NSColor.black, soft = NSColor(white: 0.35, alpha: 1)
        func style(indent: CGFloat = 0, first: CGFloat? = nil, before: CGFloat = 0, after: CGFloat = 6) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.headIndent = indent; p.firstLineHeadIndent = first ?? indent
            p.paragraphSpacingBefore = before; p.paragraphSpacing = after; p.lineHeightMultiple = 1.15
            p.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
            return p
        }
        func add(_ s: String, font: NSFont, color: NSColor = ink, para: NSParagraphStyle) {
            out.append(NSAttributedString(string: s + "\n", attributes: [.font: font, .foregroundColor: color, .paragraphStyle: para]))
        }
        func runs(_ block: ContentBlock, base: NSFont, para: NSParagraphStyle, prefix: String = "", color: NSColor = ink) {
            let line = NSMutableAttributedString(string: prefix, attributes: [.font: base, .foregroundColor: color])
            for run in block.runs {
                var font = base
                var traits: NSFontDescriptor.SymbolicTraits = []
                if run.bold { traits.insert(.bold) }
                if run.italic { traits.insert(.italic) }
                if !traits.isEmpty { font = NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(traits.union(base.fontDescriptor.symbolicTraits)), size: base.pointSize) ?? base }
                if run.code { font = .monospacedSystemFont(ofSize: base.pointSize - 1, weight: .regular) }
                var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                if run.underline || run.link != nil { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if run.strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if run.highlight { attrs[.backgroundColor] = NSColor(red: 0.98, green: 0.90, blue: 0.63, alpha: 1) }
                if let link = run.link, let url = URL(string: link), !link.hasPrefix(ItemLink.scheme) { attrs[.link] = url }
                line.append(NSAttributedString(string: run.text, attributes: attrs))
            }
            line.append(NSAttributedString(string: "\n"))
            line.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: line.length))
            out.append(line)
        }
        // NSPrintOperation's system UI font fallback can leave invalid Arabic
        // mappings when text is selected in the PDF. Use a named print face.
        let body = NSFont(name: "Helvetica Neue", size: 11.5) ?? NSFont.systemFont(ofSize: 11.5)
        let serif: (CGFloat) -> NSFont = { Theme.Font.serif($0) }
        add(title.isEmpty ? "Untitled" : title, font: serif(24), para: style(after: 14))
        var numbering = Markdown.ListNumbering()
        for block in blocks {
            let number = numbering.next(block)
            let indent = CGFloat(block.indent) * 16
            switch block.kind {
            case .paragraph: runs(block, base: body, para: style())
            case .heading1: runs(block, base: serif(19), para: style(before: 10))
            case .heading2: runs(block, base: serif(16), para: style(before: 8))
            case .heading3: runs(block, base: .boldSystemFont(ofSize: 12.5), para: style(before: 6))
            case .bullet: runs(block, base: body, para: style(indent: indent + 16, first: indent, after: 3), prefix: "•\t")
            case .numbered: runs(block, base: body, para: style(indent: indent + 20, first: indent, after: 3), prefix: "\(number).\t")
            case .task: runs(block, base: body, para: style(indent: indent + 18, first: indent, after: 3), prefix: block.checked ? "☑\t" : "☐\t")
            case .quote: runs(block, base: body, para: style(indent: 16), color: soft)
            case .divider: add("⎯⎯⎯⎯⎯⎯⎯⎯⎯⎯⎯⎯", font: body, color: NSColor(white: 0.7, alpha: 1), para: style())
            case .code: add(block.code, font: .monospacedSystemFont(ofSize: 10, weight: .regular), para: style(indent: 10, before: 4, after: 8))
            case .table:
                for (i, row) in block.table.enumerated() {
                    add(row.joined(separator: "   |   "), font: i == 0 ? .boldSystemFont(ofSize: 11) : .systemFont(ofSize: 11), para: style(after: 2))
                }
                add("", font: body, para: style(after: 2))
            case .link:
                add((block.linkTitle.isEmpty ? "" : block.linkTitle + " — ") + block.url, font: body, color: soft, para: style())
            case .image, .video, .audio, .pdf, .file:
                let attachmentRecord = block.attachmentID.flatMap { store.attachment($0) }
                if block.kind == .image, let a = attachmentRecord, let url = store.resolve(a).url,
                   let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 {
                    let fraction = CGFloat(block.widthFraction)
                    let scale = min(1, pageWidth * max(0.2, min(1, fraction)) / image.size.width, 620 / image.size.height)
                    let size = NSSize(width: scale * image.size.width, height: scale * image.size.height)
                    let attachment = NSTextAttachment()
                    let scaled = NSImage(size: size, flipped: false) { rect in image.draw(in: rect); return true }
                    attachment.image = scaled
                    attachment.bounds = NSRect(origin: .zero, size: size)
                    let s = NSMutableAttributedString(attachment: attachment)
                    s.append(NSAttributedString(string: "\n"))
                    s.addAttribute(.paragraphStyle, value: style(before: 4, after: 4), range: NSRange(location: 0, length: s.length))
                    out.append(s)
                } else if let a = attachmentRecord, block.kind != .image {
                    add("[\(block.kind.rawValue.capitalized): \(a.filename)]", font: body, color: soft, para: style())
                } else {
                    add("[\(block.kind.rawValue.capitalized) unavailable]", font: body, color: soft, para: style())
                    if !block.altText.isEmpty { add(block.altText, font: body, color: soft, para: style()) }
                }
                if !block.caption.isEmpty { add(block.caption, font: .systemFont(ofSize: 10), color: soft, para: style(after: 8)) }
            }
        }
        return out
    }
}
