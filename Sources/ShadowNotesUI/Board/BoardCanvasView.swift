import SwiftUI
import AppKit
import ShadowNotesCore

struct BoardCanvasRepresentable: NSViewRepresentable {
    let model: BoardModel

    func makeNSView(context: Context) -> BoardCanvasNSView {
        let view = BoardCanvasNSView(model: model)
        model.canvas = view
        return view
    }

    func updateNSView(_ view: BoardCanvasNSView, context: Context) { view.needsDisplay = true }

    static func dismantleNSView(_ view: BoardCanvasNSView, coordinator: ()) {
        view.model.flush()
    }
}

/// Command-Return is a key equivalent on macOS. It does not always reach the
/// text delegate as insertNewline, especially inside a SwiftUI command scene.
private final class BoardTextView: NSTextView {
    var commit: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if !isEditable, [36, 76, 48, 53].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            commit?()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, !hasMarkedText(),
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
           event.keyCode == 36 || event.keyCode == 76, let commit {
            commit()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc func undo(_ sender: Any?) {
        guard !hasMarkedText(), let manager = undoManager, manager.canUndo else { return }
        breakUndoCoalescing()
        manager.undo()
    }

    @objc func redo(_ sender: Any?) {
        guard !hasMarkedText(), let manager = undoManager, manager.canRedo else { return }
        breakUndoCoalescing()
        manager.redo()
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            item.title = undoManager?.undoMenuItemTitle ?? "Undo"
            return !hasMarkedText() && undoManager?.canUndo == true
        case #selector(redo(_:)):
            item.title = undoManager?.redoMenuItemTitle ?? "Redo"
            return !hasMarkedText() && undoManager?.canRedo == true
        default: return super.validateMenuItem(item)
        }
    }
}

/// An AX client resolves a child and queries its attributes in separate calls.
/// Retain each visible child across those calls, including selection changes.
private final class CanvasElement: NSAccessibilityElement {
    var press: (() -> Bool)?
    override func accessibilityPerformPress() -> Bool { press?() ?? false }
}

/// The board canvas: one layer-backed view that draws every card and connection itself and handles all input.
final class BoardCanvasNSView: NSView, NSTextViewDelegate, NSMenuItemValidation {
    let model: BoardModel
    private var accessibleElements: [String: CanvasElement] = [:]

    private enum Drag {
        case none
        case pan(last: CGPoint)
        case move(originals: [UUID: BoardNode], start: CGPoint, primary: UUID, moved: Bool)
        case resize(original: BoardNode, corner: ResizeCorner, moved: Bool)
        case connect(from: UUID)
        case band(start: CGPoint, base: Set<UUID>)
    }

    private var drag = Drag.none
    private var dragStart: (BoardModel.SelectionSnapshot, BoardCamera)?
    private var spaceDown = false { didSet { if spaceDown != oldValue { window?.invalidateCursorRects(for: self) } } }
    private var pendingPoint: CGPoint?
    private var connectionTarget: UUID?
    private var rubberBand: CGRect?
    private var editor: NSTextView?
    private var editorSession: UUID?
    private var checkpoint: DispatchWorkItem?
    private var editorScroll: NSScrollView?
    private var closeDetailsButton: NSButton?
    private(set) var editingNodeID: UUID?
    private(set) var editingEdgeID: UUID?
    private var isCommitting = false
    /// Duration of the most recent `draw(_:)`, for diagnostics.
    private(set) var lastDrawDuration: TimeInterval = 0

    init(model: BoardModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        registerForDraggedTypes([.fileURL, .string, .URL, .png, .tiff, BoardPasteboard.item, BoardPasteboard.nodes])
        setAccessibilityIdentifier("board.canvas")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var undoManager: UndoManager? { model.undoManager }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        model.setViewSize(newSize)
        if editor?.isEditable == false { layoutEditor() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        model.setViewSize(bounds.size)
        applyRequestedFocus()
    }

    func applyRequestedFocus() {
        guard model.needsCanvasFocus, let window, !model.isReadOnly else { return }
        if !window.isKeyWindow { window.initialFirstResponder = self }
        if window.makeFirstResponder(self) { model.needsCanvasFocus = false }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        model.renderer.invalidateCaches()
        needsDisplay = true
    }

    override func resetCursorRects() {
        if spaceDown { addCursorRect(bounds, cursor: .openHand) }
    }

    // MARK: Model callbacks

    func cameraChanged() { needsDisplay = true; layoutEditor() }
    func contentChanged() {
        if editor?.isEditable == false { endEditing() }
        needsDisplay = true
        // Clients may keep the same connection object through label edits, arrow changes and Undo.
        if accessibleElements.keys.contains(where: { $0.hasPrefix("board.edge.") }) {
            let nodes = Dictionary(uniqueKeysWithValues: model.document.nodes.map { ($0.id, $0) })
            for edge in model.document.edges {
                guard let element = accessibleElements["board.edge.\(edge.id.uuidString)"],
                      let a = nodes[edge.from], let b = nodes[edge.to] else { continue }
                let label = connectionLabel(edge, from: a, to: b)
                if element.accessibilityLabel() != label {
                    element.setAccessibilityLabel(label)
                    NSAccessibility.post(element: element, notification: .titleChanged)
                }
            }
        }
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }
    func selectionChanged() {
        if editor?.isEditable == false { endEditing() }
        needsDisplay = true
        for (key, element) in accessibleElements {
            guard let id = UUID(uuidString: String(key.suffix(36))) else { continue }
            element.setAccessibilitySelected(key.hasPrefix("board.node.") ? model.selection.contains(id) : model.selectedEdges.contains(id))
        }
        NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let started = CACurrentMediaTime()
        ctx.setFillColor(Theme.NS.canvas.cgColor)
        ctx.fill(bounds)
        let camera = model.camera
        var state = BoardRenderState()
        state.nodes = model.document.nodes
        state.edges = model.document.edges
        state.selection = model.selection
        state.selectedEdges = model.selectedEdges
        state.editingNodeID = editingNodeID
        state.editingEdgeID = editingEdgeID
        state.zoom = camera.zoom
        state.visibleRect = camera.visibleRect(viewSize: bounds.size)
        state.showGrid = model.showGrid
        state.rubberBand = rubberBand
        if case .connect(let from) = drag, let p = pendingPoint, let node = model.node(from) {
            state.pendingConnection = (node.rect, p)
            state.connectionTargetID = connectionTarget
        }
        ctx.saveGState()
        ctx.scaleBy(x: camera.zoom, y: camera.zoom)
        ctx.translateBy(x: -camera.x, y: -camera.y)
        model.renderer.draw(state, resources: model.resources, in: ctx)
        ctx.restoreGState()
        lastDrawDuration = CACurrentMediaTime() - started
    }

    // MARK: Mouse

    private func viewPoint(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    private func boardPoint(_ event: NSEvent) -> CGPoint { model.camera.toBoard(viewPoint(event)) }

    private func hit(_ p: CGPoint) -> BoardHit {
        BoardGeometry.hitTest(p, nodes: model.document.nodes, edges: model.document.edges, selection: model.selection, zoom: model.camera.zoom)
    }

    override func mouseDown(with event: NSEvent) {
        if editor != nil { endEditing() }
        window?.makeFirstResponder(self)
        dragStart = (model.selectedContent, model.camera)
        let v = viewPoint(event), b = model.camera.toBoard(v)
        let shift = event.modifierFlags.contains(.shift)
        if spaceDown { drag = .pan(last: v); NSCursor.closedHand.set(); return }
        let result = hit(b)
        switch result {
        case .connect(let id):
            guard !model.isReadOnly else { return }
            drag = .connect(from: id); pendingPoint = b; model.isInteracting = true
        case .resize(let id, let corner):
            guard !model.isReadOnly else { return }
            if let node = model.node(id) { drag = .resize(original: node, corner: corner, moved: false); model.isInteracting = true }
        case .checkbox(let id, let index):
            model.select([id])
            if !model.isReadOnly { model.toggleChecklist(nodeID: id, index: index) }
        case .node(let id):
            guard let node = model.node(id) else { return }
            if event.clickCount == 2 { model.select([id]); activateCard(node); return }
            if shift {
                var s = model.selection
                if s.contains(id) { s.remove(id) } else { s.insert(id) }
                model.selection = s
                return
            }
            if !model.selection.contains(id) { model.select([id]) } else { model.selectedEdges = [] }
            guard !model.isReadOnly else { return }
            var ids = model.selection
            for n in model.selectedNodes where n.kind == .frame { ids.formUnion(BoardGeometry.contents(of: n, in: model.document.nodes)) }
            let originals = Dictionary(uniqueKeysWithValues: model.document.nodes.filter { ids.contains($0.id) }.map { ($0.id, $0) })
            drag = .move(originals: originals, start: b, primary: id, moved: false)
            model.isInteracting = true
        case .edge(let id):
            if event.clickCount == 2 {
                model.select([], edges: [id])
                if !model.isReadOnly { beginEditing(edgeID: id) }
                return
            }
            if shift {
                var s = model.selectedEdges
                if s.contains(id) { s.remove(id) } else { s.insert(id) }
                model.selectedEdges = s
            } else { model.select([], edges: [id]) }
        case .none:
            if event.clickCount == 2 {
                if !model.isReadOnly { model.addNode(.text, at: b) }
                return
            }
            if event.modifierFlags.contains(.option) { drag = .pan(last: v); NSCursor.closedHand.set(); return }
            if !shift { model.select([]) }
            drag = .band(start: b, base: shift ? model.selection : [])
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let v = viewPoint(event), b = model.camera.toBoard(v)
        switch drag {
        case .none: break
        case .pan(let last):
            model.camera.pan(byView: CGSize(width: v.x - last.x, height: v.y - last.y))
            drag = .pan(last: v)
        case .move(let originals, let start, let primary, let moved):
            var dx = b.x - start.x, dy = b.y - start.y
            if !moved, hypot(dx, dy) * model.camera.zoom < 3 { return }
            if model.snapToGrid, let p = originals[primary] {
                dx = BoardGeometry.snap(p.x + dx) - p.x
                dy = BoardGeometry.snap(p.y + dy) - p.y
            }
            model.previewNodes(originals.values.map { n in var m = n; m.x += dx; m.y += dy; return m })
            drag = .move(originals: originals, start: start, primary: primary, moved: true)
            autoscroll(toward: v)
        case .resize(let original, let corner, _):
            model.previewNodes([BoardGeometry.resized(original, corner: corner, to: b, snap: model.snapToGrid)])
            drag = .resize(original: original, corner: corner, moved: true)
        case .connect(let from):
            pendingPoint = b
            let candidates = BoardGeometry.drawOrder(model.document.nodes).reversed()
            connectionTarget = candidates.first { $0.id != from && $0.kind != .frame && $0.rect.contains(b) }?.id
                ?? candidates.first { $0.id != from && $0.kind == .frame && $0.rect.contains(b) }?.id
            needsDisplay = true
        case .band(let start, let base):
            let rect = CGRect(x: min(start.x, b.x), y: min(start.y, b.y), width: abs(b.x - start.x), height: abs(b.y - start.y))
            rubberBand = rect
            let inside = model.document.nodes.filter { $0.kind == .frame ? rect.contains($0.rect) : rect.intersects($0.rect) }.map(\.id)
            model.selection = base.union(inside)
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let finished = drag
        drag = .none
        dragStart = nil
        switch finished {
        case .none: break
        case .pan: if spaceDown { NSCursor.openHand.set() } else { NSCursor.arrow.set() }
        case .move(let originals, _, let primary, let moved):
            if !moved {
                // A plain click on one card of a multi-selection narrows the selection to that card.
                if model.selection.count > 1 { model.select([primary]) }
            } else {
                let final = model.document.nodes.filter { originals[$0.id] != nil }
                model.previewNodes(Array(originals.values))   // restore, so the committed change carries a correct inverse
                model.perform(BoardChange(upsertNodes: final), final.count == 1 ? "Move Card" : "Move Cards")
            }
        case .resize(let original, _, let moved):
            if moved, let final = model.node(original.id) {
                model.previewNodes([original])
                model.perform(BoardChange(upsertNodes: [final]), "Resize Card")
            }
        case .connect(let from):
            if let target = connectionTarget, let id = model.connect(from, target) { model.select([], edges: [id]) }
            pendingPoint = nil; connectionTarget = nil
        case .band:
            rubberBand = nil
        }
        model.isInteracting = editor?.isEditable == true
        needsDisplay = true
    }

    /// Keeps a dragged card reachable by panning when the pointer nears an edge.
    private func autoscroll(toward v: CGPoint) {
        let margin: CGFloat = 24
        var dx: CGFloat = 0, dy: CGFloat = 0
        if v.x < margin { dx = 12 } else if v.x > bounds.width - margin { dx = -12 }
        if v.y < margin { dy = 12 } else if v.y > bounds.height - margin { dy = -12 }
        guard dx != 0 || dy != 0 else { return }
        // The next drag event recomputes the board position under the pointer from the moved camera.
        model.camera.pan(byView: CGSize(width: dx, height: dy))
    }

    override func otherMouseDown(with event: NSEvent) {
        dragStart = (model.selectedContent, model.camera)
        drag = .pan(last: viewPoint(event))
        NSCursor.closedHand.set()
    }
    override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func otherMouseUp(with event: NSEvent) { mouseUp(with: event) }

    override func scrollWheel(with event: NSEvent) {
        let precise = event.hasPreciseScrollingDeltas
        if event.modifierFlags.contains(.command) {
            let delta = event.scrollingDeltaY * (precise ? 0.01 : 0.08)
            model.camera.zoom(by: exp(delta), about: viewPoint(event))
        } else {
            let k: CGFloat = precise ? 1 : 12
            var dx = event.scrollingDeltaX * k, dy = event.scrollingDeltaY * k
            if !precise, event.modifierFlags.contains(.shift) { swap(&dx, &dy) }
            model.camera.pan(byView: CGSize(width: dx, height: dy))
        }
    }

    override func magnify(with event: NSEvent) {
        model.camera.zoom(by: 1 + event.magnification, about: viewPoint(event))
    }

    override func smartMagnify(with event: NSEvent) { model.zoomToFit() }

    // MARK: Keyboard

    @discardableResult
    func cancelDrag() -> Bool {
        switch drag {
        case .none: return false
        case .move(let originals, _, _, _): model.previewNodes(Array(originals.values))
        case .resize(let original, _, _): model.previewNodes([original])
        case .pan: NSCursor.arrow.set()
        case .band, .connect: break
        }
        drag = .none
        pendingPoint = nil
        connectionTarget = nil
        rubberBand = nil
        if let (selection, camera) = dragStart {
            model.restoreSelection(selection)
            model.camera = camera
        }
        dragStart = nil
        model.isInteracting = editor?.isEditable == true
        needsDisplay = true
        return true
    }

    override func cancelOperation(_ sender: Any?) {
        if !cancelDrag() { model.select([]) }
    }

    override func keyDown(with event: NSEvent) {
        let command = event.modifierFlags.contains(.command), shift = event.modifierFlags.contains(.shift)
        if event.keyCode == 53 { cancelOperation(self); return }
        if case .none = drag {} else { return }
        switch event.keyCode {
        case 51, 117: model.run(.delete)
        case 123, 124, 125, 126:
            let step = model.snapToGrid ? BoardGeometry.gridSize : (shift ? 1 : 10)
            let dx: Double = event.keyCode == 123 ? -1 : (event.keyCode == 124 ? 1 : 0)
            let dy: Double = event.keyCode == 126 ? -1 : (event.keyCode == 125 ? 1 : 0)
            if model.selection.isEmpty { model.camera.pan(byView: CGSize(width: -dx * 60, height: -dy * 60)) }
            else if event.modifierFlags.contains(.option) { model.resizeSelection(dx: dx * step, dy: dy * step) }
            else { model.nudge(dx: dx * step, dy: dy * step) }
            if let id = model.selectionOrder.last, let current = model.node(id),
               !model.camera.visibleRect(viewSize: bounds.size).intersects(current.rect) { model.center(on: id) }
        case 48: cycleSelection(backward: shift, extending: event.modifierFlags.contains(.option))
        case 36, 76:
            if model.selection.count == 1, let node = model.selectedNodes.first {
                if !model.isReadOnly && Self.isTextEditable(node.kind) && !(node.kind == .link && !node.url.isEmpty && !command) { beginEditing(nodeID: node.id) } else { activateCard(node) }
            } else if !model.isReadOnly, model.selectedEdges.count == 1, let id = model.selectedEdges.first { beginEditing(edgeID: id) }
            else if !model.isReadOnly, model.selection.isEmpty && model.selectedEdges.isEmpty { model.addNode(.text) }
        case 49: spaceDown = true
        default:
            if event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
               event.charactersIgnoringModifiers?.lowercased() == "c" {
                cycleConnection(backward: shift)
                return
            }
            guard command, let key = event.charactersIgnoringModifiers?.lowercased() else { super.keyDown(with: event); return }
            switch key {
            case "d": model.run(.duplicate)
            case "=", "+": model.run(.zoomIn)
            case "-": model.run(.zoomOut)
            case "0": model.run(.resetZoom)
            case "1": model.run(.zoomToFit)
            case "l": model.run(.connectSelected)
            default: super.keyDown(with: event)
            }
        }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 { spaceDown = false }
        super.keyUp(with: event)
    }

    override func resignFirstResponder() -> Bool {
        spaceDown = false
        cancelDrag()
        return super.resignFirstResponder()
    }

    func cycleConnection(backward: Bool) {
        guard case .none = drag else { return }
        endEditing()
        let edges = model.document.edges
        guard !edges.isEmpty else { return }
        let current = edges.firstIndex { model.selectedEdges.contains($0.id) }
        let index = backward
            ? ((current ?? 0) + edges.count - 1) % edges.count
            : ((current ?? -1) + 1) % edges.count
        let edge = edges[index]
        guard let a = model.node(edge.from), let b = model.node(edge.to) else { return }
        window?.makeFirstResponder(self)
        let offset = BoardGeometry.parallelOffsets(for: edges)[edge.id] ?? 0
        let point = BoardGeometry.edgePath(from: a.rect, to: b.rect, offset: offset).labelPoint
        var camera = model.camera
        if camera.zoom < 1 || !bounds.insetBy(dx: 85, dy: 20).contains(camera.toView(point)) {
            camera.zoom = max(1, camera.zoom)
            camera.center(on: point, viewSize: bounds.size)
            model.camera = camera
        }
        model.select([], edges: [edge.id])
        model.services.announce("\(connectionLabel(edge, from: a, to: b)), \(index + 1) of \(edges.count)", .medium)
    }

    private func cycleSelection(backward: Bool, extending: Bool) {
        let ordered = model.readingOrder
        guard !ordered.isEmpty else {
            if backward { window?.selectPreviousKeyView(self) } else { window?.selectNextKeyView(self) }
            return
        }
        var index = backward ? ordered.count - 1 : 0
        if let current = model.selectionOrder.last, let i = ordered.firstIndex(where: { $0.id == current }) {
            let next = i + (backward ? -1 : 1)
            if next < 0 || next >= ordered.count {
                if extending { return }
                // Exit the canvas at its boundary so keyboard focus is never trapped (WCAG 2.1.2).
                model.select([])
                if backward { window?.selectPreviousKeyView(self) } else { window?.selectNextKeyView(self) }
                return
            }
            index = next
        }
        let node = ordered[index]
        model.select(extending ? model.selection.union([node.id]) : [node.id])
        if !model.camera.visibleRect(viewSize: bounds.size).insetBy(dx: 20, dy: 20).contains(node.rect) { model.center(on: node.id) }
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: model.accessibilityLabel(for: node), .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    // MARK: Responder actions (Edit menu)

    @objc func copy(_ sender: Any?) { model.copySelection() }
    @objc func cut(_ sender: Any?) {
        guard !model.isReadOnly else { return }
        let ids = model.selection, revision = model.item?.revision
        guard model.copySelection() else { return }
        guard model.selection == ids, model.item?.revision == revision else {
            model.services.notice("The board or selection changed while copying. No cards were cut.")
            return
        }
        // Removing cards also removes incident connections. Keep unrelated selected edges.
        model.perform(BoardChange(deleteNodeIDs: Array(ids)), "Cut")
    }
    @objc func paste(_ sender: Any?) {
        let mouse = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) } ?? .zero
        let point = bounds.contains(mouse) ? model.camera.toBoard(mouse) : model.viewCenter
        if !model.insert(from: .general, at: point) { NSSound.beep() }
    }
    @objc func delete(_ sender: Any?) { model.run(.delete) }
    override func selectAll(_ sender: Any?) { model.run(.selectAll) }
    @objc func undo(_ sender: Any?) { if model.undoManager.canUndo { model.undoManager.undo() } }
    @objc func redo(_ sender: Any?) { if model.undoManager.canRedo { model.undoManager.redo() } }
    @objc private func runMenuCommand(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let command = BoardCommand(rawValue: raw) { model.run(command) }
    }
    @objc private func setColorFromMenu(_ sender: NSMenuItem) { if let key = sender.representedObject as? String { model.setColor(key) } }
    @objc private func attachmentAction(_ sender: NSMenuItem) {
        guard let (action, id) = sender.representedObject as? (String, UUID), let a = model.lookupAttachment(id) else { return }
        switch action {
        case "open": model.services.openExternally(a)
        case "reveal": model.services.reveal(a)
        case "export": model.services.export(a)
        case "relink": model.services.relink(a)
        case "preview": model.services.openPreview(id, from: window)
        default: break
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            item.title = model.undoManager.canUndo ? model.undoManager.undoMenuItemTitle : "Undo"
            return !model.isReadOnly && model.undoManager.canUndo
        case #selector(redo(_:)):
            item.title = model.undoManager.canRedo ? model.undoManager.redoMenuItemTitle : "Redo"
            return !model.isReadOnly && model.undoManager.canRedo
        case #selector(copy(_:)): return !model.selection.isEmpty
        case #selector(cut(_:)): return !model.isReadOnly && !model.selection.isEmpty
        case #selector(delete(_:)): return model.isEnabled(.delete)
        case #selector(paste(_:)):
            return !model.isReadOnly && NSPasteboard.general.availableType(from: [BoardPasteboard.nodes, .fileURL, .string, .png, .tiff]) != nil
        case #selector(runMenuCommand(_:)):
            if let raw = item.representedObject as? String, let command = BoardCommand(rawValue: raw) { return model.isEnabled(command) }
            return true
        default: return true
        }
    }

    // MARK: Context menu

    override func menu(for event: NSEvent) -> NSMenu? {
        if editor != nil { endEditing() }
        let b = boardPoint(event)
        let menu = NSMenu()
        func add(_ command: BoardCommand, title: String? = nil) {
            let item = NSMenuItem(title: title ?? command.title, action: #selector(runMenuCommand(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = command.rawValue
            menu.addItem(item)
        }
        switch hit(b) {
        case .node(let id), .checkbox(let id, _), .resize(let id, _), .connect(let id):
            if !model.selection.contains(id) { model.select([id]) }
            if model.selection.count == 1, let node = model.node(id) {
                if Self.isTextEditable(node.kind) { add(.editSelected, title: node.kind == .checklist ? "Edit Items" : "Edit Text") }
                if let attachmentID = node.attachmentID, let a = model.lookupAttachment(attachmentID) {
                    for (title, action) in [("Preview", "preview"), ("Open in Default App", "open"), ("Show in Finder", "reveal"), ("Export a Copy…", "export")] + (a.storage == .linked ? [("Relink…", "relink")] : []) {
                        let item = NSMenuItem(title: title, action: #selector(attachmentAction(_:)), keyEquivalent: "")
                        item.target = self; item.representedObject = (action, attachmentID)
                        menu.addItem(item)
                    }
                }
                menu.addItem(.separator())
            }
            let colors = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
            colors.submenu = NSMenu()
            for key in BoardPalette.keys {
                let item = NSMenuItem(title: BoardPalette.label(key), action: #selector(setColorFromMenu(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = key
                item.image = Self.swatch(key)
                colors.submenu?.addItem(item)
            }
            menu.addItem(colors)
            add(.duplicate); add(.bringToFront); add(.sendToBack)
            if model.selection.count >= 2 {
                menu.addItem(.separator())
                add(.connectSelected)
                let arrange = NSMenuItem(title: "Align", action: nil, keyEquivalent: "")
                arrange.submenu = NSMenu()
                for c in [BoardCommand.alignLeft, .alignCenterX, .alignRight, .alignTop, .alignCenterY, .alignBottom, .distributeH, .distributeV] {
                    let item = NSMenuItem(title: c.title, action: #selector(runMenuCommand(_:)), keyEquivalent: "")
                    item.target = self; item.representedObject = c.rawValue
                    arrange.submenu?.addItem(item)
                }
                menu.addItem(arrange)
            }
            menu.addItem(.separator())
            add(.noteFromSelection); add(.tasksFromSelection)
            menu.addItem(.separator())
            add(.delete)
        case .edge(let id):
            if !model.selectedEdges.contains(id) { model.select([], edges: [id]) }
            add(.editSelected, title: "Edit Label")
            add(.toggleEdgeDirection, title: model.edge(id)?.directed == true ? "Remove Arrow" : "Add Arrow")
            menu.addItem(.separator())
            add(.delete, title: "Delete Connection")
        case .none:
            contextPoint = b
            for (title, kind) in [("Add Card", NodeKind.text), ("Add Sticky Note", .sticky), ("Add Checklist", .checklist), ("Add Section", .frame), ("Add Link", .link)] {
                let item = NSMenuItem(title: title, action: #selector(addAtContextPoint(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = kind.rawValue
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let paste = NSMenuItem(title: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
            paste.target = self
            menu.addItem(paste)
            add(.selectAll); add(.zoomToFit)
        }
        return menu
    }

    private var contextPoint: CGPoint?
    @objc private func addAtContextPoint(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let kind = NodeKind(rawValue: raw) else { return }
        model.addNode(kind, at: contextPoint)
    }

    static func swatch(_ key: String) -> NSImage {
        NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
            let style = Theme.cardStyle(key)
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3)
            style.fill.setFill(); path.fill()
            style.stroke.setStroke(); path.stroke()
            return true
        }
    }

    // MARK: Drag and drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { model.isReadOnly ? [] : .copy }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { model.isReadOnly ? [] : .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard !model.isReadOnly else { return false }
        let point = model.camera.toBoard(convert(sender.draggingLocation, from: nil))
        window?.makeFirstResponder(self)
        return model.insert(from: sender.draggingPasteboard, at: point)
    }

    // MARK: In-place text editing

    static func isTextEditable(_ kind: NodeKind) -> Bool { kind != .noteRef }

    private static func isSingleLine(_ kind: NodeKind) -> Bool { [.frame, .image, .media, .file].contains(kind) }

    private func readOnlyDetails(for node: BoardNode) -> String? {
        guard model.isReadOnly else { return nil }
        switch node.kind {
        case .text, .sticky, .frame: return node.text
        case .checklist:
            let rows = node.checklist.map { entry in
                let state = entry.done ? "Checked" : "Unchecked"
                return "\(state): \(entry.text.isEmpty ? "Untitled item" : entry.text)"
            }
            return ([node.text] + rows).filter { !$0.isEmpty }.joined(separator: "\n")
        default: return nil // Preserve opening links, files, media and referenced notes.
        }
    }

    private func activateCard(_ node: BoardNode) {
        guard let details = readOnlyDetails(for: node) else { model.activate(node); return }
        endEditing()
        // No edit target, draft or undo transaction. The reader stays independent of board zoom.
        installEditor(text: details.isEmpty ? "Empty card" : details, fontSize: Theme.Font.bodySize,
                      weight: .regular, background: Theme.NS.paper, textColor: Theme.NS.ink, readOnly: true)
    }

    @objc private func closeCardDetails(_ sender: NSButton) {
        guard sender === closeDetailsButton else { return }
        endEditing()
        window?.makeFirstResponder(self)
    }

    func beginEditing(nodeID: UUID) {
        guard !model.isReadOnly, let node = model.node(nodeID), Self.isTextEditable(node.kind) else { return }
        endEditing()
        model.select([nodeID])
        editingNodeID = nodeID
        let style = Theme.cardStyle(node.color)
        let fill = node.kind == .frame || node.kind == .image || node.kind == .media ? Theme.NS.card : style.fill
        installEditor(text: model.editableText(for: node), fontSize: node.kind == .sticky ? 14 : 13, weight: node.kind == .sticky ? .medium : (node.kind == .frame ? .semibold : .regular),
                      background: fill, textColor: node.kind == .frame || node.kind == .image || node.kind == .media ? Theme.NS.ink : style.text)
        editor?.setAccessibilityLabel(node.kind == .checklist ? "Checklist: first line is the title, then one item per line" : "Card text")
    }

    func beginEditing(edgeID: UUID) {
        guard !model.isReadOnly, let edge = model.edge(edgeID) else { return }
        endEditing()
        editingEdgeID = edgeID
        installEditor(text: edge.label, fontSize: 11, weight: .medium, background: Theme.NS.card, textColor: Theme.NS.ink)
        editor?.setAccessibilityLabel("Connection label")
    }

    private func installEditor(text: String, fontSize: CGFloat, weight: NSFont.Weight, background: NSColor, textColor: NSColor,
                               readOnly: Bool = false) {
        let zoom = readOnly ? 1 : model.camera.zoom
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = readOnly
        scroll.drawsBackground = true
        scroll.backgroundColor = background
        scroll.borderType = .noBorder
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6
        scroll.layer?.borderWidth = 2
        scroll.layer?.borderColor = Theme.NS.accent.cgColor
        let tv = BoardTextView()
        tv.commit = { [weak self] in self?.endEditing() }
        tv.isRichText = false
        tv.allowsUndo = !readOnly
        if readOnly {
            tv.isEditable = false
            tv.isSelectable = true
            tv.setAccessibilityLabel("Card details, read-only")
            tv.setAccessibilityHelp("Press Escape to return to the board.")
            let close = NSButton(title: "Close Details", target: self, action: #selector(closeCardDetails(_:)))
            close.sizeToFit()
            addSubview(close)
            closeDetailsButton = close
        }
        tv.font = .systemFont(ofSize: max(9, fontSize * zoom), weight: weight)
        tv.textColor = textColor
        tv.insertionPointColor = Theme.NS.accent
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: max(2, 6 * zoom), height: max(2, 7 * zoom))
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.string = text
        tv.delegate = self
        tv.isAutomaticQuoteSubstitutionEnabled = false
        editorUndoManager = UndoManager()
        editorSession = nil
        scroll.documentView = tv
        addSubview(scroll)
        editor = tv; editorScroll = scroll
        layoutEditor()
        model.isInteracting = !readOnly
        window?.makeFirstResponder(tv)
        if readOnly { tv.setSelectedRange(NSRange(location: 0, length: 0)) }
        else { tv.selectAll(nil) }
        needsDisplay = true
    }

    private func layoutEditor() {
        guard let scroll = editorScroll else { return }
        let camera = model.camera
        if let close = closeDetailsButton {
            let panel = bounds.insetBy(dx: min(12, bounds.width / 4), dy: min(12, bounds.height / 4))
            close.setFrameOrigin(NSPoint(x: panel.maxX - close.frame.width, y: panel.minY))
            scroll.frame = CGRect(x: panel.minX, y: close.frame.maxY + 4, width: panel.width,
                                  height: max(0, panel.maxY - close.frame.maxY - 4))
        } else if let id = editingNodeID, let node = model.node(id) {
            var rect = camera.toView(node.rect)
            if node.kind == .frame { rect.size.height = max(26, 30 * camera.zoom) }
            if node.kind == .image || node.kind == .media || node.kind == .file { rect = CGRect(x: rect.minX, y: rect.maxY - max(26, 28 * camera.zoom), width: rect.width, height: max(26, 28 * camera.zoom)) }
            rect.size.width = max(rect.width, 120); rect.size.height = max(rect.height, 26)
            scroll.frame = rect
        } else if let id = editingEdgeID, let edge = model.edge(id), let a = model.node(edge.from), let b = model.node(edge.to) {
            let offsets = BoardGeometry.parallelOffsets(for: model.document.edges)
            let p = camera.toView(BoardGeometry.edgePath(from: a.rect, to: b.rect, offset: offsets[id] ?? 0).labelPoint)
            scroll.frame = CGRect(x: p.x - 80, y: p.y - 14, width: 160, height: 28)
        }
        editor?.frame.size.width = scroll.contentSize.width
    }

    /// Commits the text being edited (if any) and removes the editor.
    func endEditing() {
        guard let tv = editor, !isCommitting else { return }
        isCommitting = true
        checkpoint?.cancel()
        checkpoint = nil
        let session = editorSession
        editorSession = nil
        let text = tv.string
        let nodeID = editingNodeID, edgeID = editingEdgeID
        editor = nil; editingNodeID = nil; editingEdgeID = nil
        let hadFocus = window?.firstResponder === tv
        tv.delegate = nil
        closeDetailsButton?.removeFromSuperview()
        closeDetailsButton = nil
        editorScroll?.removeFromSuperview()
        editorScroll = nil
        if let nodeID { model.commitEdit(nodeID: nodeID, text: text, session: session) }
        if let edgeID { model.commitEdgeLabel(edgeID: edgeID, label: text, session: session) }
        if hadFocus { window?.makeFirstResponder(self) }
        isCommitting = false
        if case .none = drag { model.isInteracting = false }
        needsDisplay = true
    }

    func textDidEndEditing(_ notification: Notification) { endEditing() }

    func textDidChange(_ notification: Notification) {
        guard let editor, editor.isEditable, notification.object as? NSTextView === editor,
              !editor.hasMarkedText(), checkpoint == nil else { return }
        // Throttle instead of postponing indefinitely during continuous typing.
        let work = DispatchWorkItem { [weak self, weak editor] in
            guard let self, let editor, self.editor === editor else { return }
            self.checkpoint = nil
            guard !editor.hasMarkedText() else { return }
            let draft = self.model.textDraft(editor.string, session: self.editorSession ?? UUID())
            self.editorSession = draft.id
            do {
                try self.model.store.checkpointDraft(draft.id, noteID: draft.boardID, title: draft.title, blocks: draft.blocks)
            } catch { self.model.services.report(error) }
        }
        checkpoint = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// Typing gets its own undo stack while the editor is open; the finished edit lands on the board's stack as one step.
    private var editorUndoManager = UndoManager()
    func undoManager(for view: NSTextView) -> UndoManager? { editorUndoManager }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.insertTab(_:)):
            endEditing(); return true
        case #selector(NSResponder.insertNewline(_:)):
            let single = editingEdgeID != nil || editingNodeID.flatMap { model.node($0) }.map { Self.isSingleLine($0.kind) } ?? false
            if single || NSApp.currentEvent?.modifierFlags.contains(.command) == true { endEditing(); return true }
            return false
        default: return false
        }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityRoleDescription() -> String? { "board canvas" }
    override func accessibilityLabel() -> String? {
        let n = model.document.nodes.count, e = model.document.edges.count
        return "\(model.item?.displayTitle ?? "Board"), \(n) card\(n == 1 ? "" : "s"), \(e) connection\(e == 1 ? "" : "s")"
    }
    override func accessibilityHelp() -> String? {
        let navigation = "Tab moves between cards. C and Shift-C select the next and previous connections."
        if model.isReadOnly { return navigation + " This board is in the Trash and is read-only. Return reads or opens a card. Escape closes card details." }
        return navigation + " Option-Tab extends the selection. Command-L connects selected cards. Return edits or opens. Arrows move cards, Option-arrows resize. Escape cancels a drag."
    }

    private func connectionLabel(_ edge: BoardEdge, from a: BoardNode, to b: BoardNode) -> String {
        let from = BoardOutline.title(of: a, itemTitle: model.linkedTitle)
        let to = BoardOutline.title(of: b, itemTitle: model.linkedTitle)
        let relation = edge.directed ? "Connection from \(from) to \(to)" : "Connection between \(from) and \(to)"
        let label = edge.label.isEmpty ? "" : ", labeled \(edge.label)"
        return relation + label + (edge.directed ? ", arrow" : ", no arrow")
    }

    override func accessibilityChildren() -> [Any]? {
        guard let window else { return [] }
        let camera = model.camera
        let visibleRect = camera.visibleRect(viewSize: bounds.size)
        let visible = BoardGeometry.visibleNodes(model.document.nodes, in: visibleRect, margin: 0)
            .sorted { ($0.y, $0.x, $0.z, $0.id.uuidString) < ($1.y, $1.x, $1.z, $1.id.uuidString) }
        let byID = Dictionary(model.document.nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var current: [String: CanvasElement] = [:]
        func child(_ key: String, label: String, frame: NSRect) -> CanvasElement {
            let element = accessibleElements[key] ?? CanvasElement()
            element.setAccessibilityElement(true)
            element.setAccessibilityParent(self)
            element.setAccessibilityRole(.button)
            element.setAccessibilityIdentifier(key)
            element.setAccessibilityLabel(label)
            element.setAccessibilityFrame(frame)
            element.setAccessibilityEnabled(true)
            current[key] = element
            return element
        }
        var elements: [NSAccessibilityElement] = visible.enumerated().compactMap { index, node -> NSAccessibilityElement? in
            // Keep selected cards reachable even when Fit puts hundreds of cards on screen.
            guard index < 300 || model.selection.contains(node.id) else { return nil }
            let frame = window.convertToScreen(convert(camera.toView(node.rect), to: nil))
            let element = child("board.node.\(node.id.uuidString)", label: model.accessibilityLabel(for: node), frame: frame)
            let details = readOnlyDetails(for: node)
            element.setAccessibilityValue(details)
            element.setAccessibilityRoleDescription(node.kind == .frame ? "section" : "card")
            element.setAccessibilitySelected(model.selection.contains(node.id))
            let id = node.id
            element.press = { [weak self] in
                guard let self, self.model.node(id) != nil else { return false }
                self.window?.makeFirstResponder(self)
                self.model.select([id])
                return true
            }
            element.setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "Select") { [weak self] in self?.model.select([id]); return true },
                NSAccessibilityCustomAction(name: details != nil ? "Read card" : (model.isReadOnly ? "Open" : "Open or edit")) { [weak self] in
                    guard let self, let n = self.model.node(id) else { return false }
                    self.model.select([id]); self.activateCard(n); return true
                },
            ])
            return element
        }
        let offsets = BoardGeometry.parallelOffsets(for: model.document.edges)
        var edgeCount = 0
        for edge in model.document.edges {
            guard edgeCount < 150 || (model.selectedEdges.count == 1 && model.selectedEdges.contains(edge.id)),
                  let a = byID[edge.from], let b = byID[edge.to] else { continue }
            let path = BoardGeometry.edgePath(from: a.rect, to: b.rect, offset: offsets[edge.id] ?? 0)
            guard path.bounds.insetBy(dx: -1, dy: -1).intersects(visibleRect) else { continue }
            edgeCount += 1
            let viewRect = camera.toView(path.bounds).insetBy(dx: -6, dy: -6)
            let frame = window.convertToScreen(convert(viewRect, to: nil))
            let label = connectionLabel(edge, from: a, to: b)
            let element = child("board.edge.\(edge.id.uuidString)", label: label, frame: frame)
            element.setAccessibilityRoleDescription("connection")
            element.setAccessibilitySelected(model.selectedEdges.contains(edge.id))
            let edgeID = edge.id
            element.press = { [weak self] in
                guard let self, self.model.edge(edgeID) != nil else { return false }
                self.window?.makeFirstResponder(self)
                self.model.select([], edges: [edgeID])
                return true
            }
            var actions = [NSAccessibilityCustomAction(name: "Select") { [weak element] in
                element?.accessibilityPerformPress() ?? false
            }]
            if !model.isReadOnly {
                actions.append(NSAccessibilityCustomAction(name: "Edit label") { [weak self] in
                    guard let self, !self.model.isReadOnly, self.model.edge(edgeID) != nil else { return false }
                    self.model.select([], edges: [edgeID]); self.beginEditing(edgeID: edgeID); return true
                })
            }
            element.setAccessibilityCustomActions(actions)
            elements.append(element)
        }
        accessibleElements = current
        if let editor, let closeDetailsButton { return [editor, closeDetailsButton] + elements.map { $0 as Any } }
        if let editor { return [editor] + elements.map { $0 as Any } }
        return elements
    }

    override func accessibilitySelectedChildren() -> [Any]? {
        accessibilityChildren()?.compactMap { $0 as? NSAccessibilityElement }.filter { $0.isAccessibilitySelected() }
    }
}
