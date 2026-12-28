#!/bin/sh
# Command-line use of the ShadowNotes helper. Keep the token in a private file, never on the command line.
# Create ~/.shadownotes-token with mode 600 and enter the token in a private editor to keep it out of shell history.
HELPER="/Applications/ShadowNotes.app/Contents/Helpers/shadownotes-agent"
TOKEN_FILE="$HOME/.shadownotes-token"

"$HELPER" --token-file "$TOKEN_FILE" doctor
"$HELPER" --token-file "$TOKEN_FILE" status
"$HELPER" --token-file "$TOKEN_FILE" list-notebooks
"$HELPER" --token-file "$TOKEN_FILE" search "tide pools" --limit 5
# "$HELPER" --token-file "$TOKEN_FILE" get-note <note-id>
# "$HELPER" --token-file "$TOKEN_FILE" call shadownotes_propose_note \
#     --args '{"title":"Summary","markdown":"## Findings\n\n- one\n- two","notebookId":"<notebook-id>"}'
