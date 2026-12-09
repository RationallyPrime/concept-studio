#!/bin/bash
# Prepare locally first. Upload only when explicitly requested, to an existing release.
set -euo pipefail
repo=RationallyPrime/concept-studio
repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
usage() {
    echo "Usage: $0 prepare ConceptStudio.app notes.html TAG NEW_DIRECTORY" >&2
    echo "       $0 upload TAG PREPARED_DIRECTORY" >&2
    exit 2
}
fail() { echo "$*" >&2; exit 1; }

case "${1:-}" in
    prepare)
        [ "$#" = 5 ] || usage
        app=$2 notes=$3 tag=$4 output=$5
        ;;
    upload)
        [ "$#" = 3 ] || usage
        tag=$2 output=$3
        ;;
    *) usage ;;
esac
git check-ref-format "refs/tags/$tag" || fail "Invalid release tag: $tag"
encoded_tag="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$tag")"
prefix="https://github.com/$repo/releases/download/$encoded_tag/"

# A wrong signing key can produce an appcast with an unsigned enclosure. Check the
# actual generated item before handing it off, and catch stale assets/wrong tags on upload.
check_assets() {
    python3 - "$1" "$prefix" "${2:-}" <<'PY'
import base64
from pathlib import Path
import sys
from xml.etree import ElementTree

directory = Path(sys.argv[1])
archive = directory / "ConceptStudio.zip"
notes = directory / "ConceptStudio.html"
item, = ElementTree.parse(directory / "appcast.xml").findall("./channel/item")
ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
enclosure = item.find("enclosure")
if enclosure is None or len(base64.b64decode(enclosure.get(ns + "edSignature", ""), validate=True)) != 64:
    sys.exit("The update has no valid EdDSA signature. Check the signing key against SUPublicEDKey.")
if enclosure.get("url") != sys.argv[2] + archive.name or enclosure.get("length") != str(archive.stat().st_size):
    sys.exit("The appcast archive URL or size does not match this release.")
if sys.argv[3] and item.findtext(ns + "version") != sys.argv[3]:
    sys.exit("The appcast build number does not match the app.")
if not notes.stat().st_size or not item.findtext("description"):
    sys.exit("Release notes are missing from the appcast.")
PY
}

if [ "$1" = upload ]; then
    check_assets "$output"
    # Upload to a draft, then publish it as Latest once all assets are in place.
    # gh release upload never creates a release or tag and never overwrites by default.
    gh release upload --repo "$repo" -- "$tag" "$output/ConceptStudio.zip" "$output/ConceptStudio.html" "$output/appcast.xml"
    exit
fi

[ "$(basename "$app")" = ConceptStudio.app ] || fail "Pass the notarised ConceptStudio.app."
[ -s "$notes" ] || fail "Pass a nonempty HTML release notes file."
[ ! -e "$output" ] && [ ! -L "$output" ] || fail "Output already exists: $output"
plist="$app/Contents/Info.plist"
feed="$(plutil -extract SUFeedURL raw "$plist")" || fail "The app has no update feed."
[ "$feed" = "https://github.com/$repo/releases/latest/download/appcast.xml" ] || fail "The app's update feed does not point to this repository's latest appcast.xml."
build="$(plutil -extract CFBundleVersion raw "$plist")"
codesign --verify --strict -R='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app" || fail "The app needs a valid Developer ID Application signature."
xcrun stapler validate "$app" || fail "The app needs a stapled notarisation ticket."
generator="$repo_dir/app/.build/artifacts/sparkle/Sparkle/bin/generate_appcast"
[ -x "$generator" ] || fail "Missing Sparkle tools. Build the Developer ID app with updates first."

stage="$(mktemp -d "${output}.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto -c -k --sequesterRsrc --keepParent "$app" "$stage/ConceptStudio.zip"
cp "$notes" "$stage/ConceptStudio.html"
"$generator" --account is.conceptstudio.app --download-url-prefix "$prefix" \
    --embed-release-notes -o "$stage/appcast.xml" "$stage"
check_assets "$stage" "$build"
python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$stage" "$output"
echo "Prepared $output for release $tag."
