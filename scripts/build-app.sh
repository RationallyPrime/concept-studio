#!/bin/bash
set -euo pipefail
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
configuration="${1:-debug}"
case "$configuration" in debug|release) ;; *) echo "Use debug or release." >&2; exit 2 ;; esac
signing_identity="${CONCEPTSTUDIO_SIGNING_IDENTITY:-}"
notary_profile="${CONCEPTSTUDIO_NOTARY_PROFILE:-}"
if [ "$configuration" = debug ] && [ -z "$signing_identity" ]; then
    # A stable certificate keeps the code identity the same across rebuilds, so Keychain items and
    # folder bookmarks survive them, and it is what makes the sandbox entitlement apply at all.
    signing_identity="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: .*\)"/\1/p' | head -1)"
    if [ -z "$signing_identity" ]; then
        echo "warning: no Apple Development identity in this Mac's Keychain; the debug build is unsigned and NOT sandboxed." >&2
    fi
fi
if [ "$configuration" = release ]; then
    case "$signing_identity" in
        "Developer ID Application: "*) ;;
        *) echo 'Release builds require CONCEPTSTUDIO_SIGNING_IDENTITY="Developer ID Application: Name (TEAMID)".' >&2; exit 2 ;;
    esac
    if ! security find-identity -v -p codesigning | grep -Fq "\"$signing_identity\""; then
        echo "The selected Developer ID Application identity is not available in this Mac's Keychain." >&2
        exit 2
    fi
fi
cd "$repo_dir/app"
swift build -c "$configuration" --product ConceptStudio
bin_dir="$(swift build -c "$configuration" --show-bin-path)"
bundle="$repo_dir/app/dist/ConceptStudio.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$bin_dir/ConceptStudio" "$bundle/Contents/MacOS/ConceptStudio"
if [ "$configuration" = release ]; then
    # SwiftPM emits the matching dSYM at link time. Archive this sibling with the app.
    ditto "$bin_dir/ConceptStudio.dSYM" "$bundle.dSYM"
fi
for resource in "$bin_dir"/*.bundle; do
    [ -d "$resource" ] || continue
    ditto "$resource" "$bundle/Contents/Resources/${resource##*/}"
done
# The icon is an Icon Composer file (artwork from scripts/make-app-icon.py). actool compiles it into
# Assets.car, which current macOS shows full size; an old-style .icns alone is shrunk onto a grey
# plate there. The committed ConceptStudio.icns is actool's fallback for older systems.
icon_build="$(mktemp -d)"
xcrun actool "$repo_dir/app/Packaging/ConceptStudio.icon" --compile "$icon_build" --platform macosx \
    --minimum-deployment-target 15.0 --app-icon ConceptStudio \
    --output-partial-info-plist "$icon_build/icon.plist" --output-format human-readable-text > /dev/null
cp "$icon_build/Assets.car" "$bundle/Contents/Resources/Assets.car"
rm -rf "$icon_build"
cp "$repo_dir/app/Packaging/ConceptStudio.icns" "$bundle/Contents/Resources/ConceptStudio.icns"
app_version="$(cat Sources/ConceptStudio/Resources/Version.txt)"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>is.conceptstudio.app</string>
<key>CFBundleName</key><string>ConceptStudio</string>
<key>CFBundleDisplayName</key><string>ConceptStudio</string>
<key>CFBundleExecutable</key><string>ConceptStudio</string>
<key>CFBundleIconFile</key><string>ConceptStudio</string>
<key>CFBundleIconName</key><string>ConceptStudio</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleDocumentTypes</key>
<array><dict>
<key>CFBundleTypeName</key><string>ConceptStudio project folder</string>
<key>CFBundleTypeRole</key><string>Editor</string>
<key>LSItemContentTypes</key><array><string>public.folder</string></array>
<key>LSHandlerRank</key><string>Alternate</string>
</dict></array>
<key>CFBundleShortVersionString</key><string>$app_version</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
<key>NSHighResolutionCapable</key><true/>
<key>NSPhotoLibraryUsageDescription</key><string>Browse your Photos library, match faces on this Mac, and import the photos and clips you select.</string>
</dict></plist>
PLIST
# Read the optional pair from the environment inside the plist writer. The write
# token never becomes a command argument, shell trace, or unescaped XML fragment.
python3 - "$bundle/Contents/Info.plist" <<'PY'
import os
import plistlib
import sys

endpoint = os.environ.get("CONCEPTSTUDIO_TELEMETRY_ENDPOINT")
token = os.environ.get("CONCEPTSTUDIO_TELEMETRY_TOKEN")
if endpoint and token:
    with open(sys.argv[1], "rb") as source:
        info = plistlib.load(source)
    info["ConceptStudioTelemetryEndpoint"] = endpoint
    info["ConceptStudioTelemetryToken"] = token
    with open(sys.argv[1], "wb") as destination:
        plistlib.dump(info, destination, sort_keys=False)
PY
if [ -n "$signing_identity" ]; then
    timestamp="--timestamp"
    [ "$configuration" = debug ] && timestamp="--timestamp=none"
    codesign --force --sign "$signing_identity" --options runtime "$timestamp" \
        --entitlements "$repo_dir/app/ConceptStudio.entitlements" "$bundle"
    codesign --verify --strict --verbose=2 "$bundle"
    if ! codesign -d --entitlements - --xml "$bundle" 2>/dev/null | grep -q "com.apple.security.app-sandbox"; then
        echo "The signed app does not carry the sandbox entitlement." >&2
        exit 1
    fi
fi
if [ "$configuration" = release ] && [ -n "$notary_profile" ]; then
    # notarytool reads the Apple ID and app-specific password stored once with
    # `xcrun notarytool store-credentials <profile>`; nothing secret passes through this script.
    archive="$repo_dir/app/dist/ConceptStudio-notarize.zip"
    ditto -c -k --keepParent "$bundle" "$archive"
    xcrun notarytool submit "$archive" --keychain-profile "$notary_profile" --wait
    rm -f "$archive"
    xcrun stapler staple "$bundle"
    spctl --assess --type execute --verbose=2 "$bundle"
elif [ "$configuration" = release ]; then
    echo "warning: CONCEPTSTUDIO_NOTARY_PROFILE is not set; the release build is signed but not notarized." >&2
fi
echo "$bundle"
