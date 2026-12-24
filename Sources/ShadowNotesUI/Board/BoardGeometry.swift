import Foundation
import CoreGraphics
import ShadowNotesCore

/// Maps between board (logical) coordinates and view points. `x`/`y` is the board point shown at the view's top-left.
public struct BoardCamera: Equatable, Sendable {
    public static let minZoom = 0.05, maxZoom = 4.0
    public var x: Double
    public var y: Double
    public var zoom: Double

    public init(x: Double = 0, y: Double = 0, zoom: Double = 1) { self.x = x; self.y = y; self.zoom = min(max(zoom, Self.minZoom), Self.maxZoom) }
    public init(_ v: BoardViewport) { self.init(x: v.x, y: v.y, zoom: v.zoom.isFinite && v.zoom > 0 ? v.zoom : 1) }
    public var viewport: BoardViewport { BoardViewport(x: x, y: y, zoom: zoom) }

    public func toView(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - x) * zoom, y: (p.y - y) * zoom) }
    public func toBoard(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / zoom + x, y: p.y / zoom + y) }
    public func toView(_ r: CGRect) -> CGRect { CGRect(origin: toView(r.origin), size: CGSize(width: r.width * zoom, height: r.height * zoom)) }
    public func visibleRect(viewSize: CGSize) -> CGRect { CGRect(x: x, y: y, width: viewSize.width / zoom, height: viewSize.height / zoom) }

    /// Zooms so the board point under `viewPoint` stays under it.
    public mutating func zoom(by factor: Double, about viewPoint: CGPoint) { setZoom(zoom * factor, about: viewPoint) }

    public mutating func setZoom(_ newZoom: Double, about viewPoint: CGPoint) {
        let anchor = toBoard(viewPoint)
        zoom = min(max(newZoom, Self.minZoom), Self.maxZoom)
        x = anchor.x - viewPoint.x / zoom
        y = anchor.y - viewPoint.y / zoom
    }

    public mutating func pan(byView delta: CGSize) { x -= delta.width / zoom; y -= delta.height / zoom }

    public mutating func center(on p: CGPoint, viewSize: CGSize) { x = p.x - viewSize.width / zoom / 2; y = p.y - viewSize.height / zoom / 2 }

    public static func fitting(_ bounds: CGRect, viewSize: CGSize, padding: Double = 60, maxZoom: Double = 1) -> BoardCamera {
        guard viewSize.width > 1, viewSize.height > 1, bounds.width > 0 || bounds.height > 0 else {
            var c = BoardCamera(); c.center(on: CGPoint(x: bounds.midX, y: bounds.midY), viewSize: viewSize); return c
        }
        let zx = (viewSize.width - padding * 2) / max(bounds.width, 1), zy = (viewSize.height - padding * 2) / max(bounds.height, 1)
        var c = BoardCamera(zoom: min(max(min(zx, zy), Self.minZoom), maxZoom))
        c.center(on: CGPoint(x: bounds.midX, y: bounds.midY), viewSize: viewSize)
        return c
    }
}

public extension BoardNode {
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

public enum ResizeCorner: Int, CaseIterable, Sendable { case topLeft, topRight, bottomLeft, bottomRight }

public enum BoardHit: Equatable, Sendable {
    case none
    case node(UUID)
    case resize(UUID, ResizeCorner)
    case connect(UUID)
    case checkbox(UUID, Int)
    case edge(UUID)
}

public struct EdgePath: Equatable, Sendable {
    public var start: CGPoint
    public var control: CGPoint?
    public var end: CGPoint

    public func point(at t: Double) -> CGPoint {
        guard let c = control else { return CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t) }
        let u = 1 - t
        return CGPoint(x: u * u * start.x + 2 * u * t * c.x + t * t * end.x, y: u * u * start.y + 2 * u * t * c.y + t * t * end.y)
    }
    public var labelPoint: CGPoint { point(at: 0.5) }
    /// Direction of travel at the end point, for arrowheads.
    public var endAngle: Double {
        let from = control ?? start
        return atan2(end.y - from.y, end.x - from.x)
    }
    public var bounds: CGRect {
        var r = CGRect(x: start.x, y: start.y, width: 0, height: 0).union(CGRect(x: end.x, y: end.y, width: 0, height: 0))
        if let c = control { r = r.union(CGRect(x: c.x, y: c.y, width: 0, height: 0)) }
        return r
    }
    public func distance(to p: CGPoint) -> Double {
        let steps = control == nil ? 1 : 16
        var best = Double.infinity, a = start
        for i in 1...steps {
            let b = point(at: Double(i) / Double(steps))
            best = min(best, BoardGeometry.distance(from: p, toSegment: a, b))
            a = b
        }
        return best
    }
}

/// Pure geometry used by the canvas: hit testing, edge routing, culling and snapping. No AppKit, fully testable.
public enum BoardGeometry {
    public static let gridSize = 20.0
    public static let handleSize = 9.0
    public static let connectHandleOffset = 18.0
    public static let checklistRowHeight = 22.0

    public static func snap(_ v: Double, grid: Double = gridSize) -> Double { (v / grid).rounded() * grid }

    public static func distance(from p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        guard len2 > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(max(((p.x - a.x) * dx + (p.y - a.y) * dy) / len2, 0), 1)
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// The point on the border of `rect` along the ray from its center toward `target`.
    public static func borderPoint(of rect: CGRect, toward target: CGPoint) -> CGPoint {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let dx = target.x - c.x, dy = target.y - c.y
        guard dx != 0 || dy != 0 else { return c }
        let sx = dx == 0 ? Double.infinity : (rect.width / 2) / abs(dx)
        let sy = dy == 0 ? Double.infinity : (rect.height / 2) / abs(dy)
        let s = min(sx, sy)
        return CGPoint(x: c.x + dx * s, y: c.y + dy * s)
    }

    /// Perpendicular offsets for edges, so several edges between the same two nodes fan out instead of overlapping.
    public static func parallelOffsets(for edges: [BoardEdge], spacing: Double = 26) -> [UUID: Double] {
        struct Pair: Hashable { var a: UUID, b: UUID }
        func precedes(_ l: UUID, _ r: UUID) -> Bool {
            withUnsafeBytes(of: l.uuid) { lb in withUnsafeBytes(of: r.uuid) { rb in memcmp(lb.baseAddress!, rb.baseAddress!, 16) < 0 } }
        }
        var groups: [Pair: [Int]] = [:]
        groups.reserveCapacity(edges.count)
        for (i, e) in edges.enumerated() {
            groups[precedes(e.from, e.to) ? Pair(a: e.from, b: e.to) : Pair(a: e.to, b: e.from), default: []].append(i)
        }
        // Only edges that share their two endpoints with another edge need an entry; everything else is straight (offset 0).
        var out: [UUID: Double] = [:]
        for (pair, group) in groups where group.count > 1 {
            let n = group.count
            for (i, index) in group.enumerated() {
                let e = edges[index]
                var offset = (Double(i) - Double(n - 1) / 2) * spacing
                // Offsets are defined relative to the canonical (sorted) direction so opposite edges separate too.
                if e.from != pair.a { offset = -offset }
                out[e.id] = offset
            }
        }
        return out
    }

    public static func edgePath(from a: CGRect, to b: CGRect, offset: Double = 0) -> EdgePath {
        let ca = CGPoint(x: a.midX, y: a.midY), cb = CGPoint(x: b.midX, y: b.midY)
        guard offset != 0 else { return EdgePath(start: borderPoint(of: a, toward: cb), control: nil, end: borderPoint(of: b, toward: ca)) }
        let dx = cb.x - ca.x, dy = cb.y - ca.y
        let len = max(hypot(dx, dy), 0.001)
        let control = CGPoint(x: (ca.x + cb.x) / 2 - dy / len * offset * 2, y: (ca.y + cb.y) / 2 + dx / len * offset * 2)
        return EdgePath(start: borderPoint(of: a, toward: control), control: control, end: borderPoint(of: b, toward: control))
    }

    /// Drawing order: sections first (so they sit behind), then everything else by z.
    public static func drawOrder(_ nodes: [BoardNode]) -> [BoardNode] {
        nodes.enumerated().sorted { l, r in
            let lf = l.element.kind == .frame, rf = r.element.kind == .frame
            if lf != rf { return lf }
            if l.element.z != r.element.z { return l.element.z < r.element.z }
            return l.offset < r.offset
        }.map(\.element)
    }

    public static func visibleNodes(_ nodes: [BoardNode], in rect: CGRect, margin: Double = 40) -> [BoardNode] {
        let r = rect.insetBy(dx: -margin, dy: -margin)
        return nodes.filter { r.intersects($0.rect) }
    }

    public static func resizeHandleRects(for rect: CGRect, zoom: Double) -> [ResizeCorner: CGRect] {
        let s = handleSize / zoom
        func h(_ x: Double, _ y: Double) -> CGRect { CGRect(x: x - s / 2, y: y - s / 2, width: s, height: s) }
        return [.topLeft: h(rect.minX, rect.minY), .topRight: h(rect.maxX, rect.minY), .bottomLeft: h(rect.minX, rect.maxY), .bottomRight: h(rect.maxX, rect.maxY)]
    }

    public static func connectHandleCenter(for rect: CGRect, zoom: Double) -> CGPoint {
        CGPoint(x: rect.maxX + connectHandleOffset / zoom, y: rect.midY)
    }

    public static func checklistTitleHeight(_ node: BoardNode) -> Double { node.text.isEmpty ? 10 : 34 }

    public static func checkboxRect(for node: BoardNode, index: Int) -> CGRect {
        CGRect(x: node.x + 10, y: node.y + checklistTitleHeight(node) + Double(index) * checklistRowHeight + 3, width: 14, height: 14)
    }

    /// Height a checklist needs to show all of its entries.
    public static func checklistHeight(_ node: BoardNode) -> Double {
        checklistTitleHeight(node) + Double(max(node.checklist.count, 1)) * checklistRowHeight + 10
    }

    /// - Parameters:
    ///   - point: board coordinates.
    ///   - selection: selected node IDs; handles are only live for a single selected node.
    public static func hitTest(_ point: CGPoint, nodes: [BoardNode], edges: [BoardEdge], selection: Set<UUID>, zoom: Double) -> BoardHit {
        let tolerance = 6 / zoom
        if selection.count == 1, let id = selection.first, let node = nodes.first(where: { $0.id == id }) {
            let c = connectHandleCenter(for: node.rect, zoom: zoom)
            if hypot(point.x - c.x, point.y - c.y) <= 9 / zoom { return .connect(id) }
            for (corner, r) in resizeHandleRects(for: node.rect, zoom: zoom) where r.insetBy(dx: -3 / zoom, dy: -3 / zoom).contains(point) { return .resize(id, corner) }
        }
        let ordered = drawOrder(nodes)
        for node in ordered.reversed() where node.kind != .frame && node.rect.contains(point) {
            if node.kind == .checklist {
                for i in node.checklist.indices where checkboxRect(for: node, index: i).insetBy(dx: -3, dy: -3).contains(point) && checkboxRect(for: node, index: i).maxY <= node.rect.maxY { return .checkbox(node.id, i) }
            }
            return .node(node.id)
        }
        // Edges sit above sections but below cards.
        let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let offsets = parallelOffsets(for: edges)
        var best: (UUID, Double)?
        for e in edges {
            guard let a = byID[e.from], let b = byID[e.to] else { continue }
            let path = edgePath(from: a.rect, to: b.rect, offset: offsets[e.id] ?? 0)
            guard path.bounds.insetBy(dx: -tolerance - 40, dy: -tolerance - 40).contains(point) else { continue }
            var d = path.distance(to: point)
            if !e.label.isEmpty {
                let lp = path.labelPoint
                let w = Double(e.label.count) * 3.5 + 8
                if abs(point.x - lp.x) <= w && abs(point.y - lp.y) <= 10 { d = 0 }
            }
            if d <= tolerance, d < (best?.1 ?? .infinity) { best = (e.id, d) }
        }
        if let best { return .edge(best.0) }
        // A section is grabbed by its title strip or border, so rubber-banding inside it still works.
        for node in ordered.reversed() where node.kind == .frame && node.rect.contains(point) {
            let inner = node.rect.insetBy(dx: 8 / zoom + 4, dy: 8 / zoom + 4)
            if point.y <= node.y + 30 || !inner.contains(point) { return .node(node.id) }
        }
        return .none
    }

    /// Non-section nodes whose center lies inside the section; they travel with it.
    public static func contents(of frame: BoardNode, in nodes: [BoardNode]) -> [UUID] {
        nodes.filter { $0.id != frame.id && $0.kind != .frame && frame.rect.contains(CGPoint(x: $0.centerX, y: $0.centerY)) }.map(\.id)
    }

    public static func resized(_ original: BoardNode, corner: ResizeCorner, to p: CGPoint, snap: Bool) -> BoardNode {
        var n = original
        let minW = 60.0, minH = 36.0
        var left = original.x, right = original.x + original.width, top = original.y, bottom = original.y + original.height
        let px = snap ? Self.snap(p.x) : p.x, py = snap ? Self.snap(p.y) : p.y
        switch corner {
        case .topLeft: left = min(px, right - minW); top = min(py, bottom - minH)
        case .topRight: right = max(px, left + minW); top = min(py, bottom - minH)
        case .bottomLeft: left = min(px, right - minW); bottom = max(py, top + minH)
        case .bottomRight: right = max(px, left + minW); bottom = max(py, top + minH)
        }
        n.x = left; n.y = top; n.width = right - left; n.height = bottom - top
        return n
    }

    public static func bounds(of nodes: [BoardNode]) -> CGRect {
        guard let b = BoardLayout.bounds(of: nodes) else { return .zero }
        return CGRect(x: b.minX, y: b.minY, width: b.width, height: b.height)
    }
}
