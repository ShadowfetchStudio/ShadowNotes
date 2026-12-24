import Foundation

/// ShadowNotes connector contract, version 1. See Docs/CONNECTOR_SPEC.md.
public enum AgentContract {
    public static let version = 1
    public static let bridgeVersion = "1.0.0"

    public enum Limits {
        /// Largest request line the bridge accepts (covers a 20 MB base64 upload).
        public static let maxRequestBytes = 40 * 1024 * 1024
        public static let maxResponseBytes = 16 * 1024 * 1024
        public static let maxSearchResults = 50
        public static let defaultSearchResults = 20
        public static let maxPageSize = 500
        public static let maxQueryLength = 500
        public static let maxSnippetLength = 320
        public static let maxMarkdownBytes = 400_000
        public static let maxProposedNoteBytes = 1_000_000
        public static let maxProposedNodes = 200
        public static let maxProposedEdges = 400
        public static let maxPatchOperations = 200
        public static let maxAttachmentTextChars = 50_000
        public static let maxAttachmentReadBytes = 5 * 1024 * 1024
        public static let maxImportBytes = 20 * 1024 * 1024
        public static let maxPendingProposalsPerClient = 50
        public static let maxIdempotencyKeyLength = 100
        public static let requestsPerMinute = 120
    }

    public enum Tool: String, CaseIterable, Sendable {
        case status = "shadownotes_status"
        case listNotebooks = "shadownotes_list_notebooks"
        case search = "shadownotes_search"
        case getNote = "shadownotes_get_note"
        case listAttachments = "shadownotes_list_attachments"
        case readAttachment = "shadownotes_read_attachment"
        case listBoards = "shadownotes_list_boards"
        case getBoard = "shadownotes_get_board"
        case proposeNote = "shadownotes_propose_note"
        case proposeEdit = "shadownotes_propose_edit"
        case proposeBoardChanges = "shadownotes_propose_board_changes"
        case importAttachment = "shadownotes_import_attachment"
        case getProposalStatus = "shadownotes_get_proposal_status"

        /// Minimum permission: "readOnly", "propose" or "writeWithApproval".
        public var requiredPermission: String {
            switch self {
            case .proposeNote, .proposeBoardChanges: return "propose"
            case .proposeEdit, .importAttachment: return "writeWithApproval"
            default: return "readOnly"
            }
        }
        public var isReadOnly: Bool { requiredPermission == "readOnly" }

        public var summary: String {
            switch self {
            case .status: return "Report bridge version, readiness and what this connection may do. Returns no note content."
            case .listNotebooks: return "List the notebooks the user shared with this connection."
            case .search: return "Search shared notes and boards. Returns short snippets, stable IDs and match metadata."
            case .getNote: return "Read one shared note: structured blocks, a Markdown rendering, revision and attachment metadata."
            case .listAttachments: return "List metadata of the files attached to a shared note or board. Never returns filesystem paths."
            case .readAttachment: return "Read extracted text of a shared attachment (bounded). Only managed copies support raw bytes, with `binary: true`, explicit file access and Propose permission or higher."
            case .listBoards: return "List shared brainstorm boards."
            case .getBoard: return "Read a shared board's cards and connections, paginated."
            case .proposeNote: return "Suggest a new note. Nothing is saved until the user accepts it in ShadowNotes."
            case .proposeEdit: return "Suggest a structured patch to an existing note against the revision you read. Never overwrites; the user approves."
            case .proposeBoardChanges: return "Suggest new cards and connections for a board. The user previews and accepts the ones they want."
            case .importAttachment: return "Send a file (base64, up to 20 MB) as a staged suggestion. No paths or URLs are accepted."
            case .getProposalStatus: return "Check what happened to a suggestion this connection made."
            }
        }

        public var inputSchema: JSONValue {
            func obj(_ props: [String: JSONValue], required: [String] = []) -> JSONValue {
                ["type": "object", "properties": .object(props), "required": .array(required.map { .string($0) }), "additionalProperties": false]
            }
            func str(_ d: String, max: Int? = nil) -> JSONValue {
                var o: [String: JSONValue] = ["type": "string", "description": .string(d)]
                if let max { o["maxLength"] = .number(Double(max)) }
                return .object(o)
            }
            func int(_ d: String, min: Int = 0, max: Int) -> JSONValue {
                ["type": "integer", "description": .string(d), "minimum": .number(Double(min)), "maximum": .number(Double(max))]
            }
            let id: (String) -> JSONValue = { ["type": "string", "format": "uuid", "description": .string($0)] }
            let cursor = str("Opaque cursor from a previous page's `nextCursor`.", max: 40)
            let inline: JSONValue = ["type": "object", "properties": [
                "t": ["type": "string", "description": "Text"], "b": ["type": "boolean"], "i": ["type": "boolean"], "u": ["type": "boolean"],
                "s": ["type": "boolean"], "c": ["type": "boolean"], "h": ["type": "boolean"], "l": ["type": "string", "description": "http(s) or mailto link"],
            ], "required": ["t"]]
            let block: JSONValue = ["type": "object", "description": "A note block. Text kinds use `runs`; `code` uses `code`+`language`; `table` uses `table` rows.", "properties": [
                "kind": ["type": "string", "enum": ["paragraph", "heading1", "heading2", "heading3", "bullet", "numbered", "task", "quote", "divider", "code", "table", "link"]],
                "runs": ["type": "array", "items": inline], "checked": ["type": "boolean"], "indent": ["type": "integer", "minimum": 0, "maximum": 6],
                "code": ["type": "string"], "language": ["type": "string"], "table": ["type": "array", "items": ["type": "array", "items": ["type": "string"]]],
                "url": ["type": "string"], "linkTitle": ["type": "string"],
            ], "required": ["kind"]]
            let blocks: JSONValue = ["type": "array", "items": block, "description": "Structured blocks. Alternative to `markdown`."]
            let markdown = str("Content as Markdown (headings, lists, tasks, quotes, code fences, tables, bold/italic/code/links). Alternative to `blocks`.")
            let rationale = str("One or two sentences on why you suggest this. Shown to the user.", max: 1000)
            let idem = str("Stable key; retrying with the same key returns the original suggestion instead of a duplicate.", max: Limits.maxIdempotencyKeyLength)

            switch self {
            case .status, .listNotebooks:
                return obj([:])
            case .search:
                return obj([
                    "query": str("Words to look for. Empty lists recent items.", max: Limits.maxQueryLength),
                    "notebookId": id("Restrict to one shared notebook."),
                    "kind": ["type": "string", "enum": ["note", "board"]],
                    "tag": str("Restrict to a tag.", max: 60),
                    "limit": int("Results per page.", min: 1, max: Limits.maxSearchResults),
                    "cursor": cursor,
                ])
            case .getNote:
                return obj(["id": id("Note ID."), "blockOffset": int("First block to return.", max: 100_000), "blockLimit": int("Blocks per page.", min: 1, max: Limits.maxPageSize)], required: ["id"])
            case .listAttachments:
                return obj(["itemId": id("Note or board ID.")], required: ["itemId"])
            case .readAttachment:
                return obj([
                    "attachmentId": id("Attachment ID from list_attachments or get_note."),
                    "offset": int("Character offset (text) or byte offset (binary).", max: 1_000_000_000_000),
                    "maxChars": int("Maximum characters of text to return.", min: 1, max: Limits.maxAttachmentTextChars),
                    "binary": ["type": "boolean", "description": "Return raw bytes as base64 (≤ 5 MB per call). Copied files only. Requires explicit file access and the Propose permission or higher."],
                ], required: ["attachmentId"])
            case .listBoards:
                return obj(["notebookId": id("Restrict to one shared notebook."), "limit": int("Boards per page.", min: 1, max: Limits.maxSearchResults), "cursor": cursor])
            case .getBoard:
                return obj(["id": id("Board ID."), "nodeCursor": cursor, "edgeCursor": cursor, "limit": int("Cards and connections per page.", min: 1, max: Limits.maxPageSize)], required: ["id"])
            case .proposeNote:
                return obj([
                    "title": str("Note title.", max: 300), "markdown": markdown, "blocks": blocks,
                    "notebookId": id("Destination shared notebook. Omit for the Inbox (only if the Inbox is shared)."),
                    "tags": ["type": "array", "items": ["type": "string"], "maxItems": 20],
                    "rationale": rationale, "idempotencyKey": idem,
                ], required: ["title"])
            case .proposeEdit:
                let op: JSONValue = ["type": "object", "properties": [
                    "op": ["type": "string", "enum": ["append", "insert_after", "replace", "delete", "set_title"]],
                    "blockId": id("Existing block the operation refers to (insert_after, replace, delete)."),
                    "blocks": blocks, "markdown": markdown, "title": str("New title for set_title.", max: 300),
                ], "required": ["op"]]
                return obj([
                    "noteId": id("Note to change."),
                    "expectedRevision": ["type": "integer", "description": "The `revision` you received from get_note. A stale value is rejected with revision_conflict."],
                    "operations": ["type": "array", "items": op, "minItems": 1, "maxItems": .number(Double(Limits.maxPatchOperations))],
                    "rationale": rationale, "idempotencyKey": idem,
                ], required: ["noteId", "expectedRevision", "operations"])
            case .proposeBoardChanges:
                let node: JSONValue = ["type": "object", "properties": [
                    "ref": str("Your own short name for this new card, usable as an edge endpoint.", max: 80),
                    "kind": ["type": "string", "enum": ["text", "sticky", "checklist", "link", "frame"]],
                    "text": str("Card text.", max: 20_000),
                    "x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"],
                    "color": ["type": "string", "enum": ["paper", "gold", "sage", "sky", "rose", "graphite"]],
                    "url": ["type": "string"],
                    "checklist": ["type": "array", "items": ["type": "object", "properties": ["text": ["type": "string"], "done": ["type": "boolean"]], "required": ["text"]]],
                ], "required": ["text"]]
                let edge: JSONValue = ["type": "object", "properties": [
                    "from": str("A new card's `ref` or an existing card ID."), "to": str("A new card's `ref` or an existing card ID."),
                    "label": str("Connection label.", max: 200), "directed": ["type": "boolean"],
                ], "required": ["from", "to"]]
                return obj([
                    "boardId": id("Board to add ideas to."),
                    "nodes": ["type": "array", "items": node, "maxItems": .number(Double(Limits.maxProposedNodes))],
                    "edges": ["type": "array", "items": edge, "maxItems": .number(Double(Limits.maxProposedEdges))],
                    "anchorNodeId": id("Existing card to place the new ideas next to."),
                    "rationale": rationale, "idempotencyKey": idem,
                ], required: ["boardId"])
            case .importAttachment:
                return obj([
                    "filename": str("File name only; any directory part is discarded.", max: 200),
                    "dataBase64": str("File bytes, base64. At most 20 MB decoded."),
                    "noteId": id("Shared note to attach to. Omit to suggest a new note holding the file."),
                    "notebookId": id("Destination notebook when no noteId is given."),
                    "title": str("Title for the new note.", max: 300),
                    "rationale": rationale, "idempotencyKey": idem,
                ], required: ["filename", "dataBase64"])
            case .getProposalStatus:
                return obj(["proposalId": id("ID returned by a propose_* or import call.")], required: ["proposalId"])
            }
        }
    }

    public static func tools(allowedBy permission: String) -> [Tool] {
        let rank = ["readOnly": 0, "propose": 1, "writeWithApproval": 2]
        let have = rank[permission] ?? 0
        return Tool.allCases.filter { (rank[$0.requiredPermission] ?? 0) <= have }
    }
}

public struct AgentError: Codable, Equatable, Error, Sendable {
    public var code: String
    public var message: String
    public init(code: String, message: String) { self.code = code; self.message = message }
    public init(_ code: Code, _ message: String) { self.code = code.rawValue; self.message = message }

    public enum Code: String, CaseIterable, Sendable {
        case unauthorized, revoked, expired, forbidden
        /// Also returned for items outside the grant, so existence is never revealed.
        case notFound = "not_found"
        case invalidArgument = "invalid_argument"
        case tooLarge = "too_large"
        case rateLimited = "rate_limited"
        case revisionConflict = "revision_conflict"
        case paused, unavailable, `internal`
    }
}

public struct AgentClientInfo: Codable, Equatable, Sendable {
    public var name: String?
    public var version: String?
    public var transport: String?
    public init(name: String? = nil, version: String? = nil, transport: String? = nil) { self.name = name; self.version = version; self.transport = transport }
}

public struct AgentRequest: Codable, Equatable, Sendable {
    public var v: Int
    public var id: String
    public var token: String
    public var tool: String
    public var arguments: JSONValue?
    public var idempotencyKey: String?
    public var client: AgentClientInfo?

    public init(id: String = UUID().uuidString, token: String, tool: String, arguments: JSONValue? = nil, idempotencyKey: String? = nil, client: AgentClientInfo? = nil) {
        self.v = AgentContract.version; self.id = id; self.token = token; self.tool = tool
        self.arguments = arguments; self.idempotencyKey = idempotencyKey; self.client = client
    }
}

public struct AgentResponse: Codable, Equatable, Sendable {
    public var id: String
    public var ok: Bool
    public var result: JSONValue?
    public var error: AgentError?

    public init(id: String, result: JSONValue) { self.id = id; ok = true; self.result = result; error = nil }
    public init(id: String, error: AgentError) { self.id = id; ok = false; result = nil; self.error = error }
}
