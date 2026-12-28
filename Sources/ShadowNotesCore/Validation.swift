import Foundation

public struct ValidationError: Error, LocalizedError, Equatable, Sendable {
    public var code: String
    public var message: String
    public init(_ code: String, _ message: String) { self.code = code; self.message = message }
    public var errorDescription: String? { message }
}

/// Limits and sanitizers shared by the UI, importers and the agent service.
public enum Limits {
    public static let maxTitleLength = 300
    public static let maxMediaTextLength = 2_000
    public static let maxCodeLanguageLength = 40
    public static let maxBlocksPerNote = 5_000
    public static let maxBlockTextLength = 100_000
    public static let maxTagLength = 60
    public static let maxTagsPerItem = 50
    public static let maxNodesPerBoard = 20_000
    public static let maxEdgesPerBoard = 50_000
    public static let maxNodeTextLength = 20_000
    public static let maxEdgeLabelLength = 200
    public static let maxFilenameLength = 200
    public static let maxNotebookNameLength = 120
    public static let maxNotebookDepth = 4
    public static let maxTableCells = 2_000
    public static let boardCoordinateLimit = 1_000_000.0
}

public enum Validation {
    private static let allowedLinkSchemes: Set<String> = ["http", "https", "mailto", ItemLink.scheme]

    /// Returns a safe single path component. Never returns "", "." or "..", never contains separators.
    public static func sanitizeFilename(_ raw: String, fallback: String = "Untitled") -> String {
        var name = raw.precomposedStringWithCanonicalMapping
        // Keep only the last path component, whatever separators were used.
        if let last = name.split(whereSeparator: { $0 == "/" || $0 == "\\" || $0 == ":" }).last { name = String(last) } else { name = "" }
        name = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "\u{0}" })
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty || name == "." || name == ".." { name = fallback }
        // A single emoji can occupy several UTF-16 units and many UTF-8 bytes.
        // Reserve room for a collision suffix and extension on portable volumes.
        if name.utf8.count > Limits.maxFilenameLength {
            let ext = (name as NSString).pathExtension
            let suffix = ext.isEmpty || ext.utf8.count > 40 ? "" : "." + ext
            let stem = suffix.isEmpty ? name : (name as NSString).deletingPathExtension
            var prefix = ""
            for character in stem {
                guard prefix.utf8.count + character.utf8.count + suffix.utf8.count <= Limits.maxFilenameLength else { break }
                prefix.append(character)
            }
            name = (prefix.isEmpty ? "Untitled" : prefix) + suffix
        }
        return name
    }

    private static func normalizedTitle(_ raw: String) -> String {
        let oneLine = raw.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        let stripped = String(oneLine.unicodeScalars.filter {
            $0 == "\u{200D}" || $0 == "\u{200C}" || !CharacterSet.controlCharacters.contains($0)
        })
        return stripped.trimmingCharacters(in: .whitespaces)
    }

    public static func cleanTitle(_ raw: String) -> String {
        String(normalizedTitle(raw).prefix(Limits.maxTitleLength))
    }

    public static func validatedTitle(_ raw: String) throws -> String {
        let title = normalizedTitle(raw)
        guard title.count <= Limits.maxTitleLength else {
            throw ValidationError("too_large", "Shorten the title to \(Limits.maxTitleLength) characters or fewer.")
        }
        return title
    }

    /// Normalizes a tag: trimmed, no leading #, no commas or newlines, lower-cased for identity.
    private static func tagIdentity(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasPrefix("#") { t.removeFirst() }
        t = t.replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: "\n", with: " ")
        return t.split(separator: " ").joined(separator: "-").lowercased()
    }

    public static func normalizeTag(_ raw: String) -> String? {
        let t = String(tagIdentity(raw).prefix(Limits.maxTagLength)).precomposedStringWithCanonicalMapping
        return t.isEmpty ? nil : t
    }

    /// An editor can ask for a correction before long names collapse into one tag.
    package static func validateTagEntry(_ raw: String) throws {
        let name = tagIdentity(raw)
        guard !name.isEmpty, name.count <= Limits.maxTagLength else {
            throw ValidationError("invalid_argument", "Enter tag names of 1 to \(Limits.maxTagLength) characters.")
        }
    }

    public static func normalizeTags(_ raw: [String]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for r in raw { if let t = normalizeTag(r), seen.insert(t).inserted { out.append(t) } }
        return Array(out.prefix(Limits.maxTagsPerItem))
    }

    /// Only links that are safe to open or store. `javascript:`, `file:` and friends are dropped.
    public static func safeLink(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty, raw.count <= 4_000 else { return nil }
        guard let comps = URLComponents(string: raw), let scheme = comps.scheme?.lowercased(), allowedLinkSchemes.contains(scheme) else { return nil }
        return raw
    }

    /// Normalizes untrusted blocks (from agents, imports, archives). Throws when limits are exceeded.
    public static func sanitizeBlocks(_ blocks: [ContentBlock], regenerateIDs: Bool = false) throws -> [ContentBlock] {
        guard blocks.count <= Limits.maxBlocksPerNote else {
            throw ValidationError("too_large", "A note can hold at most \(Limits.maxBlocksPerNote) blocks.")
        }
        var seen = Set<UUID>()
        return try blocks.map { original in
            var b = original
            if regenerateIDs || !seen.insert(b.id).inserted { b.id = UUID(); seen.insert(b.id) }
            b.indent = min(max(b.indent, 0), 6)
            b.widthFraction = min(max(b.widthFraction, 0.2), 1)
            b.runs = b.runs.compactMap { run in
                var r = run
                r.text = r.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                    .replacingOccurrences(of: "\n", with: "\u{2028}").replacingOccurrences(of: "\u{0}", with: "")
                r.link = safeLink(r.link)
                return r.text.isEmpty ? nil : r
            }
            let runLength = b.runs.reduce(0) { $0 + $1.text.count }
            b.code = b.kind == .code ? b.code.replacingOccurrences(of: "\u{0}", with: "") : ""
            guard runLength + b.code.count <= Limits.maxBlockTextLength else {
                throw ValidationError("too_large", "A single block can hold at most \(Limits.maxBlockTextLength) characters.")
            }
            if b.kind == .link {
                b.url = safeLink(b.url) ?? ""
                b.linkTitle = String(b.linkTitle.replacingOccurrences(of: "\u{0}", with: "").prefix(500))
                b.linkSummary = String(b.linkSummary.replacingOccurrences(of: "\u{0}", with: "").prefix(2_000))
            } else {
                b.url = b.url.isEmpty ? "" : (safeLink(b.url) ?? "")
                b.linkTitle = ""
                b.linkSummary = ""
            }
            if b.kind == .table {
                let width = max(1, b.table.map(\.count).max() ?? 1)
                let rowCount = max(1, b.table.count)
                let (paddedCells, overflow) = rowCount.multipliedReportingOverflow(by: width)
                guard !overflow, paddedCells <= Limits.maxTableCells else {
                    throw ValidationError("too_large", "Tables can hold at most \(Limits.maxTableCells) cells.")
                }
                var totalTableChars = 0
                let normalizedRows: [[String]] = try (b.table.isEmpty ? [[""]] : b.table).map { row in
                    var out: [String] = []
                    out.reserveCapacity(width)
                    for cell in row {
                        let clean = cell.replacingOccurrences(of: "\u{0}", with: "")
                        totalTableChars += clean.count
                        guard totalTableChars <= Limits.maxBlockTextLength else {
                            throw ValidationError("too_large", "A single block can hold at most \(Limits.maxBlockTextLength) characters.")
                        }
                        out.append(clean)
                    }
                    if out.count < width { out.append(contentsOf: repeatElement("", count: width - out.count)) }
                    return out
                }
                b.table = normalizedRows
            } else { b.table = [] }
            if !b.kind.isText { b.runs = [] }
            b.language = b.kind == .code ? b.language.replacingOccurrences(of: "\u{0}", with: "") : ""
            guard b.language.count <= Limits.maxCodeLanguageLength else {
                throw ValidationError("too_large", "Shorten the code language to \(Limits.maxCodeLanguageLength) characters or fewer.")
            }
            if b.kind.isMedia {
                b.caption = b.caption.replacingOccurrences(of: "\u{0}", with: "")
                b.altText = b.altText.replacingOccurrences(of: "\u{0}", with: "")
                guard b.caption.count <= Limits.maxMediaTextLength else {
                    throw ValidationError("too_large", "Shorten the media caption to \(Limits.maxMediaTextLength) characters or fewer.")
                }
                guard b.altText.count <= Limits.maxMediaTextLength else {
                    throw ValidationError("too_large", "Shorten the image description to \(Limits.maxMediaTextLength) characters or fewer.")
                }
            } else {
                b.caption = ""
                b.altText = ""
            }
            return b
        }
    }

    public static func sanitizeNode(_ node: BoardNode) throws -> BoardNode {
        var n = node
        func finite(_ v: Double) -> Bool { v.isFinite && abs(v) <= Limits.boardCoordinateLimit }
        guard finite(n.x), finite(n.y), n.width.isFinite, n.height.isFinite else {
            throw ValidationError("invalid_argument", "Node position or size is not a usable number.")
        }
        n.width = min(max(n.width, 40), 4_000); n.height = min(max(n.height, 28), 4_000)
        guard n.text.count <= Limits.maxNodeTextLength else { throw ValidationError("too_large", "Card text is too long.") }
        n.text = n.text.replacingOccurrences(of: "\u{0}", with: "")
        n.url = safeLink(n.url) ?? ""
        n.checklist = Array(n.checklist.prefix(200)).map { ChecklistEntry(id: $0.id, text: String($0.text.prefix(1_000)), done: $0.done) }
        if !BoardPalette.keys.contains(n.color) { n.color = "paper" }
        return n
    }

    public static func sanitizeEdge(_ edge: BoardEdge) -> BoardEdge {
        var e = edge
        e.label = String(e.label.replacingOccurrences(of: "\n", with: " ").prefix(Limits.maxEdgeLabelLength))
        return e
    }
}

public enum BoardPalette {
    public static let keys: [String] = ["paper", "gold", "sage", "sky", "rose", "graphite"]
    public static func label(_ key: String) -> String { key.prefix(1).uppercased() + key.dropFirst() }
}

public extension Array where Element == ContentBlock {
    var plainText: String { map(\.plainText).filter { !$0.isEmpty }.joined(separator: "\n") }

    func excerpt(limit: Int = 220) -> String {
        var out = ""
        for b in self {
            let t = b.plainText.replacingOccurrences(of: "\u{2028}", with: " ").replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            out += out.isEmpty ? t : "  " + t
            if out.count >= limit { break }
        }
        return out.count > limit ? String(out.prefix(limit)) + "…" : out
    }
}
