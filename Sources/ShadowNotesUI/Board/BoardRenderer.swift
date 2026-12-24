import AppKit
import ShadowNotesCore
import ShadowNotesMedia

/// Everything the renderer needs to look up while drawing. All closures must be cheap (cached by the caller).
struct BoardRenderResources {
    var item: (UUID) -> ItemSummary? = { _ in nil }
    var attachment: (UUID) -> Attachment? = { _ in nil }
    var thumbnail: (UUID) -> NSImage? = { _ in nil }
}

struct BoardRenderState {
    var nodes: [BoardNode] = []
    var edges: [BoardEdge] = []
    var selection: Set<UUID> = []
    var selectedEdges: Set<UUID> = []
    var editingNodeID: UUID?
    var editingEdgeID: UUID?
    var zoom: Double = 1
    var visibleRect: CGRect = .zero
    var showGrid = true
    var isExport = false
    /// Edge being dragged out from a node: source rect and current pointer position.
    var pendingConnection: (from: CGRect, to: CGPoint)?
    var connectionTargetID: UUID?
    var rubberBand: CGRect?
}

/// Draws a board with Core Graphics. The same code renders the live canvas and PNG/PDF exports.
/// The context must already be in board coordinates (translated and scaled) and flipped (y grows downward).
@MainActor
final class BoardRenderer {
    private struct TextLayout { var signature: Int; var lines: [(line: CTLine, x: CGFloat, baseline: CGFloat)] }
    private struct ResolvedStyle { var fill: CGColor; var stroke: CGColor; var text: CGColor; var style: Theme.CardStyle }
    private var layoutCache: [UUID: TextLayout] = [:]
    private var symbolCache: [String: NSImage] = [:]
    private var styleCache: [String: ResolvedStyle] = [:]
    // Derived data that only changes when the cards or connections change, not on every pan/zoom frame.
    private var cachedNodes: [BoardNode] = [], ordered: [BoardNode] = [], byID: [UUID: BoardNode] = [:]
    private var cachedEdges: [BoardEdge] = [], offsets: [UUID: Double] = [:]
    // A padded neighborhood amortizes culling over small trackpad movements.
    // Keep document order for overlapping nodes and parallel edges.
    private var neighborhood = CGRect.null
    private var nearbyNodes: [BoardNode] = []
    private var nearbyEdges: [BoardEdge] = []
    private var appearanceName = ""
    private(set) var lastDrawnNodeCount = 0

    func invalidateCaches() { layoutCache.removeAll(); symbolCache.removeAll(); styleCache.removeAll(); labelCache.removeAll() }

    private var tinyBatches: [String: [CGRect]] = [:]

    private func flushTinyBatches(_ ctx: CGContext) {
        guard !tinyBatches.isEmpty else { return }
        for (key, rects) in tinyBatches {
            switch key {
            case "\u{1}selected": ctx.setFillColor(Theme.NS.accent.cgColor)
            case "\u{1}frame": ctx.setFillColor(Theme.NS.tertiaryInk.withAlphaComponent(0.18).cgColor)
            default: ctx.setFillColor(resolved(key).stroke)
            }
            ctx.fill(rects)
        }
        tinyBatches.removeAll(keepingCapacity: true)
    }

    private func resolved(_ key: String) -> ResolvedStyle {
        if let hit = styleCache[key] { return hit }
        let style = Theme.cardStyle(key)
        let r = ResolvedStyle(fill: style.fill.cgColor, stroke: style.stroke.cgColor, text: style.text.cgColor, style: style)
        styleCache[key] = r
        return r
    }

    /// Seconds spent in each phase of the last draw (grid and cache preparation, connections, cards), for diagnostics.
    private(set) var lastPhaseTimes: (prepare: Double, edges: Double, nodes: Double) = (0, 0, 0)

    func draw(_ state: BoardRenderState, resources: BoardRenderResources, in ctx: CGContext) {
        let tStart = CACurrentMediaTime()
        let zoom = state.zoom
        if state.showGrid && !state.isExport { drawGrid(in: state.visibleRect, zoom: zoom, ctx: ctx) }

        // Colors are resolved once per frame for the appearance being drawn into.
        styleCache.removeAll(keepingCapacity: true)
        appearanceName = NSAppearance.currentDrawing().name.rawValue
        if state.nodes != cachedNodes {
            neighborhood = .null
            cachedNodes = state.nodes
            ordered = BoardGeometry.drawOrder(state.nodes)
            byID = Dictionary(state.nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            if layoutCache.count > state.nodes.count + 500 { layoutCache.removeAll(keepingCapacity: true) }
        }
        if state.edges != cachedEdges {
            neighborhood = .null
            cachedEdges = state.edges
            offsets = BoardGeometry.parallelOffsets(for: state.edges)
        }
        if neighborhood.isNull || !neighborhood.contains(state.visibleRect) ||
            neighborhood.width > 5 * max(1, state.visibleRect.width) {
            neighborhood = state.visibleRect.insetBy(dx: -state.visibleRect.width / 2, dy: -state.visibleRect.height / 2)
            nearbyNodes = BoardGeometry.visibleNodes(ordered, in: neighborhood)
            let bounds = neighborhood.insetBy(dx: -60, dy: -60)
            nearbyEdges = state.edges.filter { edge in
                guard let a = byID[edge.from], let b = byID[edge.to] else { return false }
                let reach = abs(offsets[edge.id] ?? 0) * 2 + 2
                return a.rect.union(b.rect).insetBy(dx: -reach, dy: -reach).intersects(bounds)
            }
        }
        let visible = BoardGeometry.visibleNodes(nearbyNodes, in: state.visibleRect)
        lastDrawnNodeCount = visible.count

        let t0 = CACurrentMediaTime()
        for node in visible where node.kind == .frame { drawNode(node, state: state, resources: resources, ctx: ctx) }
        flushTinyBatches(ctx)
        let t1 = CACurrentMediaTime()
        drawEdges(state, byID: byID, ctx: ctx)
        let t2 = CACurrentMediaTime()
        for node in visible where node.kind != .frame { drawNode(node, state: state, resources: resources, ctx: ctx) }
        flushTinyBatches(ctx)
        lastPhaseTimes = (prepare: t0 - tStart, edges: t2 - t1, nodes: CACurrentMediaTime() - t2)

        guard !state.isExport else { return }
        if let pending = state.pendingConnection {
            let start = BoardGeometry.borderPoint(of: pending.from, toward: pending.to)
            ctx.setStrokeColor(Theme.NS.accent.cgColor)
            ctx.setLineWidth(2 / zoom)
            ctx.setLineDash(phase: 0, lengths: [6 / zoom, 4 / zoom])
            ctx.move(to: start); ctx.addLine(to: pending.to); ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
            if let target = state.connectionTargetID, let n = byID[target] {
                ctx.addPath(CGPath(roundedRect: n.rect.insetBy(dx: -4 / zoom, dy: -4 / zoom), cornerWidth: 10, cornerHeight: 10, transform: nil))
                ctx.strokePath()
            }
        }
        if state.selection.count == 1, let id = state.selection.first, let node = byID[id], state.editingNodeID != id {
            drawHandles(for: node, zoom: zoom, ctx: ctx)
        }
        if let band = state.rubberBand {
            ctx.setFillColor(Theme.NS.accent.withAlphaComponent(0.10).cgColor)
            ctx.fill(band)
            ctx.setStrokeColor(Theme.NS.accent.withAlphaComponent(0.8).cgColor)
            ctx.setLineWidth(1 / zoom)
            ctx.stroke(band)
        }
    }

    // MARK: Grid

    private func drawGrid(in rect: CGRect, zoom: Double, ctx: CGContext) {
        var spacing = BoardGeometry.gridSize
        while spacing * zoom < 14 { spacing *= 2 }
        let dot = 1.6 / zoom
        let x0 = (rect.minX / spacing).rounded(.down) * spacing, y0 = (rect.minY / spacing).rounded(.down) * spacing
        var rects: [CGRect] = []
        rects.reserveCapacity(Int((rect.width / spacing + 2) * (rect.height / spacing + 2)))
        var y = y0
        while y <= rect.maxY {
            var x = x0
            while x <= rect.maxX { rects.append(CGRect(x: x - dot / 2, y: y - dot / 2, width: dot, height: dot)); x += spacing }
            y += spacing
        }
        ctx.setFillColor(Theme.NS.canvasDot.cgColor)
        ctx.fill(rects)
    }

    // MARK: Edges

    private func drawEdges(_ state: BoardRenderState, byID: [UUID: BoardNode], ctx: CGContext) {
        let zoom = state.zoom
        let cull = state.visibleRect.insetBy(dx: -60, dy: -60)
        let ink = Theme.NS.secondaryInk.cgColor, accent = Theme.NS.accent.cgColor
        // Far zoomed out, connections are hairlines: batch them into one stroke and skip arrowheads and labels.
        let simplified = zoom < 0.2 && !state.isExport
        var batched = 0
        // Butt caps: round caps make batched hairlines roughly eight times slower to rasterize, and arrowheads cover the ends anyway.
        ctx.setLineCap(.butt)
        for edge in nearbyEdges {
            guard let a = byID[edge.from], let b = byID[edge.to] else { continue }
            let offset = offsets[edge.id] ?? 0
            let reach = abs(offset) * 2 + 2
            guard a.rect.union(b.rect).insetBy(dx: -reach, dy: -reach).intersects(cull) else { continue }
            let selected = state.selectedEdges.contains(edge.id) && !state.isExport
            if simplified && !selected {
                ctx.move(to: CGPoint(x: a.centerX, y: a.centerY)); ctx.addLine(to: CGPoint(x: b.centerX, y: b.centerY))
                batched += 1
                // Very large paths rasterize disproportionately slowly; stroke in modest batches.
                if batched >= 512 { strokeBatch(ink, zoom: zoom, ctx: ctx); batched = 0 }
                continue
            }
            let path = BoardGeometry.edgePath(from: a.rect, to: b.rect, offset: offset)
            guard path.bounds.insetBy(dx: -1, dy: -1).intersects(cull) else { continue }
            if batched > 0 { strokeBatch(ink, zoom: zoom, ctx: ctx); batched = 0 }
            let color = selected ? accent : ink
            ctx.setStrokeColor(color)
            ctx.setLineWidth(max(selected ? 2.6 : 1.6, 1 / zoom))
            ctx.move(to: path.start)
            if let c = path.control { ctx.addQuadCurve(to: path.end, control: c) } else { ctx.addLine(to: path.end) }
            ctx.strokePath()
            if edge.directed {
                let angle = path.endAngle, size = max(10.0, 6 / zoom)
                ctx.setFillColor(color)
                ctx.move(to: path.end)
                ctx.addLine(to: CGPoint(x: path.end.x - cos(angle - 0.42) * size, y: path.end.y - sin(angle - 0.42) * size))
                ctx.addLine(to: CGPoint(x: path.end.x - cos(angle + 0.42) * size, y: path.end.y - sin(angle + 0.42) * size))
                ctx.closePath(); ctx.fillPath()
            }
            if !edge.label.isEmpty, state.editingEdgeID != edge.id, 11 * zoom >= 4.5 {
                let label = edgeLabel(edge, selected: selected)
                let p = path.labelPoint
                let box = CGRect(x: p.x - label.width / 2 - 5, y: p.y - 9, width: label.width + 10, height: 18)
                ctx.setFillColor(Theme.NS.canvas.cgColor)
                ctx.addPath(CGPath(roundedRect: box, cornerWidth: 5, cornerHeight: 5, transform: nil)); ctx.fillPath()
                ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                ctx.textPosition = CGPoint(x: box.minX + 5, y: box.minY + 13)
                CTLineDraw(label.line, ctx)
            }
        }
        if batched > 0 { strokeBatch(ink, zoom: zoom, ctx: ctx) }
    }

    private var labelCache: [UUID: (signature: Int, line: CTLine, width: CGFloat)] = [:]

    private func edgeLabel(_ edge: BoardEdge, selected: Bool) -> (line: CTLine, width: CGFloat) {
        var hasher = Hasher()
        hasher.combine(edge.label); hasher.combine(selected); hasher.combine(appearanceName)
        let signature = hasher.finalize()
        if let hit = labelCache[edge.id], hit.signature == signature { return (hit.line, hit.width) }
        let color = (selected ? Theme.NS.accent : Theme.NS.secondaryInk).cgColor
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: edge.label, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        if labelCache.count > 4000 { labelCache.removeAll(keepingCapacity: true) }
        labelCache[edge.id] = (signature, line, width)
        return (line, width)
    }

    private func strokeBatch(_ color: CGColor, zoom: Double, ctx: CGContext) {
        ctx.setStrokeColor(color)
        ctx.setLineWidth(1 / zoom)
        ctx.strokePath()
    }

    // MARK: Nodes

    private func drawNode(_ node: BoardNode, state: BoardRenderState, resources: BoardRenderResources, ctx: CGContext) {
        let zoom = state.zoom
        let rect = node.rect
        let colors = resolved(node.color)
        let style = colors.style
        let selected = state.selection.contains(node.id) && !state.isExport
        let tiny = rect.width * zoom < 7 || rect.height * zoom < 5
        if tiny {
            // Far zoomed out a card is a few pixels: one flat rectangle, filled together with every other card of its color.
            tinyBatches[selected ? "\u{1}selected" : (node.kind == .frame ? "\u{1}frame" : node.color), default: []].append(rect)
            return
        }
        var radius: CGFloat = node.kind == .frame ? 14 : (node.kind == .sticky ? 4 : 9)
        // Corners smaller than a couple of pixels are drawn square: plain rectangles rasterize several times faster.
        if radius * zoom < 2.5 && !state.isExport { radius = 0 }
        let r = min(radius, rect.width / 2, rect.height / 2)
        let shape = r > 0 ? CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil) : CGPath(rect: rect, transform: nil)
        let showText = 13 * zoom >= 4.5
        let unavailable = node.kind == .noteRef && (node.targetItemID.flatMap(resources.item).map { $0.trashedAt != nil } ?? true)

        // Body
        if node.kind == .frame {
            ctx.setFillColor(style.fill.withAlphaComponent(node.color == "paper" ? 0.5 : 0.32).cgColor)
            ctx.addPath(shape); ctx.fillPath()
        } else {
            if node.kind == .sticky, zoom >= 0.35 {
                // A soft drop shadow drawn as two offset fills: a real blurred shadow costs far more per card.
                ctx.setFillColor(CGColor(gray: 0, alpha: 0.05))
                ctx.addPath(CGPath(roundedRect: rect.offsetBy(dx: 0, dy: 3).insetBy(dx: -1, dy: 0), cornerWidth: 5, cornerHeight: 5, transform: nil)); ctx.fillPath()
                ctx.setFillColor(CGColor(gray: 0, alpha: 0.07))
                ctx.addPath(CGPath(roundedRect: rect.offsetBy(dx: 0, dy: 1.5), cornerWidth: 4, cornerHeight: 4, transform: nil)); ctx.fillPath()
                ctx.setFillColor(colors.fill); ctx.addPath(shape); ctx.fillPath()
            } else {
                ctx.setFillColor(colors.fill); ctx.addPath(shape); ctx.fillPath()
            }
        }
        if !tiny {
            ctx.setStrokeColor(selected ? Theme.NS.accent.cgColor : colors.stroke)
            ctx.setLineWidth(selected ? max(2.2, 2 / zoom) : max(1, 1 / zoom))
            if unavailable || node.kind == .frame && !selected { ctx.setLineDash(phase: 0, lengths: unavailable ? [5, 4] : [8, 5]) }
            if node.kind != .sticky || selected { ctx.addPath(shape); ctx.strokePath() }
            ctx.setLineDash(phase: 0, lengths: [])
        }
        guard !tiny else { return }
        guard showText else {
            // Level of detail: at small zoom, text becomes quiet bars so thousands of cards stay cheap to draw.
            if node.kind != .frame, rect.height * zoom > 10 {
                ctx.setFillColor(colors.text.copy(alpha: 0.25) ?? colors.text)
                ctx.fill(CGRect(x: rect.minX + 10, y: rect.minY + 12, width: max(8, min(rect.width - 20, rect.width * 0.6)), height: 6))
            }
            return
        }
        if state.editingNodeID == node.id { return }

        ctx.saveGState()
        ctx.clip(to: rect)
        defer { ctx.restoreGState() }
        let inset = rect.insetBy(dx: 11, dy: 9)
        switch node.kind {
        case .text:
            drawText(node, node.text.isEmpty ? "Empty card" : node.text, font: .systemFont(ofSize: 13), color: node.text.isEmpty ? Theme.NS.tertiaryInk : style.text, in: inset, ctx: ctx)
        case .sticky:
            drawText(node, node.text.isEmpty ? "Empty note" : node.text, font: .systemFont(ofSize: 14, weight: .medium), color: node.text.isEmpty ? Theme.NS.tertiaryInk : style.text, in: inset, ctx: ctx)
        case .frame:
            drawText(node, node.text.isEmpty ? "Section" : node.text, font: .systemFont(ofSize: 13, weight: .semibold), color: Theme.NS.secondaryInk,
                     in: CGRect(x: rect.minX + 14, y: rect.minY + 9, width: rect.width - 28, height: 18), ctx: ctx)
        case .checklist:
            var y = rect.minY + 9
            if !node.text.isEmpty {
                drawText(node, node.text, font: .systemFont(ofSize: 13, weight: .semibold), color: style.text, in: CGRect(x: inset.minX, y: y, width: inset.width, height: 18), ctx: ctx)
            }
            y = rect.minY + BoardGeometry.checklistTitleHeight(node)
            for (i, entry) in node.checklist.enumerated() {
                let box = BoardGeometry.checkboxRect(for: node, index: i)
                if box.maxY > rect.maxY { break }
                let boxPath = CGPath(roundedRect: box, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
                if entry.done {
                    ctx.setFillColor(Theme.NS.accent.cgColor); ctx.addPath(boxPath); ctx.fillPath()
                    ctx.setStrokeColor(Theme.NS.paper.cgColor); ctx.setLineWidth(1.6); ctx.setLineCap(.round)
                    ctx.move(to: CGPoint(x: box.minX + 3.2, y: box.midY + 0.3)); ctx.addLine(to: CGPoint(x: box.minX + 6, y: box.maxY - 3.6)); ctx.addLine(to: CGPoint(x: box.maxX - 3, y: box.minY + 3.8)); ctx.strokePath()
                } else {
                    ctx.setStrokeColor(Theme.NS.tertiaryInk.cgColor); ctx.setLineWidth(1.2); ctx.addPath(boxPath); ctx.strokePath()
                }
                var attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: entry.done ? Theme.NS.tertiaryInk : style.text, .paragraphStyle: Self.truncating]
                if entry.done { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                NSAttributedString(string: entry.text.isEmpty ? "New item" : entry.text, attributes: attrs)
                    .draw(with: CGRect(x: box.maxX + 8, y: box.minY - 2, width: rect.maxX - box.maxX - 18, height: 18), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
            if node.checklist.isEmpty {
                NSAttributedString(string: "Press Return to add items", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: Theme.NS.tertiaryInk])
                    .draw(at: CGPoint(x: inset.minX, y: y))
            }
        case .image, .media:
            let attachment = node.attachmentID.flatMap(resources.attachment)
            let isAudio = attachment?.category == .audio
            if let id = node.attachmentID, !isAudio, let image = resources.thumbnail(id) {
                ctx.saveGState()
                ctx.addPath(shape); ctx.clip()
                drawAspectFill(image, in: rect)
                if node.kind == .media {
                    ctx.setFillColor(NSColor.black.withAlphaComponent(0.22).cgColor); ctx.fill(rect)
                    drawPlayGlyph(center: CGPoint(x: rect.midX, y: rect.midY), ctx: ctx)
                    if let d = attachment?.duration {
                        badge(ByteFormat.duration(d), at: CGPoint(x: rect.maxX - 8, y: rect.maxY - 8), ctx: ctx)
                    }
                }
                ctx.restoreGState()
                if !node.text.isEmpty { captionStrip(node.text, in: rect, ctx: ctx) }
            } else {
                let symbolName = attachment == nil ? "questionmark.square.dashed" : (isAudio ? "waveform" : (node.kind == .media ? "play.rectangle" : "photo"))
                iconRow(symbol: symbolName, title: node.text.isEmpty ? (attachment?.filename ?? "Missing file") : node.text,
                        subtitle: attachment.map { a in [isAudio || node.kind == .media ? a.duration.map(ByteFormat.duration) : nil, ByteFormat.string(a.byteSize)].compactMap { $0 }.joined(separator: " · ") } ?? "This file is no longer available",
                        in: inset, node: node, textColor: style.text)
            }
        case .file:
            let attachment = node.attachmentID.flatMap(resources.attachment)
            let type = attachment.map { ($0.filename as NSString).pathExtension.uppercased() } ?? ""
            iconRow(symbol: attachment?.category == .pdf ? "doc.richtext" : "doc", title: node.text.isEmpty ? (attachment?.filename ?? "Missing file") : node.text,
                    subtitle: attachment.map { [type.isEmpty ? nil : type, ByteFormat.string($0.byteSize), $0.storage == .linked ? "Linked" : nil].compactMap { $0 }.joined(separator: " · ") } ?? "This file is no longer available",
                    in: inset, node: node, textColor: style.text)
        case .link:
            let host = URL(string: node.url)?.host ?? node.url
            iconRow(symbol: "link", title: node.text.isEmpty ? (host.isEmpty ? "Link" : host) : node.text, subtitle: node.url.isEmpty ? "No address yet — press Return to add one" : node.url, in: inset, node: node, textColor: style.text)
        case .noteRef:
            let target = node.targetItemID.flatMap(resources.item)
            if let target, target.trashedAt == nil {
                // Accent spine marks a live link to a note or board.
                ctx.setFillColor(Theme.NS.gold.cgColor)
                ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: 4, height: rect.height))
                iconRow(symbol: target.kind == .board ? "rectangle.on.rectangle.angled" : "doc.text", title: target.displayTitle, subtitle: target.excerpt, in: inset.insetBy(dx: 2, dy: 0), node: node, textColor: style.text, subtitleLines: true)
            } else {
                iconRow(symbol: "doc.badge.ellipsis", title: "Note unavailable", subtitle: node.text.isEmpty ? "The linked note was deleted or moved to the Trash." : "“\(node.text)” was deleted or moved to the Trash.", in: inset, node: node, textColor: Theme.NS.secondaryInk, subtitleLines: true)
            }
        }
    }

    private static let truncating: NSParagraphStyle = {
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail; return p
    }()
    private static let wrapping: NSParagraphStyle = {
        let p = NSMutableParagraphStyle(); p.lineBreakMode = .byWordWrapping; p.lineSpacing = 1.5; return p
    }()

    /// Draws wrapped text with a per-card cached Core Text layout, so panning never re-typesets what has not changed.
    /// The last line that fits ends in an ellipsis when text is cut off.
    private func drawText(_ node: BoardNode, _ string: String, font: NSFont, color: NSColor, in rect: CGRect, ctx: CGContext) {
        guard rect.width > 4, rect.height > 4 else { return }
        var hasher = Hasher()
        hasher.combine(string); hasher.combine(font.pointSize); hasher.combine(font.fontName); hasher.combine(color.hash); hasher.combine(appearanceName)
        hasher.combine(rect.width); hasher.combine(rect.height)
        let signature = hasher.finalize()
        let layout: TextLayout
        if let hit = layoutCache[node.id], hit.signature == signature { layout = hit } else {
            layout = TextLayout(signature: signature, lines: Self.typeset(string, font: font, color: color.cgColor, size: rect.size))
            layoutCache[node.id] = layout
        }
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for l in layout.lines {
            ctx.textPosition = CGPoint(x: rect.minX + l.x, y: rect.minY + l.baseline)
            CTLineDraw(l.line, ctx)
        }
    }

    private static func typeset(_ string: String, font: NSFont, color: CGColor, size: CGSize) -> [(line: CTLine, x: CGFloat, baseline: CGFloat)] {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]
        // Very long text is cut before typesetting; only what fits the card is ever shown.
        let attributed = NSAttributedString(string: string.count > 4000 ? String(string.prefix(4000)) : string, attributes: attrs)
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let length = attributed.length
        let lineHeight = ceil(font.ascender - font.descender + font.leading) + 1.5
        var lines: [(line: CTLine, x: CGFloat, baseline: CGFloat)] = []
        var start = 0, y: CGFloat = 0
        while start < length, y + lineHeight <= size.height + 0.5 {
            let count = max(1, CTTypesetterSuggestLineBreak(typesetter, start, Double(size.width)))
            let isLastThatFits = y + lineHeight * 2 > size.height + 0.5
            var line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
            if isLastThatFits, start + count < length {
                // More text follows but no more lines fit: end this one with an ellipsis.
                let ns = attributed.string as NSString
                let paragraphEnd = ns.rangeOfCharacter(from: .newlines, range: NSRange(location: start, length: length - start)).location
                let end = paragraphEnd == NSNotFound ? length : paragraphEnd
                let rest = NSMutableAttributedString(attributedString: attributed.attributedSubstring(from: NSRange(location: start, length: max(1, end - start))))
                if end < length { rest.append(NSAttributedString(string: "…", attributes: attrs)) }
                let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attrs))
                let full = CTLineCreateWithAttributedString(rest)
                line = CTLineCreateTruncatedLine(full, Double(size.width), .end, token) ?? line
            }
            lines.append((line, 0, y + ceil(font.ascender)))
            y += lineHeight
            start += count
        }
        return lines
    }

    private func symbol(_ name: String, color: NSColor, size: CGFloat) -> NSImage? {
        let key = "\(name)|\(size)|\(color.hash)|\(appearanceName)"
        if let hit = symbolCache[key] { return hit }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .regular).applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return nil }
        symbolCache[key] = image
        return image
    }

    private func iconRow(symbol name: String, title: String, subtitle: String, in rect: CGRect, node: BoardNode, textColor: NSColor, subtitleLines: Bool = false) {
        var textX = rect.minX
        if let image = symbol(name, color: Theme.NS.accent, size: 15) {
            let s = image.size
            image.draw(in: CGRect(x: rect.minX, y: rect.minY + 1, width: s.width, height: s.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            textX += max(s.width, 18) + 7
        }
        let width = rect.maxX - textX
        NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: textColor, .paragraphStyle: Self.truncating])
            .draw(with: CGRect(x: textX, y: rect.minY, width: width, height: 18), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        guard !subtitle.isEmpty, rect.height > 30 else { return }
        NSAttributedString(string: subtitle, attributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: Theme.NS.secondaryInk, .paragraphStyle: subtitleLines ? Self.wrapping : Self.truncating])
            .draw(with: CGRect(x: textX, y: rect.minY + 20, width: width, height: subtitleLines ? max(15, rect.height - 20) : 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawAspectFill(_ image: NSImage, in rect: CGRect) {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return }
        let scale = max(rect.width / size.width, rect.height / size.height)
        let w = rect.width / scale, h = rect.height / scale
        // `from` is in the image's own (unflipped) space; a centered crop is symmetric so no flip correction is needed.
        image.draw(in: rect, from: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h), operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
    }

    private func drawPlayGlyph(center: CGPoint, ctx: CGContext) {
        let r = 19.0
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.55).cgColor)
        ctx.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.move(to: CGPoint(x: center.x - 6, y: center.y - 9)); ctx.addLine(to: CGPoint(x: center.x + 10, y: center.y)); ctx.addLine(to: CGPoint(x: center.x - 6, y: center.y + 9)); ctx.closePath(); ctx.fillPath()
    }

    private func badge(_ string: String, at bottomRight: CGPoint, ctx: CGContext) {
        let text = NSAttributedString(string: string, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium), .foregroundColor: NSColor.white])
        let size = text.size()
        let box = CGRect(x: bottomRight.x - size.width - 10, y: bottomRight.y - size.height - 4, width: size.width + 10, height: size.height + 4)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.6).cgColor)
        ctx.addPath(CGPath(roundedRect: box, cornerWidth: 4, cornerHeight: 4, transform: nil)); ctx.fillPath()
        text.draw(at: CGPoint(x: box.minX + 5, y: box.minY + 2))
    }

    private func captionStrip(_ string: String, in rect: CGRect, ctx: CGContext) {
        let strip = CGRect(x: rect.minX, y: rect.maxY - 24, width: rect.width, height: 24)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.5).cgColor); ctx.fill(strip)
        NSAttributedString(string: string.replacingOccurrences(of: "\n", with: " "), attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: NSColor.white, .paragraphStyle: Self.truncating])
            .draw(with: strip.insetBy(dx: 9, dy: 4), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawHandles(for node: BoardNode, zoom: Double, ctx: CGContext) {
        ctx.setLineWidth(1.5 / zoom)
        for (_, r) in BoardGeometry.resizeHandleRects(for: node.rect, zoom: zoom) {
            ctx.setFillColor(Theme.NS.paper.cgColor); ctx.fill(r)
            ctx.setStrokeColor(Theme.NS.accent.cgColor); ctx.stroke(r)
        }
        // Connection handle: drag from here to another card.
        let c = BoardGeometry.connectHandleCenter(for: node.rect, zoom: zoom)
        let r = 8 / zoom
        ctx.setFillColor(Theme.NS.accent.cgColor)
        ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        ctx.setStrokeColor(Theme.NS.paper.cgColor); ctx.setLineWidth(1.6 / zoom); ctx.setLineCap(.round)
        let a = 3.6 / zoom
        ctx.move(to: CGPoint(x: c.x - a, y: c.y)); ctx.addLine(to: CGPoint(x: c.x + a, y: c.y))
        ctx.move(to: CGPoint(x: c.x + a * 0.2, y: c.y - a * 0.8)); ctx.addLine(to: CGPoint(x: c.x + a, y: c.y)); ctx.addLine(to: CGPoint(x: c.x + a * 0.2, y: c.y + a * 0.8))
        ctx.strokePath()
    }
}
