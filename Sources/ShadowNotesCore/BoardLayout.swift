import Foundation

public enum BoardLayoutKind: String, CaseIterable, Sendable {
    case radial, grid, flow
    public var label: String {
        switch self {
        case .radial: return "Mind Map"
        case .grid: return "Grid"
        case .flow: return "Flow"
        }
    }
}

/// Pure layout functions. They return new positions and never drop nodes or edges; graphs may contain cycles.
public enum BoardLayout {

    public struct Bounds: Equatable, Sendable {
        public var minX: Double, minY: Double, maxX: Double, maxY: Double
        public var width: Double { maxX - minX }
        public var height: Double { maxY - minY }
        public var midX: Double { (minX + maxX) / 2 }
        public var midY: Double { (minY + maxY) / 2 }
    }

    public static func bounds(of nodes: [BoardNode]) -> Bounds? {
        guard let first = nodes.first else { return nil }
        var b = Bounds(minX: first.x, minY: first.y, maxX: first.x + first.width, maxY: first.y + first.height)
        for n in nodes.dropFirst() {
            b.minX = min(b.minX, n.x); b.minY = min(b.minY, n.y)
            b.maxX = max(b.maxX, n.x + n.width); b.maxY = max(b.maxY, n.y + n.height)
        }
        return b
    }

    /// Lays out `nodes` (a subset of the board, frames excluded by the caller if desired) and returns moved copies.
    public static func arrange(_ kind: BoardLayoutKind, nodes: [BoardNode], edges: [BoardEdge], rootID: UUID? = nil) -> [BoardNode] {
        guard nodes.count > 1 else { return nodes }
        let origin = bounds(of: nodes).map { ($0.midX, $0.midY) } ?? (0, 0)
        switch kind {
        case .grid: return grid(nodes, center: origin)
        case .radial: return radial(nodes, edges: edges, rootID: rootID, center: origin)
        case .flow: return flow(nodes, edges: edges, rootID: rootID, center: origin)
        }
    }

    static func grid(_ nodes: [BoardNode], center: (Double, Double)) -> [BoardNode] {
        let ordered = nodes.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
        let columns = max(1, Int(Double(ordered.count).squareRoot().rounded(.up)))
        let cellW = (ordered.map(\.width).max() ?? 200) + 40
        var out: [BoardNode] = []
        var y = 0.0
        var totalH = 0.0
        var rows: [[BoardNode]] = []
        for start in stride(from: 0, to: ordered.count, by: columns) { rows.append(Array(ordered[start..<min(start + columns, ordered.count)])) }
        for row in rows { totalH += (row.map(\.height).max() ?? 96) + 40 }
        let totalW = Double(columns) * cellW
        for row in rows {
            let rowH = (row.map(\.height).max() ?? 96) + 40
            for (c, var n) in row.enumerated() {
                n.x = (center.0 - totalW / 2 + Double(c) * cellW + (cellW - n.width) / 2).rounded()
                n.y = (center.1 - totalH / 2 + y + (rowH - n.height) / 2).rounded()
                out.append(n)
            }
            y += rowH
        }
        return out
    }

    /// Breadth-first spanning forest. Returns levels per component; every node appears exactly once.
    static func spanningForest(nodes: [BoardNode], edges: [BoardEdge], rootID: UUID?) -> [(root: UUID, children: [UUID: [UUID]], order: [UUID])] {
        let ids = Set(nodes.map(\.id))
        var adjacency: [UUID: [UUID]] = [:]
        var inDegree: [UUID: Int] = [:]
        for e in edges where ids.contains(e.from) && ids.contains(e.to) && e.from != e.to {
            adjacency[e.from, default: []].append(e.to)
            adjacency[e.to, default: []].append(e.from)
            if e.directed { inDegree[e.to, default: 0] += 1 }
        }
        var visited = Set<UUID>()
        var forest: [(root: UUID, children: [UUID: [UUID]], order: [UUID])] = []
        // Prefer the requested root, then nodes nothing points at, then the best-connected node.
        var candidates = nodes.sorted { a, b in
            let da = inDegree[a.id] ?? 0, db = inDegree[b.id] ?? 0
            if da != db { return da < db }
            let ca = adjacency[a.id]?.count ?? 0, cb = adjacency[b.id]?.count ?? 0
            if ca != cb { return ca > cb }
            return (a.y, a.x) < (b.y, b.x)
        }.map(\.id)
        if let rootID, ids.contains(rootID) { candidates.removeAll { $0 == rootID }; candidates.insert(rootID, at: 0) }
        for root in candidates where !visited.contains(root) {
            var children: [UUID: [UUID]] = [:], order: [UUID] = [root]
            var queue = [root]
            var head = 0
            visited.insert(root)
            while head < queue.count {
                let current = queue[head]
                head += 1
                for next in adjacency[current] ?? [] where !visited.contains(next) {
                    visited.insert(next)
                    children[current, default: []].append(next)
                    order.append(next); queue.append(next)
                }
            }
            forest.append((root, children, order))
        }
        return forest
    }

    private static func clampCoordinates(_ nodes: inout [BoardNode]) {
        let limit = Limits.boardCoordinateLimit - 100
        let maxAbs = nodes.reduce(0.0) { max($0, abs($1.x), abs($1.y)) }
        guard maxAbs > limit, maxAbs.isFinite else { return }
        let scale = limit / maxAbs
        for i in nodes.indices {
            nodes[i].x = (nodes[i].x * scale).rounded()
            nodes[i].y = (nodes[i].y * scale).rounded()
        }
    }

    static func radial(_ nodes: [BoardNode], edges: [BoardEdge], rootID: UUID?, center: (Double, Double)) -> [BoardNode] {
        var byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        let forest = spanningForest(nodes: nodes, edges: edges, rootID: rootID)
        var offsetX = 0.0
        for tree in forest {
            // Iterative post-order leaf count (BFS `order` is guaranteed parent-before-child).
            var leafCount: [UUID: Int] = [:]
            leafCount.reserveCapacity(tree.order.count)
            for id in tree.order.reversed() {
                let kids = tree.children[id] ?? []
                leafCount[id] = kids.isEmpty ? 1 : kids.reduce(0) { $0 + (leafCount[$1] ?? 1) }
            }
            var depthMax = 0
            var placed: [(UUID, Double, Double)] = []
            placed.reserveCapacity(tree.order.count)
            var stack: [(id: UUID, depth: Int, a0: Double, a1: Double)] = [(tree.root, 0, -Double.pi / 2, 1.5 * Double.pi)]
            while let item = stack.popLast() {
                depthMax = max(depthMax, item.depth)
                let angle = (item.a0 + item.a1) / 2
                let radius = Double(item.depth) * 260
                placed.append((item.id, item.depth == 0 ? 0 : cos(angle) * radius, item.depth == 0 ? 0 : sin(angle) * radius))
                let kids = tree.children[item.id] ?? []
                guard !kids.isEmpty else { continue }
                let total = Double(kids.reduce(0) { $0 + (leafCount[$1] ?? 1) })
                var cursor = item.a0
                var pending: [(UUID, Int, Double, Double)] = []
                pending.reserveCapacity(kids.count)
                for kid in kids {
                    let span = (item.a1 - item.a0) * Double(leafCount[kid] ?? 1) / max(total, 1)
                    pending.append((kid, item.depth + 1, cursor, cursor + span))
                    cursor += span
                }
                for child in pending.reversed() { stack.append(child) }
            }
            let extent = Double(depthMax) * 260 + 160
            let cx = center.0 + offsetX + (forest.count > 1 ? extent : 0)
            for (id, dx, dy) in placed {
                guard var n = byID[id] else { continue }
                n.x = (cx + dx - n.width / 2).rounded(); n.y = (center.1 + dy - n.height / 2).rounded()
                byID[id] = n
            }
            offsetX += forest.count > 1 ? extent * 2 + 80 : 0
        }
        var result = nodes.compactMap { byID[$0.id] }
        clampCoordinates(&result)
        return result
    }

    static func flow(_ nodes: [BoardNode], edges: [BoardEdge], rootID: UUID?, center: (Double, Double)) -> [BoardNode] {
        var byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        let forest = spanningForest(nodes: nodes, edges: edges, rootID: rootID)
        var cursorY = 0.0
        var placed: [(UUID, Double, Double)] = []
        placed.reserveCapacity(nodes.count)
        let columnWidth = (nodes.map(\.width).max() ?? 200) + 90
        for tree in forest {
            // Iterative post-order traversal matching the original recursive vertical layout without risking stack overflow.
            var centerY: [UUID: Double] = [:]
            centerY.reserveCapacity(tree.order.count)
            var stack: [(id: UUID, depth: Int, expanded: Bool)] = [(tree.root, 0, false)]
            while let item = stack.popLast() {
                guard let node = byID[item.id] else { continue }
                let kids = tree.children[item.id] ?? []
                if kids.isEmpty {
                    let y = cursorY
                    cursorY += node.height + 28
                    placed.append((item.id, Double(item.depth) * columnWidth, y))
                    centerY[item.id] = y + node.height / 2
                } else if !item.expanded {
                    stack.append((item.id, item.depth, true))
                    for kid in kids.reversed() { stack.append((kid, item.depth + 1, false)) }
                } else {
                    let firstCenter = centerY[kids.first!] ?? cursorY
                    let lastCenter = centerY[kids.last!] ?? cursorY
                    let mid = (firstCenter + lastCenter) / 2
                    placed.append((item.id, Double(item.depth) * columnWidth, mid - node.height / 2))
                    cursorY = max(cursorY, mid + node.height / 2 + 28)
                    centerY[item.id] = mid
                }
            }
            cursorY += 40
        }
        let minX = placed.map { $0.1 }.min() ?? 0, maxX = placed.map { $0.1 }.max() ?? 0
        let minY = placed.map { $0.2 }.min() ?? 0, maxY = placed.map { $0.2 }.max() ?? 0
        let shiftX = center.0 - (minX + maxX + columnWidth) / 2, shiftY = center.1 - (minY + maxY) / 2
        for (id, x, y) in placed {
            guard var n = byID[id] else { continue }
            n.x = (x + shiftX).rounded(); n.y = (y + shiftY).rounded()
            byID[id] = n
        }
        var result = nodes.compactMap { byID[$0.id] }
        clampCoordinates(&result)
        return result
    }

    // MARK: Alignment

    public enum Alignment: String, CaseIterable, Sendable { case left, centerX, right, top, centerY, bottom }
    public enum Axis: Sendable { case horizontal, vertical }

    public static func align(_ nodes: [BoardNode], _ alignment: Alignment) -> [BoardNode] {
        guard nodes.count > 1, let b = bounds(of: nodes) else { return nodes }
        return nodes.map { node in
            var n = node
            switch alignment {
            case .left: n.x = b.minX
            case .right: n.x = b.maxX - n.width
            case .centerX: n.x = b.midX - n.width / 2
            case .top: n.y = b.minY
            case .bottom: n.y = b.maxY - n.height
            case .centerY: n.y = b.midY - n.height / 2
            }
            return n
        }
    }

    public static func distribute(_ nodes: [BoardNode], _ axis: Axis) -> [BoardNode] {
        guard nodes.count > 2 else { return nodes }
        var sorted = nodes.sorted { axis == .horizontal ? $0.x < $1.x : $0.y < $1.y }
        let first = sorted.first!, last = sorted.last!
        let total = sorted.reduce(0.0) { $0 + (axis == .horizontal ? $1.width : $1.height) }
        let span = axis == .horizontal ? (last.x + last.width - first.x) : (last.y + last.height - first.y)
        let gap = (span - total) / Double(sorted.count - 1)
        var cursor = axis == .horizontal ? first.x : first.y
        for i in sorted.indices {
            if axis == .horizontal { sorted[i].x = cursor.rounded(); cursor += sorted[i].width + gap }
            else { sorted[i].y = cursor.rounded(); cursor += sorted[i].height + gap }
        }
        return sorted
    }
}

// MARK: - Outline

public struct BoardOutlineRow: Identifiable, Hashable, Sendable {
    public var id: String
    public var nodeID: UUID
    public var depth: Int
    public var title: String
    public var edgeLabel: String
    /// True when this row repeats a node that already appears elsewhere (cycle or second parent).
    public var isReference: Bool
}

public enum BoardOutline {
    public static func title(of node: BoardNode, itemTitle: (UUID) -> String? = { _ in nil }) -> String {
        if node.kind == .noteRef, let target = node.targetItemID {
            return itemTitle(target) ?? (node.text.isEmpty ? "Missing note" : node.text + " (missing)")
        }
        let first = node.text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        if !first.isEmpty { return first }
        switch node.kind {
        case .checklist: return node.checklist.first?.text ?? "Checklist"
        case .link: return node.url.isEmpty ? "Link" : node.url
        case .image: return "Image"
        case .media: return "Media"
        case .file: return "File"
        case .frame: return "Section"
        default: return "Empty card"
        }
    }

    /// Flattens a board into an indented outline. Every node appears at least once; every edge is represented,
    /// either as a parent/child nesting or as a reference row, so cycles never lose information.
    public static func rows(for doc: BoardDocument, itemTitle: (UUID) -> String? = { _ in nil }) -> [BoardOutlineRow] {
        let byID = Dictionary(uniqueKeysWithValues: doc.nodes.map { ($0.id, $0) })
        var outgoing: [UUID: [(BoardEdge, UUID)]] = [:]
        var incoming: [UUID: Int] = [:]
        for e in doc.edges where byID[e.from] != nil && byID[e.to] != nil {
            outgoing[e.from, default: []].append((e, e.to))
            if !e.directed { outgoing[e.to, default: []].append((e, e.from)) }
            incoming[e.to, default: 0] += 1
        }
        var rows: [BoardOutlineRow] = []
        var visited = Set<UUID>()
        var usedEdges = Set<UUID>()
        var sequence = 0
        let ordered = doc.nodes.sorted { a, b in
            let ia = incoming[a.id] ?? 0, ib = incoming[b.id] ?? 0
            if (ia == 0) != (ib == 0) { return ia == 0 }
            return (a.y, a.x) < (b.y, b.x)
        }
        // Iterative DFS with compact unique IDs so 20,000-node chains never stack-overflow or allocate quadratic path strings.
        for root in ordered where !visited.contains(root.id) {
            var stack: [(id: UUID, depth: Int, label: String, edgeID: UUID?)] = [(root.id, 0, "", nil)]
            while let current = stack.popLast() {
                guard let node = byID[current.id] else { continue }
                let already = visited.contains(current.id)
                sequence += 1
                let rowID = current.edgeID.map { "\($0.uuidString):\(sequence)" } ?? "\(current.id.uuidString):\(sequence)"
                rows.append(BoardOutlineRow(id: rowID, nodeID: current.id, depth: current.depth, title: title(of: node, itemTitle: itemTitle), edgeLabel: current.label, isReference: already))
                guard !already else { continue }
                visited.insert(current.id)
                let nextEdges = outgoing[current.id] ?? []
                var toPush: [(UUID, Int, String, UUID?)] = []
                for (edge, next) in nextEdges where !usedEdges.contains(edge.id) {
                    usedEdges.insert(edge.id)
                    toPush.append((next, current.depth + 1, edge.label, edge.id))
                }
                for child in toPush.reversed() { stack.append(child) }
            }
        }
        return rows
    }

    public static func markdown(title: String, doc: BoardDocument, itemTitle: (UUID) -> String? = { _ in nil }) -> String {
        outline(title: title, doc: doc, itemTitle: itemTitle, markdown: true)
    }

    public static func plainText(title: String, doc: BoardDocument, itemTitle: (UUID) -> String? = { _ in nil }) -> String {
        outline(title: title, doc: doc, itemTitle: itemTitle, markdown: false)
    }

    private static func outline(title: String, doc: BoardDocument, itemTitle: (UUID) -> String?, markdown: Bool) -> String {
        var lines = [(markdown ? "# " : "") + (title.isEmpty ? "Untitled board" : title), ""]
        let byID = Dictionary(uniqueKeysWithValues: doc.nodes.map { ($0.id, $0) })
        for row in rows(for: doc, itemTitle: itemTitle) {
            let pad = String(repeating: "    ", count: min(row.depth, 16))
            var line = pad + (markdown ? "- " : "• ")
            if !row.edgeLabel.isEmpty { line += markdown ? "*(\(row.edgeLabel))* " : "(\(row.edgeLabel)) " }
            line += row.isReference ? "↩︎ see “\(row.title)”" : row.title
            lines.append(line)
            guard !row.isReference, let node = byID[row.nodeID] else { continue }
            let rest = node.text.split(separator: "\n", omittingEmptySubsequences: true).dropFirst()
            for extra in rest { lines.append(pad + "    " + extra) }
            for entry in node.checklist { lines.append(pad + (markdown ? "    - " : "    ") + "[\(entry.done ? "x" : " ")] " + entry.text) }
            if !node.url.isEmpty, node.kind == .link { lines.append(pad + "    " + (markdown ? "<\(node.url)>" : node.url)) }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Converts nodes to note blocks, used by "Create note from selection".
    public static func blocks(for nodes: [BoardNode], edges: [BoardEdge], asTasks: Bool, itemTitle: (UUID) -> String? = { _ in nil }) -> [ContentBlock] {
        let doc = BoardDocument(nodes: nodes, edges: edges)
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        var out: [ContentBlock] = []
        for row in rows(for: doc, itemTitle: itemTitle) where !row.isReference {
            guard let node = byID[row.nodeID] else { continue }
            var runs = [InlineRun(row.title)]
            if node.kind == .noteRef, let target = node.targetItemID { runs = [InlineRun(row.title, link: ItemLink.url(for: target))] }
            if node.kind == .link, let link = Validation.safeLink(node.url) { runs = [InlineRun(row.title, link: link)] }
            out.append(ContentBlock(kind: asTasks ? .task : .bullet, runs: runs, indent: min(row.depth, 6)))
            for entry in node.checklist {
                out.append(ContentBlock(kind: .task, runs: [InlineRun(entry.text)], checked: entry.done, indent: min(row.depth + 1, 6)))
            }
        }
        return out
    }
}
