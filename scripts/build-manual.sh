#!/bin/bash
# The staging directory and executable are private to this build. Never modify a signed app.
set -euo pipefail
cd "$(dirname "$0")/.."
bundle="${1:?Pass the staged ConceptStudio.app}"
stage="$(dirname "$bundle")"
target="$bundle/Contents/Resources/Manual"
pandoc_dir=$(mise where pandoc@3.14) || { echo "Run mise install pandoc@3.14 to build Help." >&2; exit 1; }
export PATH="$pandoc_dir/bin:$PATH"
python3 scripts/manual.py
scripts/capture-manual.sh "$bundle/Contents/MacOS/ConceptStudio" "$stage"
python3 scripts/manual.py "$stage/screens" "$target"
# WeasyPrint uses the release Mac's Pango installation. uv pins the Python packages in the script.
DYLD_FALLBACK_LIBRARY_PATH="/opt/homebrew/lib:/usr/local/lib:/usr/lib" \
    uv run --script scripts/manual_pdf.py "$target" "$target/ConceptStudio User Manual.pdf"

# CI and offline packagers can point to a local copy of the last published app.
# For normal releases, read the same tagged artifact a user would download.
previous="${CONCEPTSTUDIO_PREVIOUS_APP:-}"
if [[ -z "$previous" ]]; then
    repo=RationallyPrime/concept-studio
    gh release view --repo "$repo" --json tagName,assets > "$stage/release.json"
    tag=$(python3 -c 'import json,sys;print(json.load(sys.stdin)["tagName"])' < "$stage/release.json")
    asset=$(python3 -c 'import json,sys
names = [item["name"] for item in json.load(sys.stdin)["assets"]]
print("ConceptStudio.zip" if "ConceptStudio.zip" in names else next(n for n in names if n.startswith("ConceptStudio-") and n.endswith(".dmg")))' < "$stage/release.json")
    echo "Comparing manual figures with $tag ($asset)"
    gh release download "$tag" --repo "$repo" --pattern "$asset" --output "$stage/previous"
    if [[ "$asset" == *.dmg ]]; then
        mkdir "$stage/mounted"
        hdiutil attach "$stage/previous" -readonly -nobrowse -noautoopen -mountpoint "$stage/mounted" >/dev/null
        trap 'hdiutil detach "$stage/mounted" >/dev/null' EXIT
        previous="$stage/mounted/ConceptStudio.app"
    else
        previous="$stage/ConceptStudio.app.previous"
        unzip -qq "$stage/previous" 'ConceptStudio.app/Contents/Info.plist' 'ConceptStudio.app/Contents/Resources/*' -d "$previous"
        previous="$previous/ConceptStudio.app"
    fi
fi
test -s "$previous/Contents/Info.plist" || { echo "Missing previous app at $previous" >&2; exit 1; }
uv run --no-project --with pillow==13.0.0 python scripts/compare-manual.py \
    "$previous/Contents/Resources/Manual/Images" "$target/Images" "$PWD/app/dist/manual-comparison.html"
