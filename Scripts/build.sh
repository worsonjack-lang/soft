#!/bin/bash
# Reproducible local release build. No network, package manager or external source is used.
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

DEFAULT_BUILD_OUTPUT="$PROJECT_ROOT/Build/Products/Codex Link.app"
PACKAGE_BUILD_OUTPUT="$PROJECT_ROOT/Build/PackageStage/Codex Link.app"
if [[ -n "${CODEXLINK_BUILD_OUTPUT:-}" ]]; then
    case "$CODEXLINK_BUILD_OUTPUT" in
        "$DEFAULT_BUILD_OUTPUT"|"$PACKAGE_BUILD_OUTPUT")
            OUTPUT_APP="$CODEXLINK_BUILD_OUTPUT" ;;
        *)
            echo "Refusing CODEXLINK_BUILD_OUTPUT outside the two exact project build paths." >&2
            exit 2 ;;
    esac
else
    OUTPUT_APP="$DEFAULT_BUILD_OUTPUT"
fi
mkdir -p "$PROJECT_ROOT/Build" "$(dirname "$OUTPUT_APP")" "$PROJECT_ROOT/TestRecords"
LOG="$PROJECT_ROOT/TestRecords/build.log"
: > "$LOG"
exec > >(tee -a "$LOG") 2>&1

echo "project=$PROJECT_ROOT"
echo "target=arm64-apple-macosx13.0 version=$VERSION build=$BUILD"

rm -rf "$OUTPUT_APP"
mkdir -p "$OUTPUT_APP/Contents/MacOS" "$OUTPUT_APP/Contents/Resources"
cp "$PROJECT_ROOT/Resources/Info.plist" "$OUTPUT_APP/Contents/Info.plist"
cp "$PROJECT_ROOT/Resources/AppIcon.icns" "$OUTPUT_APP/Contents/Resources/AppIcon.icns"
cp "$PROJECT_ROOT/Resources/AppIcon.png" "$OUTPUT_APP/Contents/Resources/AppIcon.png"
plutil -lint "$OUTPUT_APP/Contents/Info.plist"

swiftc -parse-as-library -O -whole-module-optimization \
    -target arm64-apple-macosx13.0 \
    -framework AppKit -framework SwiftUI -framework SystemConfiguration \
    "$PROJECT_ROOT"/Sources/*.swift \
    -o "$OUTPUT_APP/Contents/MacOS/$EXECUTABLE_NAME"

# Local ad hoc signature only; no Developer ID, network timestamp, notarization or keychain change.
codesign --force --deep --sign - --timestamp=none "$OUTPUT_APP"
validate_app "$OUTPUT_APP" "$VERSION" "$BUILD"

echo "BUILD OK: $OUTPUT_APP"
echo "binary_sha256=$(shasum -a 256 "$OUTPUT_APP/Contents/MacOS/$EXECUTABLE_NAME" | awk '{print $1}')"
codesign -dv --verbose=2 "$OUTPUT_APP" 2>&1 | grep -E '^(Identifier|Format|CodeDirectory|Signature|TeamIdentifier|Executable)=' || true
vtool -show-build "$OUTPUT_APP/Contents/MacOS/$EXECUTABLE_NAME" | grep -E 'platform|minos|sdk' || true
