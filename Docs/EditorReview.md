# Editor review · Crucible cycle 2

The visual, accessibility and clean-user reviews share one reviewer. This review covers editor behavior under the master brief sections 4, 5, 8 and 9. The reviewer also implemented these fixes. The release engineer owns independent acceptance.

## Destruction and reconstruction

| ID | Severity | Reproduction and observed failure | Expected behavior and change |
|---|---|---|---|
| ED-01 | High | Two writers start from the same revision. A dirty editor flush after the second writer committed replaced the newer title and body. | The editor uses its loaded revision on both write paths. On conflict, it preserves the local title and blocks under “Recovered edits” with new block IDs in the original notebook and loads the current original. An Open Copy action appears. |
| ED-02 | High | Starting an autosave cleared dirty state before storage finished. An immediate flush returned with state still saving. | A flush waits for that editor’s queued write, consumes its result once and then writes any newer typing against the resulting revision. |
| ED-03 | Medium | The returning-window image showed a clipped title. An AppKit test simulating 42 points of initial scroll left the clip view at 42 after the first measured header. | Separate the height estimate from the first measured header. Restore the intended origin once, including a nonzero saved offset, and preserve later deliberate scrolling. |
| ED-04 | Medium | Static inspection found the model retained the text view, which retained the hosted header, which observed the model. | Dismantling the representable detaches the hosted header and document view. Verify with allocation instrumentation before claiming a leak-free editor. |

## Regression evidence and limits

Run `swift test --filter NoteEditorModelTests`. The pre-fix run produced five failed assertions across ED-01 through ED-03. The new tests also check typing that arrives during a conflicting write and restoration of a saved scroll position. They operate in temporary workspaces. The header test simulates the observed offset and does not establish the exact cause of the original screenshot.

## ED-05 · high · interrupted editing

Previously, continuous edits could defer the 700 ms autosave indefinitely. A newly opened editor now receives a unique checkpoint key. During typing, the model captures a draft after 220 ms and coalesces further input. Serialization and SQLite writes run on the shared serial autosave queue. A final checkpoint precedes the save transaction. Successful saves and conflict copies remove the checkpoint inside the commit transaction. The garbage collector protects draft media references.

After an interrupted session, launch recovers inactive writers’ drafts into a fresh Recovered Drafts notebook with new block IDs, before the agent bridge starts. This keeps the original note unchanged and does not extend an Inbox grant. A duplicated process ID can postpone recovery. Unreadable drafts remain in the database and a warning appears. The last changes since the latest completed checkpoint can still be lost on abrupt termination. Disk exhaustion can prevent both types of writes. Keep an editor showing a save failure open until saving succeeds.

The final targeted run used `swift test --filter 'DraftRecoveryTests|NoteEditorModelTests|AttachmentTests'`. All 22 passed, comprising 11 editor, four recovery and seven attachment tests. The continuous-typing test verified a checkpoint before autosave and no leftover draft after flush. The restart test reopened the store and simulated the previous writer having exited. It did not terminate a running GUI application. Archive replacement, startup speed, keyboard latency under sustained large-note edits, full disk failure, actual VoiceOver focus order, accessibility settings and repeated window checks need separate acceptance evidence.
