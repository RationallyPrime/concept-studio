#!/bin/bash
# Exercise the real compiler, packager and codesign. Only the Developer ID identity and
# timestamp are substituted. No working-tree dist bundle or login Keychain is touched.
set -euo pipefail
repo="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/bin" "$tmp/app"
cp "$repo/scripts/"{build-app.sh,build-manual.sh,capture-manual.sh,manual.py,manual_pdf.py,manual_pdf.css,compare-manual.py} "$tmp/scripts"
export CONCEPTSTUDIO_PREVIOUS_APP="$tmp/baseline.app"
mkdir -p "$CONCEPTSTUDIO_PREVIOUS_APP/Contents"
echo '<plist version="1.0"><dict/></plist>' > "$CONCEPTSTUDIO_PREVIOUS_APP/Contents/Info.plist"
ditto "$repo/app/Connector" "$tmp/app/Connector"
for input in Sources Tests docs Packaging ConceptStudio.entitlements; do
    ln -s "$repo/app/$input" "$tmp/app/$input"
done
export TEST_APP_PACKAGE="$repo/app" TEST_SWIFT="$(command -v swift)"
export CONCEPTSTUDIO_SIGNING_IDENTITY="Developer ID Application: Local packaging test"
unset CONCEPTSTUDIO_NOTARY_PROFILE CONCEPTSTUDIO_TELEMETRY_ENDPOINT CONCEPTSTUDIO_TELEMETRY_TOKEN
cat > "$tmp/bin/security" <<'MOCK'
#!/bin/bash
[ "$1" = find-identity ] || exit 1
echo "1) \"$CONCEPTSTUDIO_SIGNING_IDENTITY\""
MOCK
cat > "$tmp/bin/codesign" <<'MOCK'
#!/bin/bash
set -eu
args=()
for arg in "$@"; do
    case "$arg" in
        "$CONCEPTSTUDIO_SIGNING_IDENTITY") args+=(-) ;;
        --timestamp) args+=(--timestamp=none) ;;
        *) args+=("$arg") ;;
    esac
done
exec /usr/bin/codesign "${args[@]}"
MOCK
cat > "$tmp/bin/swift" <<'MOCK'
#!/bin/bash
# Another packager must be unable to acquire the output lock even before compilation.
# Use a separate open file description; an inherited fd would share this build's lock.
python3 - <<'PYLOCK' || exit 1
import fcntl
from pathlib import Path

with Path("dist/.build-app.lock").open("a") as contender:
    try:
        fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        pass
    else:
        raise SystemExit("SwiftPM entered without exclusive ownership of packaging output")
PYLOCK
subcommand="$1"
shift
exec "$TEST_SWIFT" "$subcommand" --package-path "$TEST_APP_PACKAGE" "$@"
MOCK
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"
build="$tmp/scripts/build-app.sh"
bundle="$tmp/app/dist/ConceptStudio.app"
exe="$bundle/Contents/MacOS/ConceptStudio"
plist="$bundle/Contents/Info.plist"
unset CONCEPTSTUDIO_UPDATE_FEED_URL CONCEPTSTUDIO_UPDATE_PUBLIC_KEY
if "$build" release --with-sparkle 2>"$tmp/error"; then exit 1; fi
grep -q CONCEPTSTUDIO_UPDATE_FEED_URL "$tmp/error"
export CONCEPTSTUDIO_UPDATE_FEED_URL=https://example.invalid/appcast.xml
if "$build" release --with-sparkle 2>"$tmp/error"; then exit 1; fi
grep -q CONCEPTSTUDIO_UPDATE_PUBLIC_KEY "$tmp/error"
# A public value for packaging only. No signing key is created or used.
export CONCEPTSTUDIO_UPDATE_PUBLIC_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
"$build" release --with-sparkle
for asset in index.html window.jpg rooftop.jpg studio.jpg "City Lights.zip" "01 Rehearsal.zip" "02 Direction.zip" "04 Screening.zip" Nora.zip "ConceptStudio User Manual.pdf"; do
    test -s "$bundle/Contents/Resources/Manual/$asset"
done
python3 - "$tmp/scripts" "$bundle/Contents/Resources/Manual" "$repo/app" <<'CHECK_HELP'
import json
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, sys.argv[1])
import manual

target = Path(sys.argv[2])
app = Path(sys.argv[3])
project_id = None
for index, archive in enumerate(["01 Rehearsal.zip", "02 Direction.zip", "City Lights.zip", "04 Screening.zip"]):
    with zipfile.ZipFile(target / archive) as practice:
        project = json.loads(practice.read("City Lights/production.json"))
        project_id = project_id or project["projectID"]
        assert project["projectID"] == project_id
        assert len(project["storyboard"]) == (1 if index == 0 else 2)
        assert len(project["entries"]) == (0 if index == 0 else 4)
        assert sum(n.endswith("/take.mp4") for n in practice.namelist()) == (0 if index < 2 else 6)
with zipfile.ZipFile(target / "Nora.zip") as pictures:
    assert len([p for p in pictures.namelist() if p.endswith(".jpg")]) == 24
    assert "Nora/skyline.png" in pictures.namelist()
with zipfile.ZipFile(target / "City Lights.zip") as practice:
    script = app / "Tests/Fixtures/Screenplay/City Lights.fountain"
    assert practice.read("City Lights/City Lights.fountain") == script.read_bytes()
with zipfile.ZipFile(target.parent / "ConceptStudio.mcpb") as connector:
    manifest = json.loads(connector.read("manifest.json"))
    assert manifest["version"] == (app / "Sources/ConceptStudio/Resources/Version.txt").read_text().strip()
    assert (connector.getinfo(manifest["server"]["entry_point"]).external_attr >> 16) & 0o111
    assert manifest["tools"]
manual.check_built_html(
    (target / "index.html").read_text(), target, (manual.MANUAL / "Manual.md").read_text()
)
CHECK_HELP
test -s "$tmp/app/dist/manual-comparison.html"
framework="$bundle/Contents/Frameworks/Sparkle.framework"
[ -L "$framework/Sparkle" ] && [ -L "$framework/Versions/Current" ] || exit 1
otool -L "$exe" > "$tmp/linked"
grep -q '@rpath/Sparkle.framework/' "$tmp/linked"
otool -l "$exe" > "$tmp/load"
grep -Fq 'path @executable_path/../Frameworks ' "$tmp/load"
codesign --verify --strict "$framework"
codesign -d --entitlements - --xml "$bundle" > "$tmp/entitlements" 2>/dev/null
python3 - "$plist" "$tmp/entitlements" "$repo/app/ConceptStudio.entitlements" <<'PYTHON'
import os
from pathlib import Path
import plistlib
import sys

info, actual, base = [plistlib.loads(Path(p).read_bytes()) for p in sys.argv[1:]]
assert {k: v for k, v in info.items() if k.startswith("SU")} == {
    "SUFeedURL": os.environ["CONCEPTSTUDIO_UPDATE_FEED_URL"],
    "SUPublicEDKey": os.environ["CONCEPTSTUDIO_UPDATE_PUBLIC_KEY"],
    "SUEnableAutomaticChecks": True, "SUEnableInstallerLauncherService": True,
}
base["com.apple.security.temporary-exception.mach-lookup.global-name"] = [
    "is.conceptstudio.app-spks", "is.conceptstudio.app-spki",
]
assert actual == base, actual
PYTHON
before="$(plutil -extract CFBundleVersion raw "$plist")"
marketing="$(plutil -extract CFBundleShortVersionString raw "$plist")"

check_off() {
    otool -L "$exe" > "$tmp/linked"
    if grep -iq Sparkle.framework "$tmp/linked"; then exit 1; fi
    # Compiled UI text and ObjC references catch accidentally shipped updater code even
    # when a change removes the framework from the link command.
    if LC_ALL=C grep -aEq 'Check for Updates…|Automatically check for updates each day|SPUStandardUpdaterController' "$exe"; then
        exit 1
    fi
    if find "$bundle" -iname '*sparkle*' | grep .; then exit 1; fi
    codesign -d --entitlements - --xml "$bundle" > "$tmp/entitlements" 2>/dev/null
    python3 - "$plist" "$tmp/entitlements" "$repo/app/ConceptStudio.entitlements" <<'PY'
import plistlib
import sys
from pathlib import Path

info, actual, base = [plistlib.loads(Path(p).read_bytes()) for p in sys.argv[1:]]
assert not any(key.startswith("SU") for key in info), info.keys()
assert actual == base, actual
PY
}
"$build" release
check_off
after="$(plutil -extract CFBundleVersion raw "$plist")"
[ "$after" -gt "$before" ]
[ "$(plutil -extract CFBundleShortVersionString raw "$plist")" = "$marketing" ]
"$build" debug
check_off
echo "Verified missing feed and key, enabled release, flag-off release and debug bundles; build $before -> $after."
