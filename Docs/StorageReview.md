# Storage, recovery and security review · 24 December 2026

These combined review roles cover sections 5–8 and 10 of the ShadowNotes brief. The baseline is 6a07399. The working copy included concurrent editor and agent changes. All test inputs were temporary synthetic workspaces. No live notebooks were used.

## Destruction and reconstruction

| ID | Priority | Observation and cause | Required behavior and regression |
|---|---|---|---|
| SN-ST-01 | High | Removal of a copied image left a reference that the exporter skipped. The incomplete ZIP replaced the previous archive. | Refuse missing or mismatched objects before replacement. Verify previous ZIP bytes in testMissingMediaFailsBeforeReplacingBackup. |
| SN-ST-02 | High | Verification trusted the listed subset and ignored manifest byte counts. | Enumerate all regular files, compare names, sizes and SHA-256, verify media identity, then check required records. testVerifyRequiresRecordCoverageAndByteLengths covers omission and wrong length. |
| SN-ST-03 | High | Restoring a linked file could automatically open a path from the archive. | Omit original paths, discard them on legacy import, report missing links and require explicit relink. testImportedLinksRequireUserRelink checks before and after relinking. |
| SN-ST-04 | High | Exporting Markdown into an existing directory replaced a same-name file. | Choose an unused name and refuse overwriting at write time. testMarkdownDoesNotReplaceExistingNote checks the existing bytes. |
| SN-ST-05 | High | Unreadable blocks and board cards were silently dropped when loading and exporting. | Stop on decode or identity mismatch. testDamagedBlockStopsReadAndBackup and testDamagedNodeStopsReadAndBackup require both operations to fail. |
| SN-ST-06 | High | Reusing an edge UUID on another board rewrote the original connection. | Check ownership and roll back the entire change. testCrossBoardEdgeCollisionRollsBack checks both boards. Board reference deletion is also scoped to its owner item, and limits count only newly inserted nodes. |
| SN-ST-07 | High | A failed COMMIT decremented the transaction depth twice and selected an invalid rollback savepoint. | Preserve the outer transaction flag and unwind the depth once. testDeferredCommitFailureRollsBackAndAllowsNextTransaction checks zero leaked rows followed by a successful nested write. |

The first four checks failed before repair in build/backup-before.log (seven failed assertions). The next three failed in build/content-direct.log (seven failed assertions). SN-ST-07 was found by code review and tested after repair. An initial inventory implementation failed on the macOS /var alias. Resolving both sides of the relative path fixed this. The repeat of the existing and new archive suites passed 10/10 in build/backup-direct.log. ContentIntegrityTests passed 4/4 including deferred commit failure.

## Regression checks and limits

The direct command `xcrun xctest .build/debug/StorageTests.xctest` passed 52/52 in 5.605 s in build/storage-direct.log, including playback assets, OCR, search, agent persistence, undo, collision policy and round-trip tests. Direct timings describe a debug test process. The first board measurement for this run was 106 ms to create 1,000 cards and 11 ms to load.

Restoring linked files into a new workspace requires the user to select each original again. Previously issued backups can contain paths. Keep archives private. Checksums validate consistency, not provenance. Use trusted archives only. Recovery checks do not establish power-loss behavior, physical disk exhaustion, large archive fuzz coverage or an independent post-fix sign-off. Full backup uses incremental reads, so close other writers for a point-in-time recovery copy. Importing into a separate empty workspace avoids changing live boards.

The subsequent build included two more qualification tests. `swift test --filter StorageTests` passed 54/54 in 5.026 s in build/storage-final.log.
