#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dest="$(mktemp -d "$(cd ../../scratch && pwd -P)/notes-check.XXXXXXXX")"
echo "$dest"
swiftc Scripts/RecoveryProbe.swift -I .build/debug .build/debug/ShadowNotesCore.o .build/debug/ShadowNotesStorage.o -lsqlite3 -o "$dest/probe"
ret=0
"$dest/probe" checkpoint "$dest/first" || ret=$?
test "$ret" = 137
"$dest/probe" recover "$dest/first"
hdiutil create -quiet -size 96m -fs HFS+ -volname NotesTest "$dest/limited.dmg"
mkdir "$dest/mount"
diskutil image attach --mountOptions nobrowse --mountPoint "$dest/mount" "$dest/limited.dmg"
trap 'hdiutil detach "$dest/mount"' EXIT
mkfile -n 128m "$dest/input.bin"
"$dest/probe" small "$dest/mount/test" "$dest/input.bin"
hdiutil detach "$dest/mount"
trap - EXIT
/usr/bin/time -l "$dest/probe" repeat "$dest/endurance" "${1:-5000}"
