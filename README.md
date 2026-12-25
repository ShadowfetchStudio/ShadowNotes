# ShadowNotes

A native, offline notebook for Apple silicon and Intel Macs targeting macOS 14 or later. See [candidate checks](Docs/Crucible.md) before distribution. Build 2 is withdrawn due to nested notebook permissions.

## First five minutes

1. Open ShadowNotes and type in the first note. Use ⌘N for another note, ⇧⌘N for a notebook, ⌃⌘N for quick capture, or ⌃⌘E to expand the active note to fill the window.
2. Drag graphics, Camera RAW photos, or 4K MP4/MOV video onto the editor (or press ⇧⌘K). Hover any media item to resize (S · M · L · Full) or open full-bleed Preview. Choose Copy to keep it in backups; Link depends on the original remaining available.
3. Customize your pixel-art desktop companion in Settings → Desktop Pet — it walks along the bottom of your screen and opens ShadowNotes with a click.
4. Use ⌥⌘F to search across notes. Scanned images use on-device Vision when enabled in Privacy. Check recognition against the original.
5. Press ⌥⌘N to start a board. Choose a template, move the cards and connect related ideas. Use Undo to reverse edits.
6. Use Settings → Storage & Backups → Back Up Everything before moving computers. Recover deleted notes from Trash first.

Agents are optional. Read [setup and revocation](Docs/AGENTS.md) before sharing a notebook. See the [protocol](Docs/CONNECTOR_SPEC.md) and [security notes](SECURITY.md).

## Build and run

Tested with Xcode 27.1, Swift 6.4 and XcodeGen. Select Xcode as the active developer directory. Run from this checkout.

```sh
xcodegen generate
bash Scripts/test.sh
xcodebuild -scheme ShadowNotes -derivedDataPath build/DD -configuration Release build
open build/DD/Build/Products/Release/ShadowNotes.app
```

The UI suite uses temporary notebooks and takes control of keyboard focus. Run it with an unlocked display and no other UI test running.

```sh
xcodebuild -scheme ShadowNotes -derivedDataPath build/UI -destination 'platform=macOS,arch=arm64' test
```

## Storage and recovery

SwiftUI hosts the AppKit editor and board. The storage module serializes SQLite writes. The default root is `~/Library/Application Support/ShadowNotes`. Keep the entire directory together, including Objects and SQLite sidecar files. Caches can be regenerated. Never sync a live database by file copying.

Backups include copied media and checksums. Keep a separate copy of linked originals. Credentials and grants stay out of backups. Restore from Backup adds content to the open workspace. To check a backup safely, quit the app and run the following from the checkout, keeping Terminal open.

```sh
SHADOWNOTES_WORKSPACE="$(mktemp -d)" build/DD/Build/Products/Release/ShadowNotes.app/Contents/MacOS/ShadowNotes -agentsEnabled NO
```

Restore there, compare note and board contents, open media and check links before relying on the archive. This temporary folder is for testing only. For permanent recovery use a new, empty persistent local directory instead. Keep pre-upgrade backups. Downgrading an upgraded database is unverified. Revert with the matching older app and its own pre-upgrade workspace.

[MIT license](LICENSE) · [System frameworks and tools](THIRD_PARTY_NOTICES.md) · [Contributing](CONTRIBUTING.md) · [Changes](CHANGELOG.md)
