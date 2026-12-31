#!/bin/bash
# Run `swift test` under a watchdog. If it has not finished after WATCHDOG_SECONDS (default 300),
# sample every process under it into the log (`sample <pid> 10`), then kill it and fail.
# If the test process crashes, print the crashed thread from the report macOS writes.
# Usage: swift-test-watchdog.sh [swift test arguments...]   (run from the package directory)
# macOS ships bash 3.2: keep this script free of newer bash features.
set -u

limit=${WATCHDOG_SECONDS:-300}
samples=${RUNNER_TEMP:-/tmp}/swift-test-samples
mkdir -p "$samples"

echo "watchdog: hw.ncpu=$(sysctl -n hw.ncpu 2>/dev/null) hw.activecpu=$(sysctl -n hw.activecpu 2>/dev/null)"

started=$(mktemp)
swift test "$@" &
test_pid=$!

print_crash() {
    local report="" waited=0
    # macOS writes the report a few seconds after the process dies. An ordinary test failure writes none.
    while [ -z "$report" ] && [ "$waited" -lt 20 ]; do
        sleep 2
        waited=$((waited + 2))
        report=$(find "$HOME/Library/Logs/DiagnosticReports" -name '*.ips' -newer "$started" 2>/dev/null | head -1)
    done
    [ -n "$report" ] || return 0
    python3 - "$report" <<'PYTHON'
import json, sys
report = json.loads(open(sys.argv[1]).read().split("\n", 1)[1])
images = report["usedImages"]
print("::group::crash report:", report.get("procName"))
print(json.dumps(report.get("exception")), json.dumps(report.get("asi")))
for number, thread in enumerate(report["threads"]):
    if thread.get("triggered"):
        print("Crashed thread", number, thread.get("queue", ""), thread.get("name", ""))
        for frame in thread["frames"][:60]:
            image = images[frame["imageIndex"]].get("name", "?")
            print(f'  {image}  {frame.get("symbol", hex(frame["imageOffset"]))}')
print("::endgroup::")
PYTHON
}

descendants() {
    local child
    for child in $(pgrep -P "$1"); do
        echo "$child"
        descendants "$child"
    done
}

elapsed=0
while kill -0 "$test_pid" 2>/dev/null; do
    if [ "$elapsed" -ge "$limit" ]; then
        echo "::error::swift test did not finish within ${limit}s; sampling every process under it"
        for pid in "$test_pid" $(descendants "$test_pid"); do
            command=$(ps -o command= -p "$pid" 2>/dev/null) || continue
            echo "::group::sample $pid: $command"
            sample "$pid" 10 -mayDie -file "$samples/sample-$pid.txt" >/dev/null 2>&1
            cat "$samples/sample-$pid.txt" 2>/dev/null || echo "(sample of $pid produced nothing)"
            echo "::endgroup::"
        done
        for pid in $(descendants "$test_pid") "$test_pid"; do
            kill -9 "$pid" 2>/dev/null
        done
        wait "$test_pid" 2>/dev/null
        exit 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
done

wait "$test_pid"
status=$?
[ "$status" -eq 0 ] || print_crash
exit "$status"
