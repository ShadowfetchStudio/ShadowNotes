import Foundation

public enum AgentPreset: String, Codable, CaseIterable, Sendable {
    case muse, grokBot, hermes, other, test
    public var displayName: String {
        switch self {
        case .muse: return "Muse"
        case .grokBot: return "Grok Bot"
        case .hermes: return "Hermes"
        case .other: return "Other Agent"
        case .test: return "Test Client"
        }
    }
}

public enum AgentPermission: String, Codable, CaseIterable, Sendable, Comparable {
    /// Search and read granted notebooks.
    case readOnly
    /// Also submit new notes and board ideas for approval.
    case propose
    /// Also submit edits to existing notes and attachments for approval.
    case writeWithApproval

    private var rank: Int { switch self { case .readOnly: return 0; case .propose: return 1; case .writeWithApproval: return 2 } }
    public static func < (a: AgentPermission, b: AgentPermission) -> Bool { a.rank < b.rank }

    public var label: String {
        switch self {
        case .readOnly: return "Read only"
        case .propose: return "Propose changes"
        case .writeWithApproval: return "Write with approval"
        }
    }
    public var explanation: String {
        switch self {
        case .readOnly: return "Can search and read the notebooks you share. Cannot suggest or change anything."
        case .propose: return "Can also suggest new notes and board ideas. Your notes and boards change only if you approve."
        case .writeWithApproval: return "Can also suggest edits to existing notes and send files. Every change still waits for your approval."
        }
    }
}

public struct AgentClient: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var preset: AgentPreset
    public var permission: AgentPermission
    public var createdAt: Date
    public var expiresAt: Date?
    public var revokedAt: Date?
    public var isPaused: Bool
    /// Last request that authenticated successfully.
    public var queryVerified: Bool
    public var lastSeenAt: Date?
    /// Last successful `shadownotes_status` handshake.
    public var lastHandshakeAt: Date?
    /// Self-reported client software, e.g. "grok 1.0.116 via MCP 2025-06-18". Display only.
    public var lastClientInfo: String?
    /// Whether the data this client reads may leave this Mac (shown when approving grants).
    public var sendsDataOffDevice: Bool
    /// Grant covers the Inbox.
    public var allowsBinary: Bool = false
    public var includesInbox: Bool
    public var notebookIDs: [UUID]
    /// Individually shared boards or notes outside granted notebooks.
    public var itemIDs: [UUID]

    public init(id: UUID = UUID(), name: String, preset: AgentPreset, permission: AgentPermission = .readOnly,
                createdAt: Date = Date(), expiresAt: Date? = nil, revokedAt: Date? = nil, isPaused: Bool = false,
                lastSeenAt: Date? = nil, queryVerified: Bool = false, lastHandshakeAt: Date? = nil, lastClientInfo: String? = nil,
                sendsDataOffDevice: Bool = true, includesInbox: Bool = false, allowsBinary: Bool = false, notebookIDs: [UUID] = [], itemIDs: [UUID] = []) {
        self.id = id; self.name = name; self.preset = preset; self.permission = permission
        self.createdAt = createdAt; self.expiresAt = expiresAt; self.revokedAt = revokedAt; self.isPaused = isPaused
        self.queryVerified = queryVerified; self.lastSeenAt = lastSeenAt; self.lastHandshakeAt = lastHandshakeAt; self.lastClientInfo = lastClientInfo
        self.allowsBinary = allowsBinary && permission >= .propose
        self.sendsDataOffDevice = sendsDataOffDevice; self.includesInbox = includesInbox
        self.notebookIDs = notebookIDs; self.itemIDs = itemIDs
    }

    public var isRevoked: Bool { revokedAt != nil }
    public func isExpired(at now: Date = Date()) -> Bool { expiresAt.map { $0 <= now } ?? false }
}

/// State shown on a Connected Agents card. Derived from real events only.
public enum AgentConnectionState: String, Sendable {
    case notConnected, setupNeeded, connected, offline, restricted
    public var label: String {
        switch self {
        case .notConnected: return "Not connected"
        case .setupNeeded: return "Setup needed"
        case .connected: return "Connected"
        case .offline: return "Offline"
        case .restricted: return "Permission restricted"
        }
    }
    public var symbol: String {
        switch self {
        case .notConnected: return "circle.dashed"
        case .setupNeeded: return "wrench.and.screwdriver"
        case .connected: return "checkmark.circle.fill"
        case .offline: return "moon.zzz"
        case .restricted: return "pause.circle"
        }
    }
}

public extension AgentClient {
    /// `recentWindow`: how long after the last authenticated request a client still counts as connected.
    func connectionState(now: Date = Date(), recentWindow: TimeInterval = 15 * 60) -> AgentConnectionState {
        if isRevoked || isExpired(at: now) { return .notConnected }
        if isPaused { return .restricted }
        guard lastHandshakeAt != nil, queryVerified else { return .setupNeeded }
        if let seen = lastSeenAt, now.timeIntervalSince(seen) <= recentWindow { return .connected }
        return .offline
    }
}

public struct AgentActivity: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var clientID: UUID?
    public var clientName: String
    public var at: Date
    public var tool: String
    /// Human-readable, content-free summary ("Searched 1 notebook, 3 results").
    public var summary: String
    public var itemCount: Int
    public var byteCount: Int
    public var succeeded: Bool
    public var errorCode: String?

    public init(id: UUID = UUID(), clientID: UUID?, clientName: String, at: Date = Date(), tool: String,
                summary: String, itemCount: Int = 0, byteCount: Int = 0, succeeded: Bool = true, errorCode: String? = nil) {
        self.id = id; self.clientID = clientID; self.clientName = clientName; self.at = at; self.tool = tool
        self.summary = summary; self.itemCount = itemCount; self.byteCount = byteCount
        self.succeeded = succeeded; self.errorCode = errorCode
    }
}

public enum ProposalKind: String, Codable, Sendable {
    case newNote, editNote, boardChanges, attachment
    public var label: String {
        switch self {
        case .newNote: return "New note"
        case .editNote: return "Edit to note"
        case .boardChanges: return "Board ideas"
        case .attachment: return "File"
        }
    }
}

public enum ProposalStatus: String, Codable, Sendable {
    case pending, accepted, partiallyAccepted, rejected, conflict, undone
    public var label: String {
        switch self {
        case .pending: return "Waiting for you"
        case .accepted: return "Accepted"
        case .partiallyAccepted: return "Partly accepted"
        case .rejected: return "Rejected"
        case .conflict: return "Needs attention"
        case .undone: return "Undone"
        }
    }
}

/// One operation of a structured note patch. Never a blind overwrite: the patch names blocks by stable ID.
public struct NotePatchOp: Codable, Hashable, Sendable {
    public enum Op: String, Codable, Sendable { case append, insertAfter = "insert_after", replace, delete, setTitle = "set_title" }
    public var op: Op
    public var blockID: UUID?
    public var blocks: [ContentBlock]
    public var title: String?
    public init(op: Op, blockID: UUID? = nil, blocks: [ContentBlock] = [], title: String? = nil) {
        self.op = op; self.blockID = blockID; self.blocks = blocks; self.title = title
    }
}

public struct ProposalPayload: Codable, Hashable, Sendable {
    // newNote
    public var title: String?
    public var blocks: [ContentBlock]?
    public var tags: [String]?
    // editNote
    public var patch: [NotePatchOp]?
    // boardChanges
    public var nodes: [BoardNode]?
    public var edges: [BoardEdge]?
    /// Node to place new ideas near; purely a placement hint.
    public var anchorNodeID: UUID?
    // attachment
    public var attachmentID: UUID?
    public var filename: String?
    /// Free-text note from the agent about why it proposes this. Untrusted display text.
    public var rationale: String?

    public init(title: String? = nil, blocks: [ContentBlock]? = nil, tags: [String]? = nil, patch: [NotePatchOp]? = nil,
                nodes: [BoardNode]? = nil, edges: [BoardEdge]? = nil, anchorNodeID: UUID? = nil,
                attachmentID: UUID? = nil, filename: String? = nil, rationale: String? = nil) {
        self.title = title; self.blocks = blocks; self.tags = tags; self.patch = patch
        self.nodes = nodes; self.edges = edges; self.anchorNodeID = anchorNodeID
        self.attachmentID = attachmentID; self.filename = filename; self.rationale = rationale
    }
}

/// What applying a proposal actually changed, so it can be undone as one transaction.
public struct ProposalResult: Codable, Hashable, Sendable {
    public var createdItemID: UUID?
    public var createdNodeIDs: [UUID]
    public var createdEdgeIDs: [UUID]
    /// Revision snapshot taken right before an edit was applied.
    public var preEditRevisionID: UUID?
    /// Older results may not have recorded this. Only undo a change against its actual result.
    public var appliedRevision: Int?
    public init(createdItemID: UUID? = nil, createdNodeIDs: [UUID] = [], createdEdgeIDs: [UUID] = [], preEditRevisionID: UUID? = nil) {
        self.createdItemID = createdItemID; self.createdNodeIDs = createdNodeIDs
        self.createdEdgeIDs = createdEdgeIDs; self.preEditRevisionID = preEditRevisionID
    }
}

public struct Proposal: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var clientID: UUID
    public var clientName: String
    public var kind: ProposalKind
    public var status: ProposalStatus
    public var createdAt: Date
    public var decidedAt: Date?
    /// Destination notebook for new notes (`nil` = Inbox).
    public var targetNotebookID: UUID?
    /// Note or board the proposal changes.
    public var targetItemID: UUID?
    /// Revision of the target the agent based its proposal on.
    public var baseRevision: Int?
    public var payload: ProposalPayload
    public var idempotencyKey: String?
    public var result: ProposalResult?
    public var statusDetail: String?

    public init(id: UUID = UUID(), clientID: UUID, clientName: String, kind: ProposalKind, status: ProposalStatus = .pending,
                createdAt: Date = Date(), decidedAt: Date? = nil, targetNotebookID: UUID? = nil, targetItemID: UUID? = nil,
                baseRevision: Int? = nil, payload: ProposalPayload, idempotencyKey: String? = nil,
                result: ProposalResult? = nil, statusDetail: String? = nil) {
        self.id = id; self.clientID = clientID; self.clientName = clientName; self.kind = kind; self.status = status
        self.createdAt = createdAt; self.decidedAt = decidedAt; self.targetNotebookID = targetNotebookID
        self.targetItemID = targetItemID; self.baseRevision = baseRevision; self.payload = payload
        self.idempotencyKey = idempotencyKey; self.result = result; self.statusDetail = statusDetail
    }

    public var summaryLine: String {
        switch kind {
        case .newNote: return payload.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled note"
        case .editNote: return "\(payload.patch?.count ?? 0) change\((payload.patch?.count ?? 0) == 1 ? "" : "s")"
        case .boardChanges:
            let n = payload.nodes?.count ?? 0, e = payload.edges?.count ?? 0
            return "\(n) idea\(n == 1 ? "" : "s"), \(e) connection\(e == 1 ? "" : "s")"
        case .attachment: return payload.filename ?? "File"
        }
    }
}
