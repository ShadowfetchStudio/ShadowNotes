import AppKit
import ShadowNotesCore

/// Source-of-truth attributes stored in the editor's text storage. Display attributes (font, colors, paragraph style)
/// are always derived from these by `BlockTextConverter.applyDisplay`, never edited directly.
public extension NSAttributedString.Key {
    static let snKind = NSAttributedString.Key("sn.kind")
    static let snBlockID = NSAttributedString.Key("sn.id")
    static let snChecked = NSAttributedString.Key("sn.checked")
    static let snIndent = NSAttributedString.Key("sn.indent")
    static let snBold = NSAttributedString.Key("sn.bold")
    static let snItalic = NSAttributedString.Key("sn.italic")
    static let snCode = NSAttributedString.Key("sn.code")
    static let snHighlight = NSAttributedString.Key("sn.highlight")
    static let snStrike = NSAttributedString.Key("sn.strike")
    static let snUnderline = NSAttributedString.Key("sn.underline")
    static let snLink = NSAttributedString.Key("sn.link")
}

/// A non-text block (media, table, code, divider, link card) embedded in the text flow as a single attachment character.
/// The attachment only reserves space; an overlay view draws the content.
public final class BlockAttachment: NSTextAttachment {
    public var block: ContentBlock
    /// Height of the overlay content, updated by the embed view when its content changes.
    public var contentHeight: CGFloat
    /// Aspect ratio (height / width) for images and video, from the attachment's pixel size.
    public var aspect: CGFloat?

    public init(block: ContentBlock, aspect: CGFloat? = nil) {
        self.block = block
        self.aspect = aspect
        self.contentHeight = 0
        super.init(data: nil, ofType: nil)
        self.attachmentCell = BlockAttachmentCell(owner: self)
    }

    required init?(coder: NSCoder) { fatalError("BlockAttachment is not archived") }

    public func height(forWidth width: CGFloat) -> CGFloat {
        if contentHeight > 0 { return contentHeight }
        return BlockAttachment.defaultHeight(for: block, width: width, aspect: aspect)
    }

    public static func defaultHeight(for block: ContentBlock, width: CGFloat, aspect: CGFloat?) -> CGFloat {
        let w = width * CGFloat(block.widthFraction)
        switch block.kind {
        case .image: return min(max(w * (aspect ?? 0.62), 100), 960) + 36
        case .video: return min(max(w * (aspect ?? 0.5625), 160), 760) + 36
        case .audio: return 92
        case .pdf: return 500
        case .file: return 68
        case .link: return 76
        case .table: return CGFloat(max(block.table.count, 1)) * 31 + 46
        case .code: return CGFloat(max(block.code.components(separatedBy: "\n").count, 1)) * 19 + 58
        case .divider: return 22
        default: return 40
        }
    }
}

final class BlockAttachmentCell: NSTextAttachmentCell {
    weak var owner: BlockAttachment?
    init(owner: BlockAttachment) { self.owner = owner; super.init(textCell: "") }
    required init(coder: NSCoder) { fatalError() }

    override func cellFrame(for textContainer: NSTextContainer, proposedLineFragment lineFrag: NSRect, glyphPosition position: NSPoint, characterIndex charIndex: Int) -> NSRect {
        let width = max(lineFrag.width - 2 * textContainer.lineFragmentPadding, 120)
        return NSRect(x: 0, y: 0, width: width, height: owner?.height(forWidth: width) ?? 40)
    }
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {}
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?, characterIndex charIndex: Int, layoutManager: NSLayoutManager) {}
    override func wantsToTrackMouse() -> Bool { false }
}

public enum BlockTextConverter {
    static let attachmentCharacter = "\u{FFFC}"

    // MARK: Styles

    static func baseFont(_ kind: BlockKind, scale: CGFloat) -> NSFont {
        switch kind {
        case .heading1: return Theme.Font.serif(26 * scale, weight: .bold)
        case .heading2: return Theme.Font.serif(20.5 * scale, weight: .semibold)
        case .heading3: return .systemFont(ofSize: 16.5 * scale, weight: .semibold)
        default: return Theme.Font.body(scale: scale)
        }
    }

    static func font(kind: BlockKind, bold: Bool, italic: Bool, code: Bool, scale: CGFloat) -> NSFont {
        if code { return .monospacedSystemFont(ofSize: (Theme.Font.bodySize - 1.5) * scale, weight: bold ? .semibold : .regular) }
        var font = baseFont(kind, scale: scale)
        var traits: NSFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.bold) }
        if italic || kind == .quote { traits.insert(.italic) }
        if !traits.isEmpty {
            let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits))
            font = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        }
        return font
    }

    static let listIndentStep: CGFloat = 24
    static let listBaseIndent: CGFloat = 26

    static func paragraphStyle(kind: BlockKind, indent: Int) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.paragraphSpacing = 8
        switch kind {
        case .heading1: style.paragraphSpacingBefore = 16; style.paragraphSpacing = 8; style.lineSpacing = 1
        case .heading2: style.paragraphSpacingBefore = 14; style.paragraphSpacing = 6; style.lineSpacing = 1
        case .heading3: style.paragraphSpacingBefore = 10; style.paragraphSpacing = 4
        case .bullet, .numbered, .task:
            let x = listBaseIndent + CGFloat(indent) * listIndentStep
            style.firstLineHeadIndent = x; style.headIndent = x; style.paragraphSpacing = 4
        case .quote:
            style.firstLineHeadIndent = 18; style.headIndent = 18; style.paragraphSpacing = 6
        case .paragraph: break
        default: style.paragraphSpacing = 10; style.paragraphSpacingBefore = 4; style.lineSpacing = 0
        }
        return style
    }

    /// Source attributes for a paragraph of `kind`.
    static func paragraphAttributes(kind: BlockKind, id: UUID, checked: Bool = false, indent: Int = 0) -> [NSAttributedString.Key: Any] {
        [.snKind: kind.rawValue, .snBlockID: id.uuidString, .snChecked: checked, .snIndent: indent]
    }

    // MARK: Blocks → text

    public static func attributedString(from blocks: [ContentBlock], scale: CGFloat = 1, aspect: (UUID) -> CGFloat? = { _ in nil }) -> NSMutableAttributedString {
        let out = NSMutableAttributedString()
        for block in blocks { out.append(paragraph(for: block, aspect: aspect)) }
        applyDisplay(out, range: NSRange(location: 0, length: out.length), scale: scale)
        return out
    }

    /// One block as a paragraph including its terminating newline, carrying source attributes only.
    public static func paragraph(for block: ContentBlock, aspect: (UUID) -> CGFloat? = { _ in nil }) -> NSMutableAttributedString {
        let para = paragraphAttributes(kind: block.kind, id: block.id, checked: block.checked, indent: block.indent)
        let out = NSMutableAttributedString()
        if block.kind.isText {
            for run in block.runs {
                var attrs = para
                if run.bold { attrs[.snBold] = true }
                if run.italic { attrs[.snItalic] = true }
                if run.underline { attrs[.snUnderline] = true }
                if run.strike { attrs[.snStrike] = true }
                if run.code { attrs[.snCode] = true }
                if run.highlight { attrs[.snHighlight] = true }
                if let link = run.link { attrs[.snLink] = link }
                out.append(NSAttributedString(string: run.text, attributes: attrs))
            }
        } else {
            let attachment = BlockAttachment(block: block, aspect: block.attachmentID.flatMap(aspect))
            let s = NSMutableAttributedString(attachment: attachment)
            s.addAttributes(para, range: NSRange(location: 0, length: s.length))
            out.append(s)
        }
        out.append(NSAttributedString(string: "\n", attributes: para))
        return out
    }

    // MARK: Text → blocks

    public struct Extraction {
        public var blocks: [ContentBlock]
        /// Paragraph ranges whose block ID had to be replaced because it duplicated an earlier paragraph (after a split or paste).
        public var reassigned: [(range: NSRange, id: UUID)]
    }

    public static func blocks(from text: NSAttributedString) -> Extraction {
        var blocks: [ContentBlock] = []
        var reassigned: [(NSRange, UUID)] = []
        var seen = Set<UUID>()
        let ns = text.string as NSString
        var location = 0
        while location < ns.length {
            let range = ns.paragraphRange(for: NSRange(location: location, length: 0))
            defer { location = NSMaxRange(range) }
            var contentRange = range
            if contentRange.length > 0, ns.character(at: NSMaxRange(contentRange) - 1) == 10 { contentRange.length -= 1 }
            let attrs = text.attributes(at: range.location, effectiveRange: nil)
            var kind = (attrs[.snKind] as? String).flatMap(BlockKind.init(rawValue:)) ?? .paragraph
            var id = (attrs[.snBlockID] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
            let fresh = !seen.insert(id).inserted || attrs[.snBlockID] == nil
            if fresh { id = UUID(); seen.insert(id); reassigned.append((range, id)) }

            // Split the paragraph around any embedded attachments; normally there is at most one and nothing else.
            var segmentStart = contentRange.location
            var emittedText = false
            func emitText(_ r: NSRange) {
                guard r.length > 0 || !emittedText else { return }
                if !kind.isText { kind = .paragraph }
                var block = ContentBlock(id: emittedText ? UUID() : id, kind: kind)
                block.checked = (attrs[.snChecked] as? Bool) ?? false
                block.indent = (attrs[.snIndent] as? Int) ?? 0
                block.runs = runs(in: text, range: r)
                blocks.append(block)
                emittedText = true
            }
            var attachments: [(Int, BlockAttachment)] = []
            text.enumerateAttribute(.attachment, in: contentRange) { value, r, _ in
                if let a = value as? BlockAttachment { attachments.append((r.location, a)) }
            }
            if attachments.isEmpty {
                emitText(contentRange)
            } else {
                for (index, attachment) in attachments {
                    if index > segmentStart { emitText(NSRange(location: segmentStart, length: index - segmentStart)) }
                    var block = attachment.block
                    if !seen.insert(block.id).inserted && block.id != id { block.id = UUID(); attachment.block.id = block.id; seen.insert(block.id) }
                    blocks.append(block)
                    segmentStart = index + 1
                    emittedText = true
                }
                if segmentStart < NSMaxRange(contentRange) { emitText(NSRange(location: segmentStart, length: NSMaxRange(contentRange) - segmentStart)) }
            }
        }
        return Extraction(blocks: blocks, reassigned: reassigned)
    }

    static func runs(in text: NSAttributedString, range: NSRange) -> [InlineRun] {
        var runs: [InlineRun] = []
        text.enumerateAttributes(in: range) { attrs, r, _ in
            let string = (text.string as NSString).substring(with: r).replacingOccurrences(of: attachmentCharacter, with: "")
            guard !string.isEmpty else { return }
            let run = InlineRun(string, bold: attrs[.snBold] as? Bool ?? false, italic: attrs[.snItalic] as? Bool ?? false,
                                underline: attrs[.snUnderline] as? Bool ?? false, strike: attrs[.snStrike] as? Bool ?? false,
                                code: attrs[.snCode] as? Bool ?? false, highlight: attrs[.snHighlight] as? Bool ?? false,
                                link: Validation.safeLink(attrs[.snLink] as? String))
            if let last = runs.last, last.sameStyle(as: run) { runs[runs.count - 1].text += string } else { runs.append(run) }
        }
        return runs
    }

    // MARK: Display attributes

    /// Makes paragraph-level source attributes uniform across each paragraph touched by `range` and derives display attributes.
    /// Safe to call from `NSTextStorageDelegate.willProcessEditing` because it only changes attributes.
    public static func applyDisplay(_ storage: NSMutableAttributedString, range: NSRange, scale: CGFloat) {
        let ns = storage.string as NSString
        guard ns.length > 0 else { return }
        let clamped = NSRange(location: min(range.location, ns.length), length: min(range.length, ns.length - min(range.location, ns.length)))
        let full = ns.paragraphRange(for: clamped)
        var location = full.location
        while location < NSMaxRange(full) {
            let para = ns.paragraphRange(for: NSRange(location: location, length: 0))
            defer { location = NSMaxRange(para) }
            guard para.length > 0 else { break }
            var attrs = storage.attributes(at: para.location, effectiveRange: nil)
            var kind = (attrs[.snKind] as? String).flatMap(BlockKind.init(rawValue:)) ?? .paragraph
            var hasAttachment = false
            storage.enumerateAttribute(.attachment, in: para) { value, _, stop in
                if let a = value as? BlockAttachment { hasAttachment = true; kind = a.block.kind; attrs[.snBlockID] = a.block.id.uuidString; stop.pointee = true }
            }
            if !kind.isText && !hasAttachment { kind = .paragraph; attrs[.snBlockID] = UUID().uuidString }
            let checked = (attrs[.snChecked] as? Bool) ?? false
            let indent = kind == .bullet || kind == .numbered || kind == .task ? min(max((attrs[.snIndent] as? Int) ?? 0, 0), 6) : 0
            let id = (attrs[.snBlockID] as? String) ?? UUID().uuidString
            storage.addAttributes([.snKind: kind.rawValue, .snBlockID: id, .snChecked: kind == .task && checked, .snIndent: indent,
                                   .paragraphStyle: paragraphStyle(kind: kind, indent: indent)], range: para)
            let dimmed = kind == .task && checked
            storage.enumerateAttributes(in: para) { run, r, _ in
                if run[.attachment] != nil { return }
                let code = run[.snCode] as? Bool ?? false
                let link = run[.snLink] as? String
                let highlight = run[.snHighlight] as? Bool ?? false
                let ink: NSColor
                if highlight { ink = link == nil ? Theme.NS.ink : Theme.NS.highlightedLink }
                else if link != nil { ink = Theme.NS.accent }
                else if dimmed { ink = Theme.NS.tertiaryInk }
                else { ink = kind == .quote ? Theme.NS.secondaryInk : Theme.NS.ink }
                var display: [NSAttributedString.Key: Any] = [
                    .font: font(kind: kind, bold: run[.snBold] as? Bool ?? false, italic: run[.snItalic] as? Bool ?? false, code: code, scale: scale),
                    .foregroundColor: ink,
                ]
                let underline = (run[.snUnderline] as? Bool ?? false) || link != nil
                let strike = (run[.snStrike] as? Bool ?? false) || dimmed
                storage.addAttributes(display, range: r)
                display.removeAll()
                if underline { storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r) } else { storage.removeAttribute(.underlineStyle, range: r) }
                if strike { storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: r) } else { storage.removeAttribute(.strikethroughStyle, range: r) }
                if highlight { storage.addAttribute(.backgroundColor, value: Theme.NS.highlight, range: r) }
                else if code { storage.addAttribute(.backgroundColor, value: Theme.NS.codeBackground, range: r) }
                else { storage.removeAttribute(.backgroundColor, range: r) }
                if let link, let url = URL(string: link) { storage.addAttribute(.link, value: url, range: r); storage.addAttribute(.toolTip, value: link, range: r) }
                else { storage.removeAttribute(.link, range: r); storage.removeAttribute(.toolTip, range: r) }
            }
        }
    }

    // MARK: Pasted rich text

    /// Converts foreign rich text (RTF from other apps) into blocks, keeping bold, italic, underline, strikethrough, links,
    /// list structure and heading-sized text. Everything else (fonts, colors, layout) is dropped.
    public static func blocks(fromForeign text: NSAttributedString) -> [ContentBlock] {
        var blocks: [ContentBlock] = []
        let ns = text.string as NSString
        var location = 0
        while location < ns.length {
            let range = ns.paragraphRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(range)
            var content = range
            while content.length > 0, let scalar = UnicodeScalar(ns.character(at: NSMaxRange(content) - 1)), CharacterSet.newlines.contains(scalar) { content.length -= 1 }
            var block = ContentBlock(kind: .paragraph)
            var maxSize: CGFloat = 0, allBold = content.length > 0
            var runs: [InlineRun] = []
            text.enumerateAttributes(in: content) { attrs, r, _ in
                let string = ns.substring(with: r).replacingOccurrences(of: attachmentCharacter, with: "")
                guard !string.isEmpty else { return }
                let font = attrs[.font] as? NSFont
                let traits = font?.fontDescriptor.symbolicTraits ?? []
                maxSize = max(maxSize, font?.pointSize ?? 0)
                if !traits.contains(.bold) { allBold = false }
                let link = (attrs[.link] as? URL)?.absoluteString ?? (attrs[.link] as? String)
                let run = InlineRun(string, bold: traits.contains(.bold), italic: traits.contains(.italic),
                                    underline: (attrs[.underlineStyle] as? Int ?? 0) != 0 && link == nil,
                                    strike: (attrs[.strikethroughStyle] as? Int ?? 0) != 0, code: traits.contains(.monoSpace),
                                    link: Validation.safeLink(link))
                if let last = runs.last, last.sameStyle(as: run) { runs[runs.count - 1].text += string } else { runs.append(run) }
            }
            if content.length > 0, let style = text.attribute(.paragraphStyle, at: content.location, effectiveRange: nil) as? NSParagraphStyle, let list = style.textLists.last {
                let format = list.markerFormat.rawValue
                block.kind = format.contains("decimal") || format.contains("alpha") || format.contains("roman") ? .numbered : .bullet
                block.indent = min(max(style.textLists.count - 1, 0), 6)
                // Strip the literal "\t•\t" marker text that RTF lists carry.
                if var first = runs.first {
                    let parts = first.text.components(separatedBy: "\t")
                    if parts.count >= 3, parts[0].isEmpty { first.text = parts.dropFirst(2).joined(separator: "\t"); runs[0] = first }
                    if runs[0].text.isEmpty { runs.removeFirst() }
                }
            } else if maxSize >= 24 { block.kind = .heading1 } else if maxSize >= 19 { block.kind = .heading2 } else if maxSize >= 16.5 && allBold { block.kind = .heading3 }
            if block.kind != .paragraph && block.kind.isText && block.kind != .bullet && block.kind != .numbered {
                runs = runs.map { var r = $0; r.bold = false; return r }   // heading weight comes from the style
            }
            block.runs = runs
            blocks.append(block)
        }
        while let last = blocks.last, last.runs.isEmpty, blocks.count > 1 { blocks.removeLast() }
        return blocks
    }

    public static func blocks(fromPlainText text: String) -> [ContentBlock] {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n").map { ContentBlock(.paragraph, $0) }
    }
}
