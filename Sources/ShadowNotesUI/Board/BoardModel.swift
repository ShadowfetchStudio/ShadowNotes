import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesMedia

/// Commands the app menus can send to the board in the key window.
public enum BoardCommand: String, CaseIterable, Sendable {
    case zoomIn, zoomOut, zoomToFit, resetZoom
    case addCard, addSticky, addChecklist, addSection, addLink
    case connectSelected, toggleEdgeDirection, editSelected
    case duplicate, delete, selectAll
    case bringToFront, sendToBack
    case alignLeft, alignCenterX, alignRight, alignTop, alignCenterY, alignBottom
    case distributeH, distributeV
    case layoutRadial, layoutGrid, layoutFlow
    case toggleOutline, toggleMinimap, toggleGrid, toggleSnap
    case exportPNG, exportPDF, exportJSON, exportMarkdown
    case noteFromSelection, tasksFromSelection
    case focusTitle

    public var title: String {
        switch self {
        case .zoomIn: return "Zoom In"
        case .zoomOut: return "Zoom Out"
        case .zoomToFit: return "Zoom to Fit"
        case .resetZoom: return "Actual Size"
        case .addCard: return "Add Card"
        case .addSticky: return "Add Sticky Note"
        case .addChecklist: return "Add Checklist"
        case .addSection: return "Add Section"
        case .addLink: return "Add Link"
        case .connectSelected: return "Connect Selected Cards"
        case .toggleEdgeDirection: return "Toggle Arrow"
        case .editSelected: return "Edit"
        case .duplicate: return "Duplicate"
        case .delete: return "Delete"
        case .selectAll: return "Select All"
        case .bringToFront: return "Bring to Front"
        case .sendToBack: return "Send to Back"
        case .alignLeft: return "Align Left"
        case .alignCenterX: return "Align Horizontal Centers"
        case .alignRight: return "Align Right"
        case .alignTop: return "Align Top"
        case .alignCenterY: return "Align Vertical Centers"
        case .alignBottom: return "Align Bottom"
        case .distributeH: return "Distribute Horizontally"
        case .distributeV: return "Distribute Vertically"
        case .layoutRadial: return "Arrange as Mind Map"
        case .layoutGrid: return "Arrange as Grid"
        case .layoutFlow: return "Arrange as Flow"
        case .toggleOutline: return "Show Outline"
        case .toggleMinimap: return "Show Minimap"
        case .toggleGrid: return "Show Grid"
        case .toggleSnap: return "Snap to Grid"
        case .exportPNG: return "Export as Image…"
        case .exportPDF: return "Export as PDF…"
        case .exportJSON: return "Export as JSON…"
        case .exportMarkdown: return "Export Outline as Markdown…"
        case .noteFromSelection: return "Create Note from Selection"
        case .tasksFromSelection: return "Convert Selection to Tasks"
        case .focusTitle: return "Edit Title"
        }
    }

    /// Posts the command to whichever board is in the key window.
    public func post() { NotificationCenter.default.post(name: .boardCommand, object: nil, userInfo: ["command": rawValue]) }
}

public extension Notification.Name {
    /// userInfo["command"] carries a `BoardCommand.rawValue`.
    static let boardCommand = Notification.Name("ShadowNotesBoardCommand")
}

public enum BoardPasteboard {
    /// Carries one item UUID string; dragging a note onto a board creates a note reference card.
    public static let item = NSPasteboard.PasteboardType("studio.shadowfetch.shadownotes.item")
    /// JSON of copied cards and their connections, for copy/paste between boards.
    public static let nodes = NSPasteboard.PasteboardType("studio.shadowfetch.shadownotes.board-nodes")
}

struct BoardClip: Codable {
    var nodes: [BoardNode]
    var edges: [BoardEdge]
}

/// Decoupled viewport state so high-frequency pan/zoom updates only invalidate the zoom readout and minimap.
@MainActor
final class BoardViewportState: ObservableObject {
    @Published var camera = BoardCamera()
    var viewSize: CGSize = .zero
}

@MainActor
final class BoardModel: ObservableObject {
    let boardID: UUID
    let services: AppServices
    var store: Store { services.store }
    let sourceToken = "board-" + UUID().uuidString
    let undoManager = UndoManager()
    let renderer = BoardRenderer()
    let viewportState = BoardViewportState()

    @Published private(set) var document = BoardDocument()
    @Published private(set) var item: ItemSummary?
    @Published private(set) var outlineRows: [BoardOutlineRow] = []
    @Published var selection: Set<UUID> = [] { didSet { if selection != oldValue { selectionOrder = selectionOrder.filter(selection.contains) + selection.filter { !selectionOrder.contains($0) }; canvas?.selectionChanged() } } }
    @Published var selectedEdges: Set<UUID> = [] { didSet { if selectedEdges != oldValue { canvas?.needsDisplay = true } } }
    @Published var loadError: String?
    @Published var titleFocusRequest = 0
    @Published var showOutline = UserDefaults.standard.bool(forKey: "boardShowOutline") { didSet { UserDefaults.standard.set(showOutline, forKey: "boardShowOutline") } }
    @Published var showMinimap = UserDefaults.standard.bool(forKey: "boardShowMinimap") { didSet { UserDefaults.standard.set(showMinimap, forKey: "boardShowMinimap") } }
    @Published var showGrid = (UserDefaults.standard.object(forKey: "boardShowGrid") as? Bool ?? true) { didSet { UserDefaults.standard.set(showGrid, forKey: "boardShowGrid"); canvas?.needsDisplay = true } }
    @Published var snapToGrid = UserDefaults.standard.bool(forKey: "boardSnap") { didSet { UserDefaults.standard.set(snapToGrid, forKey: "boardSnap") } }

    private var _camera = BoardCamera()
    private var viewportPublishScheduled = false

    var camera: BoardCamera {
        get { _camera }
        set {
            guard newValue != _camera else { return }
            _camera = newValue
            scheduleViewportPublish()
            cameraChanged()
        }
    }

    var viewSize: CGSize {
        get { viewportState.viewSize }
        set { viewportState.viewSize = newValue }
    }

    private func scheduleViewportPublish() {
        guard !viewportPublishScheduled else { return }
        viewportPublishScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.viewportPublishScheduled = false
            if self.viewportState.camera != self._camera {
                self.viewportState.camera = self._camera
            }
        }
    }

    var isReadOnly: Bool { item?.trashedAt != nil }

    weak var canvas: BoardCanvasNSView?
    private(set) var selectionOrder: [UUID] = []
    /// True while a drag or in-place edit is running; external reloads wait until it ends.
    var isInteracting = false { didSet { if !isInteracting, needsReload { needsReload = false; reloadFromStore() } } }
    private var needsReload = false
    private var didInitialFit = false
    private var needsInitialFit = false
    private var viewportSave: DispatchWorkItem?
    private var indexFlushWork: DispatchWorkItem?
    private var itemCache: [UUID: ItemSummary?] = [:]
    private var attachmentCache: [UUID: Attachment?] = [:]
    private var requestedThumbnails = Set<UUID>()
    private var observers: [NSObjectProtocol] = []

    init(boardID: UUID, services: AppServices) {
        self.boardID = boardID
        self.services = services
        undoManager.levelsOfUndo = 200
        undoManager.groupsByEvent = false
        load()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: Store.didChangeNotification, object: services.store, queue: .main) { [weak self] note in
            guard let change = note.userInfo?["change"] as? StoreChange else { return }
            Task { @MainActor in self?.storeChanged(change) }
        })
        observers.append(center.addObserver(forName: .flushEditors, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        })
        observers.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        })
    }

    deinit { for o in observers { NotificationCenter.default.removeObserver(o) } }

    // MARK: Loading and syncing

    private func rebuildOutline() {
        outlineRows = BoardOutline.rows(for: document, itemTitle: { [weak self] in self?.lookupItem($0)?.displayTitle })
    }

    private func load() {
        do {
            let content = try store.board(boardID)
            document = content.document
            item = content.item
            _camera = BoardCamera(content.document.viewport)
            viewportState.camera = _camera
            needsInitialFit = content.document.viewport == BoardViewport()
            loadError = nil
            rebuildOutline()
        } catch {
            loadError = (error as? LocalizedError)?.errorDescription ?? "This board could not be opened."
        }
    }

    private func storeChanged(_ change: StoreChange) {
        let relevant: Set<StoreChange.Scope> = [.items, .content, .attachments]
        guard !change.scopes.intersection(relevant).isEmpty else { return }
        if change.scopes.contains(.items) || change.scopes.contains(.content) {
            itemCache.removeAll()
        }
        if change.scopes.contains(.attachments) {
            attachmentCache.removeAll()
            requestedThumbnails.removeAll()
        }
        if change.itemIDs.contains(boardID) {
            item = store.item(boardID) ?? item
            // Anything not written by this view (an accepted agent proposal, a restore, another window) is reloaded.
            if change.scopes.contains(.content), !(change.sources.subtracting([sourceToken]).isEmpty) {
                if isInteracting { needsReload = true } else { reloadFromStore() }
            }
        } else if change.scopes.contains(.items) && document.nodes.contains(where: { $0.kind == .noteRef }) {
            rebuildOutline()
        }
        canvas?.needsDisplay = true
    }

    func reloadFromStore() {
        guard let content = try? store.board(boardID) else { return }
        document.nodes = content.document.nodes
        document.edges = content.document.edges
        item = content.item
        pruneSelection()
        rebuildOutline()
        canvas?.contentChanged()
    }

    func setViewSize(_ size: CGSize) {
        guard size != viewSize else { return }
        viewSize = size
        if !didInitialFit, size.width > 50, size.height > 50 {
            didInitialFit = true
            if needsInitialFit {
                if document.nodes.isEmpty { var c = BoardCamera(); c.center(on: .zero, viewSize: size); camera = c } else { zoomToFit() }
            }
        }
    }

    private func cameraChanged() {
        canvas?.cameraChanged()
        viewportSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.store.saveViewport(self.camera.viewport, for: self.boardID)
        }
        viewportSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func flushViewport() {
        viewportSave?.cancel()
        viewportSave = nil
        store.saveViewport(camera.viewport, for: boardID)
    }

    func flush() {
        canvas?.endEditing()
        flushViewport()
        if let work = indexFlushWork {
            work.cancel()
            indexFlushWork = nil
            store.flushIndex()
        }
    }

    private func scheduleIndexFlush() {
        indexFlushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.indexFlushWork = nil
            self?.store.flushIndex()
        }
        indexFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    func rename(to rawTitle: String) {
        guard !isReadOnly else { return }
        let clean = Validation.cleanTitle(rawTitle)
        guard clean != (item?.title ?? "") else { return }
        do {
            try store.renameItem(boardID, to: clean, source: sourceToken)
            item = store.item(boardID)
        } catch {
            services.report(error)
        }
    }

    // MARK: Lookups (cached; never hit the store per frame)

    func lookupItem(_ id: UUID) -> ItemSummary? {
        if let hit = itemCache[id] { return hit }
        let value = store.item(id)
        itemCache[id] = .some(value)
        return value
    }

    func lookupAttachment(_ id: UUID) -> Attachment? {
        if let hit = attachmentCache[id] { return hit }
        let value = store.attachment(id)
        attachmentCache[id] = .some(value)
        return value
    }

    func thumbnail(_ id: UUID) -> NSImage? {
        if let image = services.thumbnails.cached(id, maxPixel: 480) { return image }
        guard requestedThumbnails.insert(id).inserted, let attachment = lookupAttachment(id) else { return nil }
        Task { [weak self] in
            let image = await self?.services.thumbnails.thumbnail(for: attachment, maxPixel: 480)
            await MainActor.run {
                if image == nil { self?.requestedThumbnails.insert(id) } else { self?.requestedThumbnails.remove(id) }
                self?.canvas?.needsDisplay = true
            }
        }
        return nil
    }

    var resources: BoardRenderResources {
        BoardRenderResources(item: { [weak self] in self?.lookupItem($0) }, attachment: { [weak self] in self?.lookupAttachment($0) }, thumbnail: { [weak self] in self?.thumbnail($0) })
    }

    func node(_ id: UUID) -> BoardNode? { document.nodes.first { $0.id == id } }
    func edge(_ id: UUID) -> BoardEdge? { document.edges.first { $0.id == id } }
    var selectedNodes: [BoardNode] { document.nodes.filter { selection.contains($0.id) } }

    // MARK: The one mutation path

    /// Applies a change to memory and the store and registers its inverse for undo. Every edit goes through here.
    @discardableResult
    func perform(_ raw: BoardChange, _ actionName: String) -> Bool {
        guard !isReadOnly, !raw.isEmpty else { return false }
        var change = raw
        do {
            change.upsertNodes = try change.upsertNodes.map(Validation.sanitizeNode)
            change.upsertEdges = change.upsertEdges.map(Validation.sanitizeEdge)
            let inverse = change.inverse(in: document)
            try store.applyBoardChange(change, to: boardID, source: sourceToken)
            change.apply(to: &document)
            // Each change is its own undo step, whether or not several happen in one event.
            let ownGroup = !undoManager.isUndoing && !undoManager.isRedoing
            if ownGroup { undoManager.beginUndoGrouping() }
            undoManager.registerUndo(withTarget: self) { model in model.perform(inverse, actionName) }
            undoManager.setActionName(actionName)
            if ownGroup { undoManager.endUndoGrouping() }
        } catch {
            services.report(error)
            return false
        }
        pruneSelection()
        rebuildOutline()
        scheduleIndexFlush()
        canvas?.contentChanged()
        return true
    }

    /// Replaces in-memory nodes during a drag without touching the store; the drag commits one change at the end.
    func previewNodes(_ nodes: [BoardNode]) {
        for n in nodes { if let i = document.nodes.firstIndex(where: { $0.id == n.id }) { document.nodes[i] = n } }
        canvas?.needsDisplay = true
    }

    private func pruneSelection() {
        let nodeIDs = Set(document.nodes.map(\.id)), edgeIDs = Set(document.edges.map(\.id))
        if !selection.isSubset(of: nodeIDs) { selection.formIntersection(nodeIDs) }
        if !selectedEdges.isSubset(of: edgeIDs) { selectedEdges.formIntersection(edgeIDs) }
    }

    func select(_ ids: Set<UUID>, edges: Set<UUID> = []) { selection = ids; selectedEdges = edges }

    // MARK: Creating

    var viewCenter: CGPoint { camera.toBoard(CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)) }
    private var nextZ: Int { (document.nodes.map(\.z).max() ?? 0) + 1 }

    /// Finds a spot at or near `origin` that is not exactly on top of another card.
    private func freeOrigin(_ origin: CGPoint) -> CGPoint {
        var p = origin
        while document.nodes.contains(where: { abs($0.x - p.x) < 8 && abs($0.y - p.y) < 8 }) { p.x += 24; p.y += 24 }
        return snapToGrid ? CGPoint(x: BoardGeometry.snap(p.x), y: BoardGeometry.snap(p.y)) : p
    }

    @discardableResult
    func addNode(_ kind: NodeKind, at point: CGPoint? = nil, centered: Bool = true, edit: Bool = true, configure: (inout BoardNode) -> Void = { _ in }) -> UUID? {
        guard !isReadOnly else { return nil }
        let size: CGSize
        switch kind {
        case .sticky: size = CGSize(width: 180, height: 120)
        case .checklist: size = CGSize(width: 220, height: 110)
        case .frame: size = CGSize(width: 420, height: 300)
        case .link, .file, .noteRef: size = CGSize(width: 240, height: 68)
        default: size = CGSize(width: 200, height: 80)
        }
        let anchor = point ?? viewCenter
        let origin = freeOrigin(centered ? CGPoint(x: anchor.x - size.width / 2, y: anchor.y - size.height / 2) : anchor)
        var node = BoardNode(kind: kind, x: origin.x, y: origin.y, width: size.width, height: size.height, z: kind == .frame ? (document.nodes.map(\.z).min() ?? 0) - 1 : nextZ,
                             color: kind == .sticky ? "gold" : "paper")
        if kind == .checklist { node.checklist = [ChecklistEntry(text: "")] }
        configure(&node)
        let name: String
        switch kind {
        case .sticky: name = "Add Sticky Note"
        case .checklist: name = "Add Checklist"
        case .frame: name = "Add Section"
        case .link: name = "Add Link"
        default: name = "Add Card"
        }
        guard perform(BoardChange(upsertNodes: [node]), name) else { return nil }
        select([node.id])
        if edit { canvas?.beginEditing(nodeID: node.id) }
        return node.id
    }

    private static func makeAttachmentNodes(for attachments: [Attachment], at point: CGPoint, startZ: Int, existing: [BoardNode], snap: Bool) -> [BoardNode] {
        var created: [BoardNode] = []
        var cursor = point
        var all = existing
        for a in attachments {
            var node: BoardNode
            switch a.category {
            case .image:
                let w = Double(a.pixelWidth ?? 4), h = Double(a.pixelHeight ?? 3)
                let width = min(280, max(120, w)), height = max(60, min(360, width * h / max(w, 1)))
                node = BoardNode(kind: .image, x: cursor.x, y: cursor.y, width: width, height: height)
            case .video:
                let w = Double(a.pixelWidth ?? 16), h = Double(a.pixelHeight ?? 9)
                node = BoardNode(kind: .media, x: cursor.x, y: cursor.y, width: 280, height: max(100, min(320, 280 * h / max(w, 1))))
            case .audio:
                node = BoardNode(kind: .media, x: cursor.x, y: cursor.y, width: 250, height: 64)
            default:
                node = BoardNode(kind: .file, x: cursor.x, y: cursor.y, width: 250, height: 64)
            }
            node.attachmentID = a.id
            node.z = startZ + created.count
            var p = CGPoint(x: node.x, y: node.y)
            while all.contains(where: { abs($0.x - p.x) < 8 && abs($0.y - p.y) < 8 }) { p.x += 24; p.y += 24 }
            if snap { p = CGPoint(x: BoardGeometry.snap(p.x), y: BoardGeometry.snap(p.y)) }
            node.x = p.x; node.y = p.y
            created.append(node)
            all.append(node)
            cursor.x += 28; cursor.y += 28
        }
        return created
    }

    func nodes(for attachments: [Attachment], at point: CGPoint) {
        guard !isReadOnly else { return }
        let created = Self.makeAttachmentNodes(for: attachments, at: point, startZ: nextZ, existing: document.nodes, snap: snapToGrid)
        guard !created.isEmpty, perform(BoardChange(upsertNodes: created), created.count == 1 ? "Add File" : "Add Files") else { return }
        select(Set(created.map(\.id)))
    }

    /// Turns pasteboard contents into cards at `point` (board coordinates). Used by drop and paste.
    @discardableResult
    func insert(from pasteboard: NSPasteboard, at point: CGPoint) -> Bool {
        guard !isReadOnly else { return false }
        if let data = pasteboard.data(forType: BoardPasteboard.nodes), let clip = try? JSONDecoder().decode(BoardClip.self, from: data), !clip.nodes.isEmpty {
            paste(clip, at: point)
            return true
        }
        if let idString = pasteboard.string(forType: BoardPasteboard.item), let id = UUID(uuidString: idString) {
            return addNoteReference(id, at: point)
        }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            let targetBoardID = boardID
            let services = self.services
            let snap = snapToGrid
            Task { @MainActor [weak self] in
                let imported = await services.importFiles(urls)
                guard !imported.isEmpty else { return }
                if let self, self.canvas?.window != nil {
                    self.nodes(for: imported, at: point)
                } else if let board = try? services.store.board(targetBoardID), board.item.trashedAt == nil {
                    let startZ = (board.document.nodes.map(\.z).max() ?? 0) + 1
                    let created = Self.makeAttachmentNodes(for: imported, at: point, startZ: startZ, existing: board.document.nodes, snap: snap)
                    try? services.store.applyBoardChange(BoardChange(upsertNodes: created), to: targetBoardID)
                    services.store.flushIndex()
                }
            }
            return true
        }
        if let string = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty {
            if let id = ItemLink.itemID(from: string) { return addNoteReference(id, at: point) }
            if !string.contains(where: \.isNewline), !string.contains(" "), let comps = URLComponents(string: string), ["http", "https"].contains(comps.scheme?.lowercased() ?? ""), let link = Validation.safeLink(string) {
                return addNode(.link, at: point, edit: false) { $0.url = link } != nil
            }
            return addNode(.text, at: point, edit: false) { n in
                n.text = String(string.prefix(Limits.maxNodeTextLength))
                n.width = 240
                n.height = min(400, max(80, Double(string.count) / 30 * 18 + 40))
            } != nil
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pasteboard.data(forType: type) {
                var png = data
                if type == .tiff, let rep = NSBitmapImageRep(data: data), let converted = rep.representation(using: .png, properties: [:]) { png = converted }
                if let a = services.importData(png, filename: "Pasted Image.png") { nodes(for: [store.attachment(a.id) ?? a], at: point); return true }
            }
        }
        return false
    }

    @discardableResult
    func addNoteReference(_ id: UUID, at point: CGPoint) -> Bool {
        guard id != boardID, let target = store.item(id), target.trashedAt == nil else {
            services.notice("That item is not available to link.")
            return false
        }
        return addNode(.noteRef, at: point, edit: false) { $0.targetItemID = id; $0.text = target.displayTitle } != nil
    }

    // MARK: Clipboard

    func clip(for ids: Set<UUID>) -> BoardClip {
        BoardClip(nodes: document.nodes.filter { ids.contains($0.id) }, edges: document.edges.filter { ids.contains($0.from) && ids.contains($0.to) })
    }

    func copySelection() {
        canvas?.endEditing()
        guard !selection.isEmpty else { return }
        let clip = clip(for: selection)
        let pb = NSPasteboard.general
        pb.clearContents()
        if let data = try? JSONEncoder().encode(clip) { pb.setData(data, forType: BoardPasteboard.nodes) }
        pb.setString(clip.nodes.map { BoardOutline.title(of: $0, itemTitle: { [weak self] in self?.lookupItem($0)?.displayTitle }) }.joined(separator: "\n"), forType: .string)
    }

    func paste(_ clip: BoardClip, at point: CGPoint?) {
        let bounds = BoardGeometry.bounds(of: clip.nodes)
        var dx = 28.0, dy = 28.0
        if let point { dx = point.x - bounds.midX; dy = point.y - bounds.midY }
        var map: [UUID: UUID] = [:]
        var z = nextZ
        let nodes = clip.nodes.map { original -> BoardNode in
            var n = original
            n.id = UUID(); map[original.id] = n.id
            n.x += dx; n.y += dy
            if n.kind != .frame { n.z = z; z += 1 }
            n.checklist = n.checklist.map { ChecklistEntry(text: $0.text, done: $0.done) }
            return n
        }
        let edges = clip.edges.compactMap { e -> BoardEdge? in
            guard let f = map[e.from], let t = map[e.to] else { return nil }
            return BoardEdge(from: f, to: t, label: e.label, directed: e.directed)
        }
        if perform(BoardChange(upsertNodes: nodes, upsertEdges: edges), nodes.count == 1 ? "Paste Card" : "Paste Cards") { select(Set(nodes.map(\.id))) }
    }

    // MARK: Editing content

    func editableText(for node: BoardNode) -> String {
        switch node.kind {
        case .checklist:
            return ([node.text] + node.checklist.map { ($0.done ? "[x] " : "[ ] ") + $0.text }).joined(separator: "\n")
        case .link:
            return node.url.isEmpty ? node.text : (node.text.isEmpty ? node.url : node.text + "\n" + node.url)
        default: return node.text
        }
    }

    func commitEdit(nodeID: UUID, text raw: String) {
        guard var node = node(nodeID) else { return }
        let before = node
        let text = String(raw.prefix(Limits.maxNodeTextLength))
        switch node.kind {
        case .checklist:
            var lines = text.components(separatedBy: "\n")
            node.text = lines.isEmpty ? "" : lines.removeFirst().trimmingCharacters(in: .whitespaces)
            var entries: [ChecklistEntry] = []
            for (i, line) in lines.enumerated() {
                var t = line.trimmingCharacters(in: .whitespaces)
                var done = false
                for prefix in ["- ", "* "] where t.hasPrefix(prefix) { t.removeFirst(2) }
                let lower = t.lowercased()
                if lower.hasPrefix("[x]") { done = true; t = String(t.dropFirst(3)) } else if lower.hasPrefix("[ ]") { t = String(t.dropFirst(3)) } else if lower.hasPrefix("[]") { t = String(t.dropFirst(2)) }
                t = t.trimmingCharacters(in: .whitespaces)
                if t.isEmpty { continue }
                // Keep entry identity where the position still matches, so toggles and undo stay stable.
                let id = i < before.checklist.count ? before.checklist[i].id : UUID()
                entries.append(ChecklistEntry(id: entries.contains { $0.id == id } ? UUID() : id, text: t, done: done))
            }
            node.checklist = entries
            node.height = max(node.height, BoardGeometry.checklistHeight(node))
        case .link:
            var lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var url = ""
            if let last = lines.last {
                let candidate = last.contains("://") || last.hasPrefix("mailto:") ? last : (last.contains(".") && !last.contains(" ") ? "https://" + last : "")
                if let safe = Validation.safeLink(candidate), !safe.hasPrefix(ItemLink.scheme) { url = safe; lines.removeLast() }
            }
            node.url = url
            node.text = lines.joined(separator: " ")
        default:
            node.text = text
        }
        if node != before { perform(BoardChange(upsertNodes: [node]), "Edit Card") }
    }

    func commitEdgeLabel(edgeID: UUID, label: String) {
        guard var edge = edge(edgeID) else { return }
        let clean = label.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard clean != edge.label else { return }
        edge.label = clean
        perform(BoardChange(upsertEdges: [edge]), "Edit Label")
    }

    func toggleChecklist(nodeID: UUID, index: Int) {
        guard var node = node(nodeID), node.checklist.indices.contains(index) else { return }
        node.checklist[index].done.toggle()
        perform(BoardChange(upsertNodes: [node]), node.checklist[index].done ? "Check Item" : "Uncheck Item")
    }

    func setColor(_ key: String) {
        let nodes = selectedNodes.map { n -> BoardNode in var m = n; m.color = key; return m }
        perform(BoardChange(upsertNodes: nodes), "Change Color")
    }

    @discardableResult
    func connect(_ from: UUID, _ to: UUID, directed: Bool = true) -> UUID? {
        guard from != to, node(from) != nil, node(to) != nil else { return nil }
        let edge = BoardEdge(from: from, to: to, directed: directed)
        return perform(BoardChange(upsertEdges: [edge]), "Connect Cards") ? edge.id : nil
    }

    func nudge(dx: Double, dy: Double) {
        var ids = selection
        for n in selectedNodes where n.kind == .frame { ids.formUnion(BoardGeometry.contents(of: n, in: document.nodes)) }
        let moved = document.nodes.filter { ids.contains($0.id) }.map { n -> BoardNode in var m = n; m.x += dx; m.y += dy; return m }
        perform(BoardChange(upsertNodes: moved), "Move")
    }

    // MARK: Commands

    func run(_ command: BoardCommand) {
        let center = CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)
        switch command {
        case .zoomIn: camera.zoom(by: 1.25, about: center)
        case .zoomOut: camera.zoom(by: 0.8, about: center)
        case .zoomToFit: zoomToFit()
        case .resetZoom: camera.setZoom(1, about: center)
        case .addCard: addNode(.text)
        case .addSticky: addNode(.sticky)
        case .addChecklist: addNode(.checklist)
        case .addSection: addNode(.frame)
        case .addLink: addNode(.link)
        case .editSelected:
            if let id = selection.first, selection.count == 1 { canvas?.beginEditing(nodeID: id) } else if let e = selectedEdges.first { canvas?.beginEditing(edgeID: e) }
        case .connectSelected:
            let ordered = selectionOrder.filter(selection.contains)
            guard ordered.count >= 2 else { services.notice("Select two or more cards to connect them."); return }
            let existing = Set(document.edges.map { "\($0.from)\($0.to)" })
            let edges = zip(ordered, ordered.dropFirst()).filter { !existing.contains("\($0)\($1)") }.map { BoardEdge(from: $0, to: $1) }
            if perform(BoardChange(upsertEdges: edges), "Connect Cards") { selectedEdges = Set(edges.map(\.id)) }
        case .toggleEdgeDirection:
            let edges = document.edges.filter { selectedEdges.contains($0.id) }.map { e -> BoardEdge in var m = e; m.directed.toggle(); return m }
            perform(BoardChange(upsertEdges: edges), "Toggle Arrow")
        case .duplicate:
            canvas?.endEditing()
            guard !isReadOnly, !selection.isEmpty else { return }
            paste(clip(for: selection), at: nil)
        case .delete:
            guard !isReadOnly, !selection.isEmpty || !selectedEdges.isEmpty else { return }
            let count = selection.count + selectedEdges.count
            perform(BoardChange(deleteNodeIDs: Array(selection), deleteEdgeIDs: Array(selectedEdges)), count == 1 ? "Delete" : "Delete \(count) Items")
        case .selectAll: select(Set(document.nodes.map(\.id)))
        case .bringToFront:
            var z = nextZ
            let nodes = BoardGeometry.drawOrder(selectedNodes).map { n -> BoardNode in var m = n; m.z = z; z += 1; return m }
            perform(BoardChange(upsertNodes: nodes), "Bring to Front")
        case .sendToBack:
            var z = (document.nodes.map(\.z).min() ?? 0) - selection.count
            let nodes = BoardGeometry.drawOrder(selectedNodes).map { n -> BoardNode in var m = n; m.z = z; z += 1; return m }
            perform(BoardChange(upsertNodes: nodes), "Send to Back")
        case .alignLeft: align(.left)
        case .alignCenterX: align(.centerX)
        case .alignRight: align(.right)
        case .alignTop: align(.top)
        case .alignCenterY: align(.centerY)
        case .alignBottom: align(.bottom)
        case .distributeH: distribute(.horizontal)
        case .distributeV: distribute(.vertical)
        case .layoutRadial: arrange(.radial)
        case .layoutGrid: arrange(.grid)
        case .layoutFlow: arrange(.flow)
        case .toggleOutline: showOutline.toggle()
        case .toggleMinimap: showMinimap.toggle()
        case .toggleGrid: showGrid.toggle()
        case .toggleSnap: snapToGrid.toggle()
        case .exportPNG: canvas?.endEditing(); export(.png)
        case .exportPDF: canvas?.endEditing(); export(.pdf)
        case .exportJSON: canvas?.endEditing(); export(.json)
        case .exportMarkdown: canvas?.endEditing(); export(.markdown)
        case .noteFromSelection: canvas?.endEditing(); createNote(asTasks: false)
        case .tasksFromSelection: canvas?.endEditing(); createNote(asTasks: true)
        case .focusTitle:
            guard !isReadOnly else { return }
            canvas?.endEditing()
            titleFocusRequest &+= 1
        }
    }

    func isEnabled(_ command: BoardCommand) -> Bool {
        if isReadOnly {
            switch command {
            case .zoomIn, .zoomOut, .zoomToFit, .resetZoom, .selectAll,
                 .toggleOutline, .toggleMinimap, .toggleGrid, .toggleSnap,
                 .exportJSON:
                return true
            case .exportPNG, .exportPDF, .exportMarkdown:
                return !document.nodes.isEmpty
            default:
                return false
            }
        }
        switch command {
        case .duplicate, .bringToFront, .sendToBack: return !selection.isEmpty
        case .delete: return !selection.isEmpty || !selectedEdges.isEmpty
        case .connectSelected, .alignLeft, .alignCenterX, .alignRight, .alignTop, .alignCenterY, .alignBottom: return selection.count >= 2
        case .distributeH, .distributeV: return selection.count >= 3
        case .toggleEdgeDirection: return !selectedEdges.isEmpty
        case .editSelected: return selection.count == 1 || selectedEdges.count == 1
        case .layoutRadial, .layoutGrid, .layoutFlow: return document.nodes.count >= 2
        case .noteFromSelection, .tasksFromSelection, .exportPNG, .exportPDF, .exportMarkdown: return !document.nodes.isEmpty
        default: return true
        }
    }

    func zoomToFit() {
        guard viewSize.width > 1 else { return }
        if document.nodes.isEmpty { var c = BoardCamera(); c.center(on: .zero, viewSize: viewSize); camera = c; return }
        camera = BoardCamera.fitting(BoardGeometry.bounds(of: document.nodes), viewSize: viewSize)
    }

    func center(on nodeID: UUID) {
        guard let n = node(nodeID) else { return }
        var c = camera
        if c.zoom < 0.4 { c.zoom = 0.8 }
        c.center(on: CGPoint(x: n.centerX, y: n.centerY), viewSize: viewSize)
        camera = c
    }

    private func align(_ alignment: BoardLayout.Alignment) {
        guard selection.count >= 2 else { return }
        perform(BoardChange(upsertNodes: BoardLayout.align(selectedNodes, alignment)), "Align")
    }

    private func distribute(_ axis: BoardLayout.Axis) {
        guard selection.count >= 3 else { return }
        perform(BoardChange(upsertNodes: BoardLayout.distribute(selectedNodes, axis)), "Distribute")
    }

    private func arrange(_ kind: BoardLayoutKind) {
        let usingSelection = selection.count > 1
        let nodes = (usingSelection ? selectedNodes : document.nodes).filter { $0.kind != .frame }
        guard nodes.count > 1 else { return }
        let ids = Set(nodes.map(\.id))
        let edges = document.edges.filter { ids.contains($0.from) && ids.contains($0.to) }
        let root = selectionOrder.first { ids.contains($0) }
        let arranged = BoardLayout.arrange(kind, nodes: nodes, edges: edges, rootID: usingSelection ? root : (selection.count == 1 ? selection.first : nil))
        guard perform(BoardChange(upsertNodes: arranged), "\(kind.label) Layout") else { return }
        if !usingSelection { zoomToFit() }
        services.notice("\(kind.label) layout applied to \(arranged.count) cards.", actionTitle: "Undo") { [weak self] in
            guard let self, self.undoManager.canUndo else { return }
            self.undoManager.undo()
            if !usingSelection { self.zoomToFit() }
        }
    }

    private func createNote(asTasks: Bool) {
        let source = selection.isEmpty ? document.nodes : selectedNodes
        guard !source.isEmpty else { return }
        let ids = Set(source.map(\.id))
        let edges = document.edges.filter { ids.contains($0.from) && ids.contains($0.to) }
        let blocks = BoardOutline.blocks(for: source, edges: edges, asTasks: asTasks, itemTitle: { [weak self] in self?.lookupItem($0)?.displayTitle })
        let boardTitle = item?.displayTitle ?? "Board"
        do {
            let note = try store.createNote(in: item?.notebookID, title: asTasks ? "Tasks from \(boardTitle)" : "Notes from \(boardTitle)", blocks: blocks)
            // The original cards stay; a linked card next to them points at the new note.
            let bounds = BoardGeometry.bounds(of: source)
            var ref = BoardNode(kind: .noteRef, x: bounds.maxX + 60, y: bounds.minY, width: 240, height: 68, z: nextZ, text: note.displayTitle, targetItemID: note.id)
            let o = freeOrigin(CGPoint(x: ref.x, y: ref.y)); ref.x = o.x; ref.y = o.y
            perform(BoardChange(upsertNodes: [ref]), asTasks ? "Convert to Tasks" : "Create Note from Selection")
            let open = services.openItem
            services.notice("Created “\(note.displayTitle)” from \(source.count) card\(source.count == 1 ? "" : "s"). The cards are still on the board.", actionTitle: "Open Note") { open(note.id) }
        } catch { services.report(error) }
    }

    // MARK: Activation

    /// Double-click / Return behavior for a card.
    func activate(_ node: BoardNode) {
        switch node.kind {
        case .noteRef:
            if let id = node.targetItemID, let target = lookupItem(id), target.trashedAt == nil { services.openItem(id) }
            else { services.notice("The note this card linked to is no longer available. You can delete the card or keep it as a reminder.") }
        case .media, .image:
            if let id = node.attachmentID, lookupAttachment(id) != nil { services.openPreview(id, from: canvas?.window) } else if !isReadOnly { canvas?.beginEditing(nodeID: node.id) }
        case .file:
            if let id = node.attachmentID, let a = lookupAttachment(id) { services.openExternally(a) }
        case .link:
            if let safe = Validation.safeLink(node.url), let url = URL(string: safe), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
            else if !isReadOnly { canvas?.beginEditing(nodeID: node.id) }
        default:
            if !isReadOnly { canvas?.beginEditing(nodeID: node.id) }
        }
    }

    func accessibilityLabel(for node: BoardNode) -> String {
        let kind: String
        switch node.kind {
        case .text: kind = "Card"
        case .sticky: kind = "Sticky note"
        case .image: kind = "Image"
        case .media: kind = "Media"
        case .noteRef: kind = "Linked note"
        case .link: kind = "Link"
        case .file: kind = "File"
        case .checklist: kind = "Checklist, \(node.checklist.filter(\.done).count) of \(node.checklist.count) done"
        case .frame: kind = "Section"
        }
        let title = BoardOutline.title(of: node, itemTitle: { [weak self] in self?.lookupItem($0)?.displayTitle })
        let links = document.edges.filter { $0.from == node.id || $0.to == node.id }.count
        return "\(kind): \(title)" + (links > 0 ? ", \(links) connection\(links == 1 ? "" : "s")" : "")
    }

    // MARK: Export

    enum ExportFormat { case png, pdf, json, markdown }

    func export(_ format: ExportFormat) {
        let name = Validation.sanitizeFilename(item?.displayTitle ?? "Board")
        let panel = NSSavePanel()
        let selectionOnly = NSButton(checkboxWithTitle: "Selected cards only", target: nil, action: nil)
        switch format {
        case .png: panel.allowedContentTypes = [.png]; panel.nameFieldStringValue = name + ".png"
        case .pdf: panel.allowedContentTypes = [.pdf]; panel.nameFieldStringValue = name + ".pdf"
        case .json: panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = name + ".json"
        case .markdown: panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]; panel.nameFieldStringValue = name + ".md"
        }
        if (format == .png || format == .pdf), !selection.isEmpty {
            selectionOnly.state = .off
            panel.accessoryView = selectionOnly
        }
        panel.message = format == .png || format == .pdf ? "The whole board is exported, including cards outside the current view." : ""
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data: Data
            switch format {
            case .png, .pdf:
                var doc = document
                if selectionOnly.state == .on {
                    doc.nodes = selectedNodes
                    let ids = selection
                    doc.edges = doc.edges.filter { ids.contains($0.from) && ids.contains($0.to) }
                }
                let exporter = BoardExporter(renderer: BoardRenderer(), resources: exportResources())
                guard let rendered = format == .png ? exporter.png(doc) : exporter.pdf(doc) else {
                    throw StorageError("export_failed", "The board could not be rendered. Try exporting fewer cards.")
                }
                data = rendered
            case .json: data = try store.exportBoardJSON(boardID)
            case .markdown:
                data = Data(BoardOutline.markdown(title: item?.title ?? "", doc: document, itemTitle: { [weak self] in self?.lookupItem($0)?.displayTitle }).utf8)
            }
            try data.write(to: url, options: .atomic)
            services.notice("Exported “\(url.lastPathComponent)”.", actionTitle: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        } catch { services.report(error) }
    }

    /// Export loads bounded thumbnails from cache or ImageIO (never decoding full raw bitmaps into RAM).
    func exportResources() -> BoardRenderResources {
        var r = resources
        let thumbnails = services.thumbnails, store = self.store
        r.thumbnail = { id in
            if let hit = thumbnails.cached(id, maxPixel: 480) { return hit }
            guard let a = store.attachment(id), let url = store.resolve(a).url, a.category == .image else { return nil }
            guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 1600]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        return r
    }
}
