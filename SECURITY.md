# Security

Treat the workspace and backup ZIP as private files. Protection depends on macOS account permissions and disk security. This direct build runs outside App Sandbox. Use only trusted local clients. Review notebook scope before granting access. Start read-only. Treat copied setup credentials like passwords. Revoke compromised clients in Settings → Connected Agents and remove their saved setup. Revocation cannot recall copies already read.

Report suspected issues privately to the maintainer using synthetic examples, version, steps and expected behavior. Never attach real notebooks, tokens or unsanitized logs to public issues.

## Local review builds

Agents start off. Each checked notebook is an independent grant. Sharing a parent does not share its children. Moving a notebook does not expand a grant. Moving an item into a shared notebook can expose it to that notebook’s clients. Check individual item grants separately. Copied file downloads need an explicit switch and sufficient permission. Revocation blocks new use and pending requests must recheck scope before returning data or writing a suggestion. Earlier suggestions remain available for human review.

Keep QA result bundles and logs private. Failure recordings can include the desktop, file paths and application metadata. Use only synthetic data. The local ad hoc ZIP has no Developer ID or notarization assurance. Archive checksums detect accidental damage and do not authenticate a source.
