#!/bin/bash
set -euo pipefail

# The app's existing /take-input handler stages models relative to this path.
render_root=${RENDER_ROOT:-/opt/render}
comfy_root=${RENDER_COMFY_ROOT:-/opt/ComfyUI}
slim_dir=${RENDER_SLIM_DIR:-/workspace/runpod-slim}
venv_bin=${RENDER_VENV_BIN:-/opt/render-venv/bin}
runtime_packs=${RENDER_RUNTIME_PACKS:-$render_root/runtime-packs.txt}
fetch_weights=${RENDER_FETCH_WEIGHTS:-$render_root/fetch-weights.sh}
weights_manifest=${RENDER_WEIGHTS_MANIFEST:-$render_root/weights.txt}
python_bin=${RENDER_PYTHON:-$venv_bin/python}

export PATH="$venv_bin:$PATH"
cd "$comfy_root"

# Packs the image does not redistribute come straight from their pinned public commit.
# Preserve H3 pack loading across every H3 selection (including base-only); skip only when strictly LTX-only.
groups_value=${RENDER_WEIGHT_GROUPS:-base,enhance}
ltx_only=1
IFS=',' read -r -a requested_groups <<< "$groups_value"
if (( ${#requested_groups[@]} == 0 )); then
    ltx_only=0
else
    for group in "${requested_groups[@]}"; do
        [[ $group == ltx ]] || { ltx_only=0; break; }
    done
fi
if [[ ${1:-} == --runtime-packs-only || $ltx_only -eq 0 ]]; then
    while IFS='|' read -r directory repo rev; do
        [[ -z $directory || $directory == \#* ]] && continue
        [[ -f $directory/.render-rev && $(<"$directory/.render-rev") == "$rev" ]] && continue
        echo "Fetching $repo@${rev:0:8}"
        rm -rf -- "$directory.partial" && mkdir -p "$directory.partial"
        curl --fail --location --silent --show-error --retry 3 "https://codeload.github.com/$repo/tar.gz/$rev" \
            | tar -xz --strip-components=1 -C "$directory.partial"
        echo "$rev" > "$directory.partial/.render-rev"
        rm -rf -- "$directory" && mv -- "$directory.partial" "$directory"
    done < "$runtime_packs"
fi
[[ ${1:-} != --runtime-packs-only ]] || exit 0

output=${RENDER_OUTPUT_DIRECTORY:-/outputs/output}
mkdir -p "$slim_dir" "$output"
if [[ -e "$slim_dir/ComfyUI" && ! -L "$slim_dir/ComfyUI" ]]; then
    echo "Refusing to replace non-symlink $slim_dir/ComfyUI" >&2
    exit 1
fi
ln -sfn "$comfy_root" "$slim_dir/ComfyUI"

/bin/bash "$fetch_weights" models "$weights_manifest"

# As on the kit, a multi-GPU rental leaves the other cards available to the writer.
args=(--listen 0.0.0.0 --port 8188 --output-directory "$output")
gpu_count=$(nvidia-smi -L | grep -c '^GPU ' || true)
if (( gpu_count >= 2 )) && [[ -z ${CUDA_VISIBLE_DEVICES:-} ]]; then args+=(--cuda-device 0); fi
exec "$python_bin" main.py "${args[@]}"
