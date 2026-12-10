#!/usr/bin/env bash
# Which CI areas a pull request touches, as GITHUB_OUTPUT lines (python=, swift=, pod=).
# Usage: changed-areas.sh <base-sha>. Without a base (a push to main) every area runs.
# Each pattern list names the area's own tree plus every file outside it that its tests read.
set -euo pipefail

shared='^(mise\.toml|\.github/workflows/ci\.yml|\.github/scripts/changed-areas\.sh)$'
python='^(src/|tests/|examples/|pyproject\.toml$|uv\.lock$)'
swift='^(app/|scripts/|tests/fixtures/|examples/|src/concept_captioner/skills/|pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops/'
swift+='|pod/agent/src/podagent/compute_policy\.py$|\.github/scripts/swift-test-watchdog\.sh$)'
pod='^(pod/|app/Sources/ConceptStudio/Resources/)'

if [ -z "${1:-}" ]; then
  printf 'python=true\nswift=true\npod=true\n'
  exit 0
fi
files=$(git diff --name-only "$1" HEAD)
printf '%s\n' "$files" | sed 's/^/changed: /' >&2
area() {
  if printf '%s\n' "$files" | grep -Eq "$shared|$2"; then echo "$1=true"; else echo "$1=false"; fi
}
area python "$python"
area swift "$swift"
area pod "$pod"
