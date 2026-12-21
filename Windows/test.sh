#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
source "$HERE/resolve-dotnet.sh"
RECORDS="$ROOT/TestRecords/CodexLink-1.2.3-windows.1-build1"
mkdir -p "$RECORDS"
rm -f "$RECORDS/test-results.json" "$RECORDS/test-output.log"
export DOTNET_CLI_HOME
echo "[windows/test] SDK $("$DOTNET" --version)"
"$DOTNET" build "$HERE/tests/CodexLink.Tests/CodexLink.Tests.csproj" -c Release --nologo -v:minimal > "$RECORDS/test-compile.log" 2>&1
"$DOTNET" run --project "$HERE/tests/CodexLink.Tests/CodexLink.Tests.csproj" -c Release --no-build --nologo -- --json "$RECORDS/test-results.json" > "$RECORDS/test-output.log" 2>&1
tail -1 "$RECORDS/test-output.log"
echo "[windows/test] records: $RECORDS"
