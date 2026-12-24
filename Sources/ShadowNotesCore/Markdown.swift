import Foundation

/// Markdown import and export for notes. Deliberately small: the subset ShadowNotes can represent.
public enum Markdown {

    // MARK: Export

    /// - Parameter attachmentPath: maps an attachment ID to the relative path used in the export, or nil if unavailable.
    public static func export(title: String, blocks: [ContentBlock], attachmentPath: (UUID) -> String? = { _ in nil },
                              itemTitle: (UUID) -> String? = { _ in nil }) -> String {
        var lines: [String] = []
        if !title.isEmpty { lines.append("# " + escape(title)); lines.append("") }
        var numberedCounters: [Int: Int] = [:]
        var previousKind: BlockKind?
        for b in blocks {
            if b.kind != .numbered { numberedCounters.removeAll() }
            let isList = b.kind == .bullet || b.kind == .numbered || b.kind == .task
            let previousIsList = previousKind == .bullet || previousKind == .numbered || previousKind == .task
            if previousKind != nil, !(isList && previousIsList), !(b.kind == .quote && previousKind == .quote), lines.last != "" { lines.append("") }
            let pad = String(repeating: "    ", count: b.indent)
            let text = inline(b.runs, itemTitle: itemTitle)
            switch b.kind {
            case .paragraph: lines.append(text)
            case .heading1: lines.append("# " + text)
            case .heading2: lines.append("## " + text)
            case .heading3: lines.append("### " + text)
            case .bullet: lines.append(pad + "- " + text)
            case .numbered:
                let n = (numberedCounters[b.indent] ?? 0) + 1
                numberedCounters[b.indent] = n
                numberedCounters = numberedCounters.filter { $0.key <= b.indent }
                lines.append(pad + "\(n). " + text)
            case .task: lines.append(pad + "- [\(b.checked ? "x" : " ")] " + text)
            case .quote: lines.append("> " + text)
            case .divider: lines.append("---")
            case .code:
                let fence = b.code.contains("```") ? "````" : "```"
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
                lines.append("[\(escape(b.linkTitle.isEmpty ? b.url : b.linkTitle))](\(b.url))")
                if !b.linkSummary.isEmpty { lines.append("> " + escape(b.linkSummary)) }
            }
            previousKind = b.kind
        }
        while lines.last == "" { lines.removeLast() }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func plainText(title: String, blocks: [ContentBlock]) -> String {
        var out: [String] = title.isEmpty ? [] : [title, ""]
        var counter = 0
        for b in blocks {
            if b.kind != .numbered { counter = 0 }
            let pad = String(repeating: "  ", count: b.indent)
            let text = b.plainText.replacingOccurrences(of: "\u{2028}", with: "\n")
            switch b.kind {
            case .bullet: out.append(pad + "• " + text)
            case .numbered: counter += 1; out.append(pad + "\(counter). " + text)
            case .task: out.append(pad + (b.checked ? "[x] " : "[ ] ") + text)
            case .divider: out.append("----------")
            case .image, .video, .audio, .pdf, .file: out.append("[\(b.kind.rawValue)\(text.isEmpty ? "" : ": " + text)]")
            default: out.append(text)
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    private static func encodePath(_ path: String) -> String {
        path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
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
                t = "`" + r.text.replacingOccurrences(of: "`", with: "'") + "`"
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
            if let link = r.link { t = "[" + t + "](" + link + ")" }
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
            let joined = paragraph.joined(separator: " ")
            blocks.append(ContentBlock(kind: .paragraph, runs: parseInline(joined)))
            paragraph = []
        }

        while i < lines.count {
            let raw = lines[i]
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            let indentSpaces = raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            let indent = min(indentSpaces / 2 > 0 ? max(1, indentSpaces / 4 + (indentSpaces % 4 >= 2 ? 1 : 0)) : 0, 6)

            if trimmed.hasPrefix("```") {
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
                i += 2
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") { rows.append(tableCells(lines[i])); i += 1 }
                let width = rows.map(\.count).max() ?? 1
                blocks.append(ContentBlock(kind: .table, table: rows.map { $0 + Array(repeating: "", count: width - $0.count) }))
                continue
            }
            if let item = listItem(trimmed) {
                flushParagraph()
                blocks.append(ContentBlock(kind: item.kind, runs: parseInline(item.text), checked: item.checked, indent: indent))
                i += 1; continue
            }
            paragraph.append(trimmed)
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
    public static func parseInline(_ source: String) -> [InlineRun] {
        var runs: [InlineRun] = []
        var style = InlineRun("")
        var buffer = ""
        let chars = Array(source)
        var i = 0

        func flush() {
            guard !buffer.isEmpty else { return }
            var r = style; r.text = buffer
            if let last = runs.last, last.sameStyle(as: r) { runs[runs.count - 1].text += buffer } else { runs.append(r) }
            buffer = ""
        }
        func has(_ token: String, at index: Int) -> Bool {
            let t = Array(token)
            guard index + t.count <= chars.count else { return false }
            for k in 0..<t.count where chars[index + k] != t[k] { return false }
            return true
        }
        func closes(_ token: String, after index: Int) -> Bool {
            var k = index
            while k < chars.count { if has(token, at: k) { return true }; k += 1 }
            return false
        }

        while i < chars.count {
            let ch = chars[i]
            if ch == "\\", i + 1 < chars.count { buffer.append(chars[i + 1]); i += 2; continue }
            if ch == "`" {
                if let end = chars[(i + 1)...].firstIndex(of: "`") {
                    flush()
                    var r = style; r.code = true; r.text = String(chars[(i + 1)..<end])
                    if !r.text.isEmpty { runs.append(r) }
                    i = end + 1; continue
                }
            }
            if ch == "[" {
                // [label](url)
                var depth = 0, j = i, close = -1
                while j < chars.count {
                    if chars[j] == "\\" { j += 2; continue }
                    if chars[j] == "[" { depth += 1 } else if chars[j] == "]" { depth -= 1; if depth == 0 { close = j; break } }
                    j += 1
                }
                if close > 0, close + 1 < chars.count, chars[close + 1] == "(", let end = chars[(close + 2)...].firstIndex(of: ")") {
                    flush()
                    let label = String(chars[(i + 1)..<close])
                    let url = String(chars[(close + 2)..<end]).trimmingCharacters(in: .whitespaces)
                    let safe = Validation.safeLink(url)
                    for var r in parseInline(label) {
                        r.bold = r.bold || style.bold; r.italic = r.italic || style.italic
                        r.underline = r.underline || style.underline; r.strike = r.strike || style.strike
                        r.highlight = r.highlight || style.highlight
                        r.link = safe
                        runs.append(r)
                    }
                    i = end + 1; continue
                }
            }
            var matched = false
            for (token, keyPath) in [("**", \InlineRun.bold), ("__", \InlineRun.bold), ("~~", \InlineRun.strike), ("==", \InlineRun.highlight)] as [(String, WritableKeyPath<InlineRun, Bool>)] where has(token, at: i) {
                if style[keyPath: keyPath] || closes(token, after: i + 2) {
                    flush(); style[keyPath: keyPath].toggle(); i += 2; matched = true
                }
                break
            }
            if matched { continue }
            if has("<u>", at: i), closes("</u>", after: i + 3) { flush(); style.underline = true; i += 3; continue }
            if has("</u>", at: i), style.underline { flush(); style.underline = false; i += 4; continue }
            if ch == "*" || ch == "_" {
                let prevIsWord = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber)
                let nextIsWord = i + 1 < chars.count && (chars[i + 1].isLetter || chars[i + 1].isNumber)
                let intraword = ch == "_" && prevIsWord && nextIsWord
                if !intraword, style.italic || (i + 1 < chars.count && chars[i + 1] != " " && closes(String(ch), after: i + 1)) {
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
