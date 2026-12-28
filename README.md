# ShadowNotes

A native, offline notebook for Apple silicon and Intel Macs targeting macOS 14 or later. This branch is under [local review](Docs/ManualChecks.md). Distribution is blocked. Build 2 is withdrawn due to nested notebook permissions.

## Recover the program

ShadowNotes 1.2.0 (build 6) is a review candidate. To restore from source, clone this branch and follow Build and run below. The generated Xcode project is recreated by XcodeGen. A local build does not require the studio’s signing account. For a signed recovery archive, download the ZIP and SHA256.txt from the corresponding GitHub draft with a maintainer account. In the download folder, run `shasum -a 256 -c SHA256.txt`. After a match, expand the ZIP and copy ShadowNotes.app to Applications. Preserve any previous application and back up your entire notebook folder before upgrading.

GitHub stores the program. Your notes, linked originals and credentials need separate backups.

## First five minutes

1. Open ShadowNotes and type in the first note. Use ⌘N for another note, ⇧⌘N for a notebook, ⌃⌘N for quick capture, or ⌃⌘E to expand the active note to fill the window.
2. Drag graphics, Camera RAW photos, or 4K MP4/MOV video onto the editor (or press ⇧⌘K). Hover to resize (S · M · L · Full) or preview. Use View → Attachments and ⌥⌘↓ or ⌥⌘↑ to navigate by keyboard. Choose Copy to keep it in backups; Link depends on the original remaining available.
3. Customize your pixel-art desktop companion in Settings → Desktop Pet — it walks along the bottom of your screen and opens ShadowNotes with a click.
4. Use ⌥⌘F to search across notes. Scanned images use on-device Vision when enabled in Settings → General. Turning recognition off removes recognized image text from this library. Existing backups and original files stay unchanged. Check recognition against the original.
5. Press ⌥⌘N to start a board. Choose a template, move the cards and connect related ideas. Use Undo to reverse edits.
6. Use File → Back Up Everything before moving computers. Recover deleted notes from Trash first.

Start typing without naming a note. Its first line identifies it until you give it a title. Use ⌘F inside a note, ⇧⌘F for replacement and ⌥⌘F across the library. Use ⌃⌘L to focus the item list. Use ⌃⌘T for Trash, then ⇧⌘R to restore a selected item.

Agents are optional. Read [setup and revocation](Docs/AGENTS.md) before sharing a notebook. See the [protocol](Docs/CONNECTOR_SPEC.md) and [security notes](SECURITY.md).

## Build and run

Tested with Xcode 27.1, Swift 6.4 and XcodeGen. Select Xcode as the active developer directory. Run from this checkout.

```sh
xcodegen generate
bash Scripts/test.sh
xcodebuild -scheme ShadowNotes -derivedDataPath build/DD -configuration Release build
open build/DD/Build/Products/Release/ShadowNotes.app
```

The UI suite takes control of keyboard focus. Use only a dedicated unlocked test desktop with no other UI driver. Follow the [acceptance guide](Docs/ManualChecks.md) for isolated builds, single-window captures and review records. For a standalone test run, use a unique QA bundle identifier and output directory.

```sh
run_id="$(uuidgen)"
xcodebuild -scheme ShadowNotes -derivedDataPath "build/UI-$run_id" \
  -destination "platform=macOS,arch=$(uname -m)" -parallel-testing-enabled NO \
  -resultBundlePath "build/UI-$run_id.xcresult" "SHADOWNOTES_QA_SUFFIX=.QA$run_id" test
```

## Recover missing search results

In Settings → Storage & Backups → Maintenance, choose **Check Database**. It checks SQLite structure and whether search entries match live item IDs and counts. It cannot confirm every indexed word. If entries are missing or results are stale, choose **Rebuild Search Index**, wait for completion, then check again. Cancellation rolls back the current batch. Retry to finish. If the database check itself fails, stop editing, preserve your last good backup and follow Storage & Recovery.

## Storage and recovery

SwiftUI hosts the AppKit editor and board. The storage module serializes SQLite writes. The default root is `~/Library/Application Support/ShadowNotes`. Keep the entire directory together, including Objects and SQLite sidecar files. Caches can be regenerated. Never sync a live database by file copying.

Backups include copied media and checksums. Keep a separate copy of linked originals. Credentials and grants stay out of backups. In Settings → Storage & Backups, Restore from Backup skips matching items by default. Keep Both imports a separate copy. Replace saves a note revision and places changed boards in Recovered Drafts. A recovery copy of a trashed board stays in Trash. Inspect the [archive format and limits](Docs/ARCHIVE_FORMAT.md).

### If the library won’t open

Choose **Show Original Folder**, quit ShadowNotes and copy the entire folder somewhere safe. An upgrade may have committed before a later step failed. Check available space and permissions, then retry with the current or a newer version. If the library needs a newer app, update before retrying. For rollback, use the matching older app with its own pre-upgrade workspace. Never downgrade the live database or unpack a ZIP over it.

On the failed launch screen choose **Restore into New Folder…**. Select a trusted ShadowNotes ZIP and a permanent local destination outside the original library and caches. Recovery checks the archive, imports it into a separate folder and reopens the database to check it. Choose **Show Recovered Folder** to record its location, then **Open Recovered Library**. Check notes, boards and media, including Trash. Relink external originals. Keep the ZIP and original folder until you have verified the result.

The recovered library stays on disk. Opening it this way applies to the current session only. To reopen it later, quit ShadowNotes, run the following in Terminal from the build checkout and substitute the exact recovered folder path. For an installed copy, substitute its app executable path as well.

```sh
(
    library="/absolute/path/to/Recovered ShadowNotes …"
    [ -f "$library/ShadowNotes.sqlite" ] || exit 1
    SHADOWNOTES_WORKSPACE="$library" build/DD/Build/Products/Release/ShadowNotes.app/Contents/MacOS/ShadowNotes -agentsEnabled NO
)
```

### Rehearse a restore

Quit ShadowNotes. From the checkout, run this in Terminal and leave it open. If temporary folder creation fails, stop and check space and permissions.

```sh
(
    umask 077
    library="$(mktemp -d)" || exit 1
    [ -n "$library" ] && [ -d "$library" ] || exit 1
    SHADOWNOTES_WORKSPACE="$library" build/DD/Build/Products/Release/ShadowNotes.app/Contents/MacOS/ShadowNotes -agentsEnabled NO
)
```

Continue only if you see just the starter note. Use Settings → Storage & Backups → Restore from Backup and compare the result with the original. This temporary library is for testing only. Preferences are still shared with the app.

[MIT license](LICENSE) · [System frameworks and tools](THIRD_PARTY_NOTICES.md) · [Contributing](CONTRIBUTING.md) · [Changes](CHANGELOG.md)
