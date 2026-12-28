# ShadowNotes Connector Specification (contract v1)

This is the stable, documented way for an external agent to work with ShadowNotes. External agents never touch
the SQLite database or the object store. Everything goes through the tools below, and every call is checked
against the connection's token, permission level and shared notebooks.

Bridge version: `1.0.0` · Contract version: `1` · Source of truth: `Sources/ShadowNotesAgentProtocol/Contract.swift`

## Architecture

```
agent client ──MCP stdio / CLI──▶ shadownotes-agent ──Unix socket──▶ ShadowNotes.app (AgentBridge → AgentService → Store)
                                   (bundled helper)     agent.sock
```

- **ShadowNotes.app** owns all data and all authorization. The bridge only runs while the app runs and only after
  the user enables agent connections. Nothing listens before that.
- **`shadownotes-agent`** is a small bundled helper with no access to the database. It forwards requests over the
  socket and exposes them either as an MCP stdio server (`shadownotes-agent mcp`) or as plain CLI commands.
- **Loopback HTTP** is optional, off by default, and must be switched on by the user.

## Transport 1: Unix domain socket (default)

- Path: `<workspace>/agent.sock`, normally `~/Library/Application Support/ShadowNotes/agent.sock`.
  The helper resolves it from `SHADOWNOTES_SOCKET`, else `SHADOWNOTES_WORKSPACE/agent.sock`, else the default.
- Permissions: workspace directory `0700`, socket `0600`. The bridge also checks the peer's user ID and drops
  connections from other users.
- Framing: one JSON object per line (newline-delimited), UTF-8. One response line per request line.
  Maximum request line 40 MB; maximum 32 simultaneous connections; idle connections close after 300 s.
- macOS limits socket paths to 103 bytes. If the workspace path is too long the bridge reports an error instead
  of silently using a less private location.

Request:

```json
{"v":1,"id":"req-1","token":"sn1_…","tool":"shadownotes_search","arguments":{"query":"tide"},
 "idempotencyKey":"optional","client":{"name":"my-agent","version":"1.2","transport":"cli"}}
```

Response:

```json
{"id":"req-1","ok":true,"result":{ … }}
{"id":"req-1","ok":false,"error":{"code":"not_found","message":"No shared item with that ID."}}
```

## Transport 2: MCP over stdio

`shadownotes-agent mcp` is a Model Context Protocol server using the stdio transport (JSON-RPC 2.0, one message
per line). The token is read from `SHADOWNOTES_TOKEN`, `--token-file <path>` (file must be mode 0600) or
`--keychain <account>`. A token passed as a command-line argument is refused, because arguments are visible to
other processes.

Supported protocol revisions: `2026-07-28`, `2025-11-25`, `2025-06-18`, `2025-03-26`, `2024-11-05`.

- Legacy revisions (2025-11-25 and earlier): `initialize` → `notifications/initialized` → `tools/list`,
  `tools/call`, `ping`. An unknown requested version negotiates to `2025-11-25`.
- Revision 2026-07-28 (stateless): `server/discover`, and per-request
  `_meta["io.modelcontextprotocol/protocolVersion"]`. An unsupported version returns JSON-RPC error `-32022`
  with `data.supported` and `data.requested`. Results carry `resultType: "complete"`.
  **Honest note:** the 2026-07-28 support was implemented from the published versioning and discovery pages and
  is covered by our own tests only. No third-party client speaking 2026-07-28 was available to test against.
- Only the `tools` capability is offered. `resources/list` and `prompts/list` return empty lists.
- Tool results contain `content` (one text item holding the JSON), `structuredContent` (the same JSON as an
  object) and `isError`. A failed tool call is `isError: true` with `structuredContent.error.code` set.
- After `initialize` / `server/discover` the helper makes one real `shadownotes_status` call so that ShadowNotes
  records a genuine handshake and, when safe, the client's name and version. The helper sends the
  initialization reply first, then performs this bounded local check before reading the next message.
  Connected requires that handshake followed by a successful notebook list or search. Tool discovery
  alone leaves the connection at Setup needed.
- If ShadowNotes is not running, the MCP server still starts and answers `tools/list`; tool calls return a clear
  `unavailable` error and work again as soon as the app is back. The helper never launches the app by itself.

## Transport 3: command line

```
shadownotes-agent status | list-notebooks | search <query> [--limit n] | get-note <id>
shadownotes-agent call <tool> --args '<json object>'
shadownotes-agent tools | doctor | open | version | help
Options: --token-file <path>  --keychain <account>  --socket <path>
```

Output is JSON on stdout. Exit codes: `0` ok, `1` other error, `2` usage / invalid argument, `3` ShadowNotes not
running, `4` token rejected (missing, invalid, revoked, expired), `5` not permitted or paused, `6` not found,
`7` revision conflict. `doctor` prints a redacted diagnosis (the token is never printed).

## Transport 4: loopback HTTP (optional, off by default)

- Bound to `127.0.0.1` only; never to a LAN address. Requests with an `Origin` header, `OPTIONS` requests and
  non-local `Host` headers are refused, so a web page in a browser cannot call it.
- `GET /v1/status` and `POST /v1/tools/<tool>` with a JSON object body. `Authorization: Bearer <token>`.
- Status codes: 200, 400 invalid_argument, 401 unauthorized/revoked/expired, 403 forbidden/paused, 404 not_found,
  409 revision_conflict, 413 too_large, 429 rate_limited, 500 anything else.

## Authentication and authorization

- One token per connection, created in **Settings → Connected Agents**. Format `sn1_` + 43 URL-safe characters.
  It is shown once. ShadowNotes stores only a salted SHA-256 hash.
- Permission levels: **Read only** (default) → **Propose** → **Write with approval**. Each level includes the
  ones before it. Even the highest level only creates suggestions that the user approves.
- Scope consists of explicitly selected notebooks, individual items and optionally the Inbox. Nothing is
  shared by default. Child notebooks require their own grants. Moving a notebook under a shared parent
  does not make it accessible. A separate item grant continues to follow that item.
- IDs outside the scope answer `not_found`, exactly like IDs that do not exist. Search never returns or counts
  out-of-scope items. Items in the Trash are invisible.
- Revoke, pause, expiry and scope changes apply to the next request. The service also rechecks current
  access before disclosing results or committing proposals. Revocation cannot recall data already sent.
- No tool changes permissions, and nothing an agent reads can change them. Note and attachment text is data.
- Rate limit: 120 requests per minute per connection (token bucket). At most 50 pending suggestions per connection.
- Activity log: time, connection, tool, a generic summary, success or error code. Never queries, titles or content.

## Tools

| Tool | Needs | Purpose |
|---|---|---|
| `shadownotes_status` | Read only | Bridge version, readiness, this connection's permission and capabilities. No note data. |
| `shadownotes_list_notebooks` | Read only | Notebooks shared with this connection. |
| `shadownotes_search` | Read only | Search shared notes and boards: snippets, IDs, match metadata. `query`, `notebookId`, `kind`, `tag`, `limit` (≤50), `cursor`. |
| `shadownotes_get_note` | Read only | Blocks, Markdown rendering (≤400 KB), `revision`, attachment metadata. `id`, `blockOffset`, `blockLimit`. |
| `shadownotes_list_attachments` | Read only | Attachment metadata for a shared note or board. `itemId`. No paths. |
| `shadownotes_read_attachment` | Read only (text) / Propose plus explicit file downloads (copied bytes only) | Extracted text, paged with `offset`/`maxChars` (≤50,000). `binary: true` returns base64, ≤5 MB per call. |
| `shadownotes_list_boards` | Read only | Shared boards. `notebookId`, `limit`, `cursor`. |
| `shadownotes_get_board` | Read only | Cards and connections, paged with `nodeCursor`, `edgeCursor`, `limit` (≤500). |
| `shadownotes_propose_note` | Propose | New note suggestion: `title`, `markdown` or `blocks`, `notebookId`, `tags`, `rationale`. ≤1 MB. |
| `shadownotes_propose_board_changes` | Propose | New cards and connections: `boardId`, `nodes` (≤200, each may carry a `ref`), `edges` (≤400, `from`/`to` are node IDs or refs), `anchorNodeId`. |
| `shadownotes_propose_edit` | Write with approval | Patch for an existing note: `noteId`, `expectedRevision`, `operations` (≤200; `append`, `insert_after`, `replace`, `delete`, `set_title`). |
| `shadownotes_import_attachment` | Write with approval | A file as base64 (≤20 MB decoded): `filename`, `dataBase64`, optional `noteId`/`notebookId`, `title`. Paths and URLs are rejected. |
| `shadownotes_get_proposal_status` | Read only | Status of a suggestion this connection made: `pending`, `accepted`, `partiallyAccepted`, `rejected`, `conflict`, `undone`. |

Full JSON Schemas: run `shadownotes-agent tools`, or call MCP `tools/list`.

Write tools accept an `idempotencyKey` (≤100 characters). Repeating a call with the same key returns the original
suggestion instead of creating a second one. Removing a rejected or undone entry from history deletes
the payload. A local receipt keeps the decision, dates, identifiers, kind and a digest of the retry key so that
a retry cannot requeue the suggestion. Deleting the connection clears its receipts.

### Deliberately not offered

Delete, empty Trash, shell or command execution, reading arbitrary files, fetching URLs, exporting everything,
and changing or granting permissions. These are not hidden behind a flag; they do not exist in the bridge.

## Suggestions (proposals) and conflicts

Every write is a suggestion. The user sees the connection's name, the destination, a preview or diff, and can
edit it, accept all, accept part (for board cards), or reject. Accepted changes are one undoable transaction and
are marked with the agent's name as their source.

`shadownotes_propose_edit` must name the `revision` it read. If the note changed since:

- at submission time the call fails with `revision_conflict` — read the note again and rebase;
- if the user edits the note after the suggestion was queued, accepting it reports a conflict and the note is
  left exactly as the user wrote it. The suggestion's status becomes `conflict`.

The user's text is never overwritten automatically.

## Errors

`{"code": …, "message": …}`. Codes: `unauthorized`, `revoked`, `expired`, `forbidden`, `not_found`,
`invalid_argument`, `too_large`, `rate_limited`, `revision_conflict`, `paused`, `unavailable`, `internal`.
Messages never contain the token, filesystem paths, or content from items outside the connection's scope.

## Versioning

`v` in the request is the contract version. Unknown versions are rejected with `invalid_argument`. Additive
changes (new optional fields, new tools) keep `v: 1`; anything else gets a new version. `shadownotes_status`
reports `contractVersion`, `bridgeVersion` and the tools this connection may call.
