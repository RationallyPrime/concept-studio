#!/bin/bash
# Check an assembled production image on CPU: installed services and the Comfy graph contract.
# The image is too large for a hosted runner, so the release build host runs this before publishing:
#   .github/scripts/check-production-image.sh concept-studio-production:dev
set -euo pipefail

image="${1:?usage: check-production-image.sh IMAGE}"
agent_port="${AGENT_PORT:-8800}"
export RUNNER_TEMP="${RUNNER_TEMP:-$(mktemp -d)}"
# Ephemeral local bearer, with no provider credentials or GPU.
export PODAGENT_TOKEN="$(openssl rand -hex 32)"
name="production-check-$$"
docker run --detach --name "$name" --publish "127.0.0.1:$agent_port:8800" \
  --publish 127.0.0.1:8188:8188 --env PODAGENT_TOKEN "$image" > /dev/null
trap 'docker logs "$name" > "$RUNNER_TEMP/production.log" 2>&1; docker rm -f "$name" > /dev/null' EXIT
curl --fail --silent --show-error --retry 30 --retry-delay 2 --retry-all-errors \
  --header "Authorization: Bearer $PODAGENT_TOKEN" "http://127.0.0.1:$agent_port/services" \
  > "$RUNNER_TEMP/production-services.json"
jq -e '
  ([.services[] | select(.available) | .capabilities[]?]) as $capabilities |
  ((["trainer-aitoolkit", "reference-builder", "comfy", "finishing"] - $capabilities) == [])
  and any(.services[]; .name == "comfy" and .state == "idle" and (.versions | has("ComfyUI")))
  and any(.services[]; .name == "vllm" and .available)
' "$RUNNER_TEMP/production-services.json" > /dev/null
# Start only the CPU/offline registration path, without downloading model weights.
docker exec --detach --workdir /opt/ComfyUI "$name" \
  /opt/render-venv/bin/python /opt/ComfyUI/main.py --cpu --offline --listen 0.0.0.0 --port 8188
bash "$(dirname "$0")/check-render-graph.sh"
echo "production image $image: services and graph contract passed"
