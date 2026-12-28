import Foundation
import CryptoKit
import ShadowNotesCore

/// Which parts of a proposal the user chose to accept. `nil` sets mean "everything".
public struct ProposalSelection: Equatable, Sendable {
    public var nodeIDs: Set<UUID>?
    public var edgeIDs: Set<UUID>?
    public var patchIndices: Set<Int>?
    public init(nodeIDs: Set<UUID>? = nil, edgeIDs: Set<UUID>? = nil, patchIndices: Set<Int>? = nil) {
        self.nodeIDs = nodeIDs; self.edgeIDs = edgeIDs; self.patchIndices = patchIndices
    }
}

extension AgentClient {
    /// Authentication activity can change while a settings sheet is open.
    public func hasSameSettings(as other: AgentClient) -> Bool {
        id == other.id && name == other.name && permission == other.permission &&
        isPaused == other.isPaused && expiresAt == other.expiresAt && revokedAt == other.revokedAt &&
        sendsDataOffDevice == other.sendsDataOffDevice && includesInbox == other.includesInbox &&
        allowsBinary == other.allowsBinary && Set(notebookIDs) == Set(other.notebookIDs) &&
        Set(itemIDs) == Set(other.itemIDs)
    }
}

extension Store {
    // MARK: - Clients and credentials

    static func hash(token: String, salt: String) -> String {
        SHA256.hash(data: Data((salt + ":" + token).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw StorageError("crypto_error", "ShadowNotes could not generate a secure connection token (error \(status)).")
        }
        return "sn1_" + Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    func client(_ r: Row) -> AgentClient {
        AgentClient(id: r.uuid("id"), name: r.string("name"), preset: AgentPreset(rawValue: r.string("preset")) ?? .other,
                    permission: AgentPermission(rawValue: r.string("permission")) ?? .readOnly, createdAt: r.date("created_at"),
                    expiresAt: r.optDate("expires_at"), revokedAt: r.optDate("revoked_at"), isPaused: r.bool("paused"),
                    lastSeenAt: r.optDate("last_seen_at"), queryVerified: r.bool("query_verified"), lastHandshakeAt: r.optDate("last_handshake_at"),
                    lastClientInfo: r.optString("last_client_info"), sendsDataOffDevice: r.bool("off_device"), includesInbox: r.bool("includes_inbox"), allowsBinary: r.bool("allows_binary"))
    }

    func withGrants(_ client: AgentClient) -> AgentClient {
        var c = client
        let rows = (try? db.query("SELECT notebook_id, item_id FROM agent_grants WHERE client_id = ?", [c.id]) { ($0.optUUID("notebook_id"), $0.optUUID("item_id")) }) ?? []
        c.notebookIDs = rows.compactMap(\.0)
        c.itemIDs = rows.compactMap(\.1)
        return c
    }

    public func agentClients(includeRevoked: Bool = false) -> [AgentClient] {
        sync {
            let rows = (try? db.query("SELECT * FROM agent_clients \(includeRevoked ? "" : "WHERE revoked_at IS NULL") ORDER BY created_at") { self.client($0) }) ?? []
            return rows.map(withGrants)
        }
    }

    public func agentClient(_ id: UUID) -> AgentClient? {
        sync { (try? db.first("SELECT * FROM agent_clients WHERE id = ?", [id]) { self.client($0) }).map(withGrants) }
    }

    /// Creates a client and returns its secret token. The token is returned exactly once; only a salted hash is stored.
    public func createAgentClient(_ client: AgentClient) throws -> (client: AgentClient, token: String) {
        try sync {
            let name = Validation.cleanTitle(client.name)
            guard !name.isEmpty else { throw StorageError("invalid_argument", "Give the agent a name.") }
            let token = try Self.randomToken(), salt = UUID().uuidString
            try db.transaction {
                try db.run("""
                    INSERT INTO agent_clients(id, name, preset, permission, token_hash, token_salt, created_at, expires_at, paused, off_device, includes_inbox, allows_binary)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                    """, [client.id, name, client.preset.rawValue, client.permission.rawValue, Self.hash(token: token, salt: salt), salt,
                          now(), client.expiresAt, client.isPaused, client.sendsDataOffDevice, client.includesInbox, client.allowsBinary && client.permission >= .propose])
                try writeGrants(client)
            }
            notify([.agents])
            return (agentClient(client.id) ?? client, token)
        }
    }

    private func writeGrants(_ client: AgentClient) throws {
        try db.run("DELETE FROM agent_grants WHERE client_id = ?", [client.id])
        for nb in Set(client.notebookIDs) where notebook(nb) != nil { try db.run("INSERT INTO agent_grants(client_id, notebook_id) VALUES(?, ?)", [client.id, nb]) }
        for item in Set(client.itemIDs) where self.item(item) != nil { try db.run("INSERT INTO agent_grants(client_id, item_id) VALUES(?, ?)", [client.id, item]) }
    }

    /// Updates name, permission, scope, pause and expiry. Only the user interface calls this; no agent tool can.
    public func updateAgentClient(_ client: AgentClient, expected: AgentClient? = nil) throws {
        try sync {
            try db.transaction {
                guard let current = agentClient(client.id), !current.isRevoked else { throw StorageError.notFound("That agent") }
                if let expected, !current.hasSameSettings(as: expected) {
                    throw StorageError("revision_conflict", "Permissions changed elsewhere. Reload before saving.")
                }
                guard !Validation.cleanTitle(client.name).isEmpty else { throw StorageError("invalid_argument", "Give the agent a name.") }
                try db.run("UPDATE agent_clients SET name = ?, permission = ?, paused = ?, expires_at = ?, off_device = ?, includes_inbox = ?, allows_binary = ? WHERE id = ?",
                           [Validation.cleanTitle(client.name), client.permission.rawValue, client.isPaused, client.expiresAt, client.sendsDataOffDevice, client.includesInbox, client.allowsBinary && client.permission >= .propose, client.id])
                try writeGrants(client)
            }
            notify([.agents])
        }
    }

    /// Issues a fresh token and invalidates the previous one.
    public func rotateAgentToken(_ id: UUID) throws -> String {
        try sync {
            guard let existing = agentClient(id), !existing.isRevoked else { throw StorageError.notFound("That agent") }
            let token = try Self.randomToken(), salt = UUID().uuidString
            try db.run("UPDATE agent_clients SET token_hash = ?, token_salt = ?, query_verified = 0, last_handshake_at = NULL, last_client_info = NULL WHERE id = ? AND revoked_at IS NULL", [Self.hash(token: token, salt: salt), salt, id])
            guard db.changes == 1 else { throw StorageError.notFound("That agent") }
            notify([.agents])
            return token
        }
    }

    /// Revokes immediately: the very next request with this client's token is refused. Its proposals stay visible.
    @discardableResult public func revokeAgentClient(_ id: UUID) -> Bool {
        sync {
            do {
                try db.run("UPDATE agent_clients SET revoked_at = ? WHERE id = ? AND revoked_at IS NULL", [now(), id])
                guard db.changes == 1 || agentClient(id)?.isRevoked == true else { return false }
                notify([.agents])
                return true
            } catch { return false }
        }
    }

    @discardableResult public func deleteAgentClient(_ id: UUID) -> Bool {
        sync {
            guard (try? db.transaction { () throws -> Void in
                try db.run("DELETE FROM agent_grants WHERE client_id = ?", [id])
                try db.run("DELETE FROM meta WHERE key GLOB ?", ["receipt:" + id.uuidString + ":*"])
                try db.run("DELETE FROM agent_clients WHERE id = ?", [id])
            }) != nil else { return false }
            notify([.agents])
            return true
        }
    }

    public enum TokenCheck: Equatable { case valid(AgentClient), invalid, revoked, expired }

    public func authenticate(token: String) -> TokenCheck {
        sync {
            guard token.hasPrefix("sn1_"), token.count < 200 else { return .invalid }
            let rows = (try? db.query("SELECT * FROM agent_clients") { (self.client($0), $0.string("token_hash"), $0.string("token_salt")) }) ?? []
            var match: AgentClient?
            for (client, hash, salt) in rows where Self.constantTimeEquals(Self.hash(token: token, salt: salt), hash) { match = client }
            guard let client = match else { return .invalid }
            if client.isRevoked { return .revoked }
            if client.isExpired(at: now()) { return .expired }
            return .valid(withGrants(client))
        }
    }

    /// Only the short commit/response boundary is serialized. Parsing, searching
    /// and reading attachments must not prevent a user from revoking a connection.
    package func withCurrentAgentAccess<T>(token: String, client: AgentClient, readRevision: UInt64,
                                           _ body: () throws -> T) throws -> T {
        try sync {
            try db.transaction {
                switch authenticate(token: token) {
                case .invalid: throw StorageError("unauthorized", "This connection is no longer valid.")
                case .revoked: throw StorageError("revoked", "Access for this connection was revoked.")
                case .expired: throw StorageError("expired", "This connection has expired.")
                case .valid(let current):
                    guard !current.isPaused else { throw StorageError("paused", "This connection is paused.") }
                    guard current.id == client.id, current.permission == client.permission,
                          current.allowsBinary == client.allowsBinary,
                          accessScope(for: current) == accessScope(for: client) else {
                        throw StorageError("forbidden", "Sharing settings changed. Reload the shared notebooks and try again.")
                    }
                    guard agentReadRevision == readRevision else {
                        throw StorageError("unavailable", "The workspace changed during this request. Try again.")
                    }
                    return try body()
                }
            }
        }
    }

    public func recordAgentSeen(_ id: UUID, handshake: Bool, query: Bool = false, clientInfo: String?) {
        sync {
            let t = now()
            if handshake {
                try? db.run("UPDATE agent_clients SET last_seen_at = ?, last_handshake_at = ?, last_client_info = COALESCE(?, last_client_info) WHERE id = ?",
                            [t, t, clientInfo.map { String(Validation.cleanTitle($0).prefix(120)) }, id])
            } else if query {
                try? db.run("UPDATE agent_clients SET last_seen_at = ?, query_verified = (last_handshake_at IS NOT NULL) WHERE id = ?", [t, id])
            } else {
                try? db.run("UPDATE agent_clients SET last_seen_at = ? WHERE id = ?", [t, id])
            }
            notify([.agents])
        }
    }

    /// Each checked notebook is independent, including children created after consent.
    public func accessScope(for client: AgentClient) -> AccessScope {
        AccessScope(includesInbox: client.includesInbox, notebookIDs: Set(client.notebookIDs),
                    itemIDs: Set(client.itemIDs))
    }

    // MARK: - Activity

    /// Records what a client did. Summaries describe the action, never the content that was read.
    public func recordActivity(_ activity: AgentActivity) {
        sync {
            try? db.run("INSERT INTO agent_activity(id, client_id, client_name, at, tool, summary, item_count, byte_count, succeeded, error_code) VALUES(?,?,?,?,?,?,?,?,?,?)",
                        [activity.id, activity.clientID, activity.clientName, activity.at, activity.tool, String(activity.summary.prefix(300)),
                         activity.itemCount, activity.byteCount, activity.succeeded, activity.errorCode])
            try? db.run("DELETE FROM agent_activity WHERE id NOT IN (SELECT id FROM agent_activity ORDER BY at DESC LIMIT 5000)")
            notify([.agents])
        }
    }

    public func agentActivity(clientID: UUID? = nil, limit: Int = 200) -> [AgentActivity] {
        sync {
            let filter = clientID == nil ? "" : "WHERE client_id = ?"
            return (try? db.query("SELECT * FROM agent_activity \(filter) ORDER BY at DESC LIMIT \(limit)", clientID.map { [$0] } ?? []) {
                AgentActivity(id: $0.uuid("id"), clientID: $0.optUUID("client_id"), clientName: $0.string("client_name"), at: $0.date("at"),
                              tool: $0.string("tool"), summary: $0.string("summary"), itemCount: $0.int("item_count"), byteCount: $0.int("byte_count"),
                              succeeded: $0.bool("succeeded"), errorCode: $0.optString("error_code"))
            }) ?? []
        }
    }

    /// Includes retained entries for deleted clients and requests without a client.
    public func clearAgentActivity() throws {
        try sync {
            try db.run("DELETE FROM agent_activity")
            notify([.agents])
        }
    }

    // MARK: - Proposals

    static func proposal(_ r: Row) -> Proposal? {
        guard let payload = try? JSON.decode(ProposalPayload.self, r.string("payload")) else { return nil }
        return Proposal(id: r.uuid("id"), clientID: r.uuid("client_id"), clientName: r.string("client_name"),
                        kind: ProposalKind(rawValue: r.string("kind")) ?? .newNote, status: ProposalStatus(rawValue: r.string("status")) ?? .pending,
                        createdAt: r.date("created_at"), decidedAt: r.optDate("decided_at"), targetNotebookID: r.optUUID("target_notebook_id"),
                        targetItemID: r.optUUID("target_item_id"), baseRevision: r.optInt("base_revision"), payload: payload,
                        idempotencyKey: r.optString("idempotency_key"),
                        result: r.optString("result").flatMap { try? JSON.decode(ProposalResult.self, $0) }, statusDetail: r.optString("status_detail"))
    }

    public func proposals(status: ProposalStatus? = nil, clientID: UUID? = nil, limit: Int = 500) -> [Proposal] {
        sync {
            var conditions: [String] = [], params: [SQLBindable?] = []
            if let status { conditions.append("status = ?"); params.append(status.rawValue) }
            if let clientID { conditions.append("client_id = ?"); params.append(clientID) }
            let filter = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
            return ((try? db.query("SELECT * FROM proposals \(filter) ORDER BY created_at DESC LIMIT \(limit)", params) { Self.proposal($0) }) ?? []).compactMap { $0 }
        }
    }

    public func proposal(_ id: UUID) -> Proposal? {
        sync { (try? db.first("SELECT * FROM proposals WHERE id = ?", [id]) { Self.proposal($0) }) ?? nil }
    }

    // A removed rejection or Undo must still deduplicate retries. Keep only the
    // decision metadata, not the original payload, raw key, client name or targets.
    private static func receiptKey(_ client: UUID, _ key: String) -> String {
        "receipt:" + client.uuidString + ":" + hash(token: key, salt: client.uuidString)
    }

    private func previousDecision(_ client: UUID, key: String) throws -> Proposal? {
        if let previous = try db.first("SELECT * FROM proposals WHERE client_id = ? AND idempotency_key = ?", [client, key], { Self.proposal($0) }) ?? nil {
            return previous
        }
        guard let value = try db.first("SELECT value FROM meta WHERE key = ?", [Self.receiptKey(client, key)], { $0.string("value") }) else { return nil }
        return try JSON.decode(Proposal.self, value)
    }

    public func proposal(clientID: UUID, idempotencyKey: String) -> Proposal? {
        sync { try? previousDecision(clientID, key: idempotencyKey) }
    }

    public var reviewProposalCount: Int {
        sync { (try? db.scalarInt("SELECT COUNT(*) FROM proposals WHERE status IN ('pending','conflict')")) ?? 0 }
    }

    /// Prioritize actionable decisions before limiting history. Preserve the
    /// existing chronological API for connector clients.
    public func proposalsForReview(limit: Int) throws -> [Proposal] {
        try sync {
            try db.query("""
                SELECT * FROM proposals
                ORDER BY status IN ('pending','conflict') DESC, created_at DESC, rowid DESC LIMIT ?
                """, [max(0, limit)]) { row in
                guard let p = Self.proposal(row) else { throw StorageError("record_corrupt", "A suggestion could not be read.") }
                return p
            }
        }
    }

    public var pendingProposalCount: Int { sync { (try? db.scalarInt("SELECT COUNT(*) FROM proposals WHERE status = 'pending'")) ?? 0 } }

    /// Stores a proposal. With an idempotency key, a retried submission returns the original instead of creating a duplicate.
    /// When `maxPending` is supplied, the pending-proposal quota is enforced atomically *after* idempotency deduplication.
    public func submitProposal(_ proposal: Proposal, maxPending: Int? = nil) throws -> Proposal {
        try sync {
            try db.transaction {
                if let key = proposal.idempotencyKey,
                   let existing = try previousDecision(proposal.clientID, key: key) {
                    return existing
                }
                if let maxPending {
                    let current = try db.scalarInt("SELECT COUNT(*) FROM proposals WHERE client_id = ? AND status = 'pending'", [proposal.clientID])
                    guard current < maxPending else {
                        throw StorageError("rate_limited", "\(maxPending) suggestions from this connection are still waiting for the user. Wait until some are reviewed.")
                    }
                }
                try db.run("""
                    INSERT INTO proposals(id, client_id, client_name, kind, status, created_at, target_notebook_id, target_item_id, base_revision, payload, idempotency_key)
                    VALUES(?,?,?,?,?,?,?,?,?,?,?)
                    """, [proposal.id, proposal.clientID, proposal.clientName, proposal.kind.rawValue, ProposalStatus.pending.rawValue, now(),
                          proposal.targetNotebookID, proposal.targetItemID, proposal.baseRevision, try JSON.string(proposal.payload), proposal.idempotencyKey])
                notify([.proposals])
                return self.proposal(proposal.id) ?? proposal
            }
        }
    }

    private func finish(_ id: UUID, status: ProposalStatus, result: ProposalResult? = nil, detail: String? = nil, payload: ProposalPayload? = nil) throws {
        try db.run("UPDATE proposals SET status = ?, decided_at = ?, result = COALESCE(?, result), status_detail = ?, payload = COALESCE(?, payload) WHERE id = ?",
                   [status.rawValue, now(), try result.map { try JSON.string($0) }, detail, try payload.map { try JSON.string($0) }, id])
        guard db.changes == 1 else { throw StorageError.notFound("That suggestion") }
    }

    public func rejectProposal(_ id: UUID) throws {
        try sync {
            try db.transaction {
                guard let p = proposal(id), p.status == .pending || p.status == .conflict else { throw StorageError("invalid_state", "That suggestion was already handled.") }
                try finish(id, status: .rejected)
            }
            notify([.proposals])
        }
    }

    @discardableResult public func deleteProposal(_ id: UUID) -> Bool {
        sync {
            do {
                try db.transaction {
                    guard let p = proposal(id), p.status == .rejected || p.status == .undone else {
                        throw StorageError("invalid_state", "Only rejected or undone suggestions can be removed.")
                    }
                    if let key = p.idempotencyKey, agentClient(p.clientID) != nil {
                        let receipt = Proposal(id: id, clientID: p.clientID, clientName: "", kind: p.kind, status: p.status,
                                               createdAt: p.createdAt, decidedAt: p.decidedAt, payload: ProposalPayload())
                        try db.run("INSERT INTO meta(key,value) VALUES(?,?)", [Self.receiptKey(p.clientID, key), try JSON.string(receipt)])
                    }
                    try db.run("DELETE FROM proposals WHERE id = ?", [id])
                    guard db.changes == 1 else { throw StorageError.notFound("That suggestion") }
                }
                notify([.proposals])
                return true
            } catch { return false }
        }
    }

    /// Applies a proposal through the same validated mutation path the UI uses, in a single transaction.
    /// - Parameters:
    ///   - edited: the payload after the user edited it in the review sheet, if they did.
    ///   - selection: which parts to apply.
    /// A note that changed since the agent read it is never overwritten: the proposal becomes `.conflict` instead.
    @discardableResult
    public func acceptProposal(_ id: UUID, edited: ProposalPayload? = nil, selection: ProposalSelection = ProposalSelection()) throws -> Proposal {
        // Read the pending state under the same writer lock as the mutation.
        // A conflict is a durable decision, so report it only after commit.
        let decision = try sync {
            try db.transaction { try acceptProposalLocked(id, edited: edited, selection: selection) }
        }
        if decision.status == .conflict {
            throw StorageError("revision_conflict", decision.statusDetail ?? "This suggestion needs review.")
        }
        return decision
    }

    private func acceptProposalLocked(_ id: UUID, edited: ProposalPayload?, selection: ProposalSelection) throws -> Proposal {
        guard let p = proposal(id), p.status == .pending else { throw StorageError("invalid_state", "That suggestion was already handled.") }
        let payload = edited ?? p.payload
        var result = ProposalResult()
        var partial = false
        var conflict: String?
        func apply() throws {
            if let destination = p.targetNotebookID, notebook(destination) == nil {
                conflict = "The destination notebook was removed. Nothing was added to the Inbox."
                return
            }
            switch p.kind {
            case .newNote:
                let notebook = p.targetNotebookID
                let note = try createNote(in: notebook, title: payload.title ?? "", blocks: try Validation.sanitizeBlocks(payload.blocks ?? [], regenerateIDs: true),
                                          provenance: .agent, sourceName: p.clientName, tags: payload.tags ?? [])
                result.createdItemID = note.id
            case .editNote:
                guard let target = p.targetItemID, let current = item(target), current.kind == .note, current.trashedAt == nil else {
                    conflict = "The note this change was for no longer exists."; return
                }
                guard current.revision == p.baseRevision else {
                    conflict = "You changed “\(current.displayTitle)” after \(p.clientName) read it. Nothing was overwritten."; return
                }
                let ops = payload.patch ?? []
                if let selected = selection.patchIndices, selected.isEmpty || !selected.isSubset(of: ops.indices) {
                    throw StorageError("invalid_argument", "Select one or more changes from this suggestion.")
                }
                guard !ops.isEmpty else { throw StorageError("invalid_argument", "There are no changes to apply.") }
                partial = selection.patchIndices.map { $0.count < ops.count } ?? false
                do {
                    let outcome = try NotePatch.apply(ops, selected: selection.patchIndices, title: current.title, blocks: try blocks(of: target))
                    result.preEditRevisionID = try snapshot(current, reason: "Before a change from \(p.clientName)")
                    try saveNote(target, title: outcome.title, blocks: outcome.blocks, expectedRevision: current.revision)
                } catch let e as ValidationError where e.code == "block_not_found" {
                    conflict = e.message
                }
            case .boardChanges:
                guard let target = p.targetItemID, let board = item(target), board.kind == .board, board.trashedAt == nil else {
                    conflict = "The board these ideas were for no longer exists."; return
                }
                let doc = try boardDocument(target)
                var nodes = (payload.nodes ?? []).filter { selection.nodeIDs?.contains($0.id) ?? true }
                let existingIDs = Set(doc.nodes.map(\.id))
                nodes = nodes.filter { !existingIDs.contains($0.id) }
                Self.placeClear(&nodes, of: doc.nodes, anchor: payload.anchorNodeID)
                let maxZ = doc.nodes.map(\.z).max() ?? 0
                for i in nodes.indices { nodes[i].provenance = .agent; nodes[i].z = maxZ + 1 + i }
                let available = existingIDs.union(nodes.map(\.id))
                let edges = (payload.edges ?? []).filter { (selection.edgeIDs?.contains($0.id) ?? true) && available.contains($0.from) && available.contains($0.to) && $0.from != $0.to }
                // Proposals add connections. Reusing an existing ID would replace
                // the user's edge and cause Undo to delete it.
                let edgeIDs = Set(edges.map(\.id))
                guard edgeIDs.isDisjoint(with: doc.edges.map(\.id)), edgeIDs.count == edges.count else {
                    throw StorageError("invalid_argument", "A suggested connection already exists on this board.")
                }
                guard !nodes.isEmpty || !edges.isEmpty else {
                    throw StorageError("invalid_argument", "Select a card or a connection with both cards available.")
                }
                partial = nodes.count < (payload.nodes?.count ?? 0) || edges.count < (payload.edges?.count ?? 0)
                try writeBoardChange(BoardChange(upsertNodes: nodes, upsertEdges: edges), boardID: target)
                try touch(target)
                try markBoardForIndexing(target)
                result.createdNodeIDs = nodes.map(\.id)
                result.createdEdgeIDs = edges.map(\.id)
            case .attachment:
                guard let attachmentID = payload.attachmentID, let a = attachment(attachmentID) else { conflict = "The file for this suggestion is no longer available."; return }
                let block = ContentBlock(kind: a.category.blockKind, attachmentID: a.id, caption: "")
                if let target = p.targetItemID {
                    guard let current = item(target), current.kind == .note, current.trashedAt == nil else {
                        conflict = "The note this file was for no longer exists."; return
                    }
                    result.preEditRevisionID = try snapshot(current, reason: "Before a file from \(p.clientName)")
                    try saveNote(target, blocks: try blocks(of: target) + [block])
                } else {
                    let notebook = p.targetNotebookID
                    let note = try createNote(in: notebook, title: payload.title ?? a.filename, blocks: [block], provenance: .agent, sourceName: p.clientName)
                    result.createdItemID = note.id
                }
            }
        }
        try apply()
        if let conflict {
            try finish(id, status: .conflict, detail: conflict)
            notify([.proposals])
        } else {
            result.appliedRevision = (result.createdItemID ?? p.targetItemID).flatMap { item($0)?.revision }
            try finish(id, status: partial ? .partiallyAccepted : .accepted, result: result, payload: edited)
            notify([.proposals, .items, .content], items: [result.createdItemID, p.targetItemID].compactMap { $0 }, source: "proposal")
        }
        guard let decision = proposal(id) else { throw StorageError.notFound("That suggestion") }
        return decision
    }

    /// For an edit that hit a conflict: keeps the agent's work without touching the changed note by saving the patched result as a new note.
    @discardableResult
    public func acceptConflictAsNewNote(_ id: UUID) throws -> Proposal {
        try sync {
            try db.transaction {
                guard let p = proposal(id), p.kind == .editNote, p.status == .conflict || p.status == .pending,
                      let target = p.targetItemID, let current = item(target) else { throw StorageError("invalid_state", "That suggestion cannot be saved as a new note.") }
                var blocks = try blocks(of: target)
                var title = current.title
                // Apply what still applies; changes whose blocks are gone are added at the end so nothing the agent wrote is lost.
                for op in p.payload.patch ?? [] {
                    if let outcome = try? NotePatch.apply([op], title: title, blocks: blocks) { title = outcome.title; blocks = outcome.blocks }
                    else { blocks.append(contentsOf: op.blocks) }
                }
                let annotated = (title.isEmpty ? "Untitled" : title) + " (suggested by \(p.clientName))"
                let note = try createNote(in: current.notebookID, title: annotated.count > Limits.maxTitleLength ? title : annotated,
                                          blocks: try Validation.sanitizeBlocks(blocks, regenerateIDs: true), provenance: .agent, sourceName: p.clientName)
                var result = ProposalResult(createdItemID: note.id)
                result.appliedRevision = note.revision
                try finish(id, status: .accepted, result: result, detail: "Saved as a separate note because the original changed.")
                notify([.proposals, .items])
                return proposal(id) ?? p
            }
        }
    }

    /// Reverses an accepted proposal as one transaction.
    public func undoProposal(_ id: UUID) throws {
        try sync {
            try db.transaction {
                guard let p = proposal(id), p.status == .accepted || p.status == .partiallyAccepted, let result = p.result else {
                    throw StorageError("invalid_state", "Only accepted suggestions can be undone.")
                }
                // Legacy results can be undone only when the old operation's revision
                // can be reconstructed. Otherwise keep the current working copy intact.
                let expected = result.appliedRevision ?? (result.createdItemID == nil ? p.baseRevision.flatMap { $0 < Int.max ? $0 + 1 : nil } : 1)
                guard let target = result.createdItemID ?? p.targetItemID,
                      let current = item(target), current.trashedAt == nil, current.revision == expected else {
                    throw StorageError("revision_conflict", "This item changed after you accepted the suggestion. Open it to review your edits before making further changes.")
                }
                if let created = result.createdItemID { try changeItems([created], action: .trash) }
                if let board = p.targetItemID, !(result.createdNodeIDs.isEmpty && result.createdEdgeIDs.isEmpty) {
                    try writeBoardChange(BoardChange(deleteNodeIDs: result.createdNodeIDs, deleteEdgeIDs: result.createdEdgeIDs), boardID: board)
                    try touch(board)
                    try markBoardForIndexing(board)
                }
                if let revision = result.preEditRevisionID { try restoreRevision(revision) }
                try finish(id, status: .undone)
                notify([.proposals, .items, .content], items: [result.createdItemID ?? p.targetItemID].compactMap { $0 }, source: "proposal")
            }
        }
    }

    /// Moves proposed cards as a group so they do not land on top of existing ones.
    static func placeClear(_ nodes: inout [BoardNode], of existing: [BoardNode], anchor: UUID?) {
        guard !nodes.isEmpty, let incoming = BoardLayout.bounds(of: nodes), let taken = BoardLayout.bounds(of: existing) else { return }
        var dx = 0.0, dy = 0.0
        if let anchor, let a = existing.first(where: { $0.id == anchor }) {
            dx = a.x + a.width + 120 - incoming.minX
            dy = a.centerY - incoming.midY
        }
        func overlaps(_ dx: Double, _ dy: Double) -> Bool {
            nodes.contains { n in
                existing.contains { e in
                    e.kind != .frame && n.x + dx < e.x + e.width + 16 && n.x + dx + n.width + 16 > e.x && n.y + dy < e.y + e.height + 16 && n.y + dy + n.height + 16 > e.y
                }
            }
        }
        if overlaps(dx, dy) { dx = taken.maxX + 100 - incoming.minX; dy = taken.minY - incoming.minY }
        let limit = Limits.boardCoordinateLimit - 100
        guard dx != 0 || dy != 0 else { return }
        for i in nodes.indices {
            nodes[i].x = min(max(nodes[i].x + dx, -limit), limit)
            nodes[i].y = min(max(nodes[i].y + dy, -limit), limit)
        }
    }
}
