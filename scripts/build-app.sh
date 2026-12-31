#!/bin/bash
set -euo pipefail
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
configuration="${1:-debug}"
if [ "$#" -gt 2 ]; then
    echo "Usage: $0 [debug|release [--with-sparkle]]" >&2; exit 2
fi
sparkle=false
build_args=(-c "$configuration")
case "$configuration/${2:-}" in
    debug/|release/) ;;
    release/--with-sparkle)
        sparkle=true
        : "${CONCEPTSTUDIO_UPDATE_FEED_URL:?Set CONCEPTSTUDIO_UPDATE_FEED_URL to the HTTPS appcast URL.}"
        : "${CONCEPTSTUDIO_UPDATE_PUBLIC_KEY:?Set CONCEPTSTUDIO_UPDATE_PUBLIC_KEY to the public EdDSA update key.}"
        build_args+=(--traits SparkleUpdates -Xlinker -rpath -Xlinker '@executable_path/../Frameworks')
        ;;
    *) echo "Usage: $0 [debug|release [--with-sparkle]] (updates require Developer ID release)" >&2; exit 2 ;;
esac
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
dist="$repo_dir/app/dist"
mkdir -p "$dist"
# Both release variants use SwiftPM's same product path. Hold its bytes and the matching
# dSYM stable until the finished app replaces the previous output. The shell owns fd 9.
exec 9>"$dist/.build-app.lock"
python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'
swift build "${build_args[@]}" --product ConceptStudio
bin_dir="$(swift build "${build_args[@]}" --show-bin-path)"
# Assemble from scratch so a previous Developer ID build can never leak helpers into another build.
stage="$(mktemp -d "$dist/.build-app.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/ConceptStudio.app"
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
# The icon is an Icon Composer file with one vector layer (see app/DESIGN.md). actool compiles it into
# Assets.car, which current macOS shows full size; an old-style .icns alone is shrunk onto a grey
# plate there. The committed ConceptStudio.icns is actool's fallback for older systems.
icon_build="$stage/icon"
mkdir "$icon_build"
xcrun actool "$repo_dir/app/Packaging/ConceptStudio.icon" --compile "$icon_build" --platform macosx \
    --minimum-deployment-target 15.0 --app-icon ConceptStudio \
    --output-partial-info-plist "$icon_build/icon.plist" --output-format human-readable-text > /dev/null
cp "$icon_build/Assets.car" "$bundle/Contents/Resources/Assets.car"
cp "$repo_dir/app/Packaging/ConceptStudio.icns" "$bundle/Contents/Resources/ConceptStudio.icns"
app_version="$(cat Sources/ConceptStudio/Resources/Version.txt)"
# Claude installs the connector from this file. It is a zip whose launcher has to stay executable.
connector="$stage/connector"
ditto "$repo_dir/app/Connector" "$connector"
# The list of tools comes from the app just built, so the package cannot name fewer than the app serves.
tools="$("$bin_dir/ConceptStudio" mcp --list-tools)"
python3 - "$connector/manifest.json" "$app_version" "$tools" <<'PYTHON'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
added = {"version": sys.argv[2], "tools": json.loads(sys.argv[3])}
path.write_text(json.dumps(json.loads(path.read_text()) | added, ensure_ascii=False, indent=2) + "\n")
PYTHON
(cd "$connector" && zip -q -X -r "$bundle/Contents/Resources/ConceptStudio.mcpb" .)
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
<key>NSPhotoLibraryAddUsageDescription</key><string>Add the films and scenes you export to your Photos library.</string>
</dict></plist>
PLIST
entitlements="$repo_dir/app/ConceptStudio.entitlements"
if "$sparkle"; then
    entitlements="$stage/app.entitlements"
    cp "$repo_dir/app/ConceptStudio.entitlements" "$entitlements"
fi
# Read build-machine settings inside the writer. The telemetry token never enters argv or shell traces.
python3 - "$bundle/Contents/Info.plist" "$entitlements" "$configuration" "$sparkle" "$dist" <<'PYTHON'
import base64
import binascii
import os
from pathlib import Path
import plistlib
import sys
import time
from urllib.parse import urlsplit

info_path, entitlements_path = map(Path, sys.argv[1:3])
info = plistlib.loads(info_path.read_bytes())
endpoint = os.environ.get("CONCEPTSTUDIO_TELEMETRY_ENDPOINT")
token = os.environ.get("CONCEPTSTUDIO_TELEMETRY_TOKEN")
if endpoint and token:
    info["ConceptStudioTelemetryEndpoint"] = endpoint
    info["ConceptStudioTelemetryToken"] = token

if sys.argv[4] == "true":
    feed_url = os.environ["CONCEPTSTUDIO_UPDATE_FEED_URL"]
    if urlsplit(feed_url).scheme != "https" or not urlsplit(feed_url).hostname:
        sys.exit("CONCEPTSTUDIO_UPDATE_FEED_URL must be an absolute HTTPS URL.")
    key = os.environ["CONCEPTSTUDIO_UPDATE_PUBLIC_KEY"]
    try:
        public_key = base64.b64decode(key, validate=True)
    except (binascii.Error, ValueError):
        public_key = b""
    if len(public_key) != 32:
        sys.exit("CONCEPTSTUDIO_UPDATE_PUBLIC_KEY must be a base64-encoded 32-byte EdDSA public key.")
    info.update(SUFeedURL=feed_url, SUPublicEDKey=key, SUEnableInstallerLauncherService=True,
                SUEnableAutomaticChecks=True)
    entitlements = plistlib.loads(entitlements_path.read_bytes())
    bundle_id = info["CFBundleIdentifier"]
    entitlements["com.apple.security.temporary-exception.mach-lookup.global-name"] = [
        bundle_id + "-spks", bundle_id + "-spki"
    ]
    entitlements_path.write_bytes(plistlib.dumps(entitlements, sort_keys=False))

if sys.argv[3] == "release":
    # The UTC build time as yyyymmddHHMM reads as a date in a report and rises across fresh
    # checkouts. The local floor covers two builds in one minute and a clock that steps back.
    sequence = Path(sys.argv[5]) / ".last-release-build"
    last = int(sequence.read_text()) if sequence.exists() else 0
    build = str(max(int(time.strftime("%Y%m%d%H%M", time.gmtime())), last + 1))
    sequence.write_text(build)
    info["CFBundleVersion"] = build
info_path.write_bytes(plistlib.dumps(info, sort_keys=False))
PYTHON
if "$sparkle"; then
    framework="$bundle/Contents/Frameworks/Sparkle.framework"
    mkdir -p "$bundle/Contents/Frameworks"
    ditto "$bin_dir/Sparkle.framework" "$framework"
fi
if [ "$configuration" = release ]; then
    "$repo_dir/scripts/build-manual.sh" "$bundle"
fi
if [ -n "$signing_identity" ]; then
    timestamp="--timestamp"
    [ "$configuration" = debug ] && timestamp="--timestamp=none"
    sign=(codesign --force --sign "$signing_identity" --options runtime "$timestamp")
    if "$sparkle"; then
        nested="$framework/Versions/Current"
        "${sign[@]}" "$nested/XPCServices/Installer.xpc"
        "${sign[@]}" --preserve-metadata=entitlements "$nested/XPCServices/Downloader.xpc"
        "${sign[@]}" "$nested/Autoupdate"
        "${sign[@]}" "$nested/Updater.app"
        "${sign[@]}" "$framework"
    fi
    "${sign[@]}" --entitlements "$entitlements" "$bundle"
    codesign --verify --strict --verbose=2 "$bundle"
    if ! codesign -d --entitlements - --xml "$bundle" 2>/dev/null | grep -q "com.apple.security.app-sandbox"; then
        echo "The signed app does not carry the sandbox entitlement." >&2
        exit 1
    fi
fi
if [ "$configuration" = release ] && [ -n "$notary_profile" ]; then
    # notarytool reads the Apple ID and app-specific password stored once with
    # `xcrun notarytool store-credentials <profile>`; nothing secret passes through this script.
    archive="$stage/ConceptStudio-notarize.zip"
    ditto -c -k --keepParent "$bundle" "$archive"
    xcrun notarytool submit "$archive" --keychain-profile "$notary_profile" --wait
    rm -f "$archive"
    xcrun stapler staple "$bundle"
    spctl --assess --type execute --verbose=2 "$bundle"
elif [ "$configuration" = release ]; then
    echo "warning: CONCEPTSTUDIO_NOTARY_PROFILE is not set; the release build is signed but not notarized." >&2
fi
# Publish locally only after all requested signing and notarisation steps succeed.
rm -rf "$dist/ConceptStudio.app"
mv "$bundle" "$dist/ConceptStudio.app"
if [ "$configuration" = release ]; then
    rm -rf "$dist/ConceptStudio.app.dSYM"
    mv "$bundle.dSYM" "$dist/ConceptStudio.app.dSYM"
fi
echo "$dist/ConceptStudio.app"
