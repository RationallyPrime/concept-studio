"""Collect the cockpit's reference assets, text and native H3 labels."""

import hashlib
import json
import re
import sys
from pathlib import Path

import nodes

NONE = "(none)"
PACK_PREFIX = "refpack: "
MOD_PREFIX = "refmod: "
REFERENCES_SUFFIX = ".references.safetensors"
ITEM_SLOTS = 6
PICTURE_SLOTS = 8


def node_class(name, pack):
    cls = nodes.NODE_CLASS_MAPPINGS.get(name)
    if cls is None:
        raise RuntimeError(
            f"MMH3 • References needs {pack} ({name} is not loaded). Install it and restart ComfyUI."
        )
    return cls


def list_choices(pack_files=None, mod_names=None):
    """Saved RefPack sets, then saved RefMods, as the packs' own loaders list them."""
    if pack_files is None:
        pack_files = refpacks_module().refpack_set.list_sets()
    if mod_names is None:
        loader = nodes.NODE_CLASS_MAPPINGS.get("MiniMaxH3RefModsLoader")
        try:
            mod_names = list(loader.INPUT_TYPES()["required"]["mod_1"][0]) if loader else []
        except Exception:
            mod_names = []
    packs = sorted(f for f in pack_files if f.endswith(REFERENCES_SUFFIX))
    mods = sorted(m for m in mod_names if m and m != NONE)
    return [NONE] + [PACK_PREFIX + f for f in packs] + [MOD_PREFIX + m for m in mods]


def parse_choice(choice):
    if not choice or choice == NONE:
        return None, ""
    for kind, prefix in (("refpack", PACK_PREFIX), ("refmod", MOD_PREFIX)):
        if choice.startswith(prefix):
            return kind, choice[len(prefix) :]
    raise ValueError(f"Unknown reference {choice!r}.")


def load_sets(files, *, bundles=None):
    """One merged RefPack set from saved set files, in order."""
    if not files:
        return None
    native = refpacks_module().refpack_set
    if bundles is None:
        bundles = [native.load_set(native.set_path(name)) for name in files]
    return bundles[0] if len(bundles) == 1 else native.merge_sets(bundles)


def asset_path(kind, name):
    if kind == "refmod":
        loader = node_class("MiniMaxH3RefModsLoader", "ComfyUI-MiniMaxH3Mod")
        find_mod = sys.modules[loader.__module__]._find_mod_path
        return Path(f"{find_mod(name.removesuffix('.safetensors'))}.safetensors")

    return refpacks_module().refpack_set.set_path(name)


def sidecar_path(asset):
    return asset.with_suffix(".text.json")


def read_text(asset):
    try:
        return json.loads(sidecar_path(asset).read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}


def save_text(asset, data):
    from tempfile import NamedTemporaryFile

    path = sidecar_path(asset)
    with NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump(data, file, ensure_ascii=False, indent=2)
            file.write("\n")
            file.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


MOD_ROLES = {
    "identity": "character",
    "clothing": "outfit",
    "background": "location",
    "style": "style",
}


def refmod_group(asset):
    """Inspect the same standalone and v5 member headers that the RefMod loader reads."""
    from safetensors import safe_open

    with safe_open(str(asset), framework="pt", device="cpu") as file:
        info = json.loads(file.metadata()["refmod_meta"])
    bundled = info.get("kind") == "bundle" and info.get("_format_version") == 5
    members = info["members"] if bundled else [info]
    if not members or any(
        m.get("mode") not in ("encode", "full") or m.get("kind") not in ("image", "video")
        for m in members
    ):
        raise ValueError(
            f"{asset.name}: choose a full-encode image or video RefMod for text addressing."
        )
    kinds = {m["kind"] for m in members}
    if len(kinds) != 1:
        raise ValueError(f"{asset.name}: choose a RefMod with all stills or all video members.")
    name = asset.stem
    role = (
        "video"
        if kinds == {"video"}
        else MOD_ROLES.get(members[0].get("concept_type"), "reference")
    )
    return {
        "name": name,
        "alias": name,
        "role": role,
        "description": " ".join(
            dict.fromkeys(m["description"] for m in members if m.get("description"))
        ),
        "entries": [
            {"kind": m["kind"], "tensor": f"ref_{i}" if bundled else "latent"}
            for i, m in enumerate(members)
        ],
    }


def append_refmod(references, asset, group, vae):
    from safetensors import safe_open

    native = refpacks_module().refpack_set
    entries = []
    with safe_open(str(asset), framework="pt", device="cpu") as file:
        for entry in group["entries"]:
            kind = entry["kind"]
            latent = file.get_tensor(entry["tensor"]).clone()
            pixels = vae.decode(latent)
            if pixels.ndim == 5:
                pixels = pixels.reshape(-1, *pixels.shape[-3:])
            entries.append(
                native.visual_entry(kind, latent, pixels[:1] if kind == "image" else pixels)
            )
    return native.append_group(references, group, entries)


def picture_groups(pictures):
    return [
        {
            "name": f"Picture input {n}",
            "alias": "",
            "role": "reference",
            "entries": [{"kind": "image"}] * image.shape[0],
        }
        for n, image in enumerate(pictures, 1)
    ]


def prepare_set(bundle, vae):
    """Append converted RefMods and encoded plain pictures in the table's order."""
    references = bundle["set"]
    pack_group_count = len(references["groups"]) if references else 0
    for name, group in zip(bundle["mods"], bundle["mod_groups"], strict=True):
        references = append_refmod(references, asset_path("refmod", name), group, vae)
    if bundle["pictures"]:
        native = refpacks_module().refpack_set
        for image, group in zip(
            bundle["pictures"], picture_groups(bundle["pictures"]), strict=True
        ):
            references = native.append_group(references, group, native.encode_pictures(vae, image))
    if references is not None:
        for group in references["groups"][pack_group_count:]:
            group["shared_in_take"] = True
    return references


def picture_revision(pictures):
    return [
        hashlib.sha256(image.detach().cpu().contiguous().numpy().tobytes()).hexdigest()
        for image in pictures
    ]


def plain_references(pictures):
    return {
        "set": None,
        "set_files": [],
        "mods": [],
        "mod_groups": [],
        "pictures": pictures,
        "table": reference_table(picture_groups(pictures)),
        "revision": picture_revision(pictures),
        "preview": f"{len(pictures)} plain picture input(s).",
    }


def reference_table(groups):
    """Use the pinned receiver's numbering for the saved and the pending groups alike."""
    if not groups:
        return []
    core = refpacks_module().refpack_set
    labels = [[] for _ in groups]
    for gi, _, _, label in core.reference_layout({"groups": groups}):
        labels[gi].append(label)
    return [
        {
            "alias": group.get("alias")
            or (f"{group['role'].title()} {group['role_id']}" if "role_id" in group else ""),
            "role": group["role"],
            "name": group["name"],
            "labels": group_labels,
            "description": group.get("description", ""),
            "default_retention": "",
        }
        for group, group_labels in zip(groups, labels, strict=True)
    ]


LABEL = re.compile(r"^\s*([^:]+?)\s*:\s*(.+?)\s*$")


def apply_labels(text, table, sources):
    """A label seeds an empty saved group; plain-picture labels live in the graph."""
    reports, assets = [], {}
    for row, source in zip(table, sources, strict=True):
        if source:
            path, group = source
            if path not in assets:
                assets[path] = read_text(path)
            data = assets[path]
            saved = data.get("groups", {}).get(str(group), {}) if group is not None else data
            for key in ("description", "default_retention"):
                row[key] = saved.get(key) or row[key]
    for line in text.splitlines():
        if not line.strip():
            continue
        match = LABEL.match(line)
        if match:
            key = match[1].strip().strip("<>").casefold()
            candidates = [
                i
                for i, row in enumerate(table)
                if key in {row["alias"].casefold(), row["name"].casefold()}
                or (sources[i] is None and key in [tag[1:-1].casefold() for tag in row["labels"]])
            ]
            if not candidates:
                candidates = [
                    i
                    for i, row in enumerate(table)
                    if sources[i] and sources[i][1] is None and key in row["name"].casefold()
                ]
            if len(candidates) == 1:
                i = candidates[0]
                row, source = table[i], sources[i]
                if source:
                    path, group = source
                    data = assets[path]
                    saved = (
                        data.get("groups", {}).get(str(group), {}) if group is not None else data
                    )
                    if saved.get("description") or saved.get("default_retention"):
                        reports.append(f"{row['name']}: using saved text.")
                        continue
                description, _, retention = match[2].partition(" | ")
                fields = {
                    "description": description.strip(),
                    "default_retention": retention.strip(),
                }
                if source:
                    path, group = source
                    data = assets[path]
                    if group is None:
                        data.update(fields)
                    else:
                        data.setdefault("groups", {})[str(group)] = fields
                    save_text(path, data)
                    saved_text = " | ".join(value for value in fields.values() if value)
                    reports.append(
                        f"Saved text for {row['name']} in {sidecar_path(path).name}: {saved_text}"
                    )
                row.update(fields)
                continue
        reports.append(f"Label ignored (no unique reference): {line.strip()}")
    return reports


def asset_stamp(path):
    try:
        stat = path.stat()
        return (stat.st_mtime_ns, stat.st_size)
    except FileNotFoundError:
        return None


def refpacks_module():
    forge = nodes.NODE_CLASS_MAPPINGS.get("H3ForgeRefPackPipePrompt")
    if forge is None:
        raise RuntimeError(
            "RefPack references need ComfyUI-H3Forge (H3 Forge — RefPack Pipe Timeline Prompt)."
        )
    import sys

    refpacks = sys.modules[forge.__module__.rsplit(".", 1)[0] + ".refpacks"]
    return refpacks


def take_refpack_windows(
    references, prompts, seconds, width, height, plan, cap_seconds, declared=None
):
    from .takes import cap_latents, forge_module, reference_window_layouts

    windows = forge_module("refpack_windows")
    layouts, window_audio = reference_window_layouts(plan, seconds)
    selected = windows.selection(references, prompts, layouts, declared=declared)
    cap = cap_latents(min(cap_seconds, forge_module("timeline").TRAINED_MAX_SECONDS))
    receipt = windows.budget(
        references,
        selected,
        layouts,
        width,
        height,
        cap,
        plan["latent_t"],
        full_audio_frames=None if window_audio else plan["frames"],
    )
    return selected, receipt


def clip_refpack_budget(references, width, height, frames):
    """Relay renders one full window for each clip."""
    from .takes import cap_latents, forge_module, video_latent_t

    windows = forge_module("refpack_windows")
    end = video_latent_t(frames)
    layouts = [[(0, 0, end)]]
    selected = windows.selection(references, [""], layouts)
    cap = cap_latents(forge_module("timeline").TRAINED_MAX_SECONDS)
    return windows.budget(references, selected, layouts, width, height, cap, end)[0]


def refine_refpack_windows(references, prompts, seconds, width, height, plan, settings, declared):
    from .takes import forge_module, refine_plan

    budget_error = forge_module("refpack_windows").WindowBudgetError
    refined = refine_plan(plan, settings)
    while True:
        try:
            selection, receipt = take_refpack_windows(
                references,
                prompts,
                seconds,
                width,
                height,
                refined,
                settings["refine_window_seconds"],
                declared=declared,
            )
            return refined, selection, receipt
        except budget_error as error:
            try:
                refined = refine_plan(plan, settings, window_limit=refined["window"] - 1)
            except ValueError:
                raise error from None


def describe_refpack_windows(receipt):
    return [
        f"Beat {index}: {describe_refpack_budget(row)}"
        for index, row in enumerate(receipt or (), 1)
    ]


def describe_refpack_budget(row):
    return (
        f"{', '.join(row['labels']) or 'no references'} · "
        f"{row['reference_tokens']:,} reference + {row['target_tokens']:,} output tokens "
        f"of {row['budget_tokens']:,}."
    )


def refpack_condition(
    text_encoder,
    references,
    prompts,
    seconds,
    width,
    height,
    frames,
    sections,
    window_selection=None,
):
    """One conditioning for the beats (one beat in a relay shot) against the set: no VAE calls."""
    refpacks = refpacks_module()
    prompt = "\n|\n".join(text.replace("\\", "\\\\").replace("|", "\\|") for text in prompts)
    positive, latent, details = refpacks.encode_refpack_pipe_prompt(
        text_encoder,
        references,
        prompt,
        width,
        height,
        frames,
        segment_durations=",".join(str(s) for s in seconds) if len(prompts) > 1 else "",
        delimiter="|",
        global_prompt=sections,
        auto_outfit=False,
        compress_motion=False,
        allow_raw_prompt=True,
        window_selection=window_selection,
    )
    return positive, latent, details


class MMH3References:
    """The scene's cast: RefPack sets, RefMods and plain pictures, picked from what was built, on one node."""

    @classmethod
    def INPUT_TYPES(cls):
        choices = list_choices()
        return {
            "required": {
                "model": ("MODEL",),
                **{f"item_{n}": (choices,) for n in range(1, ITEM_SLOTS + 1)},
                "labels": (
                    "STRING",
                    {
                        "default": "",
                        "multiline": True,
                        "placeholder": "Xaden leathers: Dark flight leathers. | Keep the cut and seams.",
                        "tooltip": (
                            "One line per group: alias or name: description | default retention. "
                            "The retention is optional. Text is saved the first time alongside the asset. "
                            "Plain pictures can be labelled by their final Picture N."
                        ),
                    },
                ),
            },
            "optional": {
                "start_frame": (
                    "IMAGE",
                    {"tooltip": "The first frame of the scene: shot 1 starts from it."},
                ),
                "end_frame": (
                    "IMAGE",
                    {
                        "tooltip": "The last frame of the scene: the last shot is steered to end on it."
                    },
                ),
                **{
                    f"picture_{n}": (
                        "IMAGE",
                        {"tooltip": ("Plain pictures are numbered after the saved references.")},
                    )
                    for n in range(1, PICTURE_SLOTS + 1)
                },
                # Socket only, kept so graphs that set them (the app's) still load. RefMods now load as text-addressed
                # references, so the bridge settings no longer apply.
                "refmod_strength": ("FLOAT", {"forceInput": True}),
                "refmod_copies": ("INT", {"forceInput": True}),
                "refmod_retention": ("FLOAT", {"forceInput": True}),
                "refmods_per_beat": ("STRING", {"forceInput": True}),
            },
        }

    RETURN_TYPES = ("MODEL", "MMH3_REFERENCES", "STRING")
    RETURN_NAMES = ("model", "references", "preview")
    FUNCTION = "collect"
    CATEGORY = "MMH3/Cockpit"
    DESCRIPTION = (
        "Collect text-addressed RefPack groups, RefMods and plain pictures for the writer and Generate. "
        "The model socket passes its input through."
    )

    @classmethod
    def IS_CHANGED(cls, **inputs):
        assets = [
            asset_path(kind, name)
            for n in range(1, ITEM_SLOTS + 1)
            for kind, name in [parse_choice(inputs.get(f"item_{n}"))]
            if kind
        ]
        return tuple((asset_stamp(path), asset_stamp(sidecar_path(path))) for path in assets)

    @classmethod
    def VALIDATE_INPUTS(cls, **kwargs):
        for name, value in kwargs.items():
            if re.fullmatch(r"item_\d+", name):
                try:
                    parse_choice(value)
                except ValueError as error:
                    return str(error)
        return True

    def collect(self, model, labels="", start_frame=None, end_frame=None, **inputs):
        picked = [parse_choice(inputs.get(f"item_{n}")) for n in range(1, ITEM_SLOTS + 1)]
        set_files = list(dict.fromkeys(name for kind, name in picked if kind == "refpack"))
        mod_names = list(dict.fromkeys(name for kind, name in picked if kind == "refmod"))
        slots = [inputs.get(f"picture_{n}") for n in range(1, PICTURE_SLOTS + 1)]
        pictures = [image for image in slots if image is not None]
        if any(image is None for image in slots[: len(pictures)]):
            raise ValueError("Connect pictures from picture_1 on without gaps.")

        assets = [asset_path("refpack", name) for name in set_files]
        mods = [asset_path("refmod", name) for name in mod_names]
        bundles = [refpacks_module().refpack_set.load_set(path) for path in assets]
        references = load_sets(set_files, bundles=bundles)
        mod_groups = [
            {**refmod_group(path), "alias": name.removesuffix(".safetensors")}
            for path, name in zip(mods, mod_names, strict=True)
        ]
        plain = picture_groups(pictures)
        table = reference_table(
            [*(references["groups"] if references else []), *mod_groups, *plain]
        )
        sources = (
            [
                (path, gi)
                for path, bundle in zip(assets, bundles, strict=True)
                for gi in range(len(bundle["groups"]))
            ]
            + [(path, None) for path in mods]
            + [None] * len(plain)
        )
        reports = apply_labels(labels, table, sources)
        lines = [
            f"{row['alias'] or row['name']} ({row['role']}): {', '.join(row['labels'])}"
            for row in table
        ] + reports
        frames = [
            name
            for name, image in (("start frame", start_frame), ("end frame", end_frame))
            if image is not None
        ]
        if frames:
            lines.append(f"Scene {' and '.join(frames)} set here.")
        ignored = [
            name
            for name, default in (
                ("refmod_strength", 1),
                ("refmod_copies", 1),
                ("refmod_retention", 1),
                ("refmods_per_beat", ""),
            )
            if inputs.get(name) not in (None, default)
            and str(inputs.get(name)).strip() != str(default)
        ]
        if ignored:
            lines.append(
                f"Ignored {', '.join(ignored)}: RefMods load as text-addressed references now."
            )
        preview = "\n".join(lines) or "No references picked."
        bundle = {
            "set": references,
            "set_files": set_files,
            "pictures": pictures,
            "mods": mod_names,
            "mod_groups": mod_groups,
            "table": table,
            "revision": [[str(path), list(asset_stamp(path) or ())] for path in [*assets, *mods]]
            + picture_revision(pictures)
            + [table],
            "start_frame": start_frame,
            "end_frame": end_frame,
            "preview": preview,
        }
        return {"ui": {"text": [preview]}, "result": (model, bundle, preview)}
