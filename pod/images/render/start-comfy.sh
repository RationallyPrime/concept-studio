#!/bin/bash
set -euo pipefail

# The app's existing /take-input handler stages models relative to this path.
export PATH="/opt/render-venv/bin:$PATH"
output=${RENDER_OUTPUT_DIRECTORY:-/outputs/output}
mkdir -p /workspace/runpod-slim "$output"
ln -sTfn /opt/ComfyUI /workspace/runpod-slim/ComfyUI
cd /opt/ComfyUI

# Packs the image does not redistribute come straight from their pinned public commit.
while IFS='|' read -r directory repo rev; do
    [[ -z $directory || $directory == \#* ]] && continue
    [[ -f $directory/.render-rev && $(<"$directory/.render-rev") == "$rev" ]] && continue
    echo "Fetching $repo@${rev:0:8}"
    rm -rf -- "$directory.partial" && mkdir -p "$directory.partial"
    curl --fail --location --silent --show-error --retry 3 "https://codeload.github.com/$repo/tar.gz/$rev" \
        | tar -xz --strip-components=1 -C "$directory.partial"
    echo "$rev" > "$directory.partial/.render-rev"
    rm -rf -- "$directory" && mv -- "$directory.partial" "$directory"
done < /opt/render/runtime-packs.txt

# The watchdog supervises the download as well as Comfy. Each file is published
# only after its bytes match the inventory, including on a resumed volume.
groups=",${RENDER_WEIGHT_GROUPS:-base,enhance},"
auth=()
if [[ -n ${HF_TOKEN:-} ]]; then auth=(-H "Authorization: Bearer $HF_TOKEN"); fi
while IFS='|' read -r group path digest source; do
    [[ $group != \#* && ($groups == *,all,* || $groups == *,"$group",*) ]] || continue
    dest="models/$path"
    mkdir -p "$(dirname "$dest")"
    if [[ -f $dest ]] && echo "$digest  $dest" | sha256sum --status -c -; then continue; fi
    echo "Fetching $path"
    curl --fail --location --silent --show-error --retry 3 "${auth[@]}" \
        "https://huggingface.co/$source" --output "$dest.partial"
    echo "$digest  $dest.partial" | sha256sum -c -
    mv -f -- "$dest.partial" "$dest"
done < /opt/render/weights.txt

# As on the kit, a multi-GPU rental leaves the other cards available to the writer.
args=(--listen 0.0.0.0 --port 8188 --output-directory "$output")
gpu_count=$(nvidia-smi -L | grep -c '^GPU ' || true)
if (( gpu_count >= 2 )) && [[ -z ${CUDA_VISIBLE_DEVICES:-} ]]; then args+=(--cuda-device 0); fi
exec /opt/render-venv/bin/python main.py "${args[@]}"
