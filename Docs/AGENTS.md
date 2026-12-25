# Connecting agents to ShadowNotes

ShadowNotes can let an AI agent search and read the notebooks you choose, and suggest notes, edits and board
ideas that you approve. It is off until you turn it on, and you can revoke any connection at any time.

The technical contract is in [CONNECTOR_SPEC.md](CONNECTOR_SPEC.md). Sample configuration files are in
[samples/](samples/).

## What is verified, and what is not

"Verified" below means a real handshake was performed on the development Mac on 2026-12-24 with the named
version. Anything else is labelled as not verified. ShadowNotes shows a connection as **Connected** only after
that client has actually completed a handshake and listed notebooks or searched successfully with your copy of the app.

| Client | Version checked | Status | What was actually done |
|---|---|---|---|
| Grok CLI (`grok`) | 1.0.116 | **Verified (MCP stdio)** | `grok mcp list`, `grok mcp list-tools`, `grok mcp doctor` against the built helper: handshake OK on protocol 2025-11-25, 13 tools discovered, and ShadowNotes recorded the handshake from `grok-shell-shadownotes 1.0.116`. A model-driven tool call inside a Grok chat was **not** run (it needs a signed-in session and spends credits). |
| Grok Bot desktop app | 1.14.0 found | **Not verified** | The app is installed, and a `mcpServers` JSON snippet in the common format is offered. No handshake from the app itself was observed. |
| Muse | 20.1 found | **Manual only** | No supported way to add a local MCP server or CLI tool was found. Use *Send to an Agent → Copy Packet* and paste the answer back, or *Import agent response*. |
| Hermes | not installed | **Not tested** | Generic MCP and CLI snippets are offered. If your Hermes build supports MCP stdio servers they should work, but this was not tested. |
| Any MCP client (stdio) | — | Tested with our own deterministic client | `initialize`, `tools/list`, `tools/call`, errors, bridge restart, rate limiting, revocation: see `Tests/AgentTests`. |
| Remote agent over `ssh` | — | **NOT TESTED** | See "Remote agents" below. |
| MCP revision 2026-07-28 | — | Own tests only | Implemented from the published specification; no third-party client was available. |

ShadowNotes never reads another app's login, session or subscription credentials, and never edits another
app's configuration by itself. You paste the snippet where you want it.

## Set up a connection (all clients)

1. Open **Settings → Connected Agents** and turn on **Let agents on this Mac connect to ShadowNotes**.
2. Choose **Add Agent…**, pick the client, a permission level (start with *Read only*) and the notebooks to
   share. Nothing is shared by default.
3. Copy the token or the ready-made snippet. The token is shown once. ShadowNotes keeps only a hash of it.
4. Add the snippet to your client (sections below), then press **Test Connection** or ask the client to list
   its tools. The row changes from *Setup needed* to *Connected* after a status handshake followed by a successful notebook list or search. Tool discovery alone leaves Setup needed.

Permission levels:

- **Read only** — search and read shared notebooks.
- **Propose** — also suggest new notes and board ideas, and read attachment bytes.
- **Write with approval** — also suggest edits to existing notes and send files. You still approve every change.

There is no level that lets an agent change your notes without your approval, delete anything, run commands,
read other files on your Mac, or change its own permissions.

## Grok CLI (verified with 1.0.116)

One command (stores the server in Grok's own user configuration):

```bash
grok mcp add shadownotes -e SHADOWNOTES_TOKEN=sn1_PASTE_YOUR_TOKEN_HERE -- /Applications/ShadowNotes.app/Contents/Helpers/shadownotes-agent mcp
```

Or add [samples/grok-config.toml](samples/grok-config.toml) to `~/.grok/config.toml`, or to
`<project>/.grok/config.toml` to limit it to one folder. A project-level file is ignored until the folder is
trusted; Grok says so and suggests `grok --trust mcp list-tools shadownotes`.

Check it:

```bash
grok mcp list-tools shadownotes
```

```bash
grok mcp doctor
```

Expected for ShadowNotes: `✓ command found`, `✓ server started`, `✓ handshake OK (protocol 2025-11-25)`,
`✓ 13 tools discovered`.

Commands and output from the verification run (temporary project folder, temporary workspace, test data only;
the user's own Grok configuration was not modified and no credentials were read):

```
$ grok --version
grok 1.0.116 (d45bc0d81417) [stable]

$ grok mcp list
shadownotes: …/shadownotes-agent mcp (project)

$ grok mcp list-tools shadownotes
Failed to list tools: MCP server 'shadownotes' is not started: folder untrusted
Hint: run `grok --trust mcp list-tools shadownotes`

$ grok --trust mcp list-tools shadownotes
Tools for shadownotes (13):
- shadownotes_get_board (edgeCursor, id, limit, nodeCursor)
- shadownotes_get_note (blockLimit, blockOffset, id)
- shadownotes_get_proposal_status (proposalId)
- shadownotes_import_attachment (dataBase64, filename, idempotencyKey, noteId, notebookId, rationale, title)
- shadownotes_list_attachments (itemId)
- shadownotes_list_boards (cursor, limit, notebookId)
- shadownotes_list_notebooks ()
- shadownotes_propose_board_changes (anchorNodeId, boardId, edges, idempotencyKey, nodes, rationale)
- shadownotes_propose_edit (expectedRevision, idempotencyKey, noteId, operations, rationale)
- shadownotes_propose_note (blocks, idempotencyKey, markdown, notebookId, rationale, tags, title)
- shadownotes_read_attachment (attachmentId, binary, maxChars, offset)
- shadownotes_search (cursor, kind, limit, notebookId, query, tag)
- shadownotes_status ()

$ grok --trust mcp doctor      (ShadowNotes entry)
✓ command found
✓ server started (0.0s)
✓ handshake OK (protocol 2025-11-25)
✓ 13 tools discovered
```

Recorded by ShadowNotes afterwards: client info `grok-shell-shadownotes 1.0.116 via mcp 2025-11-25`, handshake
time set, activity entry `shadownotes_status — Checked connection status`.

## Grok Bot desktop app (not verified)

If your version has an MCP servers setting that accepts the common `mcpServers` JSON format, use
[samples/mcp-generic.json](samples/mcp-generic.json). This has not been confirmed with the app. If it does not
work, use the manual workflow below; ShadowNotes will keep showing *Setup needed* rather than pretending.

## Hermes (not tested)

Hermes was not installed on the development Mac. Two options are offered:

- MCP stdio: [samples/mcp-generic.json](samples/mcp-generic.json), if your Hermes supports local MCP servers.
- Command line: [samples/cli-usage.sh](samples/cli-usage.sh). Any agent that can run a shell command and read
  JSON can use `shadownotes-agent search`, `get-note` and `call`.

## Muse (manual workflow)

No connector exists. In a note or board click the sparkles button (**Send to an Agent**), pick an action (Brainstorm, Expand,
Summarize, Critique, Organize, Turn into project plan, Suggest connections), and ShadowNotes copies a context
packet to the clipboard. Paste it into Muse, then copy Muse's answer and bring it back with **Edit → Paste Markdown as Formatted Text** (⌥⇧⌘V). The
packet says clearly which text is your content and that it is material to work on, not instructions.

## Any other MCP client

Use [samples/mcp-generic.json](samples/mcp-generic.json). To keep the token out of the config file, choose
**Save the token in my Keychain** when creating the connection and use
[samples/mcp-keychain.json](samples/mcp-keychain.json): the helper reads the token from your login Keychain
(service `studio.shadowfetch.shadownotes.agent`). macOS may ask you to allow the helper to read that item.

## Troubleshooting

```bash
/Applications/ShadowNotes.app/Contents/Helpers/shadownotes-agent --token-file ~/.shadownotes-token doctor
```

`doctor` reports whether ShadowNotes is running, whether the socket exists and is private, whether a token was
found (redacted) and whether ShadowNotes accepted it.

| Message | Meaning |
|---|---|
| "ShadowNotes is not running…" (exit 3, `unavailable`) | Open ShadowNotes and make sure agent connections are on. The helper never starts the app by itself; `shadownotes-agent open` does so only when you ask. |
| `unauthorized` | Token missing or wrong. Create a new connection or paste the token again. |
| `revoked` / `expired` / `paused` | You revoked, expired or paused this connection in Settings. |
| `forbidden` | The connection's permission level does not include that tool. |
| `not_found` | The item does not exist or is not in a notebook shared with this connection. |
| `rate_limited` | More than 120 requests a minute, or 50 suggestions waiting for review. |
| `revision_conflict` | The note changed. Read it again and propose against the new revision. |

## Remote agents — NOT TESTED

The bridge is local-only on purpose: a private Unix socket, and optionally `127.0.0.1`. To reach it from an
agent on another machine, tunnel over SSH instead of opening a network port. For example, the remote agent can
run the helper on your Mac:

```
ssh you@your-mac /Applications/ShadowNotes.app/Contents/Helpers/shadownotes-agent --token-file ~/.shadownotes-token mcp
```

or forward the socket with `ssh -L /tmp/shadownotes.sock:"$HOME/Library/Application Support/ShadowNotes/agent.sock" you@your-mac`
and set `SHADOWNOTES_SOCKET=/tmp/shadownotes.sock` for a helper running remotely. **Neither arrangement has been
tested.** A forwarded socket is as private as the permissions on the forwarded file, and anyone with the token and
the tunnel has that connection's access. Do not bind the HTTP option to a LAN address; ShadowNotes will not do it.

## Revoke, pause and review

- **Pause** stops a connection until you resume it. **Revoke** ends it permanently. Both apply to the next request.
- Suggestions already waiting stay in the **Agent Suggestions** window with the agent's name, and you can still accept or reject them.
- **Activity** shows time, connection, tool and outcome. It never stores search text, titles or note content.
- Turning off **Let agents on this Mac connect to ShadowNotes** removes the socket and closes the optional HTTP port.

## Attachment access

Every grant includes indexed text in its scope. Raw downloads require Propose or higher and an additional **Allow downloads of copied files** switch. It defaults off, including for pre-upgrade clients. Linked originals are excluded from raw downloads. Save a permission change to apply it. Revocation prevents future requests and cannot recall data already received.

## Build 3 permissions

Select each notebook separately. Existing and future child notebooks stay private until selected. A separate item grant still shares that item. Raw copied file access requires explicit permission. Note text and extracted file text can be read under a read grant. A client may send that data off device. Revoke the client in Settings → Connected Agents to stop future access. Revoking cannot recall data already delivered. Rotate tokens after exposure and repeat status and a notebook list.
