#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
RECORDS="$ROOT/TestRecords/CodexLink-1.2.3-windows.1-build1"
ZIP="$ROOT/Dist/CodexLink-1.2.3-windows.1-x64.zip"
if [[ -e "$ZIP" ]]; then echo "refusing to overwrite $ZIP" >&2; exit 1; fi
bash "$HERE/build.sh"
STAGE="$HERE/Build/package/CodexLink-1.2.3-windows.1-x64"
rm -rf "$HERE/Build/package"
mkdir -p "$STAGE"
cp "$HERE/Build/win-x64/CodexLink.exe" "$STAGE/CodexLink.exe"
cp "$HERE/README-WINDOWS.md" "$STAGE/README-WINDOWS.md"
cp "$HERE/THIRD-PARTY-NOTICES.txt" "$STAGE/THIRD-PARTY-NOTICES.txt"
(
  cd "$HERE/Build/package"
  /usr/bin/zip -X -9 -r "$ZIP" "CodexLink-1.2.3-windows.1-x64" > "$RECORDS/package.log"
)
(
  cd "$ROOT/Dist"
  shasum -a 256 "$(basename "$ZIP")" > SHA256SUMS.windows
)
{
  echo "artifact=$(basename "$ZIP")"
  echo "artifact_bytes=$(stat -f %z "$ZIP")"
  shasum -a 256 "$ZIP"
  /usr/bin/unzip -t "$ZIP"
  /usr/bin/unzip -l "$ZIP"
} > "$RECORDS/package-verification.log"
cat "$RECORDS/package-verification.log"
