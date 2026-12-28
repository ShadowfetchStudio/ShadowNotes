import AppKit
import ShadowNotesCore

extension NoteTextView {
    /// Validate before modifying the selection or undo stack. A valid
    /// clipboard fragment can still overflow its destination paragraph.
    func checkedPaste(_ input: [ContentBlock], asParagraphs: Bool = false) -> [ContentBlock]? {
        do {
            let clean = try Validation.sanitizeBlocks(input, regenerateIDs: true)
            guard !clean.isEmpty else { return nil }
            if let model = host as? NoteEditorModel {
                for id in Set(clean.compactMap(\.attachmentID)) where model.services.store.attachment(id) == nil {
                    throw ValidationError("missing_attachment", "A copied attachment isn’t available in this library. Insert the original file or paste as plain text.")
                }
            }
            let projected = NSMutableString(string: string)
            let selection = selectedRange()
            guard selection.location != NSNotFound, NSMaxRange(selection) <= projected.length else { return nil }
            if !asParagraphs, clean.count == 1, clean[0].kind.isText {
                let inserted = clean[0].plainText
                projected.replaceCharacters(in: selection, with: inserted)
                let range = projected.paragraphRange(for: NSRange(location: selection.location, length: 0))
                let count = range.length - (range.length > 0 && projected.character(at: NSMaxRange(range) - 1) == 10 ? 1 : 0)
                if count > Limits.maxBlockTextLength,
                   projected.substring(with: NSRange(location: range.location, length: count)).count > Limits.maxBlockTextLength {
                    throw ValidationError("too_large", "This paragraph would exceed \(Limits.maxBlockTextLength) characters. Split it before pasting.")
                }
            } else {
                // A multi-block paste splits nonempty text at the caret. An
                // empty paragraph is consumed. Standalone Markdown is added
                // as whole paragraphs without splitting the current text.
                if !asParagraphs { projected.deleteCharacters(in: selection) }
                let location = selection.location
                let range = projected.paragraphRange(for: NSRange(location: location, length: 0))
                let end = NSMaxRange(range)
                let hasBreak = range.length > 0 && projected.character(at: end - 1) == 10
                let length = range.length - (hasBreak ? 1 : 0)
                let split = !asParagraphs && location > range.location && location < range.location + length
                let replacement = String(repeating: "\n", count: clean.count + (split ? 1 : 0))
                if length == 0 { projected.replaceCharacters(in: range, with: replacement) }
                else { projected.insert(replacement, at: location) }
            }
            if projected.length > Limits.maxBlocksPerNote {
                var count = 0, index = 0
                while index < projected.length {
                    count += 1
                    guard count <= Limits.maxBlocksPerNote else {
                        throw ValidationError("too_large", "A note can hold \(Limits.maxBlocksPerNote) blocks. Paste into a new note or split the selection.")
                    }
                    index = NSMaxRange(projected.paragraphRange(for: NSRange(location: index, length: 0)))
                }
            }
            return clean
        } catch {
            (host as? NoteEditorModel)?.services.report(error)
            return nil
        }
    }

    func pasteMarkdown(_ text: String) {
        guard isEditable, !text.isEmpty else { return }
        guard text.count <= 400_000 else {
            (host as? NoteEditorModel)?.services.report(ValidationError("too_large", "Paste up to 400,000 characters of Markdown at a time. Nothing was added."))
            return
        }
        let parsed = Markdown.parse(text, extractTitle: false)
        guard let blocks = checkedPaste(parsed.blocks, asParagraphs: true) else { return }
        insertBlocks(blocks, actionName: "Paste Markdown")
    }
}
