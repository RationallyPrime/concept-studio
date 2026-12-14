#!/usr/bin/env bash
# Which CI areas a pull request touches, as GITHUB_OUTPUT lines (python=, swift=, pod=).
# Usage: changed-areas.sh <base-sha>. Without a base (a push to main) every area runs.
# Each pattern list names the area's own tree plus every file outside it that its tests read.
set -euo pipefail

shared='^(mise\.toml|\.github/workflows/ci\.yml|\.github/scripts/changed-areas\.sh)$'
python='^(src/|tests/|examples/|pyproject\.toml$|uv\.lock$)'
# Swift tests run pod/scripts/render_serverless.py (RunPodServerlessTests, TakeRepairTests).
swift='^(app/|scripts/|tests/fixtures/|examples/|src/concept_captioner/skills/|pod/scripts/|pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops/'
# The app bundles the root TERMS.md, PRIVACY.md, LICENSE and THIRD-PARTY-LICENSES.md (BundleBetaDocuments).
swift+='|pod/agent/src/podagent/compute_policy\.py$|\.github/scripts/swift-test-watchdog\.sh$|TERMS\.md$|PRIVACY\.md$|LICENSE$|THIRD-PARTY-LICENSES\.md$)'
# pod/scripts has no pyproject of its own: its ruff settings come from the root one.
pod='^(pod/|tests/fixtures/|app/Sources/ConceptStudio/Resources/|pyproject\.toml$)'

if [ -z "${1:-}" ]; then
  printf 'python=true\nswift=true\npod=true\n'
  exit 0
fi
# --no-renames: a moved file counts in both the area it left and the one it entered.
files=$(git diff --name-only --no-renames "$1" HEAD)
printf '%s\n' "$files" | sed 's/^/changed: /' >&2
area() {
  # grep reads all input (no -q), so printf never takes SIGPIPE and pipefail cannot hide a match.
  if printf '%s\n' "$files" | grep -E "$shared|$2" >/dev/null; then echo "$1=true"; else echo "$1=false"; fi
}
area python "$python"
area swift "$swift"
area pod "$pod"
