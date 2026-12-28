# ShadowNotes acceptance on a Mac

Work in a dedicated unlocked Mac session with an empty test account and only one UI driver. Keep your daily library, login credentials, sync tools and system preferences out of the run. Stop if any sheet points outside the fixture directory or another app starts receiving input. Use an already configured accessibility test account for each system preference. Never toggle a real user's settings to make a check pass.

## Local automation

On a Mac with Xcode 27.1, XcodeGen, Swift 6.4 and Python 3.9 or newer, run the following at the repository root. Use an external directory on local storage. Keep the scratch path short enough for a Unix socket. Every new build needs a fresh output path. A build runs the offscreen suites, recovery tests, release packaging and helper verification. It never installs or publishes. Recovery attaches and ejects a small, private, non-browsable test disk image.

```sh
umask 077
evidence="$(cd .. && pwd)/ShadowNotes-QA"
scratch="$(cd .. && pwd)/sn-tmp"
out="$evidence/$(uuidgen)"
mkdir -p "$scratch" "$evidence"
python3 -B Scripts/Acceptance/run.py build --out "$out" --scratch "$scratch"
```

Run the remaining phases **only on a dedicated desktop**. Measure before UI activity. Compare three matched baseline runs using the same Measure.swift and Launch.swift, Release objects and app from the baseline, with performance.py --baseline-no-caret only on the original revision. Record how long the session was idle, the OS build, CPU, RAM and background load. Cold means a fresh process, library and profile, with OS caches untouched.

```sh
for phase in smoke measure ui core core soak freeze
do
  python3 -B Scripts/Acceptance/run.py "$phase" --out "$out" --scratch "$scratch" || break
done
```

Keep every events.jsonl entry, log and result bundle private. Native failure screenshots or videos may include the desktop. Share only verified synthetic app windows. Stop on any failure. Diagnose it before a retry. Any source, test, project, script or asset change requires a new build and invalidates earlier votes. A frozen build records an input digest, two executable hashes, bundle digest and combined candidate digest. A completed automated run still needs the manual observations below.

## Entry-by-entry record

[Actions.tsv](Actions.tsv) lists implementation sites, including separate paths to one command. Regenerate with `python3 -B Scripts/Acceptance/actions.py Docs/Actions.tsv` before building. Each pair of XCTest names is related coverage, not a verdict on the rendered control. Use the real entry point in each row. Confirm its enabled state, positive result, disabled or error case and recovery. Expand menus and repeat for each dynamic value, including tags, templates, permission levels, palette choices and selected items. Account for native macOS commands, contextual controls and shortcuts. Add missed paths to the inventory.

Record one observation per outcome outside the checkout. Use source location, initiating control, candidate digest, test case, environment, exact steps, expected, actual, status (PASS, FAIL or BLOCKED), screenshot or log path and tester identity. For the five daily jobs record elapsed time, actions, switches, mistakes and recovery separately on first and returning use. Treat skipped, unobserved and interrupted actions as incomplete.

## Cases

| Case and reviewer | Successful exercise | Adverse exercise and evidence |
| --- | --- | --- |
| T01 · 1 | Start offline with fresh defaults. Type immediately, ⌘N, ⇧⌘N, move, ⌥⌘F, quit and open. Repeat by pointer. | Start with duplicate notebook names and a deleted last item. Check path, item ID, text and caret. Count hesitation and focus changes. |
| T02 · 1 | Type in a second app's synthetic document. ⌃⌘N, type and ⌘Return. Repeat with the menu bar. | Cancel with Escape, then try empty and whitespace-only input. Confirm prior app, both drafts and exact Inbox count. |
| T03 · 2 | Check File, Edit, View, Item, Format, Board and Help. Open Settings with ⌘, and resize each split. Toggle ⌃⌘E and full screen. Close and reopen via Dock. | Switch between note, board, detached window, Trash and no selection. Check disabled commands. Compare window bounds, sidebar widths, selection and keyboard target after relaunch. |
| T04 · 2 | Capture the main window, board, Settings and sheets in light and dark at 760×440, 1180×760 and full screen where applicable. Enable, customize, click, move and hide each pet. | Check long titles, clipping, invisible selected rows and overlays. On dedicated hardware remove the pet display and observe its return. Repeat with Reduce Motion already on. Record real display sizes. |
| T05 · 3 | Paste rich and plain text. Mix headings, links, nested lists, checklist, emoji and media. Undo and redo edits and formatting. Switch notes and reopen. | Try oversized input, malformed links and undo in a second window. Compare block order, attributes, selection and attachment IDs. |
| T06 · 3 | Use a configured Japanese input source with marked text across autosave. Edit RTL text. Use Find, Next, Previous, Replace, spelling and Print. Save PDF, Markdown and text. | Leave mid-composition and try repeated or overlapping matches. Check grapheme boundaries, wrapped lists, last page, loss warnings, missing media and cancelled destinations. |
| T07 · 4 | Compare independent seeded manifests for supported historical schemas. Reopen at least twice and match IDs, bytes, grants, structure, search and links. | Interrupt migration and retry. Reject a newer schema. Check integrity and absence of resets or duplicate rows. |
| T08 · 4 | Check typing, checkpoint, saved indication, quit and restart for both body and board. Time the unsaved interval. | Inject write refusal, real SQLite FULL and process termination before and after durable writes. Check retry, preserved drafts, original media and exactly one recovery. |
| T09 · 4 | Trash, restore and back up. Restore into empty and populated libraries. Exercise Skip, Keep Both and Replace. Check revisions, recovered boards, links, counts, hashes and absence of credentials. | Cancel both panels, close Settings during work, try Quit, damage a copied object and repeat. Race another save. Check original archive, private recovery, no partial replacement and successful retry. |
| T10 · 5 | Drag, paste and use ⇧⌘K for an image, DNG, 4K MOV and MP4. Repeat Copy and Link. Quit, move originals and reopen. | Verify copied hashes, missing source explanation, failed and successful relink. Change the destination mid-import. Check the original target's identity and privacy. |
| T11 · 5 | Resize at every preset and preview. Play, pause and scrub both movies. Compare frame and elapsed time before, during and after. | Cancel a large batch and restart. Try malformed media, denied recording and a disconnected device in a prepared lab session. Inspect staging, original and unfinished memo. |
| T12 · 6 | Create duplicate names at three levels. Rename, nest, move, pin, tag and filter items. Use list and grid, restore a deleted item. | Reject cycles and excess depth. Check the right item and updated scope after a denied write, failed move and deletion. |
| T13 · 6 | Search emoji, composed and decomposed accents, RTL and CJK. Rebuild the index. Recognize a printed phrase in General and navigate to the image. | Race queries, clear, search for no hits and switch scope. Disable recognition. Check image text disappears after reopen while typed text stays. Check Trash and unrelated scopes. |
| T14 · 7 | ⌥⌘N, create all five templates. Add cards, move, align, distribute, arrange, multi-select, connect and zoom. | Check invalid endpoints, empty layouts and cancelled creation. Compare saved positions, viewport, relationships and content after relaunch. |
| T15 · 7 | Resize, edit, traverse, connect, delete, undo and redo with keyboard. Export board image, PDF, JSON and outline. | Escape a drag, rename and trash referenced notes, edit a remote card and delete connected selections. Check edges, selection order, visible focus and bounds after reopen. |
| T16 · 8 | Begin with agents off. Grant a synthetic client one notebook. Compare read-only, propose and write-with-approval. Inspect setup and scope. | Check children, siblings, Inbox and raw attachment bytes before and after notebook moves and restart. Regress the withdrawn Build 2 inheritance behavior. Never connect real accounts. |
| T17 · 8 | Use the extracted helper and documented socket, CLI and MCP fixtures. Inspect pending requests, accept edits, reject and undo. | Pause or revoke during a request. Replay after denial and restart. Check no disclosure, mutation or duplicate. Inspect sanitized activity and error output. |
| T18 · 9 | Complete capture, note, attachment navigation, preview, search, board and recovery without a pointing device. | Tab and Shift-Tab at each boundary. Use Escape and switch windows. Record visible focus, return target and alternatives to drag and hover. |
| T19 · 9 | Inspect roles, names, values, non-color cues and announcements in the tree. A listener must record what VoiceOver actually says for errors, saving, deletion and confirmation. | Repeat across already configured contrast, motion and transparency states. Inspect text and icon crops separately. Record OS-reported issues, controls and actual measurements even when a control appears legible. |
| T20 · 10 | Compare three matched Release runs on 10,000 notes and a 100,000-character note. Save raw input and search samples, caret time, RSS, footprint and idle CPU. | Enforce 100 observations per workload per run and p95 below 50 and 250 ms respectively. Investigate repeatable changes above 10%. Flag interruptions. |
| T21 · 10 | Run the full 1,800-second GUI session, quit, reopen and reconcile every body, card, count, pending write and resource sample. | Separately observe real sleep and wake on dedicated hardware. Check event times, survival, retained resources and recovery. A short test or an uninterrupted awake session cannot prove wake behavior. |
| T22 · 10 | Inspect both slices, minimum OS, entitlements, signature and dependencies. Extract the ZIP into an empty folder and launch app and helper with synthetic profiles. | Verify clean launch without development dependencies. Record Intel and macOS 14 executions separately. Keep Developer ID, notarization, Gatekeeper and distribution outside the ad hoc result. |

## Independent review

Use a fresh reviewer per numbered assignment after freeze. Give each only the common instructions, assigned cases, read-only candidate, relevant evidence, and a unique private workspace and report directory. Serialize any GUI work. Require a new challenge and a report with environment, observations, evidence, findings and one verdict per reviewer. Record distinct agent identities in the coordinator's roster. Do not expose other reports until all ten arrive.

```sh
python3 -B Scripts/Acceptance/votes.py --frozen "$out/candidate.json" \
  --app "$out/package/Extracted/ShadowNotes.app" --round "$out/round-01" --evidence "$out"
```

The validator checks structure and evidence references. Read every observation and reproduce objections. Missing manual proof blocks completion even if every automated case passes.
