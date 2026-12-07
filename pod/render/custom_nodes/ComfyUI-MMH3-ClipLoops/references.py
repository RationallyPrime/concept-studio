"""The cockpit's References station: the cast of a scene, picked from built references.

One node, MMH3 • References, holds every reference a run uses:

* RefPack sets (``models/refpacks/references/*.references.safetensors``, built in the concept-studio app). They are
  text-addressable: a shot box names them by alias (``<Chestnut>``), and Generate conditions every shot, relay or one
  take, on them.
* RefMods (``models/refmods``). They act on the model line, so the node takes the model and gives it back with the
  RefMods attached (the Continuum RefMod Bridge's job), and can give each beat of a one take its own RefMods (the job
  of H3 Forge — RefMods Per Beat). Strength, copies, retention and the per-beat choice all live here.
* Plain pictures, addressed as ``<Picture N>``, the way Long take's reference slots were.
* A one-line label per RefMod or picture (what it shows, in the words the shots should use), read by the writer.
* The start and end frame of the scene, read by Generate and by the writer.

Nothing is built or encoded here. The third-party packs are looked up by node name when the node runs, so the
cockpit still loads without them.
"""

import re

import nodes

NONE = "(none)"
PACK_PREFIX = "refpack: "
MOD_PREFIX = "refmod: "
REFERENCES_SUFFIX = ".references.safetensors"
ITEM_SLOTS = 6
PICTURE_SLOTS = 8
MAX_COPIES = 10
FIELD = re.compile(
    r"^\s*(integrated_multimodal_description|overall_soundscape|non_diegetic_music)\s*:\s*",
    re.MULTILINE,
)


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
        try:
            import folder_paths

            pack_files = list(folder_paths.get_filename_list("bexplains_refpacks_references"))
        except Exception:
            pack_files = []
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


def load_sets(files):
    """One merged RefPack set from saved set files, in order."""
    if not files:
        return None
    loader = node_class("BExplainsLoadRefPacksReferences", "ComfyUI-RefPacks")()
    sets = [loader.load(name)[0] for name in files]
    if len(sets) == 1:
        return sets[0]
    return node_class("BExplainsMergeRefPackBundles", "ComfyUI-RefPacks")().merge(
        *sets[:2], **{f"bundle_{n}": s for n, s in enumerate(sets[2:], 3)}
    )[0]


def describe_set(references):
    """Alias, role and slots of each group, in the order H3 numbers them (pictures, then videos, then audio)."""
    lines = []
    counters = {"image": 0, "video": 0, "audio": 0}
    labels = {"image": "Picture", "video": "Video", "audio": "Audio"}
    slots = {}
    for kind in ("image", "video", "audio"):
        for gi, group in enumerate(references.get("groups") or []):
            for entry in group.get("entries", []):
                if entry.get("kind") == kind:
                    counters[kind] += 1
                    slots.setdefault(gi, []).append(f"{labels[kind]} {counters[kind]}")
    for gi, group in enumerate(references.get("groups") or []):
        tag = (
            f"<{group['alias']}>"
            if group.get("alias")
            else f"<{str(group.get('role', '?')).title()} {group.get('role_id', '?')}>"
        )
        lines.append(
            f"  {tag} {group.get('role', '?')} '{group.get('name', '?')}': {', '.join(slots.get(gi, [])) or 'no media'}"
        )
    return lines


LABEL = re.compile(r"^\s*([^:]+?)\s*:\s*(.+?)\s*$")


def mod_key(name):
    """A RefMod's name as a label may write it: no folder, no extension, lower case."""
    stem = name.replace("\\", "/").rsplit("/", 1)[-1]
    return (stem.rsplit(".", 1)[0] if "." in stem else stem).strip().lower()


def parse_labels(text, mod_names, picture_count):
    """Label lines ('midnight: the black horse', 'Picture 2: Morgan, the young woman') → {'refmods': {name: label},
    'pictures': [label or '' per picture], 'unmatched': [line]}. A RefMod is matched by its file name without folder or
    extension, or by a part of it when only one RefMod has that part. A line that fits nothing is kept aside and shown,
    never an error."""
    refmods, pictures, unmatched = {}, [""] * picture_count, []
    keys = {name: mod_key(name) for name in mod_names}
    for line in (text or "").splitlines():
        if not line.strip():
            continue
        match = LABEL.match(line)
        if not match:
            unmatched.append(line.strip())
            continue
        key, label = match.group(1).strip().strip("<>").lower(), match.group(2)
        picture = re.fullmatch(r"picture\s*(\d+)", key)
        if picture and 1 <= int(picture.group(1)) <= picture_count:
            pictures[int(picture.group(1)) - 1] = label
            continue
        exact = [name for name, stem in keys.items() if stem == key]
        partial = [name for name, stem in keys.items() if key in stem]
        found = exact or (partial if len(partial) == 1 else [])
        if found:
            refmods[found[0]] = label
        else:
            unmatched.append(line.strip())
    return {"refmods": refmods, "pictures": pictures, "unmatched": unmatched}


def compile_refpack_prompt(core, references, composed):
    """A cockpit prompt (description, soundscape, music fields) as an H3 Ref2VA prompt for a RefPack set.

    The RefPacks compiler resolves the aliases in the description and writes subject_definitions, summary and
    retention_analysis from the set; the shot's own soundscape and music replace its placeholders."""
    parts = FIELD.split(composed)
    fields = {"integrated_multimodal_description": parts[0].strip()}
    for name, value in zip(parts[1::2], parts[2::2], strict=False):
        fields[name] = value.strip()
    description = fields.get("integrated_multimodal_description", "")
    if not description:
        raise ValueError("A shot with RefPack references needs a description.")
    compiled = core.assemble(references, description, "h3_video", allow_raw_prompt=False)[0]
    for name in ("overall_soundscape", "non_diegetic_music"):
        if fields.get(name):
            compiled = re.sub(
                rf"^{name}:\n.*?(?=\n\n[a-z_]+:\n|\Z)",
                lambda _, name=name: f"{name}:\n{fields[name]}",
                compiled,
                count=1,
                flags=re.MULTILINE | re.DOTALL,
            )
    return compiled


def refpacks_core():
    forge = nodes.NODE_CLASS_MAPPINGS.get("H3ForgeRefPackPipePrompt")
    if forge is None:
        raise RuntimeError(
            "RefPack references need ComfyUI-H3Forge (H3 Forge — RefPack Pipe Timeline Prompt)."
        )
    import sys

    refpacks = sys.modules[forge.__module__.rsplit(".", 1)[0] + ".refpacks"]
    return refpacks, refpacks.resolve_h3_refpacks_core()


def refpack_condition(text_encoder, references, compiled, seconds, width, height, frames):
    """One conditioning for the beats (one beat in a relay shot) against the set: no VAE calls."""
    refpacks, _ = refpacks_core()
    prompt = "\n|\n".join(text.replace("|", "\\|") for text in compiled)
    positive, latent, details = refpacks.encode_refpack_pipe_prompt(
        text_encoder,
        references,
        prompt,
        width,
        height,
        frames,
        segment_durations=",".join(str(s) for s in seconds) if len(compiled) > 1 else "",
        delimiter="|",
        allow_raw_prompt=True,
    )
    return positive, latent, details


class MMH3References:
    """The scene's cast: RefPack sets, RefMods and plain pictures, picked from what was built, on one node."""

    @classmethod
    def INPUT_TYPES(cls):
        choices = list_choices()
        items = {
            f"item_{n}": (
                choices,
                {
                    "tooltip": (
                        "A built RefPack set (name it by its alias in the shot boxes, e.g. <Chestnut>) or a RefMod (acts on the "
                        "model line; describe what it shows in the same words every shot)."
                    )
                },
            )
            for n in range(1, ITEM_SLOTS + 1)
        }
        return {
            "required": {
                "model": (
                    "MODEL",
                    {"tooltip": "The model line. RefMods picked here are attached to it."},
                ),
                **items,
                "refmod_strength": (
                    "FLOAT",
                    {
                        "default": 1.0,
                        "min": 0.0,
                        "max": 1.0,
                        "step": 0.01,
                        "tooltip": (
                            "Strength of every RefMod. 1.0 is full; lower blurs it. One copy at full strength tested best."
                        ),
                    },
                ),
                "refmod_copies": (
                    "INT",
                    {
                        "default": 1,
                        "min": 1,
                        "max": MAX_COPIES,
                        "tooltip": (
                            "Copies of each RefMod. Each copy costs its full tokens in every block."
                        ),
                    },
                ),
                "refmod_retention": (
                    "FLOAT",
                    {
                        "default": 1.0,
                        "min": 0.0,
                        "max": 1.0,
                        "step": 0.01,
                        "tooltip": (
                            "Bridge retention for every RefMod: 1.0 fully preserved (tested best), 0.7 partly, 0.4 attributes only."
                        ),
                    },
                ),
                "refmods_per_beat": (
                    "STRING",
                    {
                        "default": "",
                        "multiline": True,
                        "placeholder": (
                            "One take only: which RefMods each beat sees, e.g. midnight, chestnut | midnight, hall. Empty = all, every beat."
                        ),
                    },
                ),
                "labels": (
                    "STRING",
                    {
                        "default": "",
                        "multiline": True,
                        "placeholder": (
                            "What each RefMod and picture shows, one per line, in the words the shots should use:\n"
                            "midnight: a large black horse with a white blaze\nPicture 1: Morgan, a slight young woman (S1)"
                        ),
                        "tooltip": (
                            "Read by the prompt writer. A RefMod is named by its file name (or a unique part of it), a "
                            "picture as Picture N. A RefPack set needs no label: its aliases and names come with it."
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
                        {
                            "tooltip": (
                                f"A plain reference picture, <Picture {n}> in the shot boxes. Not together with RefPack sets."
                            )
                        },
                    )
                    for n in range(1, PICTURE_SLOTS + 1)
                },
            },
        }

    RETURN_TYPES = ("MODEL", "MMH3_REFERENCES", "STRING")
    RETURN_NAMES = ("model", "references", "preview")
    FUNCTION = "collect"
    CATEGORY = "MMH3/Cockpit"
    DESCRIPTION = (
        "The scene's cast. RefPack sets condition every shot, relay or one take, and are named by alias in "
        "the shot boxes. RefMods are attached to the model line here. Plain pictures are <Picture N>. "
        "Wire model on to Generate and Enhance, and references into Generate."
    )

    @classmethod
    def VALIDATE_INPUTS(cls, **kwargs):
        for name, value in kwargs.items():
            if re.fullmatch(r"item_\d+", name):
                try:
                    parse_choice(value)
                except ValueError as error:
                    return str(error)
        return True

    def collect(
        self,
        model,
        refmod_strength=1.0,
        refmod_copies=1,
        refmod_retention=1.0,
        refmods_per_beat="",
        labels="",
        start_frame=None,
        end_frame=None,
        **inputs,
    ):
        picked = [parse_choice(inputs.get(f"item_{n}")) for n in range(1, ITEM_SLOTS + 1)]
        set_files = list(dict.fromkeys(name for kind, name in picked if kind == "refpack"))
        mod_names = list(dict.fromkeys(name for kind, name in picked if kind == "refmod"))
        slots = [inputs.get(f"picture_{n}") for n in range(1, PICTURE_SLOTS + 1)]
        pictures = [image for image in slots if image is not None]
        if any(image is None for image in slots[: len(pictures)]):
            raise ValueError(
                "Connect pictures from picture_1 on without gaps; they are <Picture 1>, <Picture 2> and "
                "so on in that order."
            )
        if set_files and pictures:
            raise ValueError(
                "Use RefPack sets or plain pictures in one run, not both: the set numbers its own "
                "pictures. Build the pictures into a RefPack in the app instead."
            )
        lines = []
        set_lines = []
        references = load_sets(set_files)
        if references is not None:
            lines.append(f"RefPack sets: {', '.join(set_files)}. Name them in the shot boxes:")
            set_lines = describe_set(references)
            lines += set_lines
        if pictures:
            lines.append(f"Plain pictures: <Picture 1> to <Picture {len(pictures)}>.")
        if mod_names:
            loader = node_class("MiniMaxH3RefModsLoader", "ComfyUI-MiniMaxH3Mod")()
            kwargs = {}
            for n, name in enumerate(mod_names, 1):
                kwargs.update(
                    {
                        f"mod_{n}": name,
                        f"strength_{n}": float(refmod_strength),
                        f"copies_{n}": max(1, min(MAX_COPIES, int(refmod_copies))),
                    }
                )
            mods = loader.load(show_info=False, **kwargs)[0]
            bridge = node_class("MiniMaxH3RefModContinuumBridge", "ComfyUI-MiniMaxH3Mod")()
            model = bridge.arm(model, mods, True, float(refmod_retention))[0]
            beats = (refmods_per_beat or "").strip()
            if beats:
                per_beat = node_class("H3ForgeBeatRefMods", "ComfyUI-H3Forge")()
                model = per_beat.patch(model, mods, beats)[0]
            lines.append(
                f"RefMods on the model line: {', '.join(mod_names)} (strength {refmod_strength:g}, "
                f"{refmod_copies} cop{'y' if refmod_copies == 1 else 'ies'}, retention {refmod_retention:g}"
                + (f"; per beat: {beats}" if beats else "")
                + "). A RefMod has no alias: describe it in words."
            )
        named = parse_labels(labels, mod_names, len(pictures))
        for name in mod_names:
            if named["refmods"].get(name):
                lines.append(f"  {mod_key(name)}: {named['refmods'][name]}")
        for n, label in enumerate(named["pictures"], 1):
            if label:
                lines.append(f"  Picture {n}: {label}")
        if named["unmatched"]:
            lines.append(
                "Labels that name no picked RefMod or picture (ignored): "
                + "; ".join(named["unmatched"])
            )
        frames = [
            name
            for name, image in (("start frame", start_frame), ("end frame", end_frame))
            if image is not None
        ]
        if frames:
            lines.append(f"Scene {' and '.join(frames)} set here.")
        if not lines:
            lines.append("No references picked.")
        preview = "\n".join(lines)
        bundle = {
            "set": references,
            "set_files": set_files,
            "set_lines": set_lines,
            "pictures": pictures,
            "mods": mod_names,
            "labels": named,
            "start_frame": start_frame,
            "end_frame": end_frame,
            "preview": preview,
        }
        return {"ui": {"text": [preview]}, "result": (model, bundle, preview)}
