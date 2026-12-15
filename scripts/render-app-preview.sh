#!/bin/bash
# Render actual SwiftUI content offscreen with offline demo services.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
output=${1:-"$repo/app/dist/visual-check"}
mkdir -p "$output"
output=$(cd "$output" && pwd)
# The BundleBetaDocuments plugin reads TERMS.md etc. from the parent of the package folder,
# so the snapshot mirrors the repository layout: <root>/app plus the root files.
snapshot_root=$(mktemp -d "${TMPDIR:-/tmp}/conceptstudio-preview.XXXXXX")
snapshot="$snapshot_root/app"
mkdir -p "$snapshot"

python3 - "$repo" "$snapshot" "$output" <<'PY'
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

repo, snapshot, output = map(Path, sys.argv[1:])
app = repo / "app"
checkouts_dir = app / ".build/checkouts"

original_manifest = (app / "Package.swift").read_text()


def find_checkout(url: str) -> Path:
    name = Path(url.rstrip("/")).name
    if name.endswith(".git"):
        name = name[:-4]
    exact = checkouts_dir / name
    if (exact / "Package.swift").is_file():
        return exact
    if checkouts_dir.is_dir():
        for candidate in sorted(checkouts_dir.iterdir()):
            if candidate.name.lower() == name.lower() and (candidate / "Package.swift").is_file():
                return candidate
    raise SystemExit(
        f"Missing local {name} checkout at {exact}. Run `swift package --package-path app resolve --enable-all-traits` before rendering."
    )


def rewrite_remote_packages(manifest: str) -> tuple[str, list[str]]:
    pattern = re.compile(r'(?m)^([ \t]*)\.package\(\s*url:\s*"([^"]+)"')
    rewritten_parts: list[str] = []
    local_deps: list[str] = []
    cursor = 0
    for match in pattern.finditer(manifest):
        start = match.start() + len(match.group(1))
        if start < cursor:
            continue
        depth = 0
        end = start
        while end < len(manifest):
            ch = manifest[end]
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    end += 1
                    break
            end += 1
        else:
            raise SystemExit("Unterminated .package(url:) declaration in app/Package.swift.")
        checkout = find_checkout(match.group(2))
        local_deps.append(checkout.name)
        rewritten_parts.append(manifest[cursor:start])
        rewritten_parts.append(f".package(path: {json.dumps(str(checkout))})")
        cursor = end
    if not local_deps:
        raise SystemExit("No remote .package(url:) dependencies found in app/Package.swift.")
    rewritten_parts.append(manifest[cursor:])
    rewritten = "".join(rewritten_parts)
    if re.search(r'(?m)^[ \t]*\.package\(\s*url:', rewritten):
        raise SystemExit("Unrewritten remote package declaration remained in snapshot Package.swift.")
    return rewritten, local_deps


rewritten_manifest, local_deps = rewrite_remote_packages(original_manifest)
(snapshot / "Package.swift").write_text(rewritten_manifest)
# PrevisCore is a local package dependency: copy its manifest and sources, never its .build folder.
source_files = sorted(
    [
        path
        for folder in ("Sources", "Tests", "Plugins", "PrevisCore/Sources", "PrevisCore/Tests")
        for path in (app / folder).rglob("*")
        if path.is_file()
    ]
    + [app / "PrevisCore" / "Package.swift"]
)
hashes = {}
for source in source_files:
    relative = source.relative_to(app)
    target = snapshot / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    data = source.read_bytes()
    target.write_bytes(data)
    hashes[str(relative)] = hashlib.sha256(data).hexdigest()

# Files the BundleBetaDocuments and BundleH3PromptSkill plugins copy from the repository root.
skill = "pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops/skills/h3-prompt-writing"
for name in (
    "TERMS.md", "PRIVACY.md", "LICENSE", "THIRD-PARTY-LICENSES.md",
    "pod/images/render/weights.txt", "pod/images/render/fetch-weights.sh",
    f"{skill}/SKILL.md", f"{skill}/references/base-en.txt",
    f"{skill}/references/ref-en.txt", f"{skill}/references/pipe-timeline-en.txt",
):
    target = snapshot.parent / name
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes((repo / name).read_bytes())

for relative, expected in hashes.items():
    if hashlib.sha256((app / relative).read_bytes()).hexdigest() != expected:
        raise SystemExit(f"Source changed while taking snapshot: {relative}. Run again after the author freezes it.")
if (app / "Package.swift").read_text() != original_manifest:
    raise SystemExit("Package.swift changed while taking snapshot. Run again after the author freezes it.")

manifest = {
    "head": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip(),
    "snapshot": str(snapshot),
    "package_manifest_sha256": hashlib.sha256(original_manifest.encode()).hexdigest(),
    "dependencies": local_deps,
    "source_sha256": hashes,
}
(output / "source-manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
PY

export CONCEPTSTUDIO_RENDER_PREVIEWS=1
export CONCEPTSTUDIO_PREVIEW_OUTPUT="$output"
swift test --package-path "$snapshot" --filter PreviewRenderTests 2>&1 | tee "$output/render.log"
printf '\nOffscreen PNGs: %s\nSource snapshot: %s\n' "$output" "$snapshot_root"
