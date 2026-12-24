# Portable backup v1

The ZIP root contains manifest.json with format shadownotes-archive, version 1, schema version, creation date, counts, external file names and relative paths with byte counts and SHA-256 digests. Checksums detect damage. They do not authenticate the sender. Restore only trusted archives.

The records folder holds notebooks.json, items.json, smart_collections.json and attachments.json. The notes and boards subfolders use one UUID-named JSON document per item. Copied objects are in media. The readable folder is for inspection. Use the structured records to restore relationships and formatting. Linked originals must be preserved separately.

See the [recovery guide](../README.md#storage-and-recovery). Keep the original ZIP until the recovered notebook and attachments have been checked.
