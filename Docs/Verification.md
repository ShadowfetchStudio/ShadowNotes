> For the current native notebook investigation see [Native review](NativeReview.md) and [acceptance checks](ManualChecks.md). Earlier results below belong to their original builds.

# Local verification · 24 December 2026

Release blocked. macOS 27.3 (26C62), Apple M6, 24 GB, Xcode 27.1, Swift 6.4 compiler in Swift 5 mode, macOS 14 deployment target. Recovered commit 281ca56. Local work only. No publication or client configuration changes.

## Engineering

The original checkout passed 141 tests. After changes, bash Scripts/test.sh passed 21 core, 44 storage, 27 agent and 52 editor tests. The tests cover archive restore, media, editor operations, board undo, cross-process bridge restart, authorization, proposals and revision conflict. The release compiler reported capture warnings in Media.swift and AppModel.swift. No Swift 6 strict concurrency certification.

An extensionless synthetic image containing ShadowNotes Orchard took 78.034 seconds with accurate recognition, then 0.158 seconds in the last fast-first run. Cold model loading and concurrent system work may contribute. This checks a single printed word. The three original failing images were unavailable. Fast recognition can sacrifice accuracy. If older failed imports need retry, switch image recognition off and back on in Privacy.

The new cancellation check ensures an interrupted search repair retains searchable notes. The backup failure test verifies that an invalid source leaves an existing destination intact. The package suites ran again after the backup fix.

## Performance

Run from the repository root with fresh destinations. The JSON files under Measurements are the raw results. The second benchmark preceded the final backup replacement change.

```sh
swift build -c release --product shadownotes-fixtures
/usr/bin/time -l .build/release/shadownotes-fixtures perf "$PWD/build/load2" --json build/perf2.json
/usr/bin/time -l .build/release/shadownotes-fixtures import-large "$PWD/../../scratch/shadownotes-vision/large" "$PWD/../../scratch/shadownotes-vision/test.mov" --json build/large.json
```

| Operation | First run | Second run |
|---|---:|---:|
| Create 10,000 notes | 92.88 s | 33.39 s |
| Copy 1,000 images | 1.32 s | 1.86 s |
| Common query median | 49.98 ms | 35.92 ms |
| Load 1,000 cards and 1,499 connections median | 9.37 ms | 11.65 ms |
| Create archive | 45.13 s | 34.80 s |
| Verify checksums | 20.93 s | 14.64 s |
| Peak resident bytes, fixture process | 58,818,560 | 61,849,600 |

Concurrent work varied. These are storage timings, not frame rates. The 2,050 MiB MOV used three seconds of synthetic H.264 and a large free atom. Copy took 3.38 s, size matched and a repeat import reused its hash. This measures streaming I/O only. Long high-bitrate playback is unverified.

## Clean-user checks

XCTest with the README command and -resultBundlePath build/UI.xcresult timed out synthesizing keyboard events in two tests. Other foreground apps interrupted the third. The run was stopped. The new screenshot test did not run in that attempt. Keyboard-only navigation, full VoiceOver, drag/drop, playback controls, exports and approval through the window remain open gates. No client-specific handshake was repeated. See [agent setup](AGENTS.md) for prior Grok CLI evidence and manual alternatives.

## Design and certification

[Light](Light.png) and [dark](Dark.png) show the actual Release window with separate fresh workspaces. [Returning window](Returning.png) shows the sample title partly scrolled behind the toolbar. Launch used ApplePersistenceIgnoreState and the window was in the background, so normal selection restoration still needs a separate check. First window observations were 3.43 and 0.82 seconds on the same workspace, and 0.87 seconds from the unpacked ZIP with a fresh workspace. These include system launch and polling. The small icon artwork was inspected in the Design preview. Full Retina and contrast testing remains pending.

Xcode built the arm64 and x86_64 slices. Only arm64 ran. Follow [packaging](BUILDING.md). The app and helper passed deep strict verification before and after extraction. Runtime and ad hoc flags were present. Gatekeeper rejected the app. No Developer ID signing, notarization, Intel execution, minimum OS test, hosted CI run or clean installation was performed. The archive SHA-256 is 8167c9cc7efcbb93a77ff4cb3abcaf15b426625f462603aef13b6c18bd2165d4.

### Crucible review

Destruction covered invalid archives, revocation and conflicts. Reconstruction covered backup replacement and cancelled search repair. Acceleration measured the workloads above. Refinement checked the two appearances and icon. Certification failed Gatekeeper and the full UI gate remains open.

| Category | Points | Remaining evidence |
|---|---:|---|
| Reliability | 15/25 | Endurance, disk pressure, interruption during import |
| Performance | 12/20 | Sustained memory and frame pacing |
| Workflow | 5/20 | Complete five timed journeys for new and returning users |
| Regression protection | 10/15 | Full UI run and hosted CI |
| Security and integrity | 6/10 | Independent review and adversarial archive validation |
| Distribution | 2/5 | Trusted signing, notarization and clean install |
| Visual quality and accessibility | 2/5 | VoiceOver, compact states and title visibility |
| Total | 52/100 | Blocked |

### Product evidence

Provisional judgments only. No timed five-job comparison, independent user study or competing product comparison was available. Pending categories contribute zero.

| Category | Recovered | Current | Evidence |
|---|---:|---:|---|
| Workflow efficiency | pending | pending | Five-job study missing |
| Usability | pending | 5/20 | First launch and visible controls only |
| Reliability | 8/15 | 10/15 | Regression coverage and two recovery fixes |
| Performance | 6/15 | 8/15 | Fixture comparison above |
| Visual craftsmanship | pending | 5/10 | Both appearances, returning title issue |
| Distinctive value | pending | pending | Comparative study missing |
| Accessibility | pending | pending | Assistive technology pass missing |
| Evidence total | 14/100 | 28/100 | Evidence differs between runs |
