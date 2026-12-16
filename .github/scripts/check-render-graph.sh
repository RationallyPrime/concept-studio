#!/bin/bash
set -euo pipefail

port="${COMFY_PORT:-8188}"
curl --fail --silent --show-error --retry 40 --retry-delay 3 --retry-all-errors \
  --max-time 60 --output "$RUNNER_TEMP/object_info.json" "http://127.0.0.1:${port}/object_info"
uv sync --directory pod/agent --locked --extra pod --python 3.12
COMFY_OBJECT_INFO="$RUNNER_TEMP/object_info.json" \
  pod/agent/.venv/bin/python -m pytest pod/render/tests/test_graph_contract.py -q
