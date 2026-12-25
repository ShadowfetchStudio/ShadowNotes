import Foundation

/// Applies structured patches to a note. A patch refers to blocks by stable ID, so it can never blindly overwrite a note.
public enum NotePatch {
    public struct Outcome: Equatable, Sendable {
        public var title: String
        public var blocks: [ContentBlock]
    }

    /// - Parameter selected: indices of the operations to apply; `nil` applies all.
    public static func apply(_ ops: [NotePatchOp], selected: Set<Int>? = nil, title: String, blocks: [ContentBlock]) throws -> Outcome {
        var out = Outcome(title: title, blocks: blocks)
        var existingIDs = Set(out.blocks.map(\.id))
        for (index, op) in ops.enumerated() where selected?.contains(index) ?? true {
            func position(of id: UUID?) throws -> Int {
                guard let id, let i = out.blocks.firstIndex(where: { $0.id == id }) else {
                    throw ValidationError("block_not_found", "A block this change refers to no longer exists in the note.")
                }
                return i
            }
            let fresh: [ContentBlock] = op.blocks.map { block in
                var b = block
                if !existingIDs.insert(b.id).inserted { b.id = UUID(); existingIDs.insert(b.id) }
                return b
            }
            switch op.op {
            case .append:
                out.blocks.append(contentsOf: fresh)
            case .insertAfter:
                if op.blockID == nil { out.blocks.insert(contentsOf: fresh, at: 0) }
                else { out.blocks.insert(contentsOf: fresh, at: try position(of: op.blockID) + 1) }
            case .replace:
                let i = try position(of: op.blockID)
                guard let first = op.blocks.first else { throw ValidationError("invalid_argument", "A replace change needs a replacement block.") }
                var replacement = first
                replacement.id = out.blocks[i].id
                out.blocks[i] = replacement
                out.blocks.insert(contentsOf: fresh.dropFirst(), at: i + 1)
            case .delete:
                let i = try position(of: op.blockID)
                existingIDs.remove(out.blocks[i].id)
                out.blocks.remove(at: i)
            case .setTitle:
                out.title = Validation.cleanTitle(op.title ?? "")
            }
        }
        return out
    }

    /// One-line description of an operation for the approval diff.
    public static func describe(_ op: NotePatchOp, in blocks: [ContentBlock]) -> (label: String, before: String, after: String) {
        let old = op.blockID.flatMap { id in blocks.first { $0.id == id } }?.plainText ?? ""
        let new = op.blocks.map(\.plainText).joined(separator: "\n")
        switch op.op {
        case .append: return ("Add to the end", "", new)
        case .insertAfter: return (op.blockID == nil ? "Add at the top" : "Add after “\(old.prefix(40))”", "", new)
        case .replace: return ("Replace", old, new)
        case .delete: return ("Remove", old, "")
        case .setTitle: return ("Rename note", "", op.title ?? "")
        }
    }
}
