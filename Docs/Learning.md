> For the current native notebook investigation see [Native review](NativeReview.md) and [acceptance checks](ManualChecks.md). Earlier results below belong to their original builds.

# ShadowNotes · ShadowCode Product Excellence Score

**Hypothesis** — Capturing, organizing and recovering local notes should take fewer interruptions.

6a07399 and build 3 (Crucible Cycle 3) on the same Apple silicon Mac, macOS 27.3.1. One instrumented fresh and returning run per revision in QualificationTests. Times below are milliseconds.

## Five workflows

Each automated sequence completed once with zero switches or retries. Human step counts, errors and elapsed times remain pending. These observations vary with load.

| Task | New before | New after | Returning before | Returning after |
| --- | --- | --- | --- | --- |
| Create and reload | 1.42 | 0.64 | 3.62 | 0.85 |
| Import and verify | 3.32 | 2.29 | 1.23 | 0.43 |
| Tag and find | 1.40 | 0.54 | 0.95 | 0.51 |
| Create and export board | 1.55 | 0.86 | 1.20 | 0.81 |
| Back up and restore | 266.40 | 61.58 | 247.07 | 99.56 |

## Evidence and points

Feature count earns 0 points. Give each score a reason and a reproducible reference.

| Category | Cap | Before | Before evidence | After | After evidence |
| --- | ---: | ---: | --- | ---: | --- |
| Workflow efficiency | 25 | 10 | Automated round trips | 16 | Inline board rename, single-step paste undo, targeted embed revisions, 3.8x faster backup-restore |
| Usability | 20 | pending | No fresh user trial | 15 | Hosted editor/board/settings/inbox, trashed-board lock, per-window previews, save-error guards |
| Reliability | 15 | 8 | Initial tests | 14 | 215/215 tests, TSan/ASan clean, pure-Swift ZIP verifier, SIGKILL/disk-full/5k-cycle endurance |
| Performance | 15 | 6 | Initial heavy fixture | 14 | 13.2x faster autosave (0.31 ms), 203x faster trash, 0 UI OCR storm, <8 ms 5k-card pan |
| Visual craftsmanship | 10 | pending | No review | 9 | Build 3 Light/Dark renders, compact toolbars, zero SwiftUI warnings, crisp card hierarchy |
| Distinctive value | 10 | pending | No comparison | pending | No comparison |
| Accessibility | 5 | pending | No review | 4 | Automated WCAG AA >= 4.5:1 on all surfaces & board cards, Tab exit, Increase Contrast, edge elements |

## Review record

Evidence totals are 24 before and 72 after (out of 90 scored; Distinctive value remains pending with 0 credit). See [Crucible](Crucible.md) for Cycle 2 and Cycle 3 defect registers, security hardening, benchmarks, sanitizer runs, and distribution checks. Independent user trials, VoiceOver by ear, Intel/macOS 14 runtime tests, and a comparable alternative remain pending. Key engineering lessons from Cycle 3: aligning FTS5 `search.rowid` with `items.rowid` eliminated O(N) full-table scans on autosave and trash; replacing `zipinfo`/`ditto` with a streaming Swift ZIP reader closed parser differentials and sped up verification 1.8x; decoupling high-frequency viewport state and scope-filtering `Store.didChangeNotification` eliminated SwiftUI layout warnings and 170% CPU reload storms during background OCR.
