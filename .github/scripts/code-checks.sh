#!/bin/bash
# Find code nobody uses and code that was copied. Each check fails when it finds something.
# Usage, from anywhere in the repository: code-checks.sh python | copies | swift
#   python  functions, classes and names in the Python trees that nothing but tests uses (vulture)
#   copies  functions shaped like another one, in Swift, Python and TypeScript (afford-dry)
#   swift   Swift declarations nothing uses (Periphery); reads the index of a finished
#           `swift build --package-path app --build-tests`, and builds nothing itself
#           (a plain `swift build` in between leaves old entries in the index: false reports)
# macOS ships bash 3.2: keep this script free of newer bash features.
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

# The copy finder lives in github.com/Skrates/agent-affordances (dry/). The date fixes its dependencies too.
dry_commit=4b69b7b30d0a1900a5d4fd221f5e1a4aa8fb00c0
dry_date=2027-01-02T00:00:00Z

fail() {
  echo "::error::$1"
  exit 1
}

python_check() {
  local files
  files=$(git ls-files '*.py' ':!:**/tests/**')
  # shellcheck disable=SC2086 # one argument per file; no tracked Python path has a space
  python3 .github/scripts/names-python-cannot-see.py $files > "$scratch/used.py"
  # shellcheck disable=SC2086
  vulture $files "$scratch/used.py" || fail "Nothing uses the Python code listed above, except perhaps a test. \
Remove it. If a framework calls it, add its name and the reason to [tool.vulture] in pyproject.toml."
}

copies() {
  uvx --quiet --python 3.13 --exclude-newer "$dry_date" \
    --from "git+https://github.com/Skrates/agent-affordances@$dry_commit#subdirectory=dry" \
    afford-dry scan --text --fail --limit 200 --keep .github/afford-dry.toml "$@" .
}

copies_check() {
  local near=0 long=0
  # Two passes: near copies of anything with some substance, and looser likenesses between long functions.
  copies --threshold 0.82 --min-shapes 60 > "$scratch/near" 2>&1 &
  local near_pass=$!
  copies --threshold 0.72 --min-shapes 120 > "$scratch/long" 2>&1 || long=$?
  wait "$near_pass" || near=$?
  echo "== Near copies"; cat "$scratch/near"
  echo "== Long functions that are mostly alike"; cat "$scratch/long"
  [ "$near$long" = 00 ] && return
  case "$near$long" in
    *[!03]*) fail "The copy finder did not finish: see its message above." ;;
  esac
  fail "The functions listed above do the same work. Keep one and call it from both places. \
If they must stay apart, name both with the reason in .github/afford-dry.toml."
}

swift_check() {
  local index file line name found=0
  for index in app/.build/out app/.build/debug/index/store missing; do
    [ -d "$index/v5/units" ] && break
  done
  [ "$index" = missing ] && fail "No index to read. Run 'swift build --package-path app --build-tests' first."
  (cd app && periphery scan --quiet --disable-update-check --relative-results --index-store-path "../$index") \
    > "$scratch/swift" || fail "Periphery did not finish: see its message above."
  while IFS= read -r finding; do
    file=app/${finding%%:*}
    line=${finding#*:}; line=${line%%:*}
    name=${finding#*\'}; name=${name%%\'*}
    # Seen with Xcode 27.3: a @State value that is only handed on as `$name` is reported as unused.
    if [[ $(sed -n "${line}p" "$file") == *@State* ]] && grep -qE "[$]$name([^A-Za-z0-9_]|\$)" "$file"; then
      continue
    fi
    echo "app/$finding"
    found=$((found + 1))
  done < <(grep ': warning: ' "$scratch/swift")
  [ "$found" = 0 ] || fail "$found places above hold Swift code that nothing uses, except perhaps a test. Remove it. \
If the system calls it, put '// periphery:ignore - reason' on the line before it."
}

case "${1:-}" in
  python) python_check ;;
  copies) copies_check ;;
  swift) swift_check ;;
  *) sed -n '2,8s/^# //p' "$0"; exit 2 ;;
esac
