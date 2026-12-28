import SwiftUI
import AppKit
import ShadowNotesCore

/// Brainstorm Mode: an infinite canvas of cards and connections for one board item.
public struct BoardWorkspaceView: View {
    @EnvironmentObject private var services: AppServices
    private let boardID: UUID
    @Binding private var writingRequest: UUID?

    public init(boardID: UUID, writingRequest: Binding<UUID?> = .constant(nil)) {
        self.boardID = boardID
        _writingRequest = writingRequest
    }

    public var body: some View {
        BoardWorkspaceContent(model: BoardModel(boardID: boardID, services: services), writingRequest: $writingRequest)
            .id(boardID)
    }
}

private struct BoardWorkspaceContent: View {
    @StateObject private var model: BoardModel
    @Binding private var writingRequest: UUID?

    init(model: @autoclosure @escaping () -> BoardModel, writingRequest: Binding<UUID?>) {
        _model = StateObject(wrappedValue: model())
        _writingRequest = writingRequest
    }

    var body: some View {
        Group {
            if let error = model.loadError {
                EmptyStateView(symbol: "exclamationmark.triangle", title: "This board can’t be opened", message: error,
                               actionTitle: "Try Again") { model.reloadFromStore() }
            } else {
                VStack(spacing: 0) {
                    BoardToolbar(model: model)
                    Divider().overlay(Theme.separator)
                    if model.isReadOnly {
                        TrashRestoreBar { model.services.changeItems([model.boardID], .restore) }
                        Divider().overlay(Theme.separator)
                    }
                    GeometryReader { workspace in
                        HStack(spacing: 0) {
                            if model.showOutline {
                                // Leave most of a split-window detail pane for the actual board.
                                let width = min(230, floor(workspace.size.width * 0.375))
                                BoardOutlinePanel(model: model, width: width).frame(width: width)
                                Divider().overlay(Theme.separator)
                            }
                            canvas.clipped()
                        }
                    }
                }
            }
        }
        .background(Theme.canvas)
        .focusedSceneValue(\.boardHasSelectedCards, !model.selection.isEmpty)
        .focusedSceneValue(\.boardActions, Set(BoardCommand.allCases.filter(model.isEnabled)))
        .onChange(of: writingRequest, initial: true) { _, request in
            guard request == model.boardID else { return }
            model.needsCanvasFocus = true
            model.canvas?.applyRequestedFocus()
            writingRequest = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .boardCommand)) { note in
            guard let raw = note.userInfo?["command"] as? String, let command = BoardCommand(rawValue: raw),
                  model.canvas?.window?.isKeyWindow == true, model.isEnabled(command) else { return }
            model.run(command)
        }
        .onDisappear { model.flush() }
    }

    private var canvas: some View {
        BoardCanvasRepresentable(model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if model.document.nodes.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "rectangle.3.group").font(.system(size: 30, weight: .light))
                            .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                        if model.isReadOnly {
                            Text("Empty board").font(.headline).foregroundStyle(.secondary)
                        } else {
                            Text("Start your board").font(.title3.weight(.semibold))
                            Text("Press Return or double-click to add a card.\nDrop files anywhere on the board.")
                                .font(.body).foregroundStyle(.secondary)
                        }
                    }
                    .multilineTextAlignment(.center)
                    .padding(16)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .combine)
                } else if model.showMinimap {
                    // An overlay must never dictate the width of the underlying AppKit canvas.
                    GeometryReader { canvas in
                        let scale = min(1, canvas.size.width / 450, canvas.size.height / 400)
                        BoardMinimap(model: model, viewportState: model.viewportState)
                            .frame(width: 180 * scale, height: 124 * scale)
                            .padding(10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    }
                }
            }
    }
}

// MARK: - Toolbar

private struct BoardToolbar: View {
    @ObservedObject var model: BoardModel
    @State private var titleDraft = ""
    @State private var titleAtFocus: String?
    @State private var revisionAtFocus: Int?
    @FocusState private var titleFocused: Bool

    var body: some View {
        GeometryReader { proxy in
            controls(compact: proxy.size.width < 560)
        }
        .frame(height: 40)
        .background(Theme.paper)
    }

    private func controls(compact: Bool) -> some View {
        HStack(spacing: 4) {
            TextField("Board title", text: $titleDraft)
                .textFieldStyle(.plain)
                .font(.headline)
                .foregroundStyle(Theme.ink)
                .lineLimit(1).truncationMode(.tail)
                .frame(minWidth: 72, maxWidth: compact ? 132 : 168)
                .help(titleDraft.isEmpty ? "Board title" : titleDraft)
                .focused($titleFocused)
                .disabled(model.isReadOnly)
                .onAppear { titleDraft = model.item?.title ?? "" }
                .onChange(of: model.item?.title) { _, new in
                    let t = new ?? ""
                    if !titleFocused, t != titleDraft { titleDraft = t }
                }
                .onChange(of: model.titleFocusRequest) { _, _ in titleFocused = true }
                .onChange(of: titleFocused) { _, focused in
                    if focused {
                        titleAtFocus = titleDraft
                        revisionAtFocus = model.item?.revision
                    } else {
                        commitTitle()
                        titleAtFocus = nil
                        revisionAtFocus = nil
                    }
                }
                .onSubmit { commitTitle(); model.canvas?.window?.makeFirstResponder(model.canvas) }
                .onReceive(NotificationCenter.default.publisher(for: .flushEditors)) { _ in commitTitle() }
                .accessibilityLabel("Board title")
            if !model.isReadOnly {
                separator

                ViewThatFits(in: .horizontal) {
                    if !compact {
                        HStack(spacing: 4) {
                            tool(.addCard, "rectangle", "Card")
                            tool(.addSticky, "note", "Sticky")
                            tool(.addChecklist, "checklist", "Checklist")
                            tool(.addSection, "rectangle.dashed", "Section")
                            tool(.addLink, "link", "Link")
                        }.fixedSize()
                    }
                    Menu {
                        item(.addCard); item(.addSticky); item(.addChecklist); item(.addSection); item(.addLink)
                    } label: { Label("Add card", systemImage: "plus.square").labelStyle(.iconOnly) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("Add to board").accessibilityLabel("Add to board")
                }
                separator
                if !compact { tool(.connectSelected, "arrow.right", "Connect selected cards (⌘L)") }

                Menu {
                    ForEach(BoardPalette.keys, id: \.self) { key in
                        Button { model.setColor(key) } label: {
                            Label { Text(BoardPalette.label(key)) } icon: { Image(nsImage: BoardCanvasNSView.swatch(key)) }
                        }
                    }
                } label: { Label("Card color", systemImage: "paintpalette").labelStyle(.iconOnly) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .disabled(model.selection.isEmpty)
                    .help("Card color").accessibilityLabel("Card color")

                Menu {
                    Section("Layout") { item(.layoutRadial); item(.layoutGrid); item(.layoutFlow) }
                    Section("Align") { item(.alignLeft); item(.alignCenterX); item(.alignRight); item(.alignTop); item(.alignCenterY); item(.alignBottom) }
                    Section("Distribute") { item(.distributeH); item(.distributeV) }
                    Section("Order") { item(.bringToFront); item(.sendToBack) }
                } label: { Label("Arrange", systemImage: "square.grid.3x3.square").labelStyle(.iconOnly) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .disabled(model.document.nodes.count < 2 && model.selection.isEmpty)
                    .help("Arrange").accessibilityLabel("Arrange")
            }

            if compact {
                Spacer(minLength: 2)
                tool(.zoomToFit, "arrow.up.left.and.arrow.down.right", "Zoom to fit (⌘1)")
                Menu {
                    connectionNavigation
                    if !model.isReadOnly {
                        item(.connectSelected)
                        noteActions
                        Divider()
                    }
                    Toggle("Outline", isOn: $model.showOutline)
                    Toggle("Minimap", isOn: $model.showMinimap)
                    Toggle("Show Grid", isOn: $model.showGrid)
                    Toggle("Snap to Grid", isOn: $model.snapToGrid)
                    Divider()
                    item(.zoomIn)
                    item(.zoomOut)
                    item(.zoomToFit)
                    item(.resetZoom)
                } label: { Label("Board options", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(model.isReadOnly ? "Connections, outline, grid and zoom" : "Connections, notes, outline and zoom")
                .accessibilityLabel("Board options")
            } else {
                if !model.isReadOnly {
                    Menu { noteActions } label: {
                        Label(model.selection.isEmpty ? "Create note from board" : "Create note from selection",
                              systemImage: "doc.badge.plus").labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .disabled(!model.isEnabled(.noteFromSelection))
                    .help(model.selection.isEmpty ? "Turn all cards into a note" : "Turn the selected cards into a note")
                }

                Spacer(minLength: 6)

                toggle($model.showOutline, "sidebar.left", "Outline")
                toggle($model.showMinimap, "map", "Minimap")
                Menu {
                    Toggle("Show Grid", isOn: $model.showGrid)
                    Toggle("Snap to Grid", isOn: $model.snapToGrid)
                    connectionNavigation
                } label: { Label("Grid and connections", systemImage: "grid").labelStyle(.iconOnly) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Grid and connections").accessibilityLabel("Grid and connections")
                separator
                BoardZoomControls(model: model, viewportState: model.viewportState)
                separator
            }
            Menu {
                item(.exportPNG); item(.exportPDF)
                Divider()
                item(.exportMarkdown); item(.exportJSON)
            } label: { Label("Export board", systemImage: "square.and.arrow.up").labelStyle(.iconOnly) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Export").accessibilityLabel("Export board")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 12)
        .frame(height: 40)
    }

    private func commitTitle() {
        guard let original = titleAtFocus else { return }
        if titleDraft != original { model.rename(to: titleDraft, expectedRevision: revisionAtFocus) }
        titleDraft = model.item?.title ?? ""
        titleAtFocus = titleDraft
        revisionAtFocus = model.item?.revision
    }

    private var separator: some View {
        Rectangle().fill(Theme.separator).frame(width: 1, height: 18).padding(.horizontal, 4)
    }

    private func tool(_ command: BoardCommand, _ symbol: String, _ help: String) -> some View {
        Button { model.run(command) } label: {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).frame(width: 26, height: 24).contentShape(Rectangle())
        }
        .disabled(!model.isEnabled(command))
        .help(help)
        .accessibilityLabel(command.title)
    }

    @ViewBuilder private var connectionNavigation: some View {
        if !model.document.edges.isEmpty {
            Section("Connections") {
                Button("Next Connection (C)") { model.canvas?.cycleConnection(backward: false) }
                Button("Previous Connection (⇧C)") { model.canvas?.cycleConnection(backward: true) }
            }
        }
    }

    @ViewBuilder private var noteActions: some View {
        if model.selection.isEmpty {
            Button("Create Note from Entire Board") { model.run(.noteFromSelection) }
                .disabled(!model.isEnabled(.noteFromSelection))
            Button("Create Tasks from Entire Board") { model.run(.tasksFromSelection) }
                .disabled(!model.isEnabled(.tasksFromSelection))
        } else {
            item(.noteFromSelection)
            item(.tasksFromSelection)
        }
    }

    private func item(_ command: BoardCommand) -> some View {
        Button(command.title) { model.run(command) }.disabled(!model.isEnabled(command))
    }

    private func toggle(_ binding: Binding<Bool>, _ symbol: String, _ name: String) -> some View {
        Button { binding.wrappedValue.toggle() } label: {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).frame(width: 26, height: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(binding.wrappedValue ? Theme.selection : .clear))
                .contentShape(Rectangle())
        }
        .help(binding.wrappedValue ? "Hide \(name)" : "Show \(name)")
        .accessibilityLabel(name)
        .accessibilityAddTraits(binding.wrappedValue ? .isSelected : [])
    }
}

private struct BoardZoomControls: View {
    let model: BoardModel
    @ObservedObject var viewportState: BoardViewportState

    var body: some View {
        HStack(spacing: 2) {
            Button { model.run(.zoomOut) } label: {
                Image(systemName: "minus").font(.system(size: 13, weight: .medium)).frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .help("Zoom out (⌘−)").accessibilityLabel(BoardCommand.zoomOut.title)
            Menu {
                Button(BoardCommand.zoomToFit.title) { model.run(.zoomToFit) }
                Button(BoardCommand.resetZoom.title) { model.run(.resetZoom) }
                Divider()
                ForEach([25, 50, 100, 150, 200], id: \.self) { pct in
                    Button("\(pct)%") { model.camera.setZoom(Double(pct) / 100, about: CGPoint(x: viewportState.viewSize.width / 2, y: viewportState.viewSize.height / 2)) }
                }
            } label: {
                Text("\(Int((viewportState.camera.zoom * 100).rounded()))%").font(.system(size: 12, weight: .medium)).monospacedDigit().frame(minWidth: 38)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Zoom").accessibilityLabel("Zoom").accessibilityValue("\(Int((viewportState.camera.zoom * 100).rounded())) percent")
            Button { model.run(.zoomIn) } label: {
                Image(systemName: "plus").font(.system(size: 13, weight: .medium)).frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .help("Zoom in (⌘+)").accessibilityLabel(BoardCommand.zoomIn.title)
            Button { model.run(.zoomToFit) } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 13, weight: .medium)).frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .help("Zoom to fit (⌘1)").accessibilityLabel(BoardCommand.zoomToFit.title)
        }
    }
}

// MARK: - Outline

private struct BoardOutlinePanel: View {
    @ObservedObject var model: BoardModel
    let width: CGFloat

    var body: some View {
        let rows = model.outlineRows
        let indent = min(12, max(2, (width - 106) / 8))
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Outline").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button { model.showOutline = false } label: {
                    Label("Hide Outline", systemImage: "xmark").labelStyle(.iconOnly)
                        .font(.caption).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Hide Outline")
            }
            .foregroundStyle(Theme.secondaryInk)
            .padding(.leading, 14).padding(.trailing, 6).padding(.top, 6).padding(.bottom, 4)
            if rows.isEmpty {
                Text(model.isReadOnly ? "No cards" : "Cards you add appear here as an outline.")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondaryInk).padding(.horizontal, 14).padding(.top, 4)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(rows) { row in
                            Button {
                                model.select([row.nodeID])
                                model.center(on: row.nodeID)
                                model.canvas?.window?.makeFirstResponder(model.canvas)
                            } label: {
                                HStack(spacing: 5) {
                                    if row.isReference { Image(systemName: "arrow.turn.down.right").font(.system(size: 9)).foregroundStyle(Theme.tertiaryInk) }
                                    VStack(alignment: .leading, spacing: 1) {
                                        if !row.edgeLabel.isEmpty { Text(row.edgeLabel).font(.system(size: 10)).foregroundStyle(Theme.tertiaryInk).lineLimit(1) }
                                        Text(row.title.isEmpty ? "Untitled card" : row.title)
                                            .font(.system(size: 12.5, weight: row.depth == 0 ? .medium : .regular))
                                            .foregroundStyle(row.isReference ? Theme.secondaryInk : Theme.ink).lineLimit(2)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.leading, 10 + CGFloat(min(row.depth, 8)) * indent).padding(.trailing, 8).padding(.vertical, 4)
                                .background(RoundedRectangle(cornerRadius: 5).fill(model.selection.contains(row.nodeID) ? Theme.selection : .clear))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(row.title.isEmpty ? "Untitled card" : row.title), level \(row.depth + 1)")
                            .help(row.title.isEmpty ? "Untitled card" : row.title)
                            .accessibilityValue(row.edgeLabel)
                            .accessibilityAddTraits(model.selection.contains(row.nodeID) ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, 6).padding(.bottom, 10)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.list)
    }
}

// MARK: - Minimap

private struct BoardMinimap: View {
    @ObservedObject var model: BoardModel
    @ObservedObject var viewportState: BoardViewportState

    /// Board area the minimap shows: all cards plus the current viewport.
    private var world: CGRect {
        BoardGeometry.bounds(of: model.document.nodes).union(viewportState.camera.visibleRect(viewSize: viewportState.viewSize)).insetBy(dx: -40, dy: -40)
    }

    var body: some View {
        let world = self.world
        GeometryReader { geo in
            let scale = min(geo.size.width / max(world.width, 1), geo.size.height / max(world.height, 1))
            let ox = (geo.size.width - world.width * scale) / 2 - world.minX * scale
            let oy = (geo.size.height - world.height * scale) / 2 - world.minY * scale
            Canvas { ctx, _ in
                for node in model.document.nodes {
                    let r = CGRect(x: node.x * scale + ox, y: node.y * scale + oy, width: max(1.5, node.width * scale), height: max(1.5, node.height * scale))
                    if node.kind == .frame {
                        ctx.stroke(Path(r), with: .color(Theme.tertiaryInk.opacity(0.7)), lineWidth: 0.5)
                    } else {
                        ctx.fill(Path(r), with: .color(model.selection.contains(node.id) ? Theme.accent : Color(nsColor: Theme.cardStyle(node.color).stroke)))
                    }
                }
                let v = viewportState.camera.visibleRect(viewSize: viewportState.viewSize)
                let vr = CGRect(x: v.minX * scale + ox, y: v.minY * scale + oy, width: v.width * scale, height: v.height * scale)
                ctx.fill(Path(vr), with: .color(Theme.accent.opacity(0.10)))
                ctx.stroke(Path(vr), with: .color(Theme.accent), lineWidth: 1.2)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let p = CGPoint(x: (value.location.x - ox) / scale, y: (value.location.y - oy) / scale)
                model.camera.center(on: p, viewSize: viewportState.viewSize)
            })
        }
        .background(Theme.paper.opacity(0.94))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.separator, lineWidth: 1))
        .shadow(color: .black.opacity(0.10), radius: 6, y: 2)
        .accessibilityElement()
        .accessibilityLabel("Minimap")
        .accessibilityHint("Click or drag to move around the board")
    }
}
