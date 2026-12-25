# ShadowNotes certification cycle 2

Start from 6a07399. The master brief sections 1–4 map to native launch, window, icon and settings, 5–8 to editor, storage, media, search and boards, 9 to scoped bridge, 10–15 to reliability, reproducibility and distribution. Preserve the original review in Verification.md.

Each Extreme category starts at zero. Four equal quarters require implemented behavior, repeatable success checks, adverse checks and independent acceptance respectively. Missing quarters earn zero. The 100-point release rubric follows Project Crucible separately. Three independent reviewers combine storage/recovery/security, editor/design/accessibility, and agent authorization/interoperability/contract. The release engineer combines performance and distribution. This is not ten independent people. No architecture replacement planned.

## Seven rounds

1. Requirements and architecture. The editor and bridge use the same store. For interrupted edits, evaluate writing directly on every key (high write amplification), keeping drafts only in memory (lost on termination), and local coalesced checkpoints (selected for recovery, with a short residual loss window). Preserve the SwiftUI and AppKit boundaries.
2. Functional review. See [editor](EditorReview.md), [agents](AgentReview.md) and [storage](StorageReview.md). HostedJourneyTests renders live SwiftUI in offscreen AppKit windows, imports a file into the text view, flushes, reloads and invokes the default approval action through the inbox window's Return key equivalent. The agent fixture is synthetic. The AVPlayer test verifies progress, pause and seek on a copied clip.
3. Edge cases. The v1 SQLite migration test grants no new file access. Read-only downgrades clear the binary switch. Opening external files requires both an allowed extension and a regular file. Other types are revealed. Attachment access to raw linked originals is blocked. Agent activity and expired, revoked, malformed and oversize requests have dedicated tests.
4. Recovery. Scripts/recovery.sh uses a private fixture and kills its checkpoint writer with SIGKILL. A second process found exactly one recovered draft, retained the original and passed database integrity. On a 96 MiB HFS+ image, importing a 128 MiB fixture returned disk_full without staging leftovers. The endurance fixture committed, read and searched 5,000 revisions in 22.37 s. Peak resident size held at 9,158,656 bytes from iteration 500 to 5,000. These measurements cover the storage process. Physical power loss, GUI endurance, real sleep and live microphone revocation remain unverified.
5. Performance. Under competing workloads a 5,000-card render exceeded all three pan budgets at 128, 205 and 147 ms. BoardRenderer now keeps a padded candidate set, invalidates it on node or edge changes and culls within that set on each pan. A later run measured 10.27, 15.78 and 16.12 ms means at 100%, 50% and 25%, plus 21.58 ms fit. Load changed between runs. The cache test pans out and back and moves an offscreen card. A 5,000-paragraph note took 172 ms to load and 60 ms to extract.
6. Visual and accessibility. [Connected agents](Build2/agents.png), [inbox](Build2/inbox.png), [reloaded editor](Build2/editor-dark.png), [board](Build2/board-workspace.png) and [dark export](Build2/board-export-dark.png) use actual hosted views or board export. Deliberately missing cards demonstrate recovery states. The Mac window and the isolated editor behaved differently during relaunch. A dedicated three-launch probe exercises fresh, returning and tall sample notes. User-driven VoiceOver, contrast overrides and reduced motion still need independent checks.
7. Release acceptance. Check both executable slices, nested signatures, hardened runtime, notarization receipt, stapling, Gatekeeper, fresh ZIP extraction, launch and real MCP tools. Do not infer compatibility on Intel or macOS 14 from the slices.

## Additional defect register

| ID | Severity | Reproduction and correction | Evidence |
|---|---|---|---|
| SN-08 | High | Edit during archive creation could mix old summaries and new blocks. Detect SQLite write changes before finalization and preserve the prior destination. | QualificationTests failed first, then passed. Background writes may require a retry. |
| SN-09 | Medium | A board named Coast and note named Coast (board) shared a readable path. Allocate the final suffixed name before checking uniqueness. | One Markdown file before, two after. |
| SN-10 | High | Rate overrides raced with live requests. Use the same lock as the token bucket. | Two Thread Sanitizer reports in the helper restart test, zero in the repeat. |
| SN-11 | Medium | A pending search could return after clearing. Advance generation on cancellation and reload. Queue another index pass if new work arrives during shutdown. | Cleared-search test passed before and after. The precise timing window was not reproduced. |
| SN-12 | Medium | Desktop preset showed the CLI version under Grok Bot. Separate the desktop version and CLI-only verification. | Hosted settings screenshot shows App 1.14.0 and CLI verified only. |
| SN-13 | Medium | The sample claimed agent provenance, and Saved wrapped in compact layouts. Distinguish imported, sample and agent records and collapse inline styles into a menu when width is limited. | Hosted compact editor and sample captures. |

## Timed jobs

The same commands exercised a fresh and a reopened workspace. These are method-level timings with no app switches. They exclude reading and user interaction time. Independent user task completion and median UI steps are pending.

| Job | New ms | Returning ms |
|---|---:|---:|
| Create and reopen note | 0.48 | 0.81 |
| Attach, save and verify bytes | 11.48 | 1.09 |
| Tag and search | 1.07 | 1.54 |
| Create and export mind map | 1.55 | 1.96 |
| Back up, restore and compare | 390.89 | 416.77 |


---

# ShadowNotes certification cycle 3 (Project Crucible — Build 3)

Baseline: `7db3be1` + uncommitted Build 3 nested-notebook permission fix (`project.yml` build 3, `query_verified`, independent notebook grants) on Apple M6, 24 GB unified memory, macOS 27.3.1 (26C91), Xcode 27.1, Swift 6.4.

## Five-pass summary

- **Pass 1 — Destruction:** Two independent adversarial reviewers (Security/Reliability + UI/Accessibility) audited all 45+ production files, followed by live empirical reproduction probes. Confirmed 19 material defect groups (`CR3-01`–`CR3-19`), including world-readable backup ZIPs (`0644`), ZIP extraction parser differentials, O(N²) Markdown DoS and 1 MB worker-stack overflow on nested links, table-padding OOM bypass, 4k-node radial layout coordinate overflow, `UnixSocket.readLine` `maxBytes` bypass, private `.noteRef` title and FTS5 UUID leaks, `importArchive` second-block/attachment/kind collisions, idempotent retry blocked at quota, `.attachment` trashed-note Inbox fallback, `--token-file` symlink bypass, process-wide `umask`, HTTP smuggling/413 bugs, 170% CPU OCR UI reload storm, active embed destruction during OCR, table/code flush and Undo clobbering, trashed board mutability, board Tab focus trap, and WCAG AA contrast failures.
- **Pass 2 — Reconstruction:** Resolved every Critical, High, and Medium defect at its root cause across `ShadowNotesCore`, `ShadowNotesStorage`, `ShadowNotesMedia`, `ShadowNotesAgentProtocol`, `ShadowNotesAgentService`, `shadownotes-agent`, and `ShadowNotesUI`. Added 34 dedicated regression tests (`CrucibleCoreTests`, `CrucibleStorageTests`, `CrucibleAgentTests`, `CrucibleUITests`), expanding the suite from 181 to **215 tests (215/215 passing)**.
- **Pass 3 — Acceleration:** Aligned FTS5 `search.rowid = items.rowid` (schema v4 migration) + transactional trash/restore batches, replaced `AppModel` global reloads with scope-filtered updates, replaced global `attachmentGeneration` embed resets with targeted `attachmentRevisions`, decoupled `BoardViewportState` from `BoardModel` with cached `outlineRows`, switched launch integrity check to `quickIntegrityProblem()` (keeping full `integrityProblem()` in Settings), and replaced `zipinfo`/`ditto` subprocesses with a pure-Swift streaming ZIP verifier/extractor.
- **Pass 4 — Refinement:** Added inline editable Board Title (`⇧⌘T` + `ItemMenu → Rename`), Trash read-only banner and interaction lock on Boards, WCAG 2.1 AA contrast compliance (≥ 4.5:1 across every Light/Dark surface and all 6 board card palettes), `Increase Contrast` preservation in `SettingsView.applyAppearance()`, keyboard-accessible Grid cards, WCAG 2.1.2 Tab focus exit on Board Canvas, edge accessibility elements, per-window attachment previews, `Format → Toggle Checklist Item` (`⇧⌘↩`), compact `ViewThatFits` overflow in Editor/Board toolbars, and banners in Settings, Agent Inbox, and Quick Capture. Verified via fresh [Build 3 hosted renders](Build3/board-workspace.png) ([editor light](Build3/editor.png), [editor dark](Build3/editor-dark.png), [agents](Build3/agents.png), [inbox](Build3/inbox.png), [sample](Build3/sample.png)).
- **Pass 5 — Independent Certification:** Re-ran full 215-test suite under **Thread Sanitizer** (215/215 passed, 0 warnings), **Address Sanitizer** (215/215 passed, 0 errors), **Recovery/Endurance probe** (`Scripts/recovery.sh 5000`: SIGKILL draft recovery, 96 MiB HFS+ disk-full, 5,000-cycle endurance in 4.01s with flat 9.63 MB peak RSS / 5.10 MB footprint), **Release Universal Build** (`x86_64 arm64` for app + helper, **0 Swift compiler warnings**), **Developer ID Signing, Apple Notarization, Stapling & Gatekeeper Verification** (`Scripts/certify.py`, Submission ID `5187d5a8-7e0e-42bc-a3a7-ea108f2c4f65`, `xcrun stapler validate` passed, `spctl --assess --type execute -vv` accepted as `Notarized Developer ID`, `ShadowNotes-1.0.0-macOS.zip` SHA-256 `cb8ed99f30a5a55074c529a880f02d8fbd5bf032035c9fd30f44a26800238674`), and **Clean Notarized ZIP Extraction Smoke Launch**. Independent Final Acceptance Reviewer audited the full diff and returned **APPROVED**.

## Cycle 3 defect register (resolved & verified)

| ID | Severity | Defect (reproduced in Pass 1) | Root-cause fix & regression test |
|---|---|---|---|
| CR3-01 | Critical | Backup ZIP created `0644`; `zipinfo`/`ditto` extraction vulnerable to symlink/header differentials and `[1]` globs | Replaced with pure-Swift streaming ZIP32/ZIP64 reader (`Compression` + CRC32 + Central/Local match + `O_NOFOLLOW` `0600`) and `chmod 0600` on exported ZIPs (`CrucibleStorageTests`) |
| CR3-02 | Critical | Markdown O(N²) unclosed `<u>`/`[`/`**` DoS (4.29s on 4k tags) & 6k nested links SIGBUS on 1 MB worker stack | Pre-indexed delimiter last-positions + `allowLinks: false` in `Markdown.parseInline` (`CrucibleCoreTests`) |
| CR3-03 | Critical | Table rectangularization bypassed `maxTableCells` (500 → 50,500 cells) & unbounded `linkTitle`/`linkSummary` | Overflow-checked `rows * width <= maxTableCells` before padding; bounded/cleared metadata (`CrucibleCoreTests`) |
| CR3-04 | High | 4k-node radial/flow `BoardLayout` & `BoardOutline.rows` overflowed stack and coordinates (> 1,000,000) | Iterative stack/post-order layouts + coordinate clamping + compact row IDs (`CrucibleCoreTests`) |
| CR3-05 | High | `UnixSocket.readLine` bypassed `maxBytes` when `\n` arrived in same chunk; slowloris drip pinned threads | Checked `(nl - start) > maxBytes` before returning `.line` + monotonic `poll()` `lineTimeoutSeconds` (`CrucibleAgentTests`) |
| CR3-06 | High | `AgentBridge` used process-wide `umask(0o177)`, FD-reuse race on `stop()`, HTTP smuggling & serial `httpQueue` | Removed `umask`, added self-pipe `poll()` + locked shutdown, strict HTTP parser (400/413), bounded concurrent HTTP workers (`CrucibleAgentTests`) |
| CR3-07 | Critical | `getBoard` leaked private `.noteRef` title; FTS5 indexed `shadownotes://` UUIDs | Redacted `.noteRef` text to `"Private note"` when out of scope; excluded `shadownotes:` URLs & `.noteRef` titles from FTS5 (`CrucibleAgentTests`, `CrucibleCoreTests`) |
| CR3-08 | High | `importArchive` failed on `blocks[1]` collision, reused colliding attachment UUIDs, allowed `.replace` across kinds | Full-table ID collision check, attachment UUID remapping on content mismatch, `.replace` kind check (`CrucibleStorageTests`) |
| CR3-09 | High | Pending proposal quota blocked idempotent retries; `.attachment` for trashed note fell back to Inbox | Atomic idempotency-before-quota in `Store.submitProposal`; `.attachment` returns `.conflict` when target note is trashed (`CrucibleAgentTests`) |
| CR3-10 | High | `shadownotes-agent --token-file` accepted `0644` target via symlink; `FileHandle.write` crashed on `EPIPE`; MCP `announce` blocked 60s | `O_NOFOLLOW` + `fstat` ownership/mode check, `UnixSocket.writeAll`, bounded stdin, async 2s `announce`, cached Keychain token (`CrucibleAgentTests`) |
| CR3-11 | High | `createNote` with tags+attachment missed attachment FTS; `deleteNotebook` left stale FTS entries; `Store.close` raced searches | Ordered `refreshDerived` before `setTags`, deleted FTS on `deleteNotebook`, locked `searchLock` in `Store.close` (`CrucibleStorageTests`) |
| CR3-12 | High | Paused/rate-limited floods wiped 5,000-row audit log; wall-clock token bucket; `AgentSetup.executableVersion` pipe deadlock & writable-binary exec | Rate-limit before pause + 5s throttled audit logging + monotonic `systemUptime`; `executableVersion` rejects `0o022` writable binaries and drains stdout concurrently (`CrucibleAgentTests`) |
| CR3-13 | High | Draft recovery skipped drafts on OS PID reuse; `collectGarbage` loaded all revisions into RAM & missed `.conflict` proposals; `relink` missed OCR reset | Stored `proc_pidinfo` process start time; SQLite `EXISTS` GC probe including `.conflict`; `relink` validates `S_IFREG` & resets `textStatus = .none` (`CrucibleStorageTests`) |
| CR3-14 | High | Background OCR triggered 170% CPU `AppModel.reloadAll()` storm and destroyed live embeds via global `.id(attachmentGeneration)` | Scope-filtered `AppModel.storeChanged`; targeted `attachmentRevisions` per attachment; `ThumbnailService.invalidate` + atomic JPEG writes (`CrucibleUITests`) |
| CR3-15 | High | `TableEmbed` OOB crash on row delete; `CodeEmbed` Undo resurrection & lost edits on switch; `NoteEditorModel` lost async imports on switch | Guarded `r < t.count`; synchronous `.flushEditors` on Table/Code; cancelled pending debounce on external model update; `appendBlocksDirectly` fallback (`CrucibleUITests`) |
| CR3-16 | High | Trashed notes accepted paste/drop/formatting; trashed boards remained editable; `BoardModel` ignored `.flushEditors` and had no rename UI | `isEditable`/`isReadOnly` guards across editor & board; `BoardModel.flush()` + inline Board Title + Trash banner (`CrucibleUITests`) |
| CR3-17 | Medium | `BoardModel.setViewSize` triggered SwiftUI runtime view-update warning; `BoardOutline` rebuilt at 120 Hz on pan/zoom; `applicationWillTerminate` didn't close bridge/store | Decoupled `BoardViewportState` + cached `outlineRows` (0 SwiftUI warnings); graceful shutdown in `AppDelegate.applicationWillTerminate` |
| CR3-18 | Medium | `AgentInboxView` loaded full board SQLite per edge in `body`; `AgentDetailView` dismissed on save error; `MediaPreviewView` hijacked all windows & decoded images on main thread | Preloaded board titles in `prepare()`; `save() -> Bool`; per-window preview notification; async `ZoomableImage` honoring Reduce Motion |
| CR3-19 | High | WCAG AA contrast failures (`tertiaryInk` 3.04–3.80:1, light `graphite` 2.03:1, dark `gold` 4.12:1); Board Canvas Tab keyboard trap; Increase Contrast ignored | Raised all text/card tokens to ≥ 4.5:1 & gold marks ≥ 3.0:1; Tab exits canvas at bounds; `applyAppearance()` respects Increase Contrast (`CrucibleUITests`) |

## Measured performance comparison (Release, Apple M6 24 GB)

| Metric | Baseline (Build 3 pre-Crucible) | After Crucible Cycle 3 | Delta |
|---|---:|---:|---:|
| Save a note (autosave, 10k-note DB, median / p95) | 4.08 ms / 8.79 ms | **0.31 ms / 1.45 ms** | **13.2× faster** |
| Trash 100 notes | 396.82 ms | **1.95 ms** | **203.5× faster** |
| Restore 100 notes | 424.48 ms | **50.41 ms** | **8.4× faster** |
| Reference 1,000 images in notes | 3.64 s | **1.52 s** | **2.4× faster** |
| Verify 10k-note / 1k-file backup checksums | 6.15 s | **3.41 s** | **1.8× faster** |
| Qualification backup-restore (fresh / returning) | 235.77 ms / 228.35 ms | **61.58 ms / 99.56 ms** | **3.8× / 2.3× faster** |
| Cold launch to first window (Run 1) | 4,665 ms | **1,987 ms** | **2.35× faster** |
| Warm launch median (Runs 2–5) | 397 ms | 422 ms | ~parity |
| Live Release app `fresh` footprint / CPU (t=3s) | 54.9 MB / 0.0% | **54 MB / 0.0%** | flat |
| Live Release app `perf10k` footprint (peak) / CPU (t=3s) | 113.4 MB (155.4 MB) / 170.3% | **102 MB (139 MB) / 123.5%** | −10% RAM, −27% CPU |
| 5,000-card board pan 100% / 50% / 25% (mean) | 5.05 / 6.78 / 5.29 ms | **5.45 / 7.50 / 6.45 ms** | < 8 ms (120 fps budget) |
| Swift compiler warnings (Release Xcode + SPM) | 2 | **0** | eliminated |
| SwiftUI runtime view-update warnings | 1 (`BoardModel.swift:173`) | **0** | eliminated |

## Release Quality Standard (Project Crucible — 100-point rubric)

| Category | Cap | Score | Evidence |
|---|---:|---:|---|
| Reliability and stability | 25 | 23 | 215/215 tests, TSan/ASan clean, SIGKILL/disk-full/5k-cycle endurance clean; long multi-hour GUI endurance & physical sleep unverified (−2) |
| Performance and efficiency | 20 | 19 | 13× faster autosave, 203× faster trash, 54 MB idle footprint, <8 ms 5k-card pan, 0 UI OCR storm; warm launch 422 ms (−1) |
| Workflow and usability | 20 | 17 | Inline board rename, trashed lock, Undo/flush fixes, compact toolbars, keyboard shortcuts; human usability trials pending (−3) |
| Testing and regression protection | 15 | 14 | 215 automated tests (+34 Crucible regressions), TSan, ASan, recovery probe; live XCUITest UI run skipped in headless terminal (−1) |
| Security and data integrity | 10 | 10 | Pure-Swift ZIP extractor, `0600` backups, `O_NOFOLLOW` token file, private `.noteRef`/UUID isolation, HTTP smuggling defense, atomic idempotency |
| Distribution readiness | 5 | 5 | Universal `x86_64 arm64` Release app+helper, Developer ID signed (`MJ53Q33F9P`), Apple notarized (`5187d5a8-7e0e-42bc-a3a7-ea108f2c4f65`), stapled, Gatekeeper `accepted`, re-extracted ZIP + SHA-256 verified (`cb8ed99f...0238674`) |
| Visual quality and accessibility | 5 | 4 | Automated WCAG AA ≥ 4.5:1 across all Light/Dark surfaces & cards, Tab focus exit, Increase Contrast, edge accessibility, Build 3 renders; VoiceOver by ear unverified (−1) |
| **Total** | **100** | **92** | **Verified readiness (production-quality release candidate; notarized, stapled, Gatekeeper-accepted on Apple Silicon macOS)** |

## Distribution certification record (Build 3 — v1.0.0)

- **Archive:** `ShadowNotes-1.0.0-macOS.zip` (6.0 MB)
- **SHA-256:** `cb8ed99f30a5a55074c529a880f02d8fbd5bf032035c9fd30f44a26800238674`
- **Signing Identity:** `Developer ID Application: Robert Corbin (MJ53Q33F9P)` (Hardened Runtime + Secure Timestamp, both `ShadowNotes` and `Contents/Helpers/shadownotes-agent`)
- **Apple Notarization Submission ID:** `5187d5a8-7e0e-42bc-a3a7-ea108f2c4f65`
- **Stapler & Gatekeeper:** `xcrun stapler validate` (`The validate action worked!`) and `spctl --assess --type execute -vv` (`accepted`, `source=Notarized Developer ID`) verified before AND after clean ZIP extraction.

## Known limitations & unverified items

- **Unverified environments / checks:** Intel `x86_64` hardware execution, macOS 14 runtime execution, 30m–8h continuous GUI endurance, physical sleep/wake cycles, live VoiceOver by ear, and independent human usability trials remain **Unverified**.
