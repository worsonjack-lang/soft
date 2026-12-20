#!/bin/bash
# Shared, path-independent constants and package validation. Source from other scripts.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="1.2.2"
BUILD="5"
BUNDLE_ID="com.corn.codexlink"
EXECUTABLE_NAME="CodexLink"
ARTIFACT_BASENAME="CodexLink-${VERSION}-build${BUILD}"
ORIGINAL_VERSION="1.2.1"
ORIGINAL_BUILD="4"
ORIGINAL_APP_SHA256="84400abe97412893d69c22e513c25d11bfd2df021827124b939f430ac5abacc3"
ORIGINAL_ARCHIVE="${PROJECT_ROOT}/backups/1.2.1/CodexLink-1.2.1-build4.app.zip"
PRODUCTION_INSTALL_TARGET="/Applications/Codex Link.app"
SANDBOX_INSTALL_TARGET="${PROJECT_ROOT}/Build/RollbackTest/Applications/Codex Link.app"
if [[ -n "${CODEXLINK_INSTALL_TARGET:-}" ]]; then
    case "$CODEXLINK_INSTALL_TARGET" in
        "$PRODUCTION_INSTALL_TARGET"|"$SANDBOX_INSTALL_TARGET")
            INSTALL_TARGET="$CODEXLINK_INSTALL_TARGET" ;;
        *)
            echo "Refusing CODEXLINK_INSTALL_TARGET outside the two exact audited paths." >&2
            exit 2 ;;
    esac
else
    INSTALL_TARGET="$PRODUCTION_INSTALL_TARGET"
fi

plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null
}

validate_app() {
    local app="$1" expected_version="${2:-$VERSION}" expected_build="${3:-$BUILD}"
    [[ -d "$app" && -f "$app/Contents/MacOS/$EXECUTABLE_NAME" && -f "$app/Contents/Info.plist" ]] || {
        echo "validate_app: incomplete bundle: $app" >&2; return 1;
    }
    plutil -lint "$app/Contents/Info.plist" >/dev/null
    [[ "$(plist_value "$app" CFBundleIdentifier)" == "$BUNDLE_ID" ]] || { echo "bundle id mismatch" >&2; return 1; }
    [[ "$(plist_value "$app" CFBundleExecutable)" == "$EXECUTABLE_NAME" ]] || { echo "executable key mismatch" >&2; return 1; }
    [[ "$(plist_value "$app" CFBundleShortVersionString)" == "$expected_version" ]] || { echo "short version mismatch" >&2; return 1; }
    [[ "$(plist_value "$app" CFBundleVersion)" == "$expected_build" ]] || { echo "build number mismatch" >&2; return 1; }
    [[ "$(plist_value "$app" LSMinimumSystemVersion)" == "13.0" ]] || { echo "minimum OS mismatch" >&2; return 1; }
    [[ "$(plist_value "$app" CFBundleIconFile)" == "AppIcon" ]] || { echo "icon key mismatch" >&2; return 1; }
    [[ -s "$app/Contents/Resources/AppIcon.icns" && -s "$app/Contents/Resources/AppIcon.png" ]] || { echo "icon resource missing" >&2; return 1; }
    local exe="$app/Contents/MacOS/$EXECUTABLE_NAME"
    [[ "$(lipo -archs "$exe" | tr -d ' ')" == "arm64" ]] || { echo "architecture is not arm64-only" >&2; return 1; }
    if [[ "$expected_version" == "$VERSION" ]]; then
        vtool -show-build "$exe" | grep -Eq '^[[:space:]]*minos 13\.0$' || { echo "Mach-O minos is not 13.0" >&2; return 1; }
    else
        vtool -show-build "$exe" | grep -Eq '^[[:space:]]*minos [0-9]' || { echo "original Mach-O build metadata missing" >&2; return 1; }
    fi
    codesign --verify --deep --strict --verbose=2 "$app" >/dev/null 2>&1 || { echo "codesign verification failed" >&2; return 1; }
    local details
    details="$(codesign -dv --verbose=2 "$app" 2>&1)"
    grep -qx "Identifier=$BUNDLE_ID" <<<"$details" || { echo "signature identifier mismatch" >&2; return 1; }
    grep -qx 'Signature=adhoc' <<<"$details" || { echo "signature is not local ad hoc" >&2; return 1; }
    grep -qx 'TeamIdentifier=not set' <<<"$details" || { echo "unexpected signing team" >&2; return 1; }
}
