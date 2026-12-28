#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
dest="$(mktemp -d "${SHADOWNOTES_TEST_TMP:-${TMPDIR:-/tmp}}/notes-check.XXXXXXXX")"
dest="$(cd "$dest" && pwd -P)"
echo "$dest"
export SHADOWNOTES_TEST_RUN="$dest" SHADOWNOTES_DISABLE_PET=1
unset SHADOWNOTES_TOKEN SHADOWNOTES_SOCKET
swiftc Scripts/RecoveryProbe.swift -I .build/debug .build/debug/ShadowNotesCore.o .build/debug/ShadowNotesStorage.o -lsqlite3 -o "$dest/probe"
run_case() { SHADOWNOTES_WORKSPACE="$2" "$dest/probe" "$@"; }
interrupt_case() {
    local ret=0
    run_case "$1" "$2" || ret=$?
    test "$ret" = 137
}
python3 -B Scripts/Acceptance/seed.py seed "$dest/upgrade" --version 1 --index reversed
interrupt_case upgrade "$dest/upgrade/workspace"
python3 -B Scripts/Acceptance/seed.py check-original "$dest/upgrade"
for lap in 1 2 3; do
    run_case reopen "$dest/upgrade/workspace"
    python3 -B Scripts/Acceptance/seed.py check "$dest/upgrade"
done
for phase in before after board; do
    interrupt_case "$phase" "$dest/$phase"
    run_case "check-$phase" "$dest/$phase"
done
interrupt_case checkpoint "$dest/first"
run_case recover "$dest/first"
run_case short-write "$dest/short-write"
hdiutil create -quiet -size 96m -fs HFS+ -volname NotesTest "$dest/limited.dmg"
mkdir "$dest/mount"
diskutil image attach --mountOptions nobrowse --mountPoint "$dest/mount" "$dest/limited.dmg"
trap 'diskutil eject "$dest/mount"' EXIT
mkfile -n 128m "$dest/input.bin"
run_case small "$dest/mount/test" "$dest/input.bin"
diskutil eject "$dest/mount"
trap - EXIT
SHADOWNOTES_WORKSPACE="$dest/endurance" /usr/bin/time -l "$dest/probe" repeat "$dest/endurance" "${1:-5000}"
