#!/bin/bash
set -euo pipefail

# Volume contents span training, reference building, rendering and stop/resume.
# The packaged layout includes small configs. Never overwrite a resumed input or model.
mkdir -p /workspace/models/comfy /workspace/inputs/comfy "$RENDER_OUTPUT_DIRECTORY"
rsync -a --ignore-existing /opt/render/model-layout/ /workspace/models/comfy/
rsync -a --ignore-existing /opt/render/input-layout/ /workspace/inputs/comfy/
exec /opt/pod/entrypoint.sh
