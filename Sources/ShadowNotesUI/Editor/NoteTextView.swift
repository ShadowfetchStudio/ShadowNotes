import AppKit
import ShadowNotesCore

public extension NSPasteboard.PasteboardType {
    /// Structured blocks copied from a ShadowNotes note (keeps formatting and block types between notes).
    static let shadowNotesBlocks = NSPasteboard.PasteboardType("studio.shadowfetch.shadownotes.blocks")
    /// A note or board dragged from the item list; the payload is its UUID string.
    static let shadowNotesItem = NSPasteboard.PasteboardType("studio.shadowfetch.shadownotes.item")
}

@MainActor
public protocol NoteTextViewHost: AnyObject {
    func noteTextDidChange()
    func embedView(for attachment: BlockAttachment, in textView: NoteTextView) -> NSView
    /// Imports files and returns the blocks to insert for them.
    func importFiles(_ urls: [URL]) async -> [ContentBlock]
    func importImageData(_ data: Data, suggestedName: String) -> ContentBlock?
    func aspect(forAttachment id: UUID) -> CGFloat?
    func open(link: URL)
    func title(forItem id: UUID) -> String?
    /// Moves keyboard focus to the note's title field.
    func focusTitle()
}

public extension NoteTextViewHost {
    func focusTitle() {}
}

/// Draws list markers, checkboxes and quote bars in the paragraph's indent area.
final class NoteLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, storage.length > 0 else { return }
        let ns = storage.string as NSString
        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        var location = ns.paragraphRange(for: NSRange(location: charRange.location, length: 0)).location
        while location < NSMaxRange(charRange), location < ns.length {
            let para = ns.paragraphRange(for: NSRange(location: location, length: 0))
            defer { location = NSMaxRange(para) }
            let attrs = storage.attributes(at: para.location, effectiveRange: nil)
            guard let kind = (attrs[.snKind] as? String).flatMap(BlockKind.init(rawValue:)) else { continue }
            guard kind == .bullet || kind == .numbered || kind == .task || kind == .quote else { continue }
            let glyphs = glyphRange(forCharacterRange: para, actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            let firstLine = lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let style = attrs[.paragraphStyle] as? NSParagraphStyle
            let headIndent = (style?.headIndent ?? 26) + (textContainers.first?.lineFragmentPadding ?? 5)
            let font = (attrs[.font] as? NSFont) ?? Theme.Font.body()
            let baseline = origin.y + firstLine.minY + (style?.paragraphSpacingBefore ?? 0)
            switch kind {
            case .quote:
                Theme.NS.gold.withAlphaComponent(0.8).setFill()
                NSBezierPath(roundedRect: quoteBarRect(forGlyphs: glyphs).offsetBy(dx: origin.x, dy: origin.y), xRadius: 1.5, yRadius: 1.5).fill()
            case .bullet:
                let indent = attrs[.snIndent] as? Int ?? 0
                let d: CGFloat = 5.5
                let rect = NSRect(x: origin.x + headIndent - 16, y: baseline + (font.ascender - font.descender + font.leading) / 2 - d / 2 + 0.5, width: d, height: d)
                Theme.NS.secondaryInk.setFill(); Theme.NS.secondaryInk.setStroke()
                let path = indent % 2 == 0 ? NSBezierPath(ovalIn: rect) : NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
                if indent % 2 == 0 { path.fill() } else { path.lineWidth = 1; path.stroke() }
            case .numbered:
                let number = NoteLayoutManager.ordinal(in: storage, paragraph: para)
                let label = NSAttributedString(string: "\(number).", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular), .foregroundColor: Theme.NS.secondaryInk])
                let size = label.size()
                label.draw(at: NSPoint(x: origin.x + headIndent - size.width - 6, y: baseline))
            case .task:
                let checked = attrs[.snChecked] as? Bool ?? false
                let box = NoteLayoutManager.checkboxRect(lineOrigin: NSPoint(x: origin.x, y: baseline), headIndent: headIndent, font: font)
                let path = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4)
                if checked {
                    Theme.NS.accent.setFill(); path.fill()
                    let tick = NSBezierPath()
                    tick.move(to: NSPoint(x: box.minX + 3.6, y: box.midY + 0.4))
                    tick.line(to: NSPoint(x: box.minX + 6.3, y: box.maxY - 3.8))
                    tick.line(to: NSPoint(x: box.maxX - 3.2, y: box.minY + 4))
                    tick.lineWidth = 1.7; tick.lineCapStyle = .round; tick.lineJoinStyle = .round
                    Theme.NS.paper.setStroke(); tick.stroke()
                } else {
                    Theme.NS.tertiaryInk.setStroke(); path.lineWidth = 1.3; path.stroke()
                }
            default: break
            }
        }
    }

    /// The bar beside a quote, in container coordinates: from the top of its first line of text to the bottom of its last.
    func quoteBarRect(forGlyphs glyphs: NSRange) -> NSRect {
        var top = CGFloat.greatestFiniteMagnitude, bottom = -CGFloat.greatestFiniteMagnitude
        enumerateLineFragments(forGlyphRange: glyphs) { [self] line, _, _, range, _ in
            let index = characterIndexForGlyph(at: range.location)
            let font = (textStorage?.attribute(.font, at: index, effectiveRange: nil) as? NSFont) ?? Theme.Font.body()
            let baseline = line.minY + location(forGlyphAt: range.location).y
            top = min(top, baseline - font.ascender)
            bottom = max(bottom, baseline - font.descender)
        }
        guard bottom > top else { return .zero }
        return NSRect(x: 6, y: top, width: 3, height: bottom - top)
    }

    static func checkboxRect(lineOrigin: NSPoint, headIndent: CGFloat, font: NSFont) -> NSRect {
        let side: CGFloat = 15
        let lineHeight = font.ascender - font.descender + font.leading
        return NSRect(x: lineOrigin.x + headIndent - side - 7, y: lineOrigin.y + (lineHeight - side) / 2 + 0.5, width: side, height: side)
    }

    /// 1-based position of a numbered paragraph within its run at the same indent.
    static func ordinal(in storage: NSTextStorage, paragraph: NSRange) -> Int {
        let ns = storage.string as NSString
        let indent = storage.attribute(.snIndent, at: paragraph.location, effectiveRange: nil) as? Int ?? 0
        var count = 1, location = paragraph.location, guardSteps = 0
        while location > 0, guardSteps < 2_000 {
            guardSteps += 1
            let previous = ns.paragraphRange(for: NSRange(location: location - 1, length: 0))
            let attrs = storage.attributes(at: previous.location, effectiveRange: nil)
            let kind = attrs[.snKind] as? String, prevIndent = attrs[.snIndent] as? Int ?? 0
            if prevIndent > indent, kind == BlockKind.numbered.rawValue || kind == BlockKind.bullet.rawValue || kind == BlockKind.task.rawValue { location = previous.location; continue }
            guard kind == BlockKind.numbered.rawValue, prevIndent == indent else { break }
            count += 1
            location = previous.location
        }
        return count
    }
}

/// The note editor's text view: native text editing with block semantics layered on top.
public final class NoteTextView: NSTextView, NSTextStorageDelegate, NSLayoutManagerDelegate {
    public weak var host: NoteTextViewHost?
    private var editGeneration: UInt64 = 0
    private var afterComposition: [() -> Void] = []
    public var scale: CGFloat = 1 { didSet { if scale != oldValue { restyleEverything() } } }
    /// When true, expands the note column to fill wide windows for 4K video, graphics, and tables.
    public var isExpandedWidth: Bool = false {
        didSet {
            guard isExpandedWidth != oldValue else { return }
            updateInsets()
            if let storage = textStorage, storage.length > 0 {
                layoutManager?.invalidateLayout(forCharacterRange: NSRange(location: 0, length: storage.length), actualCharacterRange: nil)
            }
            scheduleOverlayLayout()
        }
    }
    /// Height reserved at the top for the title and metadata header.
    public var headerHeight: CGFloat = 0 { didSet { updateInsets() } }
    /// The title and metadata header; it scrolls with the text.
    public var headerView: NSView? {
        didSet { oldValue?.removeFromSuperview(); if let headerView { addSubview(headerView) }; relayoutHeader() }
    }
    public private(set) var isLoading = false
    private var overlays: [UUID: NSView] = [:]
    private var overlayLayoutScheduled = false
    private var scrollObserver: NSObjectProtocol?
    // NSTextView otherwise inherits its window's manager. Replacing the
    // document in a split view would leave undo targeting the previous note.
    private let noteUndoManager: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = 100
        return manager
    }()
    public override var undoManager: UndoManager? { noteUndoManager }

    // AppKit can route the standard menu selectors to NSWindow even when
    // the text system registered the edit in our document-local manager.
    @objc func undo(_ sender: Any?) {
        guard isEditable, !hasMarkedText(), noteUndoManager.canUndo else { return }
        breakUndoCoalescing()
        noteUndoManager.undo()
    }

    @objc func redo(_ sender: Any?) {
        guard isEditable, !hasMarkedText(), noteUndoManager.canRedo else { return }
        breakUndoCoalescing()
        noteUndoManager.redo()
    }

    public override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            item.title = noteUndoManager.undoMenuItemTitle
            return isEditable && !hasMarkedText() && noteUndoManager.canUndo
        case #selector(redo(_:)):
            item.title = noteUndoManager.redoMenuItemTitle
            return isEditable && !hasMarkedText() && noteUndoManager.canRedo
        default:
            return super.validateMenuItem(item)
        }
    }

    public static func make() -> NoteTextView {
        let storage = NSTextStorage()
        let layout = NoteLayoutManager()
        layout.allowsNonContiguousLayout = true
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        let view = NoteTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), textContainer: container)
        view.configure()
        return view
    }

    private func configure() {
        textStorage?.delegate = self
        layoutManager?.delegate = self
        isRichText = true
        allowsUndo = true
        importsGraphics = false
        usesFontPanel = false
        usesRuler = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = true
        allowsImageEditing = false
        drawsBackground = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        minSize = NSSize(width: 0, height: 0)
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        insertionPointColor = .textInsertionPointColor
        selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor, .foregroundColor: NSColor.selectedTextColor]
        linkTextAttributes = [.cursor: NSCursor.pointingHand]
        typingAttributes = defaultTypingAttributes()
        setAccessibilityLabel("Note body")
        registerForDraggedTypes([.fileURL, .shadowNotesItem])
        updateInsets()
    }

    deinit { if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) } }

    private var waitingForWindow = false

    /// A one-shot request follows this particular editor to its own window.
    /// A delayed app-wide action can instead steal focus in another document.
    func requestWritingFocus() {
        guard let window else { waitingForWindow = true; return }
        waitingForWindow = false
        guard isEditable else { return }
        if !window.isKeyWindow { window.initialFirstResponder = self }
        window.makeFirstResponder(self)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if waitingForWindow, window != nil { requestWritingFocus() }
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        guard let clip = enclosingScrollView?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleOverlayLayout() }
        }
    }

    public override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        updateInsets()
        if widthChanged { placeHeader() }
        scheduleOverlayLayout()
    }

    private var columnLimit: CGFloat {
        isExpandedWidth ? Theme.expandedTextColumnWidth : Theme.textColumnWidth
    }

    private func updateInsets() {
        let side = max(32, (bounds.width - columnLimit) / 2)
        let inset = NSSize(width: side.rounded(), height: headerHeight + 16)
        if textContainerInset != inset { textContainerInset = inset }
        placeHeader()
    }

    private var headerColumn: NSRect {
        let side = max(32, (bounds.width - columnLimit) / 2).rounded() + 5
        return NSRect(x: side, y: 20, width: max(120, bounds.width - side * 2), height: 0)
    }

    private func placeHeader() {
        guard let headerView else { return }
        var frame = headerColumn
        frame.size.height = max(0, headerHeight - 18)
        if headerView.frame != frame { headerView.frame = frame }
    }

    // AppKit can scroll the insertion point while the hosting view measures its
    // title. Restore the intended origin only once, after that first measurement.
    var initialScrollOffset: CGFloat? = 0

    /// Called by the header when its natural height changes (title wrapped, tags added).
    public func setHeaderContentHeight(_ height: CGFloat) {
        let total = ceil(height) + 18
        if abs(total - headerHeight) > 0.5 { headerHeight = total } else { placeHeader() }
        guard height > 0, let offset = initialScrollOffset, let scroll = enclosingScrollView else { return }
        initialScrollOffset = nil
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: max(0, offset)))
        scroll.reflectScrolledClipView(clip)
        // AppKit completes its insertion-point reveal after the SwiftUI header
        // preference callback. Finish initial positioning at the end of layout.
        let initialSelection = selectedRange()
        DispatchQueue.main.async { [weak self, weak scroll] in
            guard let self, let scroll, scroll.documentView === self,
                  self.selectedRange() == initialSelection, !scroll.inLiveResize,
                  scroll.contentView.bounds.origin.y < self.headerHeight || offset > 0 else { return }
            scroll.layoutSubtreeIfNeeded()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, offset)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    public func relayoutHeader() { placeHeader() }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyleEverything()
    }

    private func restyleEverything() {
        guard let storage = textStorage, storage.length > 0 else { typingAttributes = defaultTypingAttributes(); return }
        storage.beginEditing()
        BlockTextConverter.applyDisplay(storage, range: NSRange(location: 0, length: storage.length), scale: scale)
        storage.endEditing()
        needsDisplay = true
    }

    func defaultTypingAttributes(kind: BlockKind = .paragraph, id: UUID = UUID()) -> [NSAttributedString.Key: Any] {
        var attrs = BlockTextConverter.paragraphAttributes(kind: kind, id: id)
        attrs[.font] = BlockTextConverter.baseFont(kind, scale: scale)
        attrs[.foregroundColor] = Theme.NS.ink
        attrs[.paragraphStyle] = BlockTextConverter.paragraphStyle(kind: kind, indent: 0)
        return attrs
    }

    // MARK: - Loading and extracting

    public func setBlocks(_ blocks: [ContentBlock]) {
        breakUndoCoalescing()
        isLoading = true
        // An empty note still holds one empty paragraph, so the caret always sits in a real block.
        let blocks = blocks.isEmpty ? [ContentBlock(kind: .paragraph)] : blocks
        let text = BlockTextConverter.attributedString(from: blocks, scale: scale, aspect: { [weak self] in self?.host?.aspect(forAttachment: $0) })
        textStorage?.setAttributedString(text)
        isLoading = false
        setSelectedRange(NSRange(location: 0, length: 0))
        undoManager?.removeAllActions()
        for (_, view) in overlays { view.removeFromSuperview() }
        overlays.removeAll()
        typingAttributes = text.length > 0 ? sourceAttributes(at: 0) : defaultTypingAttributes()
        scheduleOverlayLayout()
    }

    /// Current content as blocks. Paragraphs that share an ID after a split or paste get fresh IDs, written back silently.
    public func currentBlocks() -> [ContentBlock] {
        guard let storage = textStorage else { return [] }
        let extraction = BlockTextConverter.blocks(from: storage)
        if !extraction.reassigned.isEmpty {
            isLoading = true
            storage.beginEditing()
            for (range, id) in extraction.reassigned where NSMaxRange(range) <= storage.length { storage.addAttribute(.snBlockID, value: id.uuidString, range: range) }
            storage.endEditing()
            isLoading = false
        }
        var blocks = extraction.blocks
        if blocks.count == 1, blocks[0].kind == .paragraph, blocks[0].runs.isEmpty { blocks = [] }
        return blocks
    }

    // MARK: - Text storage

    public func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        // Display attributes are applied after the edit finishes (see `flushDisplay`). Changing attributes here would widen
        // the storage's edited range to the whole paragraph, and the text view then moves the caret past the paragraph end.
        guard !isLoading, !isApplyingDisplay, textStorage.length > 0 else { return }
        pendingDisplay = pendingDisplay.map { NSUnionRange($0, editedRange) } ?? editedRange
        if !displayFlushScheduled {
            displayFlushScheduled = true
            DispatchQueue.main.async { [weak self] in self?.displayFlushScheduled = false; self?.flushDisplay() }
        }
    }

    private var pendingDisplay: NSRange?
    private var isApplyingDisplay = false
    private var displayFlushScheduled = false

    /// Re-derives fonts, colors and paragraph styles for the paragraphs touched since the last flush.
    func flushDisplay() {
        guard let range = pendingDisplay, let storage = textStorage else { return }
        pendingDisplay = nil
        guard storage.length > 0 else { return }
        let location = min(range.location, storage.length)
        let clamped = NSRange(location: location, length: min(range.length, storage.length - location))
        isApplyingDisplay = true
        storage.beginEditing()
        BlockTextConverter.applyDisplay(storage, range: clamped, scale: scale)
        storage.endEditing()
        isApplyingDisplay = false
    }

    public override func didChangeText() {
        editGeneration &+= 1
        ensureTerminator()
        flushDisplay()
        super.didChangeText()
        scheduleOverlayLayout()
        host?.noteTextDidChange()
        scheduleDeferredInsertions()
    }

    public override func unmarkText() {
        let composing = hasMarkedText()
        super.unmarkText()
        if composing, !hasMarkedText() { host?.noteTextDidChange() }
        scheduleDeferredInsertions()
    }

    private func scheduleDeferredInsertions() {
        guard !afterComposition.isEmpty, !hasMarkedText() else { return }
        DispatchQueue.main.async { [weak self] in self?.finishDeferredInsertions() }
    }

    func finishDeferredInsertions() {
        guard !hasMarkedText(), !afterComposition.isEmpty else { return }
        let work = afterComposition
        afterComposition.removeAll()
        for insert in work { insert() }
    }

    /// Every block ends with a newline, so the last paragraph can carry its attributes even when empty.
    private func ensureTerminator() {
        guard let storage = textStorage, storage.length > 0, !(storage.string as NSString).hasSuffix("\n") else { return }
        var attrs = sourceAttributes(at: storage.length - 1)
        if storage.attribute(.attachment, at: storage.length - 1, effectiveRange: nil) != nil { attrs = BlockTextConverter.paragraphAttributes(kind: .paragraph, id: UUID()) }
        let selection = selectedRange()
        storage.append(NSAttributedString(string: "\n", attributes: attrs))
        setSelectedRange(selection)
    }

    /// Source (sn.*) attributes at an index, without display attributes or attachments.
    func sourceAttributes(at index: Int) -> [NSAttributedString.Key: Any] {
        guard let storage = textStorage, storage.length > 0 else { return defaultTypingAttributes() }
        var attrs = storage.attributes(at: min(index, storage.length - 1), effectiveRange: nil)
        attrs.removeValue(forKey: .attachment)
        attrs.removeValue(forKey: .link); attrs.removeValue(forKey: .toolTip)
        return attrs
    }

    struct ParagraphInfo {
        var range: NSRange
        var contentLength: Int
        var kind: BlockKind
        var indent: Int
        var checked: Bool
        var isEmbed: Bool { !kind.isText }
    }

    func paragraphInfo(at location: Int) -> ParagraphInfo {
        let ns = string as NSString
        let range = ns.paragraphRange(for: NSRange(location: min(location, ns.length), length: 0))
        guard range.length > 0, let storage = textStorage else {
            return ParagraphInfo(range: range, contentLength: 0, kind: .paragraph, indent: 0, checked: false)
        }
        let attrs = storage.attributes(at: range.location, effectiveRange: nil)
        let hasNewline = ns.character(at: NSMaxRange(range) - 1) == 10
        return ParagraphInfo(range: range, contentLength: range.length - (hasNewline ? 1 : 0),
                             kind: (attrs[.snKind] as? String).flatMap(BlockKind.init(rawValue:)) ?? .paragraph,
                             indent: attrs[.snIndent] as? Int ?? 0, checked: attrs[.snChecked] as? Bool ?? false)
    }

    /// Paragraph ranges covered by the selection.
    func selectedParagraphs() -> [ParagraphInfo] {
        let ns = string as NSString
        let selection = selectedRange()
        let union = ns.paragraphRange(for: selection)
        var out: [ParagraphInfo] = [], location = union.location
        while location < NSMaxRange(union) || (out.isEmpty && location <= ns.length) {
            let info = paragraphInfo(at: location)
            out.append(info)
            if info.range.length == 0 { break }
            location = NSMaxRange(info.range)
        }
        return out
    }

    /// Applies attribute changes as one undoable edit.
    func editAttributes(in range: NSRange, actionName: String, _ body: (NSTextStorage) -> Void) {
        guard let storage = textStorage, range.length > 0, shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        body(storage)
        storage.endEditing()
        didChangeText()
        undoManager?.setActionName(actionName)
        refreshTypingAttributes()
    }

    func replace(_ range: NSRange, with text: NSAttributedString, actionName: String, selectAfter: Int? = nil) {
        guard let storage = textStorage, shouldChangeText(in: range, replacementString: text.string) else { return }
        storage.replaceCharacters(in: range, with: text)
        didChangeText()
        undoManager?.setActionName(actionName)
        if let selectAfter { setSelectedRange(NSRange(location: min(selectAfter, storage.length), length: 0)) }
        refreshTypingAttributes()
    }

    func refreshTypingAttributes() {
        guard let storage = textStorage else { return }
        let location = selectedRange().location
        if storage.length == 0 { typingAttributes = defaultTypingAttributes(); return }
        let info = paragraphInfo(at: location)
        if info.range.length == 0 || info.isEmbed {
            typingAttributes = defaultTypingAttributes()
        } else if location > info.range.location {
            var attrs = storage.attributes(at: location - 1, effectiveRange: nil)
            attrs.removeValue(forKey: .attachment)
            typingAttributes = attrs
        } else {
            var attrs = storage.attributes(at: info.range.location, effectiveRange: nil)
            for key in [NSAttributedString.Key.snBold, .snItalic, .snCode, .snHighlight, .snStrike, .snUnderline, .snLink, .link, .toolTip, .backgroundColor, .underlineStyle, .strikethroughStyle, .attachment] { attrs.removeValue(forKey: key) }
            attrs[.font] = BlockTextConverter.baseFont(info.kind, scale: scale)
            typingAttributes = attrs
        }
    }

    // MARK: - Block operations

    public var currentKind: BlockKind { paragraphInfo(at: selectedRange().location).kind }

    public func setKind(_ kind: BlockKind) {
        guard isEditable, kind.isText else { return }
        if textStorage?.length == 0 {
            typingAttributes = defaultTypingAttributes(kind: kind)
            return
        }
        let paragraphs = selectedParagraphs().filter { !$0.isEmbed && $0.range.length > 0 }
        guard let first = paragraphs.first, let last = paragraphs.last else {
            typingAttributes = defaultTypingAttributes(kind: kind); return
        }
        let union = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
        // Choosing the kind a paragraph already has turns it back into plain text (a toggle), except for plain paragraphs.
        let target: BlockKind = paragraphs.allSatisfy { $0.kind == kind } && kind != .paragraph ? .paragraph : kind
        editAttributes(in: union, actionName: "Change Style") { storage in
            for p in paragraphs {
                storage.addAttribute(.snKind, value: target.rawValue, range: p.range)
                storage.addAttribute(.snChecked, value: false, range: p.range)
                if !(target == .bullet || target == .numbered || target == .task) { storage.addAttribute(.snIndent, value: 0, range: p.range) }
            }
        }
    }

    public func changeIndent(by delta: Int) {
        guard isEditable else { return }
        let paragraphs = selectedParagraphs().filter { ($0.kind == .bullet || $0.kind == .numbered || $0.kind == .task) && $0.range.length > 0 }
        guard let first = paragraphs.first, let last = paragraphs.last else { return }
        let union = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
        editAttributes(in: union, actionName: delta > 0 ? "Indent" : "Outdent") { storage in
            for p in paragraphs { storage.addAttribute(.snIndent, value: min(max(p.indent + delta, 0), 6), range: p.range) }
        }
    }

    public func toggleChecked() {
        guard isEditable else { return }
        let paragraphs = selectedParagraphs().filter { $0.kind == .task && $0.range.length > 0 }
        guard let first = paragraphs.first, let last = paragraphs.last else { return }
        let union = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
        let value = !paragraphs.allSatisfy(\.checked)
        editAttributes(in: union, actionName: value ? "Check" : "Uncheck") { storage in
            for p in paragraphs { storage.addAttribute(.snChecked, value: value, range: p.range) }
        }
    }

    /// Resolve the task again after a reload or insertion. The checklist must
    /// never change the writer's selection or apply a stale paragraph offset.
    func setTaskChecked(_ checked: Bool, id: UUID) {
        guard isEditable, !hasMarkedText(), let storage = textStorage else { return }
        var location: Int?
        storage.enumerateAttribute(.snBlockID, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
            if value as? String == id.uuidString { location = range.location; stop.pointee = true }
        }
        guard let location else { return }
        let task = paragraphInfo(at: location)
        guard task.range.location == location, task.kind == .task, task.checked != checked else { return }
        editAttributes(in: task.range, actionName: checked ? "Check" : "Uncheck") { storage in
            storage.addAttribute(.snChecked, value: checked, range: task.range)
        }
    }

    public func isInlineActive(_ key: NSAttributedString.Key) -> Bool {
        let selection = selectedRange()
        guard let storage = textStorage, selection.length > 0, NSMaxRange(selection) <= storage.length else { return typingAttributes[key] as? Bool ?? false }
        var all = true
        storage.enumerateAttribute(key, in: selection) { value, r, stop in
            if storage.attribute(.attachment, at: r.location, effectiveRange: nil) != nil { return }
            if (storage.string as NSString).substring(with: r).trimmingCharacters(in: .newlines).isEmpty { return }
            if !(value as? Bool ?? false) { all = false; stop.pointee = true }
        }
        return all
    }

    public func toggleInline(_ key: NSAttributedString.Key, actionName: String) {
        guard isEditable else { return }
        let selection = selectedRange()
        let value = !isInlineActive(key)
        if selection.length == 0 {
            var attrs = typingAttributes
            attrs[key] = value
            let kind = (attrs[.snKind] as? String).flatMap(BlockKind.init(rawValue:)) ?? .paragraph
            attrs[.font] = BlockTextConverter.font(kind: kind, bold: attrs[.snBold] as? Bool ?? false, italic: attrs[.snItalic] as? Bool ?? false, code: attrs[.snCode] as? Bool ?? false, scale: scale)
            typingAttributes = attrs
            return
        }
        editAttributes(in: selection, actionName: actionName) { storage in
            if value { storage.addAttribute(key, value: true, range: selection) } else { storage.removeAttribute(key, range: selection) }
        }
        setSelectedRange(selection)
    }

    /// Range of the link at the caret, or the selection.
    public func linkTargetRange() -> NSRange {
        let selection = selectedRange()
        guard selection.length == 0, let storage = textStorage, storage.length > 0 else { return selection }
        var effective = NSRange()
        let index = min(selection.location, storage.length - 1)
        if storage.attribute(.snLink, at: index, longestEffectiveRange: &effective, in: NSRange(location: 0, length: storage.length)) != nil { return effective }
        if index > 0, storage.attribute(.snLink, at: index - 1, longestEffectiveRange: &effective, in: NSRange(location: 0, length: storage.length)) != nil { return effective }
        return selection
    }

    public func currentLink() -> String? {
        let range = linkTargetRange()
        guard let storage = textStorage, range.length > 0 else { return nil }
        return storage.attribute(.snLink, at: range.location, effectiveRange: nil) as? String
    }

    /// Sets or removes a link. With no selection and a non-empty `text`, inserts linked text at the caret.
    public func setLink(_ link: String?, text: String? = nil) {
        guard isEditable else { return }
        let range = linkTargetRange()
        let safe = Validation.safeLink(link)
        if range.length == 0 {
            guard let safe else { return }
            var attrs = sourceAttributes(at: max(selectedRange().location - 1, 0))
            attrs[.snLink] = safe
            escapeEmbedParagraph()
            let label = (text?.isEmpty == false ? text! : safe)
            replace(selectedRange(), with: NSAttributedString(string: label, attributes: attrs), actionName: "Add Link", selectAfter: selectedRange().location + (label as NSString).length)
            return
        }
        editAttributes(in: range, actionName: safe == nil ? "Remove Link" : "Add Link") { storage in
            if let safe { storage.addAttribute(.snLink, value: safe, range: range) } else { storage.removeAttribute(.snLink, range: range) }
        }
    }

    /// If the caret sits in a media/table paragraph, opens an empty text paragraph next to it so typing never mixes with the block.
    func escapeEmbedParagraph() {
        guard let storage = textStorage, storage.length > 0 else { return }
        let selection = selectedRange()
        let info = paragraphInfo(at: selection.location)
        guard info.isEmbed, info.range.length > 0 else { return }
        if selection.length > 0 { return }   // replacing a selected block is handled by the normal replace path
        let before = selection.location <= info.range.location
        let at = before ? info.range.location : NSMaxRange(info.range)
        let newline = NSAttributedString(string: "\n", attributes: BlockTextConverter.paragraphAttributes(kind: .paragraph, id: UUID()))
        replace(NSRange(location: at, length: 0), with: newline, actionName: "Typing", selectAfter: at)
        typingAttributes = defaultTypingAttributes()
    }

    /// Inserts whole blocks as their own paragraphs at (or right after) the caret's paragraph.
    public func insertBlocks(_ blocks: [ContentBlock], at characterIndex: Int? = nil, actionName: String = "Insert") {
        guard isEditable, !blocks.isEmpty, let storage = textStorage else { return }
        let text = NSMutableAttributedString()
        for block in blocks { text.append(BlockTextConverter.paragraph(for: block, aspect: { [weak self] in self?.host?.aspect(forAttachment: $0) })) }
        let location = characterIndex ?? selectedRange().location
        if storage.length == 0 {
            replace(NSRange(location: 0, length: 0), with: text, actionName: actionName, selectAfter: text.length)
            return
        }
        let info = paragraphInfo(at: location)
        var target = NSRange(location: NSMaxRange(info.range), length: 0)
        if info.range.length == 0 { target = NSRange(location: storage.length, length: 0) }
        else if !info.isEmbed && info.contentLength == 0 { target = info.range }            // replace an empty paragraph
        else if location == info.range.location && characterIndex != nil { target = NSRange(location: info.range.location, length: 0) }
        replace(target, with: text, actionName: actionName, selectAfter: target.location + text.length)
        scrollRangeToVisible(NSRange(location: min(target.location + text.length, storage.length), length: 0))
    }

    /// Inserts copied or pasted blocks. A single text block flows into the current paragraph; anything else becomes paragraphs.
    func insertInline(_ blocks: [ContentBlock]) {
        guard isEditable, !blocks.isEmpty else { return }
        if blocks.count == 1, blocks[0].kind.isText {
            undoManager?.beginUndoGrouping()
            defer { undoManager?.endUndoGrouping() }
            escapeEmbedParagraph()
            let base = sourceAttributes(at: max(selectedRange().location - (selectedRange().location > 0 ? 1 : 0), 0))
            let info = paragraphInfo(at: selectedRange().location)
            var para: [NSAttributedString.Key: Any] = [:]
            for key in [NSAttributedString.Key.snKind, .snBlockID, .snChecked, .snIndent] { para[key] = base[key] }
            if info.contentLength == 0 { para[.snKind] = blocks[0].kind.rawValue; para[.snChecked] = blocks[0].checked; para[.snIndent] = blocks[0].indent }
            let text = NSMutableAttributedString()
            for run in blocks[0].runs {
                var attrs = para
                if run.bold { attrs[.snBold] = true }; if run.italic { attrs[.snItalic] = true }
                if run.underline { attrs[.snUnderline] = true }; if run.strike { attrs[.snStrike] = true }
                if run.code { attrs[.snCode] = true }; if run.highlight { attrs[.snHighlight] = true }
                if let link = run.link { attrs[.snLink] = link }
                text.append(NSAttributedString(string: run.text, attributes: attrs))
            }
            let selection = selectedRange()
            replace(selection, with: text, actionName: "Paste", selectAfter: selection.location + text.length)
            if info.contentLength == 0, info.range.length > 0, let storage = textStorage {
                // The (previously empty) paragraph takes the pasted block's style, including its terminator.
                let range = (storage.string as NSString).paragraphRange(for: NSRange(location: selection.location, length: 0))
                isLoading = true
                storage.addAttributes([.snKind: blocks[0].kind.rawValue, .snChecked: blocks[0].checked, .snIndent: blocks[0].indent], range: range)
                isLoading = false
                storage.beginEditing(); BlockTextConverter.applyDisplay(storage, range: range, scale: scale); storage.endEditing()
            }
        } else {
            let fresh = blocks.map { b -> ContentBlock in var c = b; c.id = UUID(); return c }
            undoManager?.beginUndoGrouping()
            defer { undoManager?.endUndoGrouping() }
            if selectedRange().length > 0 { replace(selectedRange(), with: NSAttributedString(), actionName: "Paste") }
            let caret = selectedRange().location
            let info = paragraphInfo(at: caret)
            if !info.isEmbed, info.contentLength > 0, caret > info.range.location, caret < info.range.location + info.contentLength {
                // Mid-paragraph paste: split the paragraph at the caret before inserting the pasted blocks.
                let attrs = BlockTextConverter.paragraphAttributes(kind: info.kind, id: UUID(), checked: info.checked, indent: info.indent)
                replace(NSRange(location: caret, length: 0), with: NSAttributedString(string: "\n", attributes: attrs), actionName: "Paste", selectAfter: caret)
                insertBlocks(fresh, at: caret, actionName: "Paste")
            } else if !info.isEmbed, info.contentLength > 0, caret == info.range.location {
                insertBlocks(fresh, at: info.range.location, actionName: "Paste")
            } else {
                insertBlocks(fresh, actionName: "Paste")
            }
        }
    }

    // MARK: - Embeds

    func attachmentLocation(for blockID: UUID) -> (attachment: BlockAttachment, range: NSRange)? {
        guard let storage = textStorage else { return nil }
        var found: (BlockAttachment, NSRange)?
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
            if let a = value as? BlockAttachment, a.block.id == blockID { found = (a, range); stop.pointee = true }
        }
        return found
    }

    /// Replaces an embedded block's content (caption, table cells, code, size) as an undoable change.
    public func updateEmbed(_ block: ContentBlock, actionName: String) {
        guard isEditable, let (attachment, range) = attachmentLocation(for: block.id), attachment.block != block else { return }
        let old = attachment.block
        attachment.block = block
        attachment.contentHeight = 0
        undoManager?.registerUndo(withTarget: self) { view in MainActor.assumeIsolated { view.updateEmbed(old, actionName: actionName) } }
        undoManager?.setActionName(actionName)
        layoutManager?.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
        NotificationCenter.default.post(name: .embedBlockDidChange, object: self, userInfo: ["block": block])
        scheduleOverlayLayout()
        host?.noteTextDidChange()
    }

    public func setEmbedHeight(_ height: CGFloat, for blockID: UUID) {
        guard let (attachment, range) = attachmentLocation(for: blockID), abs(attachment.contentHeight - height) > 0.5, height > 8 else { return }
        attachment.contentHeight = height
        layoutManager?.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
        scheduleOverlayLayout()
    }

    public func removeEmbed(_ blockID: UUID) {
        guard isEditable, let (_, range) = attachmentLocation(for: blockID) else { return }
        let para = (string as NSString).paragraphRange(for: range)
        replace(para, with: NSAttributedString(), actionName: "Delete", selectAfter: para.location)
    }

    public func selectEmbed(_ blockID: UUID) {
        guard let (_, range) = attachmentLocation(for: blockID) else { return }
        window?.makeFirstResponder(self)
        setSelectedRange(range)
    }

    public func layoutManager(_ layoutManager: NSLayoutManager, didCompleteLayoutFor textContainer: NSTextContainer?, atEnd layoutFinishedFlag: Bool) {
        scheduleOverlayLayout()
    }

    func scheduleOverlayLayout() {
        guard !overlayLayoutScheduled else { return }
        overlayLayoutScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.overlayLayoutScheduled = false
            self?.layoutOverlays()
        }
    }

    /// Positions overlay views over the attachments near the visible area and removes the ones that scrolled far away.
    func layoutOverlays() {
        guard let storage = textStorage, let layout = layoutManager, let container = textContainer else { return }
        var alive = Set<UUID>()
        if storage.length > 0 {
            let origin = textContainerOrigin
            let window = visibleRect.insetBy(dx: 0, dy: -900).offsetBy(dx: -origin.x, dy: -origin.y)
            let glyphs = layout.glyphRange(forBoundingRect: window, in: container)
            let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            storage.enumerateAttribute(.attachment, in: chars) { value, range, _ in
                guard let attachment = value as? BlockAttachment else { return }
                let glyphRange = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let line = layout.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
                let location = layout.location(forGlyphAt: glyphRange.location)
                let size = layout.attachmentSize(forGlyphAt: glyphRange.location)
                guard size.width > 0 else { return }
                let frame = NSRect(x: origin.x + line.minX + location.x, y: origin.y + line.minY + location.y - size.height, width: size.width, height: size.height)
                let id = attachment.block.id
                alive.insert(id)
                let view: NSView
                if let existing = overlays[id] { view = existing } else {
                    guard let host else { return }
                    view = host.embedView(for: attachment, in: self)
                    overlays[id] = view
                    addSubview(view)
                }
                let target = frame.integral
                if view.frame != target { view.frame = target }
            }
        }
        for (id, view) in overlays where !alive.contains(id) {
            view.removeFromSuperview()
            overlays.removeValue(forKey: id)
        }
    }

    // MARK: - Accessibility

    // AppKit can report a custom text document as disabled even while it
    // receives input. Mirror the model's read-only state for assistive clients.
    public override func isAccessibilityEnabled() -> Bool { isEditable }

    /// Embedded blocks are ordinary subviews laid over their attachment characters. A text view reports no children of
    /// its own, so without this VoiceOver could not reach an image, table, code block or player inside a note.
    public override func accessibilityChildren() -> [Any]? {
        let embeds = overlays.values.sorted { $0.frame.minY < $1.frame.minY }
        return (super.accessibilityChildren() ?? []) + NSAccessibility.unignoredChildren(from: embeds)
    }

    public override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        if let window {
            let local = convert(window.convertPoint(fromScreen: point), from: nil)
            for view in subviews.reversed() where !view.isHidden && view.frame.contains(local) {
                if let hit = view.accessibilityHitTest(point) { return hit }
            }
        }
        return super.accessibilityHitTest(point)
    }

    // MARK: - Keyboard

    /// Up arrow on the first line continues into the title, so the whole note is reachable without the mouse.
    public override func moveUp(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0, let layout = layoutManager, let storage = textStorage, storage.length > 0 {
            let glyph = layout.glyphIndexForCharacter(at: min(selection.location, storage.length - 1))
            var firstLine = NSRange()
            layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &firstLine)
            if firstLine.location == 0 { host?.focusTitle(); return }
        }
        super.moveUp(sender)
    }

    public override func insertText(_ insertString: Any, replacementRange: NSRange) {
        if hasMarkedText() {
            super.insertText(insertString, replacementRange: replacementRange)
            return
        }
        let text = (insertString as? String) ?? (insertString as? NSAttributedString)?.string ?? ""
        if selectedRange().length == 0 { escapeEmbedParagraph() }
        if text == " ", applyMarkdownShortcut() { return }
        super.insertText(insertString, replacementRange: replacementRange)
    }

    /// Returning in a list already creates a marker. A writer who supplies
    /// another marker explicitly is choosing the list style for this line.
    private func applyMarkdownShortcut() -> Bool {
        let selection = selectedRange()
        guard isEditable, selection.length == 0 else { return false }
        let info = paragraphInfo(at: selection.location)
        let continuing = [.bullet, .numbered, .task].contains(info.kind)
        guard info.kind == .paragraph || continuing, info.range.length > 0 else { return false }
        let prefixLength = selection.location - info.range.location
        guard prefixLength > 0, prefixLength <= 3 else { return false }
        let prefix = (string as NSString).substring(with: NSRange(location: info.range.location, length: prefixLength))
        let kind: BlockKind?
        switch prefix {
        case "-", "*", "•": kind = .bullet
        case "1.", "1)": kind = .numbered
        case "[]", "[ ]", "☐": kind = .task
        case "#": kind = .heading1
        case "##": kind = .heading2
        case "###": kind = .heading3
        case ">": kind = .quote
        default: kind = nil
        }
        guard let kind else { return false }
        if continuing, ![.bullet, .numbered, .task].contains(kind) { return false }
        undoManager?.beginUndoGrouping()
        replace(NSRange(location: info.range.location, length: prefixLength), with: NSAttributedString(), actionName: "Format", selectAfter: info.range.location)
        if kind != info.kind { setKind(kind) }
        undoManager?.endUndoGrouping()
        return true
    }

    public override func insertNewline(_ sender: Any?) {
        guard let storage = textStorage, storage.length > 0 else { super.insertNewline(sender); return }
        let selection = selectedRange()
        let info = paragraphInfo(at: selection.location)
        if selection.length == 0, info.range.length > 0 {
            if info.isEmbed {
                let before = selection.location <= info.range.location
                let at = before ? info.range.location : NSMaxRange(info.range)
                let newline = NSAttributedString(string: "\n", attributes: BlockTextConverter.paragraphAttributes(kind: .paragraph, id: UUID()))
                replace(NSRange(location: at, length: 0), with: newline, actionName: "Typing", selectAfter: before ? at + 1 : at)
                if before { setSelectedRange(NSRange(location: at + 1, length: 0)) }
                return
            }
            if info.contentLength == 0, info.kind != .paragraph {
                if info.indent > 0 { changeIndent(by: -1) } else { setKind(.paragraph) }
                return
            }
            let content = (storage.string as NSString).substring(with: NSRange(location: info.range.location, length: info.contentLength))
            if info.kind == .paragraph, selection.location == info.range.location + info.contentLength {
                if content == "---" || content == "***" {
                    replaceParagraph(info, with: [ContentBlock(kind: .divider), ContentBlock(kind: .paragraph)]); return
                }
                if content.hasPrefix("```") {
                    replaceParagraph(info, with: [ContentBlock(kind: .code, language: String(content.dropFirst(3)).trimmingCharacters(in: .whitespaces)), ContentBlock(kind: .paragraph)]); return
                }
            }
        }
        let atEnd = selection.location == info.range.location + info.contentLength
        undoManager?.beginUndoGrouping()
        super.insertNewline(sender)
        let newLocation = selectedRange().location
        let newPara = (storage.string as NSString).paragraphRange(for: NSRange(location: newLocation, length: 0))
        if newPara.length > 0, info.range.length > 0 {
            var kind = info.kind
            if atEnd, kind == .heading1 || kind == .heading2 || kind == .heading3 { kind = .paragraph }
            if !kind.isText { kind = .paragraph }
            isLoading = true
            storage.addAttributes([.snBlockID: UUID().uuidString, .snChecked: false, .snKind: kind.rawValue], range: newPara)
            isLoading = false
            storage.beginEditing(); BlockTextConverter.applyDisplay(storage, range: newPara, scale: scale); storage.endEditing()
        }
        undoManager?.endUndoGrouping()
        refreshTypingAttributes()
    }

    private func replaceParagraph(_ info: ParagraphInfo, with blocks: [ContentBlock]) {
        let text = NSMutableAttributedString()
        for block in blocks { text.append(BlockTextConverter.paragraph(for: block)) }
        replace(info.range, with: text, actionName: "Insert", selectAfter: info.range.location + text.length - 1)
    }

    public override func insertTab(_ sender: Any?) {
        let kind = currentKind
        if kind == .bullet || kind == .numbered || kind == .task { changeIndent(by: 1) } else { super.insertTab(sender) }
    }

    public override func insertBacktab(_ sender: Any?) {
        let kind = currentKind
        if kind == .bullet || kind == .numbered || kind == .task { changeIndent(by: -1) } else { super.insertBacktab(sender) }
    }

    public override func deleteBackward(_ sender: Any?) {
        guard let storage = textStorage, storage.length > 0 else { super.deleteBackward(sender); return }
        let selection = selectedRange()
        guard selection.length == 0 else { super.deleteBackward(sender); return }
        let info = paragraphInfo(at: selection.location)
        if selection.location == info.range.location, info.range.length > 0 {
            if !info.isEmbed, info.kind != .paragraph {
                if info.indent > 0 { changeIndent(by: -1) } else { setKind(.paragraph) }
                return
            }
            if selection.location > 0 {
                let previous = paragraphInfo(at: selection.location - 1)
                if info.isEmbed {
                    // Never merge a block into the text above it.
                    if !previous.isEmbed, previous.contentLength == 0 { replace(previous.range, with: NSAttributedString(), actionName: "Delete", selectAfter: previous.range.location) }
                    else { setSelectedRange(NSRange(location: NSMaxRange(previous.range) - 1, length: 0)) }
                    return
                }
                if previous.isEmbed {
                    if info.contentLength == 0 { replace(info.range, with: NSAttributedString(), actionName: "Delete", selectAfter: NSMaxRange(previous.range) - 1) }
                    else { setSelectedRange(NSRange(location: previous.range.location, length: 1)) }   // select the block; a second Delete removes it
                    return
                }
            }
        } else if info.isEmbed, selection.location > info.range.location {
            // Caret right after a block: delete the whole block paragraph.
            replace(info.range, with: NSAttributedString(), actionName: "Delete", selectAfter: info.range.location)
            return
        }
        super.deleteBackward(sender)
        refreshTypingAttributes()
    }

    public override func deleteForward(_ sender: Any?) {
        guard let storage = textStorage, storage.length > 0 else { super.deleteForward(sender); return }
        let selection = selectedRange()
        guard selection.length == 0 else { super.deleteForward(sender); return }
        let info = paragraphInfo(at: selection.location)
        guard info.range.length > 0 else { return }
        let atContentEnd = selection.location == info.range.location + info.contentLength
        if info.isEmbed {
            if selection.location <= info.range.location { replace(info.range, with: NSAttributedString(), actionName: "Delete", selectAfter: info.range.location) }
            else if NSMaxRange(info.range) < storage.length { setSelectedRange(NSRange(location: NSMaxRange(info.range), length: 0)) }
            return
        }
        if atContentEnd, NSMaxRange(info.range) < storage.length {
            let next = paragraphInfo(at: NSMaxRange(info.range))
            if next.isEmbed {
                if info.contentLength == 0 { replace(info.range, with: NSAttributedString(), actionName: "Delete", selectAfter: info.range.location) }
                else { setSelectedRange(NSRange(location: next.range.location, length: 1)) }
                return
            }
        } else if atContentEnd { return }   // never delete the final terminator
        super.deleteForward(sender)
    }

    public override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        var ranges = ranges
        // The caret never sits after the final paragraph terminator: that position belongs to no block.
        if ranges.count == 1, let only = ranges.first?.rangeValue, only.length == 0, let storage = textStorage,
           storage.length > 0, only.location >= storage.length, (storage.string as NSString).hasSuffix("\n") {
            ranges = [NSValue(range: NSRange(location: storage.length - 1, length: 0))]
        }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if !stillSelecting, !isLoading { refreshTypingAttributes() }
        NotificationCenter.default.post(name: .noteSelectionDidChange, object: self)
    }

    // MARK: - Mouse

    public override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1, toggleCheckbox(at: convert(event.locationInWindow, from: nil)) { return }
        super.mouseDown(with: event)
    }

    private func toggleCheckbox(at point: NSPoint) -> Bool {
        guard isEditable, let storage = textStorage, let layout = layoutManager, let container = textContainer, storage.length > 0 else { return false }
        let origin = textContainerOrigin
        let local = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = layout.glyphIndex(for: local, in: container)
        let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        guard line.minY <= local.y, local.y <= line.maxY else { return false }
        let index = layout.characterIndexForGlyph(at: glyph)
        let info = paragraphInfo(at: index)
        guard info.kind == .task, info.range.length > 0 else { return false }
        let firstGlyph = layout.glyphRange(forCharacterRange: NSRange(location: info.range.location, length: 1), actualCharacterRange: nil).location
        let firstLine = layout.lineFragmentRect(forGlyphAt: firstGlyph, effectiveRange: nil)
        let attrs = storage.attributes(at: info.range.location, effectiveRange: nil)
        let style = attrs[.paragraphStyle] as? NSParagraphStyle
        let headIndent = (style?.headIndent ?? 26) + container.lineFragmentPadding
        let font = (attrs[.font] as? NSFont) ?? Theme.Font.body()
        let box = NoteLayoutManager.checkboxRect(lineOrigin: NSPoint(x: 0, y: firstLine.minY + (style?.paragraphSpacingBefore ?? 0)), headIndent: headIndent, font: font)
        guard box.insetBy(dx: -6, dy: -6).contains(local) else { return false }
        let value = !info.checked
        guard shouldChangeText(in: info.range, replacementString: nil) else { return false }
        storage.addAttribute(.snChecked, value: value, range: info.range)
        didChangeText()
        undoManager?.setActionName(value ? "Check" : "Uncheck")
        return true
    }

    public override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL { host?.open(link: url) } else if let s = link as? String, let url = URL(string: s) { host?.open(link: url) }
    }

    // MARK: - Copy, paste, drop

    public override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        let ok = super.writeSelection(to: pboard, types: types)
        let selection = selectedRange()
        if let storage = textStorage, selection.length > 0, NSMaxRange(selection) <= storage.length {
            let blocks = BlockTextConverter.blocks(from: storage.attributedSubstring(from: selection)).blocks
            if let data = try? JSONEncoder().encode(blocks) { pboard.addTypes([.shadowNotesBlocks], owner: nil); pboard.setData(data, forType: .shadowNotesBlocks) }
        }
        return ok
    }

    public override func paste(_ sender: Any?) { pasteContents(of: .general, plainOnly: false) }
    public override func pasteAsPlainText(_ sender: Any?) { pasteContents(of: .general, plainOnly: true) }

    func pasteContents(of pboard: NSPasteboard, plainOnly: Bool) {
        guard isEditable else { NSSound.beep(); return }
        if !plainOnly, let data = pboard.data(forType: .shadowNotesBlocks), let blocks = try? JSONDecoder().decode([ContentBlock].self, from: data) {
            if let clean = checkedPaste(blocks) { insertInline(clean) }
            return
        }
        if !plainOnly, let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            insertFiles(urls, at: nil); return
        }
        let hasText = pboard.availableType(from: [.string, .rtf]) != nil
        if !plainOnly, !hasText, let type = pboard.availableType(from: [.png, .tiff]), let data = pboard.data(forType: type) {
            let name = type == .tiff ? "Pasted Image.tiff" : "Pasted Image.png"
            if data.count > 4 * 1024 * 1024, let model = host as? NoteEditorModel {
                model.pasteLargeBitmap(data, filename: name)
            } else if let block = host?.importImageData(data, suggestedName: name) {
                insertBlocks([block], actionName: "Paste Image")
            }
            return
        }
        // RTF only: it never needs the network. HTML is deliberately not parsed.
        if !plainOnly, let rtf = pboard.data(forType: .rtf), let rich = NSAttributedString(rtf: rtf, documentAttributes: nil), rich.length > 0 {
            let blocks = BlockTextConverter.blocks(fromForeign: rich)
            if !blocks.isEmpty {
                if let clean = checkedPaste(blocks) { insertInline(clean) }
                return
            }
        }
        guard let string = pboard.string(forType: .string), !string.isEmpty else { return }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !plainOnly, !trimmed.contains(where: \.isWhitespace), trimmed.hasPrefix("http"), let safe = Validation.safeLink(trimmed) {
            // A pasted address becomes linked text. Nothing is fetched.
            if let clean = checkedPaste([ContentBlock(kind: .paragraph, runs: [InlineRun(trimmed, link: safe)])]) {
                insertInline(clean)
            }
            return
        }
        let blocks = BlockTextConverter.blocks(fromPlainText: string)
        if let clean = checkedPaste(blocks) { insertInline(clean) }
    }

    /// A slow copy can outlive the caret, the paragraph or the entire editor.
    /// Resolve the block identity again before inserting in a changing document.
    struct ImportAnchor {
        let blockID: String?
        let atStart: Bool
        let selection: NSRange
        let generation: UInt64
    }

    func importAnchor(at index: Int? = nil) -> ImportAnchor {
        let location = index ?? selectedRange().location
        let info = paragraphInfo(at: location)
        let id = info.range.length == 0 ? nil : textStorage?.attribute(.snBlockID, at: info.range.location, effectiveRange: nil) as? String
        return ImportAnchor(blockID: id, atStart: location == info.range.location, selection: selectedRange(), generation: editGeneration)
    }

    func insertImported(_ blocks: [ContentBlock], near anchor: ImportAnchor, name: String, completion: @escaping (Bool) -> Void) {
        guard isEditable, let storage = textStorage, !blocks.isEmpty else { completion(false); return }
        if hasMarkedText() {
            afterComposition.append { [weak self] in
                guard let self else { completion(false); return }
                self.insertImported(blocks, near: anchor, name: name, completion: completion)
            }
            return
        }
        var target = NSRange(location: storage.length, length: 0)
        if let id = anchor.blockID {
            storage.enumerateAttribute(.snBlockID, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
                guard value as? String == id else { return }
                let info = self.paragraphInfo(at: range.location)
                if !info.isEmbed && info.contentLength == 0 { target = info.range }
                else { target.location = anchor.atStart ? info.range.location : NSMaxRange(info.range) }
                stop.pointee = true
            }
        } else if storage.length > 0, anchor.generation == editGeneration {
            let info = paragraphInfo(at: anchor.selection.location)
            if !info.isEmbed && info.contentLength == 0 { target = info.range }
            else { target.location = NSMaxRange(info.range) }
        }
        let live = selectedRange()
        let preserve = editGeneration != anchor.generation || live != anchor.selection
        let text = NSMutableAttributedString()
        for block in blocks { text.append(BlockTextConverter.paragraph(for: block, aspect: { [weak self] in self?.host?.aspect(forAttachment: $0) })) }
        let before = editGeneration
        breakUndoCoalescing()
        replace(target, with: text, actionName: name)
        guard editGeneration != before else { completion(false); return }
        if preserve {
            func adjusted(_ index: Int) -> Int {
                if index < target.location { return index }
                return min(storage.length, max(index, NSMaxRange(target)) + text.length - target.length)
            }
            let start = adjusted(live.location)
            setSelectedRange(NSRange(location: start, length: adjusted(NSMaxRange(live)) - start))
        } else {
            setSelectedRange(NSRange(location: target.location + text.length, length: 0))
            scrollRangeToVisible(selectedRange())
        }
        completion(true)
    }

    public func insertFiles(_ urls: [URL], at characterIndex: Int?) {
        guard isEditable, let host else { return }
        let anchor = importAnchor(at: characterIndex)
        if let model = host as? NoteEditorModel {
            model.addFiles(urls, near: anchor, name: "Add Files")
            return
        }
        Task { @MainActor [weak self] in
            let blocks = await host.importFiles(urls)
            self?.insertImported(blocks, near: anchor, name: "Add Files") { _ in }
        }
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isEditable else { return [] }
        if sender.draggingPasteboard.availableType(from: [.fileURL, .shadowNotesItem]) != nil { return .copy }
        return super.draggingEntered(sender)
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isEditable else { return [] }
        if sender.draggingPasteboard.availableType(from: [.fileURL, .shadowNotesItem]) != nil { return .copy }
        return super.draggingUpdated(sender)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard isEditable else { return false }
        let pboard = sender.draggingPasteboard
        let point = convert(sender.draggingLocation, from: nil)
        let index = characterIndexForInsertion(at: point)
        if let id = pboard.string(forType: .shadowNotesItem).flatMap(UUID.init(uuidString:)) {
            window?.makeFirstResponder(self)
            setSelectedRange(NSRange(location: index, length: 0))
            setLink(ItemLink.url(for: id), text: host?.title(forItem: id) ?? "Linked note")
            return true
        }
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            insertFiles(urls, at: index)
            return true
        }
        return super.performDragOperation(sender)
    }

    // MARK: - Actions (menu and toolbar targets)

    /// Pastes clipboard text as formatted blocks, e.g. an agent's Markdown answer.
    @objc public func snPasteMarkdown(_ sender: Any?) {
        guard isEditable, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { NSSound.beep(); return }
        pasteMarkdown(text)
    }

    @objc public func snToggleBold(_ sender: Any?) { toggleInline(.snBold, actionName: "Bold") }
    @objc public func snToggleItalic(_ sender: Any?) { toggleInline(.snItalic, actionName: "Italic") }
    @objc public func snToggleUnderline(_ sender: Any?) { toggleInline(.snUnderline, actionName: "Underline") }
    @objc public func snToggleStrike(_ sender: Any?) { toggleInline(.snStrike, actionName: "Strikethrough") }
    @objc public func snToggleCode(_ sender: Any?) { toggleInline(.snCode, actionName: "Code") }
    @objc public func snToggleHighlight(_ sender: Any?) { toggleInline(.snHighlight, actionName: "Highlight") }
    @objc public func snToggleChecked(_ sender: Any?) { toggleChecked() }
}

public extension Notification.Name {
    static let noteSelectionDidChange = Notification.Name("ShadowNotesNoteSelectionDidChange")
    static let embedBlockDidChange = Notification.Name("ShadowNotesEmbedBlockDidChange")
}
