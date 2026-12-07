"""The H3 container metadata and receipt records written by the real and CPU fixture builders."""

from __future__ import annotations

from typing import Any

REFPACK_META_KEY = "bexplains_refpack"
REFMOD_META_KEY = "refmod_meta"


def refpack(name: str, encoder_class: str, entries: list[dict[str, Any]]) -> dict[str, Any]:
    return {
        "format": "bexplains.refpack",
        "version": 1,
        "name": name,
        "target": "h3" if all(e["kind"] == "image" for e in entries) else "h3_video",
        "source_target": "h3_video",
        "encoder_class": encoder_class,
        "entries": entries,
    }


def refmod(name: str, members: list[dict[str, Any]]) -> dict[str, Any]:
    return {"_format_version": 5, "kind": "bundle", "name": name, "members": members}


def source_record(source: dict[str, Any], digest: str, masked: bool) -> dict[str, Any]:
    return {
        "filename": source["filename"],
        "original_name": source.get("original_name") or source["filename"],
        "kind": source["kind"],
        "masked": masked,
        "sha256": digest,
        "refpack_width": None,
        "refpack_height": None,
        "refpack_frames": None,
        "refpack_latent_shape": None,
        "refmod_latent_shape": None,
        "duration_seconds": None,
        "sample_rate": None,
        "tokens_refpack": 0,
        "tokens_refmod": 0,
    }


def artifact(
    kind: str, path: str, header: dict[str, Any], tokens: int, size: int, digest: str
) -> dict[str, Any]:
    if kind == "refmod":
        format_name, version, target = "minimax_h3_refmod", header["_format_version"], "minimax-h3"
        entries = header["members"]
    else:
        format_name, version, target = header["format"], header["version"], header["target"]
        entries = header["entries"]
    print(f"[refasset] wrote {path} ({tokens} tokens, {size} bytes)", flush=True)
    return {
        "kind": kind,
        "path": path,
        "format": format_name,
        "format_version": version,
        "target": target,
        "entry_count": len(entries),
        "entry_kinds": [e["kind"] for e in entries],
        "tokens": tokens,
        "size_bytes": size,
        "sha256": digest,
    }


if __name__ == "__main__":
    import argparse

    argparse.ArgumentParser(description=__doc__).parse_args()
