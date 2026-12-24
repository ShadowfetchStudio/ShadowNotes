import AppKit
import ShadowNotesCore

/// Renders a whole board (not just what is on screen) to PNG or PDF with the same drawing code as the live canvas.
/// Exports use the light appearance so they print and share predictably.
@MainActor
struct BoardExporter {
    let renderer: BoardRenderer
    var resources = BoardRenderResources()
    var padding: Double = 48
    var appearance: NSAppearance = NSAppearance(named: .aqua)!
    static let maxPixelDimension = 12_000.0

    /// The board area an export covers: every card plus padding. Empty boards export a small blank page.
    func exportRect(for doc: BoardDocument) -> CGRect {
        guard !doc.nodes.isEmpty else { return CGRect(x: -200, y: -150, width: 400, height: 300) }
        var bounds = BoardGeometry.bounds(of: doc.nodes)
        // Curved parallel edges can bulge outside the node bounds.
        let byID = Dictionary(doc.nodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let offsets = BoardGeometry.parallelOffsets(for: doc.edges)
        for e in doc.edges {
            guard let a = byID[e.from], let b = byID[e.to] else { continue }
            bounds = bounds.union(BoardGeometry.edgePath(from: a.rect, to: b.rect, offset: offsets[e.id] ?? 0).bounds)
        }
        return bounds.insetBy(dx: -padding, dy: -padding).integral
    }

    private func state(for doc: BoardDocument, rect: CGRect, zoom: Double) -> BoardRenderState {
        var s = BoardRenderState()
        s.nodes = doc.nodes; s.edges = doc.edges; s.zoom = zoom; s.visibleRect = rect; s.showGrid = false; s.isExport = true
        return s
    }

    /// Pixel scale actually used for a PNG of this board (reduced for very large boards).
    func pngScale(for doc: BoardDocument, requested: Double = 2) -> Double {
        let rect = exportRect(for: doc)
        return min(requested, Self.maxPixelDimension / max(rect.width, rect.height, 1))
    }

    func bitmap(_ doc: BoardDocument, scale requested: Double = 2) -> NSBitmapImageRep? {
        let rect = exportRect(for: doc)
        let scale = pngScale(for: doc, requested: requested)
        let w = max(1, Int((rect.width * scale).rounded())), h = max(1, Int((rect.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let base = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        let ctx = base.cgContext
        ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)
        render(doc, rect: rect, scale: scale, into: ctx)
        return rep
    }

    func png(_ doc: BoardDocument, scale: Double = 2) -> Data? {
        bitmap(doc, scale: scale)?.representation(using: .png, properties: [:])
    }

    func pdf(_ doc: BoardDocument) -> Data? {
        let rect = exportRect(for: doc)
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: rect.width, height: rect.height)
        guard let consumer = CGDataConsumer(data: data as CFMutableData), let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { return nil }
        ctx.beginPDFPage(nil)
        ctx.translateBy(x: 0, y: rect.height); ctx.scaleBy(x: 1, y: -1)
        render(doc, rect: rect, scale: 1, into: ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    /// `ctx` must be flipped (origin top-left) and sized `rect.size * scale`.
    private func render(_ doc: BoardDocument, rect: CGRect, scale: Double, into ctx: CGContext) {
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        defer { NSGraphicsContext.current = previous }
        appearance.performAsCurrentDrawingAppearance {
            ctx.saveGState()
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -rect.minX, y: -rect.minY)
            ctx.setFillColor(Theme.NS.canvas.cgColor)
            ctx.fill(rect)
            renderer.draw(state(for: doc, rect: rect, zoom: scale), resources: resources, in: ctx)
            ctx.restoreGState()
        }
    }
}
