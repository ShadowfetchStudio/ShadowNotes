# 1.2.0 (Build 7) · Crucible candidate

- Database and search membership checks read committed data through the existing read-only connection, leaving note lookup and saving available during maintenance. Checks can still queue behind searches.
- Added regression coverage for concurrent maintenance, committed snapshots and checks after a library closes.

# 1.2.0 (Build 6) · review candidate

- Sidebar counts use stronger ink and heavier digits for readability in inactive windows.
- Check Database now distinguishes missing or mismatched search entries from database damage. Maintenance includes recovery instructions and accessibility hints.
- Cancelling a rebuild rolls back the current batch or full realignment. Completion is reported once after cleanup.
- Regression coverage includes current-format index damage, interrupted repair, retry and reopening.

# Unreleased · Native notebook review

- Open straight into writing, return to the last item and capture from another app. Added keyboard routes to the item list, Trash, media and board editing.
- Keep rich text, nested lists, marked input, attachment order and undo history associated with the active note. Preserve original files when a copy, import or export fails.
- Preserve drafts and changed boards on conflicts or replacement. Protect against mixed backups, stale approvals and interrupted storage jobs.
- Keep search results tied to the current query and scope. Remove image recognition text on opt-out. Require explicit sharing of child notebooks.
- Added isolated migration, media, accessibility, connector, recovery, packaging and review checks. See [acceptance status](Docs/NativeReview.md). No public release.

# v1.1.0 (Build 4)

### Broad Picture Format Support & Customizable Desktop Sprite Pet
- **29+ Picture Formats:** Expanded `ContentSniffer`, `MediaInspector`, `ThumbnailService`, and external-open allowlists to support Camera RAW (`DNG`, `CR2`, `CR3`, `NEF`, `ARW`, `ORF`, `RW2`, `RAF`, `PEF`, `SRW`), pro/HDR/legacy formats (`JP2`/`J2K`, `EXR`, `HDR`, `TGA`, `ICNS`, `PPM`/`PGM`/`PBM`/`PNM`, `EPS`, `PSD`, `SVG`, `JXL`, `AVIF`, `HEIC`/`HEIF`, `WebP`, `ICO`), and standard formats (`PNG`, `JPEG`, `GIF`, `TIFF`, `BMP`), while preserving Mach-O/executable spoofing rejection.
- **Customizable Desktop Sprite Pet:** Added a native floating pixel-art companion (`DesktopPetController` + `PetSpriteRenderer`) that walks along the bottom of the screen above the Dock and opens ShadowNotes when clicked. Includes 5 species (*Shadow Cat, Ember Fox, Night Owl, Pocket Dragon, Bit Bot*), 6 color palettes, 3 sizes, 3 walk speeds, custom pet naming, horizontal drag repositioning, right-click quick actions, Reduce Motion accessibility support, and a live-preview **Settings → Desktop Pet** tab.
- **Stress Testing:** Expanded automated suite to 223 tests (all passing, 0 Swift warnings), including 120 concurrent multi-format & malformed image imports/renders, 960 sprite frames, 2,100 movement/multi-monitor bounds ticks, 100 rapid click-to-open bursts, and 5,000-note crash-recovery/disk-full stress testing.

### Graphics, 4K Video, Note Expansion & Native Apple Polish
- **4K Video & Pro Graphics Right in Notes:** Fixed HEVC `.mp4`/`.mov` sniffing so 4K H.265/HEVC videos classify as `.video` (never `.heic`), added `.svg`, `.psd`, `.jxl`, and `.ico` graphic sniffing, added out-of-process `QuickLookThumbnailing` rendering fallback for vector/pro graphics (SVG/PSD/RAW), improved 4K video poster frame extraction (`1920px` HiDPI + `.zero` fallback), and added `MediaInspector.resolutionBadge` (`8K`/`4K`/`1440p`/`1080p`) and format labels.
- **Rich Inline Media Experience:** Upgraded inline images (`2400px` HiDPI, 12pt continuous corners, subtle frame/shadow) and 4K video cards (frosted-glass play button, `4K · MP4` and duration pills, hardware-accelerated `AVPlayerView` inline playback) with an Apple-style `.ultraThinMaterial` hover toolbar (**S · M · L · Full** width presets + full-bleed Preview/Theater), plus a dedicated **Insert Graphics or 4K Video** picker in the editor bar.
- **Expand Each Note & Effortless Naming:** Added one-click **Expand / Collapse Note** (`⌃⌘E` + toolbar button) to fill the entire window, **Expand Page Width** toggle (`760pt` ↔ `1260pt` wide canvas for 4K video & graphics), inline **Rename** directly in the note list & grid (`ItemMenu → Rename`), prominent `"Untitled Note"` title header focused first on `⌘N`, and live active note title + scope subtitle in the window bar.
- **Native Apple macOS Look:** Enabled native translucent macOS sidebar vibrancy, richer `52×52` list and `112pt` gallery/grid thumbnails with `4K`/video play badges, and full WCAG 2.1 AA contrast compliance.

# v1.0.0 (Build 3) — Project Crucible Cycle 3

### Distribution & Certification
- Universal `x86_64` + `arm64` macOS bundle (`ShadowNotes.app` + `Contents/Helpers/shadownotes-agent`) signed with Developer ID (`MJ53Q33F9P`), hardened runtime, secure timestamp, Apple notarized (`5187d5a8-7e0e-42bc-a3a7-ea108f2c4f65`), stapled, and Gatekeeper-verified (`ShadowNotes-1.0.0-macOS.zip`, SHA-256 `cb8ed99f30a5a55074c529a880f02d8fbd5bf032035c9fd30f44a26800238674`).

### Security & Data Integrity
- Fixed Build 2 nested notebook permission inheritance (`Store+Agents.swift`): each notebook grant is independent and verified by `query_verified` (schema v3).
- Replaced `zipinfo`/`ditto` backup extraction with a pure-Swift streaming ZIP32/ZIP64 reader/verifier (`Compression` + CRC32 + Central/Local header validation + `O_NOFOLLOW` `0600` writes) and enforced `0600` permissions on exported backup archives.
- Fixed `importArchive` multi-block ID collisions, attachment UUID content-mismatch remapping, and `.replace` item-kind mismatch validation.
- Redacted private `.noteRef` titles (`"Private note"`) in `shadownotes_get_board` and excluded internal `shadownotes://` URLs and `.noteRef` titles from FTS5 search bodies.
- Hardened `AgentBridge` and `SocketClient`: removed process-wide `umask`, added deterministic self-pipe shutdown, strict `readLine` `maxBytes` and slowloris deadlines, strict HTTP request parsing (rejecting smuggling headers and returning `413` on oversized requests), and bounded concurrent HTTP workers.
- Hardened `AgentService`: atomic idempotency-before-quota checks, `.conflict` on `.attachment` proposals targeting trashed notes, throttled audit-log failure writes, monotonic rate limiting, and cumulative `proposeEdit` limits.
- Hardened `shadownotes-agent` (`O_NOFOLLOW` + `fstat` `--token-file`, `EPIPE`-safe I/O, bounded stdin, async MCP `announce`, Keychain token caching) and `AgentSetup` (writable-binary check, non-deadlocking version probe, in-place Keychain updates).
- Eliminated Markdown O(N²) unclosed-delimiter DoS, nested-link worker-stack overflow, table-padding OOM bypass, and recursive `BoardLayout`/`BoardOutline` stack/coordinate overflows.
- Hardened draft recovery against OS PID reuse (`proc_pidinfo` start time), preserved `.conflict` proposal attachments during GC, and ensured graceful shutdown of agent bridge and SQLite store on app termination.

### Performance (Apple Silicon)
- Aligned FTS5 `search.rowid` with `items.rowid` (schema v4) and wrapped batch trash/restore in transactions: autosave **13.2× faster** (0.31 ms median), trashing 100 notes **203× faster** (1.95 ms), restoring 100 notes **8.4× faster** (50.4 ms).
- Scope-filtered `AppModel.storeChanged` and replaced global `attachmentGeneration` embed resets with targeted `attachmentRevisions`, eliminating UI reload storms and embed resets during background OCR.
- Decoupled `BoardViewportState` from `BoardModel` with cached `outlineRows`, eliminating 120 Hz outline rebuilds and SwiftUI view-update warnings.
- Switched launch integrity check to `quickIntegrityProblem()` (keeping full `integrityProblem()` in Settings).

### Usability, Visual Craftsmanship & Accessibility
- Achieved WCAG 2.1 AA contrast (≥ 4.5:1) across all Light/Dark surfaces and all 6 board card palettes, plus `Increase Contrast` support in `SettingsView.applyAppearance()`.
- Added inline editable Board Title (`⇧⌘T` and `ItemMenu → Rename`), Trash read-only banner & interaction lock on Boards, `Format → Toggle Checklist Item` (`⇧⌘↩`), keyboard-accessible Grid cards, WCAG 2.1.2 Tab focus exit and edge accessibility elements on Board Canvas, and per-window attachment previews.
- Fixed `TableEmbed` out-of-bounds row deletion, `CodeEmbed` Undo resurrection and flush on switch, mid-paragraph multi-block paste with single-step Undo, and async file/voice import persistence after switching notes.
- Expanded automated test suite to 215 tests (215/215 passing under Debug, Thread Sanitizer, and Address Sanitizer) with zero Swift compiler warnings.

## Earlier

- Local notes, rich text, media, boards, search, backup and a scoped agent bridge.
- Fast Vision recognition first, with an accurate retry on request errors. Fast mode may miss difficult text.
- Search repair retains untouched entries on cancellation. New untagged notes skip a full index scan.
- Added OCR, cancelled repair and light/dark relaunch coverage.
