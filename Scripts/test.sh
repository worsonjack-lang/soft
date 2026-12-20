#!/bin/bash
# Build and run the isolated tests. No installed app or real ChatGPT process is invoked.
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

mkdir -p "$PROJECT_ROOT/Build" "$PROJECT_ROOT/TestRecords"
TEST_BIN="$PROJECT_ROOT/Build/CodexLinkTests"
REPORT="$PROJECT_ROOT/TestRecords/test-results.json"

swiftc -parse-as-library -DCODEXLINK_TESTS -O \
    -target arm64-apple-macosx13.0 \
    -framework AppKit -framework SwiftUI -framework SystemConfiguration \
    "$PROJECT_ROOT"/Sources/*.swift "$PROJECT_ROOT/Tests/tests.swift" \
    -o "$TEST_BIN" > "$PROJECT_ROOT/TestRecords/test-compile.log" 2>&1

(
    cd "$PROJECT_ROOT"
    CODEXLINK_TEST_REPORT="$REPORT" "$TEST_BIN"
) | tee "$PROJECT_ROOT/TestRecords/test-output.log"
status=${PIPESTATUS[0]}
echo "test_exit=$status report=$REPORT"
exit "$status"
