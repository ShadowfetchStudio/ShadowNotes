#!/bin/bash
# Builds the tests once, then runs the suites side by side and prints one summary line for each.
# Usage: Scripts/test.sh [CoreTests StorageTests AgentTests EditorTests]
# Logs: .build/test-logs/<suite>.log
set -uo pipefail
umask 077
cd "$(dirname "$0")/.." || exit 1

suites=("$@"); [ ${#suites[@]} -eq 0 ] && suites=(CoreTests StorageTests AgentTests EditorTests)
for suite in "${suites[@]}"; do
  if [[ ! "$suite" =~ ^[A-Za-z0-9_]+Tests$ ]] || [[ ! -d "Tests/$suite" ]]; then
    echo "Unknown test suite $suite" >&2
    exit 2
  fi
done
logs=.build/test-logs; mkdir -p "$logs"

unset SHADOWNOTES_TOKEN SHADOWNOTES_SOCKET
export SHADOWNOTES_DISABLE_PET=1
swift build --jobs "${SHADOWNOTES_TEST_JOBS:-3}" --build-tests > "$logs/build.log" 2>&1 || { grep -aE "error:" "$logs/build.log" | sort -u | cut -c1-300 | head -20; echo "BUILD FAILED"; exit 1; }
products="$(swift build --show-bin-path)"
profiles=$(mktemp -d "${SHADOWNOTES_TEST_TMP:-${TMPDIR:-/tmp}}/sn.XXXXXX") || exit 1
profiles=$(cd "$profiles" && pwd -P) || exit 1
printf 'Temporary profiles %s\n' "$profiles"

pids=()
for suite in "${suites[@]}"; do
  # Each suite is its own process and every test makes its own temporary workspace, so nothing is shared between them.
  bundle="$products/$suite.xctest"; filter=()
  if [ ! -e "$bundle" ]; then # older toolchains link every suite into one bundle
    bundle="$products/ShadowNotesPackageTests.xctest"
    filter=(-XCTest "$(grep -rhoE "class [A-Za-z0-9_]+ *: *[A-Za-z0-9_]*TestCase" "Tests/$suite" | sed -E "s/class ([A-Za-z0-9_]+).*/$suite.\1/" | paste -sd, -)")
  fi
  profile="$profiles/$suite"
  mkdir -p "$profile/home" "$profile/tmp" "$profile/empty" || exit 1
  HOME="$profile/home" CFFIXED_USER_HOME="$profile/home" TMPDIR="$profile/tmp/" \
    SHADOWNOTES_WORKSPACE="$profile/empty" \
    xcrun xctest ${filter[@]+"${filter[@]}"} "$bundle" > "$logs/$suite.log" 2>&1 &
  pids+=($!)
done

status=0
for i in "${!suites[@]}"; do
  suite=${suites[$i]}
  wait "${pids[$i]}"; code=$?
  total=$(grep -aE "^[[:space:]]*Executed [0-9]+ test" "$logs/$suite.log" | tail -1 | sed -E 's/^[[:space:]]*//')
  [ $code -ne 0 ] && status=1
  printf "%-13s exit %d  %s\n" "$suite" "$code" "${total:-no summary, see $logs/$suite.log}"
  grep -aE "error: -\[" "$logs/$suite.log" | sed -E 's|^.*/Tests/|Tests/|' | cut -c1-260 | head -10
done
python3 -B Scripts/Acceptance/results.py "$logs" "${suites[@]}" || status=1
exit $status
