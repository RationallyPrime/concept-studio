#!/bin/bash
set -euo pipefail
root=$1
manifest=$2

# The watchdog supervises the download as well as Comfy. Each file is published
# only after its bytes match the inventory, including on a resumed volume.
groups=",${RENDER_WEIGHT_GROUPS:-base,enhance},"
options=(--fail --location --silent --show-error --retry 3)
if [[ -n ${HF_TOKEN:-} ]]; then options+=(-H "Authorization: Bearer $HF_TOKEN"); fi
while IFS='|' read -r group path digest source; do
    [[ $group != \#* && ($groups == *,all,* || $groups == *,"$group",*) ]] || continue
    # The legacy all preset is H3-only. Every gated LTX group requires explicit selection.
    [[ ($group != ltx && $group != ltx-*) || $groups == *,"$group",* ]] || continue
    dest="$root/$path"
    mkdir -p "$(dirname "$dest")"
    if [[ -f $dest ]]; then
        if echo "$digest  $dest" | sha256sum --status -c -; then continue; fi
        # Never leave a corrupted file visible to ComfyUI if a resumed volume fails verification.
        rm -f -- "$dest"
    fi
    partial="$dest.partial"
    rm -f -- "$partial"
    echo "Fetching $path"
    curl "${options[@]}" \
        "https://huggingface.co/$source" --output "$partial"
    if ! echo "$digest  $partial" | sha256sum -c -; then
        rm -f -- "$partial"
        exit 1
    fi
    mv -f -- "$partial" "$dest"
done < "$manifest"
