import Foundation

/// Markdown import and export for notes. Deliberately small: the subset ShadowNotes can represent.
public enum Markdown {
    /// Nested bullets and tasks interrupt only their own level. The outer
    /// numbered list continues when the writer returns to that indentation.
    public struct ListNumbering {
        private var counters: [Int: Int] = [:]
        public init() {}

        public mutating func next(_ block: ContentBlock) -> Int {
            guard [.numbered, .bullet, .task].contains(block.kind) else {
                if !counters.isEmpty { counters.removeAll(keepingCapacity: true) }
                return 0
            }
            let level = max(0, min(16, block.indent))
            counters = counters.filter { $0.key <= level }
            guard block.kind == .numbered else { counters[level] = nil; return 0 }
            counters[level, default: 0] += 1
            return counters[level] ?? 1
        }
    }

    // MARK: Export

    /// - Parameter attachmentPath: maps an attachment ID to the relative path used in the export, or nil if unavailable.
    public static func export(title: String, blocks: [ContentBlock], attachmentPath: (UUID) -> String? = { _ in nil },
                              itemTitle: (UUID) -> String? = { _ in nil }) -> String {
        var lines: [String] = []
        if !title.isEmpty { lines.append("# " + escape(title)); lines.append("") }
        var numbering = ListNumbering()
        var previousKind: BlockKind?
        for b in blocks {
            let number = numbering.next(b)
            let isList = b.kind == .bullet || b.kind == .numbered || b.kind == .task
            let previousIsList = previousKind == .bullet || previousKind == .numbered || previousKind == .task
            if previousKind != nil, !(isList && previousIsList), !(b.kind == .quote && previousKind == .quote), lines.last != "" { lines.append("") }
            let pad = String(repeating: "    ", count: max(0, min(16, b.indent)))
            let text = inline(b.runs, itemTitle: itemTitle)
            switch b.kind {
            case .paragraph: lines.append(text)
            case .heading1: lines.append("# " + text)
            case .heading2: lines.append("## " + text)
            case .heading3: lines.append("### " + text)
            case .bullet: lines.append(pad + "- " + text)
            case .numbered: lines.append(pad + "\(number). " + text)
            case .task: lines.append(pad + "- [\(b.checked ? "x" : " ")] " + text)
            case .quote: lines.append("> " + text)
            case .divider: lines.append("---")
            case .code:
                let fence = delimiter(around: b.code, minimum: 3)
                lines.append(fence + b.language)
                lines.append(b.code)
                lines.append(fence)
            case .table:
                guard let header = b.table.first else { break }
                func row(_ cells: [String]) -> String { "| " + cells.map { $0.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ") }.joined(separator: " | ") + " |" }
                lines.append(row(header))
                lines.append("| " + header.map { _ in "---" }.joined(separator: " | ") + " |")
                for r in b.table.dropFirst() { lines.append(row(r)) }
            case .image:
                let path = b.attachmentID.flatMap(attachmentPath) ?? ""
                lines.append("![\(escape(b.altText.isEmpty ? b.caption : b.altText))](\(encodePath(path)))")
                if !b.caption.isEmpty { lines.append("*\(escape(b.caption))*") }
            case .video, .audio, .pdf, .file:
                let path = b.attachmentID.flatMap(attachmentPath) ?? ""
                let label = b.caption.isEmpty ? ((path as NSString).lastPathComponent.isEmpty ? b.kind.rawValue : (path as NSString).lastPathComponent) : b.caption
                lines.append("[\(escape(label))](\(encodePath(path)))")
            case .link:
                lines.append("[\(escape(b.linkTitle.isEmpty ? b.url : b.linkTitle))](\(linkDestination(b.url)))")
                if !b.linkSummary.isEmpty { lines.append("> " + escape(b.linkSummary)) }
            }
            previousKind = b.kind
        }
        while lines.last == "" { lines.removeLast() }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func plainText(title: String, blocks: [ContentBlock]) -> String {
        var out: [String] = title.isEmpty ? [] : [title, ""]
        var numbering = ListNumbering()
        for b in blocks {
            let number = numbering.next(b)
            let pad = String(repeating: "  ", count: max(0, min(16, b.indent)))
            let text = b.plainText.replacingOccurrences(of: "\u{2028}", with: "\n")
            switch b.kind {
            case .bullet: out.append(pad + "• " + text)
            case .numbered: out.append(pad + "\(number). " + text)
            case .task: out.append(pad + (b.checked ? "[x] " : "[ ] ") + text)
            case .divider: out.append("----------")
            case .image, .video, .audio, .pdf, .file: out.append("[\(b.kind.rawValue)\(text.isEmpty ? "" : ": " + text)]")
            default: out.append(text)
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    private static func encodePath(_ path: String) -> String {
        path.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "()"))) ?? path
    }

    private static func linkDestination(_ url: String) -> String {
        url.replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
            .replacingOccurrences(of: " ", with: "%20")
    }

    private static func delimiter(around text: String, minimum: Int) -> String {
        var longest = 0, current = 0
        for c in text {
            current = c == "`" ? current + 1 : 0
            longest = max(longest, current)
        }
        return String(repeating: "`", count: max(minimum, longest + 1))
    }

    private static func escape(_ s: String) -> String {
        var out = ""
        for ch in s {
            if "\\`*_[]<>".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    private static func inline(_ runs: [InlineRun], itemTitle: (UUID) -> String?) -> String {
        var out = ""
        for r in runs {
            var t: String
            if r.code {
                let fence = delimiter(around: r.text, minimum: 1)
                let spaces = r.text.hasPrefix(" ") && r.text.hasSuffix(" ") && r.text.contains { $0 != " " }
                let pad = spaces || r.text.hasPrefix("`") || r.text.hasSuffix("`") ? " " : ""
                t = fence + pad + r.text + pad + fence
            } else {
                // Emphasis markers must hug the text, so move surrounding whitespace outside.
                let lead = String(r.text.prefix { $0 == " " })
                let trail = r.text.count > lead.count ? String(r.text.reversed().prefix { $0 == " " }) : ""
                let core = String(r.text.dropFirst(lead.count).dropLast(trail.count))
                t = escape(core).replacingOccurrences(of: "\u{2028}", with: "  \n")
                if !core.isEmpty {
                    if r.highlight { t = "==" + t + "==" }
                    if r.strike { t = "~~" + t + "~~" }
                    if r.underline { t = "<u>" + t + "</u>" }
                    if r.italic { t = "*" + t + "*" }
                    if r.bold { t = "**" + t + "**" }
                }
                t = lead + t + trail
            }
            if let link = r.link {
                t = "[" + t + "](" + linkDestination(link) + ")"
            }
            out += t
        }
        return out
    }

    // MARK: Import

    public struct Parsed: Equatable, Sendable {
        public var title: String
        public var blocks: [ContentBlock]
    }

    /// Parses Markdown into blocks. A leading `# Heading` becomes the title when `extractTitle` is set.
    public static func parse(_ source: String, extractTitle: Bool = true) -> Parsed {
        let text = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = text.components(separatedBy: "\n")
        var blocks: [ContentBlock] = []
        var title = ""
        var paragraph: [String] = []
        var i = 0

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            var joined = ""
            for (index, part) in paragraph.enumerated() {
                if index != 0 && !joined.hasSuffix("\u{2028}") { joined += " " }
                joined += part
            }
            if joined.hasSuffix("\u{2028}") { joined.removeLast() }
            blocks.append(ContentBlock(kind: .paragraph, runs: parseInline(joined)))
            paragraph = []
        }

        while i < lines.count {
            let raw = lines[i]
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            let indentSpaces = raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            let indent = min(indentSpaces / 2 > 0 ? max(1, indentSpaces / 4 + (indentSpaces % 4 >= 2 ? 1 : 0)) : 0, 6)

            if trimmed.hasPrefix("```"), !trimmed.drop(while: { $0 == "`" }).contains("`") {
                flushParagraph()
                let fence = String(trimmed.prefix { $0 == "`" })
                let language = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { code.append(lines[i]); i += 1 }
                blocks.append(ContentBlock(kind: .code, language: language, code: code.joined(separator: "\n")))
                i += 1
                continue
            }
            if trimmed.isEmpty { flushParagraph(); i += 1; continue }
            if let h = heading(trimmed) {
                flushParagraph()
                if extractTitle, h.level == 1, title.isEmpty, blocks.isEmpty {
                    title = parseInline(h.text).map(\.text).joined()
                } else {
                    blocks.append(ContentBlock(kind: h.level == 1 ? .heading1 : (h.level == 2 ? .heading2 : .heading3), runs: parseInline(h.text)))
                }
                i += 1; continue
            }
            if trimmed.count >= 3, Set(trimmed.replacingOccurrences(of: " ", with: "")).isSubset(of: ["-"]) || Set(trimmed.replacingOccurrences(of: " ", with: "")).isSubset(of: ["*"]) || Set(trimmed).isSubset(of: ["_"]),
               trimmed.replacingOccurrences(of: " ", with: "").count >= 3 {
                flushParagraph(); blocks.append(ContentBlock(kind: .divider)); i += 1; continue
            }
            if trimmed.hasPrefix(">") {
                flushParagraph()
                var body = String(trimmed.dropFirst())
                if body.hasPrefix(" ") { body.removeFirst() }
                blocks.append(ContentBlock(kind: .quote, runs: parseInline(body)))
                i += 1; continue
            }
            if trimmed.hasPrefix("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                flushParagraph()
                var rows = [tableCells(trimmed)]
                var width = max(1, rows[0].count)
                i += 2
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    let row = tableCells(lines[i])
                    let nextWidth = max(width, row.count)
                    let (padded, overflow) = (rows.count + 1).multipliedReportingOverflow(by: nextWidth)
                    if overflow || padded > Limits.maxTableCells { break }
                    rows.append(row)
                    width = nextWidth
                    i += 1
                }
                let (totalPadded, overflow) = rows.count.multipliedReportingOverflow(by: width)
                if !overflow, totalPadded <= Limits.maxTableCells {
                    blocks.append(ContentBlock(kind: .table, table: rows.map { $0 + Array(repeating: "", count: width - $0.count) }))
                } else {
                    blocks.append(ContentBlock(kind: .table, table: [[""]]))
                }
                continue
            }
            if let item = listItem(trimmed) {
                flushParagraph()
                blocks.append(ContentBlock(kind: item.kind, runs: parseInline(item.text), checked: item.checked, indent: indent))
                i += 1; continue
            }
            paragraph.append(trimmed + (raw.hasSuffix("  ") ? "\u{2028}" : ""))
            i += 1
        }
        flushParagraph()
        return Parsed(title: title, blocks: blocks)
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        let hashes = line.prefix { $0 == "#" }.count
        guard hashes >= 1, hashes <= 6, line.count > hashes, line[line.index(line.startIndex, offsetBy: hashes)] == " " else { return nil }
        return (min(hashes, 3), String(line.dropFirst(hashes + 1)).trimmingCharacters(in: .whitespaces))
    }

    private static func listItem(_ line: String) -> (kind: BlockKind, text: String, checked: Bool)? {
        for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) {
            let rest = String(line.dropFirst(2))
            let lower = rest.lowercased()
            if lower.hasPrefix("[ ] ") || lower == "[ ]" { return (.task, String(rest.dropFirst(min(4, rest.count))), false) }
            if lower.hasPrefix("[x] ") || lower == "[x]" { return (.task, String(rest.dropFirst(min(4, rest.count))), true) }
            return (.bullet, rest, false)
        }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 9 {
            let rest = line.dropFirst(digits.count)
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") { return (.numbered, String(rest.dropFirst(2)), false) }
        }
        return nil
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("|"), t.contains("-") else { return false }
        return Set(t).isSubset(of: ["|", "-", ":", " "])
    }

    private static func tableCells(_ line: String) -> [String] {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|"), !t.hasSuffix("\\|") { t.removeLast() }
        var cells: [String] = [], current = "", escaped = false
        for ch in t {
            if escaped { current.append(ch); escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if ch == "|" { cells.append(current.trimmingCharacters(in: .whitespaces)); current = "" } else { current.append(ch) }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    /// Inline parser: **bold**, *italic* / _italic_, ~~strike~~, ==highlight==, `code`, <u>underline</u>, [text](url).
    /// Linear-time over unclosed delimiters and bounded in link nesting depth so untrusted input cannot stall or stack-overflow.
    public static func parseInline(_ source: String) -> [InlineRun] {
        parseInline(source, allowLinks: true)
    }

    private static let tokenBoldStar: [Character] = ["*", "*"]
    private static let tokenBoldUnder: [Character] = ["_", "_"]
    private static let tokenStrike: [Character] = ["~", "~"]
    private static let tokenHighlight: [Character] = ["=", "="]
    private static let tokenUnderlineOpen: [Character] = ["<", "u", ">"]
    private static let tokenUnderlineClose: [Character] = ["<", "/", "u", ">"]

    private static func parseInline(_ source: String, allowLinks: Bool) -> [InlineRun] {
        var runs: [InlineRun] = []
        var style = InlineRun("")
        var buffer = ""
        let chars = Array(source)
        let n = chars.count
        var i = 0

        func has(_ token: [Character], at index: Int) -> Bool {
            guard index + token.count <= n else { return false }
            for k in 0..<token.count where chars[index + k] != token[k] { return false }
            return true
        }

        // Precompute the last index of each delimiter in a single O(N) pass so unclosed delimiters never cause O(N^2) rescans.
        var lastDoubleStar = -1, lastDoubleUnder = -1, lastStrike = -1, lastHighlight = -1
        var lastStar = -1, lastUnder = -1, lastCloseU = -1, lastCloseParen = -1
        var latestFence: [Int: Int] = [:], matchingFence: [Int: Int] = [:]
        var scan = 0
        while scan < n {
            let c = chars[scan]
            if c == "\\", scan + 1 < n { scan += 2; continue }
            if c == "`" {
                let start = scan
                while scan < n, chars[scan] == "`" { scan += 1 }
                let length = scan - start
                if let previous = latestFence[length] { matchingFence[previous] = start }
                latestFence[length] = start
                continue
            }
            else if c == ")" { lastCloseParen = scan }
            else if c == "*" {
                lastStar = scan
                if scan + 1 < n && chars[scan + 1] == "*" { lastDoubleStar = scan }
            } else if c == "_" {
                lastUnder = scan
                if scan + 1 < n && chars[scan + 1] == "_" { lastDoubleUnder = scan }
            } else if c == "~", scan + 1 < n && chars[scan + 1] == "~" { lastStrike = scan }
            else if c == "=", scan + 1 < n && chars[scan + 1] == "=" { lastHighlight = scan }
            else if c == "<", has(tokenUnderlineClose, at: scan) { lastCloseU = scan }
            scan += 1
        }

        func flush() {
            guard !buffer.isEmpty else { return }
            var r = style; r.text = buffer
            if let last = runs.last, last.sameStyle(as: r) { runs[runs.count - 1].text += buffer } else { runs.append(r) }
            buffer = ""
        }

        // Track the furthest position scanned when a `[` had no matching `]` to avoid O(N^2) on repeated `[` characters.
        var unclosedBracketFailPos = -1

        while i < n {
            let ch = chars[i]
            if ch == "\\", i + 1 < n { buffer.append(chars[i + 1]); i += 2; continue }
            if ch == "`" {
                let start = i
                while i < n, chars[i] == "`" { i += 1 }
                if let end = matchingFence[start] {
                    flush()
                    var content = chars[i..<end]
                    if content.first == " ", content.last == " ", content.contains(where: { $0 != " " }) {
                        content = content.dropFirst().dropLast()
                    }
                    var r = style; r.code = true; r.text = String(content)
                    if !r.text.isEmpty { runs.append(r) }
                    i = end + (i - start)
                } else {
                    buffer.append(contentsOf: chars[start..<i])
                }
                continue
            }
            if allowLinks, ch == "[", lastCloseParen > i, i > unclosedBracketFailPos {
                // [label](url) — links cannot nest per CommonMark, preventing stack overflow on `[[[...](a)...](a)`.
                var depth = 0, j = i, close = -1
                while j < n {
                    if chars[j] == "\\" { j += 2; continue }
                    if chars[j] == "[" { depth += 1 }
                    else if chars[j] == "]" { depth -= 1; if depth == 0 { close = j; break } }
                    j += 1
                }
                if close < 0 { unclosedBracketFailPos = n }
                if close > 0, close + 1 < n, chars[close + 1] == "(", let end = chars[(close + 2)...].firstIndex(of: ")") {
                    flush()
                    let label = String(chars[(i + 1)..<close])
                    let url = String(chars[(close + 2)..<end]).trimmingCharacters(in: .whitespaces)
                    let safe = Validation.safeLink(url)
                    for var r in parseInline(label, allowLinks: false) {
                        r.bold = r.bold || style.bold; r.italic = r.italic || style.italic
                        r.underline = r.underline || style.underline; r.strike = r.strike || style.strike
                        r.highlight = r.highlight || style.highlight
                        r.link = safe
                        runs.append(r)
                    }
                    i = end + 1; continue
                }
            }
            if has(tokenBoldStar, at: i), style.bold || lastDoubleStar >= i + 2 {
                flush(); style.bold.toggle(); i += 2; continue
            }
            if has(tokenBoldUnder, at: i), style.bold || lastDoubleUnder >= i + 2 {
                flush(); style.bold.toggle(); i += 2; continue
            }
            if has(tokenStrike, at: i), style.strike || lastStrike >= i + 2 {
                flush(); style.strike.toggle(); i += 2; continue
            }
            if has(tokenHighlight, at: i), style.highlight || lastHighlight >= i + 2 {
                flush(); style.highlight.toggle(); i += 2; continue
            }
            if has(tokenUnderlineOpen, at: i), lastCloseU >= i + 3 { flush(); style.underline = true; i += 3; continue }
            if has(tokenUnderlineClose, at: i), style.underline { flush(); style.underline = false; i += 4; continue }
            if ch == "*" || ch == "_" {
                let prevIsWord = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber)
                let nextIsWord = i + 1 < n && (chars[i + 1].isLetter || chars[i + 1].isNumber)
                let intraword = ch == "_" && prevIsWord && nextIsWord
                let lastMatch = ch == "*" ? lastStar : lastUnder
                if !intraword, style.italic || (i + 1 < n && chars[i + 1] != " " && lastMatch >= i + 1) {
                    flush(); style.italic.toggle(); i += 1; continue
                }
            }
            buffer.append(ch)
            i += 1
        }
        flush()
        return runs
    }
}
