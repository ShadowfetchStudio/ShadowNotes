# Connected agents review · 24 December 2026

This review combines protocol, interoperability and grant checks for master brief §9. It covers the Swift service, helper, data returned to clients, connection status and audit history. The same reviewer implemented these fixes and ran their regressions. Independent release acceptance is separate.

## Findings and corrections

Three new fixture tests initially failed nine assertions with `swift test --filter GrantBoundaryTests`. The tests use synthetic notebooks and local clients.

| ID | Severity | Reproduction and cause | Expected outcome and correction |
|---|---|---|---|
| AG-01 | High | Grant a single note and board inside an unshared notebook. Inline and card links point to a private note. Item serialization exposed container IDs, full blocks and raw link URLs. | Return only authorized references. Filter container IDs, scope links before exporting Markdown or JSON, suppress internal URL snippets and recheck visibility on loaded documents. A shared target remains linked. |
| AG-02 | Medium | Send an authenticated status request with a list in place of an object. The service recorded a handshake before validating arguments. | Only a successful dispatch records a handshake. A subsequent valid request still connects. |
| AG-03 | High | An unrecognized tool name containing a synthetic credential persisted in the activity record. | The activity field uses contract identifiers or unknown. Suppress self-reported client details containing connection tokens or paths. Verify valid client version reporting separately. |
| AG-04 | High | Original attachment tests allowed Propose alone to read copied bytes. A live linked original could change after sharing. | Require a separately enabled file grant and at least Propose. Open regular copied files with a matching size under the managed object path. Reject linked raw reads. Linked text comes only from indexed content. Verify permission removal on the next request. |
| AG-05 | Medium | Code inspection found that stopping HTTP cancelled the listener while previously accepted connections could remain pending. | Track and cancel accepted connections on shutdown, limit concurrent clients and require a matching local host. Keep the socket transport independent. |

## Evidence and limits

`swift test --filter AgentTests` passed 31 checks after AG-01 through AG-03, then 32 with binary access controls. The final rerun passed all 33 in 3.237 seconds, including closure of a pending local client during HTTP shutdown. This covers the helper process, MCP negotiation, restarts, optimistic conflicts, scope, pause, revocation, malformed inputs, the local socket and optional loopback service. The tests are run against synthetic data. They do not exercise third-party accounts or remote sessions.

A granted note can itself contain private information written as ordinary text. The service cannot infer which user-written words should be hidden. Internal structured link targets and permission checks do not make arbitrary note contents safe to share. An agent client can retain data already read. Revoke access before removing client configuration. Earlier activity history is preserved. Rotate credentials if any have previously been exposed.

No new Muse, Hermes or Grok Bot desktop handshake is claimed. See [connection guidance](AGENTS.md) for recorded Grok CLI evidence and fallback methods. Real-world setup, remote transport and GUI consent behavior need separate acceptance.
