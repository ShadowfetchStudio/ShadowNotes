#!/bin/bash
# Builds the tests once, then runs the suites side by side and prints one summary line for each.
# Usage: Scripts/test.sh [CoreTests StorageTests AgentTests EditorTests]
# Logs: .build/test-logs/<suite>.log
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

suites=("$@"); [ ${#suites[@]} -eq 0 ] && suites=(CoreTests StorageTests AgentTests EditorTests)
logs=.build/test-logs; mkdir -p "$logs"

swift build --build-tests > "$logs/build.log" 2>&1 || { grep -aE "error:" "$logs/build.log" | sort -u | cut -c1-300 | head -20; echo "BUILD FAILED"; exit 1; }
products="$(swift build --show-bin-path)"

pids=()
for suite in "${suites[@]}"; do
  # Each suite is its own process and every test makes its own temporary workspace, so nothing is shared between them.
  bundle="$products/$suite.xctest"; filter=()
  if [ ! -e "$bundle" ]; then # older toolchains link every suite into one bundle
    bundle="$products/ShadowNotesPackageTests.xctest"
    filter=(-XCTest "$(grep -rhoE "class [A-Za-z0-9_]+ *: *[A-Za-z0-9_]*TestCase" "Tests/$suite" | sed -E "s/class ([A-Za-z0-9_]+).*/$suite.\1/" | paste -sd, -)")
  fi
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
exit $status
