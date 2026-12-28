import AppKit
import SwiftUI
import ShadowNotesCore

/// The context menu, keyboard menu and compact overlay must set identical
/// widths. Existing documents with intermediate widths remain unchanged.
enum AttachmentSize: String, CaseIterable, Identifiable {
    case small = "Small", medium = "Medium", large = "Large", full = "Full Width"
    var id: Self { self }
    var fraction: Double {
        switch self {
        case .small: return 0.4
        case .medium: return 0.6
        case .large: return 0.8
        case .full: return 1
        }
    }
    var abbreviation: String { self == .full ? "Full" : String(rawValue.prefix(1)) }
    func matches(_ value: Double) -> Bool { abs(fraction - value) < 0.0001 }
}

struct AttachmentMenuState: Equatable {
    var enabled = false
    var selected: ContentBlock?
}

private struct AttachmentStateKey: FocusedValueKey { typealias Value = AttachmentMenuState }

extension FocusedValues {
    var attachmentMenu: AttachmentMenuState? {
        get { self[AttachmentStateKey.self] }
        set { self[AttachmentStateKey.self] = newValue }
    }
}

extension NoteTextView {
    private typealias LocatedAttachment = (block: ContentBlock, range: NSRange)

    private func attachment(in range: NSRange, backwards: Bool = false) -> LocatedAttachment? {
        guard let storage = textStorage, range.length > 0, NSMaxRange(range) <= storage.length else { return nil }
        var result: LocatedAttachment?
        storage.enumerateAttribute(.attachment, in: range, options: backwards ? .reverse : []) { value, found, stop in
            guard let embedded = value as? BlockAttachment, embedded.block.attachmentID != nil else { return }
            result = (embedded.block, found)
            stop.pointee = true
        }
        return result
    }

    var attachmentMenuState: AttachmentMenuState {
        guard let storage = textStorage, storage.containsAttachments, !hasMarkedText() else { return .init() }
        let selected = attachment(in: selectedRange())?.block
        let enabled = selected != nil || attachment(in: NSRange(location: 0, length: storage.length)) != nil
        return AttachmentMenuState(enabled: enabled, selected: selected)
    }

    @discardableResult
    func selectAttachment(backwards: Bool = false) -> ContentBlock? {
        guard !hasMarkedText(), let storage = textStorage else { return nil }
        let cursor = selectedRange()
        let full = NSRange(location: 0, length: storage.length)
        let start = min(storage.length, NSMaxRange(cursor))
        let search = backwards ? NSRange(location: 0, length: cursor.location) :
            NSRange(location: start, length: storage.length - start)
        guard let match = attachment(in: search, backwards: backwards) ?? attachment(in: full, backwards: backwards) else { return nil }
        window?.makeFirstResponder(self)
        setSelectedRange(match.range)
        scrollRangeToVisible(match.range)
        if let id = match.block.attachmentID, let model = host as? NoteEditorModel,
           let file = model.services.store.attachment(id) {
            let detail = match.block.altText.isEmpty ? match.block.caption : match.block.altText
            let message = [file.filename, detail, "Command Y to preview"].filter { !$0.isEmpty }.joined(separator: ". ")
            NSAccessibility.post(element: self, notification: .announcementRequested,
                                 userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
        return match.block
    }

    func previewAttachment() {
        guard !hasMarkedText(), let model = host as? NoteEditorModel,
              let block = attachment(in: selectedRange())?.block ?? selectAttachment(),
              let id = block.attachmentID else { return }
        model.services.openPreview(id, from: window)
    }

    func resizeAttachment(to fraction: Double) {
        guard isEditable, !hasMarkedText(), (0.4...1).contains(fraction),
              var selected = attachment(in: selectedRange())?.block,
              selected.kind == .image || selected.kind == .video else { return }
        selected.widthFraction = fraction
        updateEmbed(selected, actionName: "Resize Attachment")
    }
}
