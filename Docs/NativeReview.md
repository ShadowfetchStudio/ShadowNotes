# ShadowNotes recovery snapshot

This is a source checkpoint for restoring the program. Release approval is pending. See [manual checks](ManualChecks.md) for remaining qualification procedures.

Clone this branch and follow [Build and run](../README.md#build-and-run). The generated Xcode project, local caches, signing credentials and personal notebooks are intentionally excluded. An ordinary local build needs no distribution credentials. The studio-only certification script uses a separate export utility.

For the notarized build 5 fallback archive, repository maintainers can open the draft named ShadowNotes 1.2.0 (5) in GitHub Releases. Download the ZIP and SHA256.txt into the same folder, run `shasum -a 256 -c SHA256.txt` there, then expand the ZIP and copy ShadowNotes.app to Applications. Keep the original notebook folder backed up separately. Never replace newer customer data with an older workspace.
