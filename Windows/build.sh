#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
source "$HERE/resolve-dotnet.sh"
export DOTNET_CLI_HOME
if [[ "${1:-}" != "--skip-tests" ]]; then bash "$HERE/test.sh"; fi
RECORDS="$ROOT/TestRecords/CodexLink-1.2.3-windows.1-build1"
mkdir -p "$RECORDS"
OUT="$HERE/Build/win-x64"
rm -rf "$OUT"
"$DOTNET" publish "$HERE/src/CodexLink.Windows/CodexLink.Windows.csproj" \
  -c Release -r win-x64 --self-contained true -o "$OUT" --nologo -v:minimal \
  -p:EnableWindowsTargeting=true -p:DebugType=None -p:DebugSymbols=false \
  > "$RECORDS/publish.log" 2>&1
test -f "$OUT/CodexLink.exe"
if find "$OUT" -type f ! -name CodexLink.exe | grep -q .; then
  echo "unexpected extra publish outputs:" >&2
  find "$OUT" -type f ! -name CodexLink.exe >&2
  exit 1
fi
shasum -a 256 "$OUT/CodexLink.exe" > "$RECORDS/windows-exe.sha256"
file "$OUT/CodexLink.exe" > "$RECORDS/windows-pe.txt"
echo "[windows/build] $OUT/CodexLink.exe"
cat "$RECORDS/windows-exe.sha256"
cat "$RECORDS/windows-pe.txt"
