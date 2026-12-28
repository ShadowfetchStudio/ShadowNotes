import Foundation

/// Current on-disk schema version of the domain model. Bump together with a storage migration.
public let shadowNotesSchemaVersion = 1

public enum ItemKind: String, Codable, CaseIterable, Sendable {
    case note, board
}

/// Where a piece of content came from. Shown unobtrusively; never a substitute for the content itself.
public enum Provenance: String, Codable, Sendable {
    case human, agent, imported, sample
}

public struct Notebook: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var parentID: UUID?
    public var sortIndex: Double
    public var createdAt: Date
    public var modifiedAt: Date
    public var isSample: Bool

    public init(id: UUID = UUID(), name: String, parentID: UUID? = nil, sortIndex: Double = 0,
                createdAt: Date = Date(), modifiedAt: Date = Date(), isSample: Bool = false) {
        self.id = id; self.name = name; self.parentID = parentID; self.sortIndex = sortIndex
        self.createdAt = createdAt; self.modifiedAt = modifiedAt; self.isSample = isSample
    }
}

/// Lightweight row for lists. Content (blocks / nodes) is loaded separately.
public struct ItemSummary: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var kind: ItemKind
    /// `nil` means the Inbox.
    public var notebookID: UUID?
    public var title: String
    public var excerpt: String
    public var createdAt: Date
    public var modifiedAt: Date
    public var trashedAt: Date?
    public var isFavorite: Bool
    public var isPinned: Bool
    public var sortIndex: Double
    /// Monotonic change token used for optimistic concurrency.
    public var revision: Int
    public var provenance: Provenance
    /// Name of the agent client that created the item, when provenance is `.agent`.
    public var sourceName: String?
    public var thumbnailAttachmentID: UUID?
    public var tags: [String]

    public init(id: UUID = UUID(), kind: ItemKind, notebookID: UUID?, title: String, excerpt: String = "",
                createdAt: Date = Date(), modifiedAt: Date = Date(), trashedAt: Date? = nil,
                isFavorite: Bool = false, isPinned: Bool = false, sortIndex: Double = 0, revision: Int = 1,
                provenance: Provenance = .human, sourceName: String? = nil,
                thumbnailAttachmentID: UUID? = nil, tags: [String] = []) {
        self.id = id; self.kind = kind; self.notebookID = notebookID; self.title = title; self.excerpt = excerpt
        self.createdAt = createdAt; self.modifiedAt = modifiedAt; self.trashedAt = trashedAt
        self.isFavorite = isFavorite; self.isPinned = isPinned; self.sortIndex = sortIndex
        self.revision = revision; self.provenance = provenance; self.sourceName = sourceName
        self.thumbnailAttachmentID = thumbnailAttachmentID; self.tags = tags
    }

    public var displayTitle: String { title.isEmpty ? (kind == .note ? "Untitled note" : "Untitled board") : title }
}

// MARK: - Note content

public struct InlineRun: Codable, Hashable, Sendable {
    public var text: String
    public var bold: Bool
    public var italic: Bool
    public var underline: Bool
    public var strike: Bool
    public var code: Bool
    public var highlight: Bool
    public var link: String?

    public init(_ text: String, bold: Bool = false, italic: Bool = false, underline: Bool = false,
                strike: Bool = false, code: Bool = false, highlight: Bool = false, link: String? = nil) {
        self.text = text; self.bold = bold; self.italic = italic; self.underline = underline
        self.strike = strike; self.code = code; self.highlight = highlight; self.link = link
    }

    enum CodingKeys: String, CodingKey { case text = "t", bold = "b", italic = "i", underline = "u", strike = "s", code = "c", highlight = "h", link = "l" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        bold = try c.decodeIfPresent(Bool.self, forKey: .bold) ?? false
        italic = try c.decodeIfPresent(Bool.self, forKey: .italic) ?? false
        underline = try c.decodeIfPresent(Bool.self, forKey: .underline) ?? false
        strike = try c.decodeIfPresent(Bool.self, forKey: .strike) ?? false
        code = try c.decodeIfPresent(Bool.self, forKey: .code) ?? false
        highlight = try c.decodeIfPresent(Bool.self, forKey: .highlight) ?? false
        link = try c.decodeIfPresent(String.self, forKey: .link)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        if bold { try c.encode(true, forKey: .bold) }
        if italic { try c.encode(true, forKey: .italic) }
        if underline { try c.encode(true, forKey: .underline) }
        if strike { try c.encode(true, forKey: .strike) }
        if code { try c.encode(true, forKey: .code) }
        if highlight { try c.encode(true, forKey: .highlight) }
        if let link { try c.encode(link, forKey: .link) }
    }

    /// True when two runs differ only in text and can be merged.
    public func sameStyle(as other: InlineRun) -> Bool {
        bold == other.bold && italic == other.italic && underline == other.underline && strike == other.strike
            && code == other.code && highlight == other.highlight && link == other.link
    }
}

public enum BlockKind: String, Codable, CaseIterable, Sendable {
    case paragraph, heading1, heading2, heading3, bullet, numbered, task, quote
    case divider, code, table
    case image, video, audio, pdf, file, link

    /// Blocks whose content is inline text edited in the main text flow.
    public var isText: Bool {
        switch self {
        case .paragraph, .heading1, .heading2, .heading3, .bullet, .numbered, .task, .quote: return true
        default: return false
        }
    }
    public var isMedia: Bool {
        switch self {
        case .image, .video, .audio, .pdf, .file: return true
        default: return false
        }
    }
}

/// One block of a note. A single flat struct keeps the JSON stable and easy for other tools to read.
public struct ContentBlock: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var kind: BlockKind
    public var runs: [InlineRun]
    public var checked: Bool
    public var indent: Int
    public var attachmentID: UUID?
    public var caption: String
    public var altText: String
    /// Display width as a fraction of the text column (images / video).
    public var widthFraction: Double
    public var language: String
    /// Code text for `.code` blocks.
    public var code: String
    public var url: String
    public var linkTitle: String
    public var linkSummary: String
    public var table: [[String]]

    public init(id: UUID = UUID(), kind: BlockKind = .paragraph, runs: [InlineRun] = [], checked: Bool = false,
                indent: Int = 0, attachmentID: UUID? = nil, caption: String = "", altText: String = "",
                widthFraction: Double = 1, language: String = "", code: String = "", url: String = "",
                linkTitle: String = "", linkSummary: String = "", table: [[String]] = []) {
        self.id = id; self.kind = kind; self.runs = runs; self.checked = checked; self.indent = indent
        self.attachmentID = attachmentID; self.caption = caption; self.altText = altText
        self.widthFraction = widthFraction; self.language = language; self.code = code; self.url = url
        self.linkTitle = linkTitle; self.linkSummary = linkSummary; self.table = table
    }

    public init(_ kind: BlockKind, _ text: String, id: UUID = UUID(), checked: Bool = false) {
        self.init(id: id, kind: kind, runs: text.isEmpty ? [] : [InlineRun(text)], checked: checked)
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, runs, checked, indent, attachmentID, caption, altText, widthFraction, language, code, url, linkTitle, linkSummary, table
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try c.decodeIfPresent(BlockKind.self, forKey: .kind) ?? .paragraph
        runs = try c.decodeIfPresent([InlineRun].self, forKey: .runs) ?? []
        checked = try c.decodeIfPresent(Bool.self, forKey: .checked) ?? false
        indent = try c.decodeIfPresent(Int.self, forKey: .indent) ?? 0
        attachmentID = try c.decodeIfPresent(UUID.self, forKey: .attachmentID)
        caption = try c.decodeIfPresent(String.self, forKey: .caption) ?? ""
        altText = try c.decodeIfPresent(String.self, forKey: .altText) ?? ""
        widthFraction = try c.decodeIfPresent(Double.self, forKey: .widthFraction) ?? 1
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? ""
        code = try c.decodeIfPresent(String.self, forKey: .code) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        linkTitle = try c.decodeIfPresent(String.self, forKey: .linkTitle) ?? ""
        linkSummary = try c.decodeIfPresent(String.self, forKey: .linkSummary) ?? ""
        table = try c.decodeIfPresent([[String]].self, forKey: .table) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        if !runs.isEmpty { try c.encode(runs, forKey: .runs) }
        if checked { try c.encode(true, forKey: .checked) }
        if indent != 0 { try c.encode(indent, forKey: .indent) }
        try c.encodeIfPresent(attachmentID, forKey: .attachmentID)
        if !caption.isEmpty { try c.encode(caption, forKey: .caption) }
        if !altText.isEmpty { try c.encode(altText, forKey: .altText) }
        if widthFraction != 1 { try c.encode(widthFraction, forKey: .widthFraction) }
        if !language.isEmpty { try c.encode(language, forKey: .language) }
        if !code.isEmpty { try c.encode(code, forKey: .code) }
        if !url.isEmpty { try c.encode(url, forKey: .url) }
        if !linkTitle.isEmpty { try c.encode(linkTitle, forKey: .linkTitle) }
        if !linkSummary.isEmpty { try c.encode(linkSummary, forKey: .linkSummary) }
        if !table.isEmpty { try c.encode(table, forKey: .table) }
    }

    /// Plain text used for excerpts and the search index. Internal `shadownotes://` URLs are excluded so private IDs never enter full-text search.
    public var plainText: String {
        switch kind {
        case .code: return code
        case .table: return table.map { $0.joined(separator: " ") }.joined(separator: "\n")
        case .link:
            let searchableURL = url.lowercased().hasPrefix("\(ItemLink.scheme):") ? "" : url
            return [linkTitle, linkSummary, searchableURL].filter { !$0.isEmpty }.joined(separator: " ")
        case .divider: return ""
        case .image, .video, .audio, .pdf, .file: return [caption, altText].filter { !$0.isEmpty }.joined(separator: " ")
        default: return runs.map(\.text).joined()
        }
    }

    /// Links to other ShadowNotes items found in this block (`shadownotes://item/<uuid>`).
    public var linkedItemIDs: [UUID] {
        var urls = runs.compactMap(\.link)
        if !url.isEmpty { urls.append(url) }
        return urls.compactMap(ItemLink.itemID(from:))
    }
}

public enum ItemLink {
    public static let scheme = "shadownotes"
    public static func url(for id: UUID) -> String { "\(scheme)://item/\(id.uuidString)" }
    public static func itemID(from string: String) -> UUID? {
        guard let u = URL(string: string), u.scheme == scheme, u.host == "item" else { return nil }
        return UUID(uuidString: u.lastPathComponent)
    }
}

// MARK: - Attachments

public enum MediaCategory: String, Codable, Sendable {
    case image, video, audio, pdf, text, other
    public var blockKind: BlockKind {
        switch self {
        case .image: return .image
        case .video: return .video
        case .audio: return .audio
        case .pdf: return .pdf
        case .text, .other: return .file
        }
    }
}

public enum AttachmentStorage: String, Codable, Sendable {
    /// Bytes live inside the workspace object store (portable).
    case copied
    /// Only a bookmark to the original file is kept (may become unavailable).
    case linked
}

public enum TextExtractionStatus: String, Codable, Sendable {
    case none, pending, done, unsupported, failed
}

public struct Attachment: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var sha256: String?
    public var filename: String
    /// Uniform Type Identifier, determined from content sniffing where possible.
    public var contentType: String
    public var category: MediaCategory
    public var byteSize: Int64
    public var storage: AttachmentStorage
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var duration: Double?
    public var createdAt: Date
    public var extractedText: String?
    public var textStatus: TextExtractionStatus

    public init(id: UUID = UUID(), sha256: String? = nil, filename: String, contentType: String,
                category: MediaCategory, byteSize: Int64, storage: AttachmentStorage,
                pixelWidth: Int? = nil, pixelHeight: Int? = nil, duration: Double? = nil,
                createdAt: Date = Date(), extractedText: String? = nil, textStatus: TextExtractionStatus = .none) {
        self.id = id; self.sha256 = sha256; self.filename = filename; self.contentType = contentType
        self.category = category; self.byteSize = byteSize; self.storage = storage
        self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight; self.duration = duration
        self.createdAt = createdAt; self.extractedText = extractedText; self.textStatus = textStatus
    }
}

// MARK: - Boards

public enum NodeKind: String, Codable, CaseIterable, Sendable {
    case text, sticky, image, media, noteRef, link, file, checklist, frame
}

public struct ChecklistEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var text: String
    public var done: Bool
    public init(id: UUID = UUID(), text: String, done: Bool = false) { self.id = id; self.text = text; self.done = done }
}

public struct BoardNode: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var kind: NodeKind
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var z: Int
    public var text: String
    /// Style key from the board palette ("paper", "gold", "sage", "sky", "rose", "graphite").
    public var color: String
    public var attachmentID: UUID?
    public var targetItemID: UUID?
    public var url: String
    public var checklist: [ChecklistEntry]
    public var provenance: Provenance

    public init(id: UUID = UUID(), kind: NodeKind = .text, x: Double, y: Double, width: Double = 200, height: Double = 96,
                z: Int = 0, text: String = "", color: String = "paper", attachmentID: UUID? = nil,
                targetItemID: UUID? = nil, url: String = "", checklist: [ChecklistEntry] = [],
                provenance: Provenance = .human) {
        self.id = id; self.kind = kind; self.x = x; self.y = y; self.width = width; self.height = height
        self.z = z; self.text = text; self.color = color; self.attachmentID = attachmentID
        self.targetItemID = targetItemID; self.url = url; self.checklist = checklist; self.provenance = provenance
    }

    enum CodingKeys: String, CodingKey { case id, kind, x, y, width, height, z, text, color, attachmentID, targetItemID, url, checklist, provenance }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try c.decodeIfPresent(NodeKind.self, forKey: .kind) ?? .text
        x = try c.decodeIfPresent(Double.self, forKey: .x) ?? 0
        y = try c.decodeIfPresent(Double.self, forKey: .y) ?? 0
        width = try c.decodeIfPresent(Double.self, forKey: .width) ?? 200
        height = try c.decodeIfPresent(Double.self, forKey: .height) ?? 96
        z = try c.decodeIfPresent(Int.self, forKey: .z) ?? 0
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        color = try c.decodeIfPresent(String.self, forKey: .color) ?? "paper"
        attachmentID = try c.decodeIfPresent(UUID.self, forKey: .attachmentID)
        targetItemID = try c.decodeIfPresent(UUID.self, forKey: .targetItemID)
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        checklist = try c.decodeIfPresent([ChecklistEntry].self, forKey: .checklist) ?? []
        provenance = try c.decodeIfPresent(Provenance.self, forKey: .provenance) ?? .human
    }

    public var centerX: Double { x + width / 2 }
    public var centerY: Double { y + height / 2 }

    public var plainText: String {
        var parts = [text]
        parts.append(contentsOf: checklist.map(\.text))
        if !url.isEmpty, !url.lowercased().hasPrefix("\(ItemLink.scheme):") { parts.append(url) }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

public struct BoardEdge: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var from: UUID
    public var to: UUID
    public var label: String
    public var directed: Bool

    public init(id: UUID = UUID(), from: UUID, to: UUID, label: String = "", directed: Bool = true) {
        self.id = id; self.from = from; self.to = to; self.label = label; self.directed = directed
    }
}

public struct BoardViewport: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var zoom: Double
    public init(x: Double = 0, y: Double = 0, zoom: Double = 1) { self.x = x; self.y = y; self.zoom = zoom }
}

public struct BoardDocument: Codable, Hashable, Sendable {
    public var nodes: [BoardNode]
    public var edges: [BoardEdge]
    public var viewport: BoardViewport
    public init(nodes: [BoardNode] = [], edges: [BoardEdge] = [], viewport: BoardViewport = BoardViewport()) {
        self.nodes = nodes; self.edges = edges; self.viewport = viewport
    }
}

/// A reversible set of changes to a board. `apply` then `inverse` restores the previous state.
public struct BoardChange: Codable, Hashable, Sendable {
    public var upsertNodes: [BoardNode]
    public var deleteNodeIDs: [UUID]
    public var upsertEdges: [BoardEdge]
    public var deleteEdgeIDs: [UUID]

    public init(upsertNodes: [BoardNode] = [], deleteNodeIDs: [UUID] = [], upsertEdges: [BoardEdge] = [], deleteEdgeIDs: [UUID] = []) {
        self.upsertNodes = upsertNodes; self.deleteNodeIDs = deleteNodeIDs
        self.upsertEdges = upsertEdges; self.deleteEdgeIDs = deleteEdgeIDs
    }

    public var isEmpty: Bool { upsertNodes.isEmpty && deleteNodeIDs.isEmpty && upsertEdges.isEmpty && deleteEdgeIDs.isEmpty }

    /// Applies the change to an in-memory document. Deleting a node also deletes its edges.
    public func apply(to doc: inout BoardDocument) {
        let deadNodes = Set(deleteNodeIDs)
        let deadEdges = Set(deleteEdgeIDs)
        if !deadNodes.isEmpty { doc.nodes.removeAll { deadNodes.contains($0.id) } }
        if !deadNodes.isEmpty || !deadEdges.isEmpty {
            doc.edges.removeAll { deadEdges.contains($0.id) || deadNodes.contains($0.from) || deadNodes.contains($0.to) }
        }
        var nodeIndex = Dictionary(uniqueKeysWithValues: doc.nodes.enumerated().map { ($0.element.id, $0.offset) })
        for node in upsertNodes {
            if let i = nodeIndex[node.id] { doc.nodes[i] = node }
            else { nodeIndex[node.id] = doc.nodes.count; doc.nodes.append(node) }
        }
        var edgeIndex = Dictionary(uniqueKeysWithValues: doc.edges.enumerated().map { ($0.element.id, $0.offset) })
        for edge in upsertEdges where edge.from != edge.to && nodeIndex[edge.from] != nil && nodeIndex[edge.to] != nil {
            if let i = edgeIndex[edge.id] { doc.edges[i] = edge }
            else { edgeIndex[edge.id] = doc.edges.count; doc.edges.append(edge) }
        }
    }

    /// Computes the change that undoes `self` when applied to `doc` (call before applying).
    public func inverse(in doc: BoardDocument) -> BoardChange {
        let nodeByID = Dictionary(uniqueKeysWithValues: doc.nodes.map { ($0.id, $0) })
        let edgeByID = Dictionary(uniqueKeysWithValues: doc.edges.map { ($0.id, $0) })
        var inv = BoardChange()
        let deadNodes = Set(deleteNodeIDs)
        for node in upsertNodes {
            if let old = nodeByID[node.id] { inv.upsertNodes.append(old) } else { inv.deleteNodeIDs.append(node.id) }
        }
        for id in deleteNodeIDs { if let old = nodeByID[id] { inv.upsertNodes.append(old) } }
        for edge in upsertEdges {
            if let old = edgeByID[edge.id] { inv.upsertEdges.append(old) } else { inv.deleteEdgeIDs.append(edge.id) }
        }
        for id in deleteEdgeIDs { if let old = edgeByID[id] { inv.upsertEdges.append(old) } }
        // Edges removed implicitly because an endpoint was deleted.
        let explicit = Set(deleteEdgeIDs)
        for edge in doc.edges where !explicit.contains(edge.id) && (deadNodes.contains(edge.from) || deadNodes.contains(edge.to)) {
            inv.upsertEdges.append(edge)
        }
        return inv
    }
}

// MARK: - Search

public struct SearchQuery: Codable, Hashable, Sendable {
    public var text: String
    public var kind: ItemKind?
    /// `.some(nil)` is not representable in Codable; use `inboxOnly` for the Inbox.
    public var notebookID: UUID?
    public var inboxOnly: Bool
    public var tag: String?
    public var modifiedAfter: Date?
    /// Only newly saved rolling searches set this. Keep modifiedAfter as
    /// the saved cutoff for readers that predate rolling Smart Collections.
    public var modifiedWithinDays: Int?
    public var modifiedBefore: Date?
    public var hasMedia: Bool?
    public var favoritesOnly: Bool
    /// Absent in smart collections saved before a pinned scope was available.
    public var pinnedOnly: Bool?
    public var limit: Int
    public var offset: Int

    public init(text: String = "", kind: ItemKind? = nil, notebookID: UUID? = nil, inboxOnly: Bool = false,
                tag: String? = nil, modifiedAfter: Date? = nil, modifiedBefore: Date? = nil,
                hasMedia: Bool? = nil, favoritesOnly: Bool = false, pinnedOnly: Bool? = nil, limit: Int = 50, offset: Int = 0) {
        self.text = text; self.kind = kind; self.notebookID = notebookID; self.inboxOnly = inboxOnly; self.tag = tag
        self.modifiedAfter = modifiedAfter; self.modifiedBefore = modifiedBefore; self.hasMedia = hasMedia
        self.favoritesOnly = favoritesOnly; self.limit = limit; self.offset = offset
        self.pinnedOnly = pinnedOnly
    }

    public var hasFilters: Bool {
        kind != nil || notebookID != nil || inboxOnly || tag != nil || modifiedAfter != nil || modifiedWithinDays != nil
            || modifiedBefore != nil || hasMedia != nil || favoritesOnly || pinnedOnly == true
    }
}

public struct SearchHit: Identifiable, Codable, Hashable, Sendable {
    public var item: ItemSummary
    /// Snippet with matches wrapped in U+E000 … U+E001 private-use markers.
    public var snippet: String
    /// Which field matched best: "title", "body", "tags" or "attachments".
    public var matchedField: String
    public var id: UUID { item.id }
    public init(item: ItemSummary, snippet: String, matchedField: String) {
        self.item = item; self.snippet = snippet; self.matchedField = matchedField
    }
    public static let markStart: Character = "\u{E000}"
    public static let markEnd: Character = "\u{E001}"
    public var plainSnippet: String { snippet.filter { $0 != Self.markStart && $0 != Self.markEnd } }
}

public struct SmartCollection: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var query: SearchQuery
    public init(id: UUID = UUID(), name: String, query: SearchQuery) { self.id = id; self.name = name; self.query = query }
}

public struct RevisionInfo: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var itemID: UUID
    public var createdAt: Date
    public var reason: String
    public var revision: Int
    public var title: String
    public init(id: UUID, itemID: UUID, createdAt: Date, reason: String, revision: Int, title: String) {
        self.id = id; self.itemID = itemID; self.createdAt = createdAt; self.reason = reason; self.revision = revision; self.title = title
    }
}

public struct TagCount: Identifiable, Hashable, Sendable {
    public var name: String
    public var count: Int
    public var id: String { name }
    public init(name: String, count: Int) { self.name = name; self.count = count }
}

public enum ItemSort: String, Codable, CaseIterable, Sendable {
    case updated, created, title, manual
    public var label: String {
        switch self {
        case .updated: return "Date Updated"
        case .created: return "Date Created"
        case .title: return "Title"
        case .manual: return "Manual"
        }
    }
}
