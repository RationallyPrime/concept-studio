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
    # The legacy all preset is H3-only. Gated LTX downloads need an explicit selection.
    [[ $group != ltx || $groups == *,ltx,* ]] || continue
    dest="$root/$path"
    mkdir -p "$(dirname "$dest")"
    if [[ -f $dest ]] && echo "$digest  $dest" | sha256sum --status -c -; then continue; fi
    echo "Fetching $path"
    curl "${options[@]}" \
        "https://huggingface.co/$source" --output "$dest.partial"
    echo "$digest  $dest.partial" | sha256sum -c -
    mv -f -- "$dest.partial" "$dest"
done < "$manifest"
