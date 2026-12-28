# Portable backup v1

The ZIP root contains manifest.json with format shadownotes-archive, version 1, schema version, creation date, counts, external file names and relative paths with byte counts and SHA-256 digests. Checksums detect damage. They do not authenticate the sender. Restore only trusted archives.

The records folder holds notebooks.json, items.json, smart_collections.json and attachments.json. The notes and boards subfolders use one UUID-named JSON document per item. Copied objects are in media. The readable folder is for inspection. Use the structured records to restore relationships and formatting. Linked originals must be preserved separately.

Keep the ZIP private. Even when the original stays outside the ZIP, a linked file’s name and indexed text can appear in attachment records. A short document’s entire text may be searchable after restore, before you relink the original.

Unsaved Quick Capture drafts in the panel or menu bar stay out of the ZIP. To include them, cancel the backup, save each draft to Inbox and start the backup again. Check whether you share Inbox with agents before saving. Choosing **Back Up Without Drafts** leaves the drafts unsaved and available for editing.

See the [recovery guide](../README.md#storage-and-recovery). Keep the original ZIP until the recovered notebook and attachments have been checked.

## Restore decisions

An archive describes notebook content, including Trash for a full backup. It is not a clone of the live SQLite database. Do not rely on it for draft checkpoints, historical revisions, app preferences, client credentials or agent grants. Keep linked originals separately and relink them on the receiving Mac. A received archive never grants access to the sender’s local files.

Skip keeps matching items. Keep Both assigns new item identities and retargets references among imported copies. Replace saves the current note in version history and makes a separate copy of a changed board before replacing the graph. The copy keeps its media, viewport, connections and tags. Its top-level recovery notebook is chosen by internal identity and checked for grants. An existing shared notebook with the same name is not a safe destination. A failed transaction rolls back the recovery copy along with the replacement. Trashed recovery copies stay in Trash.

Choose a backup destination outside both the workspace and caches. The app verifies media and stages the archive before replacing the selected file. If another writer changes the destination during collection, choose a fresh name and try again. Check the resulting backup by restoring it into a separate empty library.

## ZIP limits and interrupted restores

Before replacement, ShadowNotes reads and decompresses the staged ZIP without writing another extracted copy. Export and restore allow at most 500,000 ZIP entries including directories and the manifest, a 256 MiB central directory and 200 GiB of expanded content including readable copies. Once expanded output exceeds 512 MiB, an integer expansion ratio above 200 is rejected for the whole ZIP or any streamed prefix. If a check fails, the existing backup stays in place. A restore also needs free space for extraction.

Restore records the identities of staged media in the workspace database before installing new objects. Committing the restore clears this record atomically. After rollback or before the next restore attempt, ShadowNotes checks for interrupted installations under the database writer lock. It reclaims only unchanged, single-link files with matching identities and checksums and no attachment record. It leaves replaced files, adopted objects and older unjournaled files alone. Keep the source ZIP until you have checked the restored library.
