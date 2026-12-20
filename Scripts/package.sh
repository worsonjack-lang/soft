#!/bin/bash
# Build, locally sign, validate, archive, then remove the uncompressed staging app.
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

STAGE_PARENT="$PROJECT_ROOT/Build/PackageStage"
STAGED_APP="$STAGE_PARENT/Codex Link.app"
DIST="$PROJECT_ROOT/Dist"
ZIP="$DIST/${ARTIFACT_BASENAME}.app.zip"
mkdir -p "$DIST" "$PROJECT_ROOT/TestRecords"
LOG="$PROJECT_ROOT/TestRecords/package.log"
: > "$LOG"
exec > >(tee -a "$LOG") 2>&1

cleanup() { rm -rf "$STAGE_PARENT"; }
trap cleanup EXIT
rm -rf "$STAGE_PARENT"
CODEXLINK_BUILD_OUTPUT="$STAGED_APP" "$PROJECT_ROOT/Scripts/build.sh"
validate_app "$STAGED_APP" "$VERSION" "$BUILD"

rm -f "$ZIP" "$DIST/SHA256SUMS"
ditto -c -k --keepParent "$STAGED_APP" "$ZIP"
unzip -tqq "$ZIP"

# Verify the archive itself, not only the build directory. Extraction is temporary and cleaned.
TMP_VERIFY="$(mktemp -d "${TMPDIR:-/tmp}/codexlink-package-verify.XXXXXX")"
trap 'rm -rf "$STAGE_PARENT" "$TMP_VERIFY"' EXIT
ditto -x -k "$ZIP" "$TMP_VERIFY"
validate_app "$TMP_VERIFY/Codex Link.app" "$VERSION" "$BUILD"
(
    cd "$DIST"
    shasum -a 256 "${ARTIFACT_BASENAME}.app.zip" > SHA256SUMS
)
echo "PACKAGE OK: $ZIP"
cat "$DIST/SHA256SUMS"
echo "archive_sha256=$(shasum -a 256 "$ZIP" | awk '{print $1}')"
