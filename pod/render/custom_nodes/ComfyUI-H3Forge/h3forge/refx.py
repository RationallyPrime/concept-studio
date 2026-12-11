# Modified for the ConceptStudio import. See H3FORGE-IMPORT.md.
"""List and route saved RefPack sets and RefMods without encoding them."""

from __future__ import annotations

import sys
from typing import Any

from . import refpack_set

NONE = "(none)"
PACK_PREFIX = "refpack: "
MOD_PREFIX = "refmod: "

MAX_COPIES = 10


def find_node(class_name: str):
    """Look a node class up in ComfyUI's registry; None when its pack is not installed."""
    comfy_nodes = sys.modules.get("nodes")
    return (getattr(comfy_nodes, "NODE_CLASS_MAPPINGS", None) or {}).get(class_name)


def require_node(class_name: str, pack: str):
    cls = find_node(class_name)
    if cls is None:
        raise RuntimeError(
            f"H3 Forge — RefX needs {pack} for this choice ({class_name} is not loaded). "
            "Install it and restart ComfyUI."
        )
    return cls


def list_choices(
    pack_files: list[str] | None = None, mod_names: list[str] | None = None
) -> list[str]:
    """The dropdown: saved RefPack sets, then saved RefMods, as the packs' loaders list them."""
    if pack_files is None:
        pack_files = refpack_set.list_sets()
    if mod_names is None:
        mod_names = []
        loader = find_node("MiniMaxH3RefModsLoader")
        if loader is not None:
            try:
                mod_names = list(loader.INPUT_TYPES()["required"]["mod_1"][0])
            except Exception:
                mod_names = []
    packs = sorted(f for f in pack_files if f.endswith(refpack_set.SUFFIX))
    mods = sorted(m for m in mod_names if m and m != NONE)
    return [NONE] + [PACK_PREFIX + f for f in packs] + [MOD_PREFIX + m for m in mods]


def parse_choice(choice: str | None) -> tuple[str, str]:
    """('refpack'|'refmod'|'none', name)."""
    if not choice or choice == NONE:
        return "none", ""
    if choice.startswith(PACK_PREFIX):
        return "refpack", choice[len(PACK_PREFIX) :]
    if choice.startswith(MOD_PREFIX):
        return "refmod", choice[len(MOD_PREFIX) :]
    raise ValueError(f"Unknown RefX choice '{choice}'.")


def clamp_copies(copies: int) -> int:
    return max(1, min(MAX_COPIES, int(copies)))


def with_strength_and_copies(mods: list, strength: float, copies: int) -> list:
    """Apply strength (multiplying each mod's own) and repeat the list ``copies`` times."""
    strength = float(strength)
    if not 0.0 <= strength <= 1.0:
        raise ValueError("RefMod strength must be between 0 and 1.")
    scaled = [(mod, float(s) * strength) for mod, s in mods] if strength != 1.0 else list(mods)
    return scaled * clamp_copies(copies)


def describe_references(references: dict[str, Any]) -> str:
    """Alias, role, picture count and the Picture slots of a loaded reference set."""
    groups = references.get("groups") or []
    lines = [f"RefPack set: {len(groups)} group{'s' if len(groups) != 1 else ''}"]
    labels = [[] for _ in groups]
    for index, _, _, label in refpack_set.reference_layout({"groups": groups}):
        labels[index].append(label[1:-1])
    for g, slots in zip(groups, labels, strict=True):
        kinds = g["entries"]
        who = g.get("alias") or g.get("name", "?")
        tag = f"<{g['alias']}>" if g.get("alias") else "(no alias; use the numbered tag)"
        lines.append(
            f"  {who}: {g.get('role', '?')}, {len(kinds)} item{'s' if len(kinds) != 1 else ''} "
            f"[{', '.join(slots) or 'none'}] address as {tag}"
        )
    if not groups:
        lines.append("  (empty)")
    lines.append(
        "Slots count in group order; check them against the RefPack Pipe Prompt's own preview."
    )
    return "\n".join(lines)


def describe_mods(name: str, mods: list, strength: float, copies: int) -> str:
    kinds = [getattr(m, "kind", "?") for m, _ in mods]
    tokens = sum(int(getattr(m, "token_count", 0) or 0) for m, _ in mods)
    head = f"RefMod '{name}': {len(mods)} component{'s' if len(mods) != 1 else ''}"
    detail = f"strength {strength:g}, {clamp_copies(copies)} cop{'y' if clamp_copies(copies) == 1 else 'ies'}"
    lines = [
        head
        + " ("
        + ", ".join(dict.fromkeys(kinds))
        + "), "
        + detail
        + (f", about {tokens} tokens" if tokens else "")
    ]
    lines.append(
        "A RefMod has no text addressing: describe it in the prompt in the same words every beat, "
        "and use a RefPack when anyone else shares the shot."
    )
    if float(strength) < 1.0:
        lines.append(
            "Strength below 1 blurs the reference toward a softened copy; one copy at full strength "
            "was the best in our tests."
        )
    return "\n".join(lines)
