#!/usr/bin/env python3
"""Runpod serverless worker: build one RefPack from media sent inline with the job.

    python refpack_serverless.py          # inside the refpack-serverless image (runpod.serverless.start)

The job's ``input`` is ``{"manifest": {...}, "files": {"s0001.png": "<base64>", ...}}``: the same
``manifest.json`` and staged media the pod's build-reference-asset service receives. The build itself is
``build_reference_asset.build_reference_asset``, unchanged, so a pack built here is the pack the pod builds.
Every file the build wrote streams back raw-DEFLATE compressed (a pack is mostly float32 pixels, which shrink
about ninefold) in base64 parts, then one item lists each file's path, size, SHA-256 and encoding.

The two H3 VAEs come from the Hugging Face cache Runpod mounts for the endpoint's model reference
(``H3_VAE_REPO`` at ``H3_VAE_REVISION``); they are linked into the workspace where ``h3_recipe`` looks for
them, so nothing is downloaded. Loaded VAEs stay in memory for the worker's next job.

Stdlib-only at import time, so the tests run without torch or the runpod SDK.
"""

from __future__ import annotations

import argparse
import base64
import binascii
import hashlib
import os
import re
import runpy
import sys
import tempfile
import time
import zlib
from collections.abc import Callable, Iterator
from pathlib import Path
from typing import Any

SCRIPTS = Path(__file__).resolve().parent
VAE_REPO = os.environ.get("H3_VAE_REPO", "RationallyPrime/MiniMax-H3-VAE")
VAE_REVISION = os.environ.get("H3_VAE_REVISION", "435c0e192d36bd689a311f55bfb9092197d4e7bb")
VAE_ROOT = "models/h3-bf16-quality"  # where h3_recipe.download_vaes looks first
# A built pack (tens of MB) is far past the 10 MB /run result cap, so it streams back. Runpod caps one
# streamed item at 1 MB; 512 KiB of bytes is about 700 KB of base64 plus its JSON envelope.
CHUNK_BYTES = int(os.environ.get("REFPACK_CHUNK_BYTES", str(512 * 1024)))
SAFE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")

_loaded_vaes: dict[str, Any] = {}  # "video" / "audio" -> a VAE already on the GPU


def say(message: str) -> None:
    print(f"[refpack-serverless] {message}", flush=True)


def cached_vae_files(cache_lookup: Callable[..., str] | None = None) -> dict[str, Path]:
    """The two VAE files from the endpoint's Hugging Face cache, keyed like h3_recipe's ASSETS."""
    recipe = runpy.run_path(str(SCRIPTS / "h3_recipe.py"))
    assets = recipe["ASSETS"]
    if cache_lookup is None:
        from huggingface_hub import hf_hub_download

        def cache_lookup(**kwargs: Any) -> str:
            return hf_hub_download(local_files_only=True, **kwargs)

    found: dict[str, Path] = {}
    for key in ("video_vae_path", "audio_vae_path"):
        filename = assets[key]
        try:
            found[filename] = Path(
                cache_lookup(repo_id=VAE_REPO, filename=filename, revision=VAE_REVISION)
            )
        except Exception as error:  # an endpoint without the model reference, or a local run
            say(
                f"{filename} is not in the model cache ({type(error).__name__}); the build will download it"
            )
    return found


def link_cached_vaes(workspace: Path, files: dict[str, Path]) -> None:
    """Place cached VAEs where h3_recipe.download_vaes reuses them instead of downloading."""
    for filename, source in files.items():
        target = workspace / VAE_ROOT / filename
        target.parent.mkdir(parents=True, exist_ok=True)
        if not target.exists():
            target.symlink_to(source)


def remembered_vaes(load: Callable[..., tuple[Any, Any]]) -> Callable[..., tuple[Any, Any]]:
    """Wrap a VAE loader so a warm worker loads each VAE once and keeps it for later jobs."""

    def factory(workspace: Path, *, need_video: bool, need_audio: bool, device: str, **kwargs: Any):
        load_video = need_video and "video" not in _loaded_vaes
        load_audio = need_audio and "audio" not in _loaded_vaes
        if load_video or load_audio:
            video, audio = load(
                workspace, need_video=load_video, need_audio=load_audio, device=device, **kwargs
            )
            if load_video:
                _loaded_vaes["video"] = video
            if load_audio:
                _loaded_vaes["audio"] = audio
        return (
            _loaded_vaes["video"] if need_video else None,
            _loaded_vaes["audio"] if need_audio else None,
        )

    return factory


def stage_job(job_input: Any, run_dir: Path) -> None:
    """Write manifest.json and the media into ``run_dir/inputs``, refusing anything the manifest does not name."""
    import json

    if not isinstance(job_input, dict):
        raise ValueError("The job input must be an object with manifest and files.")
    manifest = job_input.get("manifest")
    files = job_input.get("files")
    if not isinstance(manifest, dict) or not isinstance(files, dict):
        raise ValueError("The job input needs a manifest object and a files object.")
    sources = manifest.get("sources")
    if not isinstance(sources, list) or not sources:
        raise ValueError("The manifest lists no sources.")
    named = {source.get("filename") for source in sources if isinstance(source, dict)}
    if set(files) != named:
        raise ValueError("The files sent do not match the sources the manifest names.")
    inputs = run_dir / "inputs"
    inputs.mkdir(parents=True)
    for name, encoded in files.items():
        if not isinstance(name, str) or not SAFE_NAME.match(name) or name == "manifest.json":
            raise ValueError(f"Invalid staged file name: {name!r}")
        if not isinstance(encoded, str):
            raise ValueError(f"{name} is not base64 text.")
        try:
            (inputs / name).write_bytes(base64.b64decode(encoded, validate=True))
        except binascii.Error as error:
            raise ValueError(f"{name} is not valid base64.") from error
    (inputs / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
    (run_dir / "output").mkdir()


def deflated(data: bytes) -> bytes:
    """Raw DEFLATE (RFC 1951, no zlib header): what Apple's Compression framework calls zlib."""
    packer = zlib.compressobj(6, zlib.DEFLATED, -15)
    return packer.compress(data) + packer.flush()


def stream_output(run_dir: Path) -> Iterator[dict[str, Any]]:
    """Every file the build wrote, deflated, as base64 chunks; the closing item lists each file's size and
    SHA-256 before compression."""
    output = run_dir / "output"
    paths = sorted(p for p in output.rglob("*") if p.is_file())
    if not any(p.relative_to(output).as_posix() == "receipt.json" for p in paths):
        raise RuntimeError("The build wrote no receipt.json.")
    listed = []
    for path in paths:
        data = path.read_bytes()
        name = path.relative_to(output).as_posix()
        packed = deflated(data)
        chunks = max(1, -(-len(packed) // CHUNK_BYTES))
        for index in range(chunks):
            piece = packed[index * CHUNK_BYTES : (index + 1) * CHUNK_BYTES]
            yield {
                "path": name,
                "chunk": index,
                "chunks": chunks,
                "data": base64.b64encode(piece).decode("ascii"),
            }
        listed.append(
            {
                "path": name,
                "size": len(data),
                "sha256": hashlib.sha256(data).hexdigest(),
                "encoding": "deflate",
            }
        )
    yield {"files": listed}


def gpu_stats() -> dict[str, Any]:
    """The GPU and its peak memory for this job, for measuring which cards the endpoint should use."""
    try:
        import torch
    except ImportError:
        return {}
    if not torch.cuda.is_available():
        return {}
    peak = torch.cuda.max_memory_allocated() / 2**30
    torch.cuda.reset_peak_memory_stats()
    return {"gpu": torch.cuda.get_device_name(0), "peak_vram_gb": round(peak, 2)}


def handler(
    job: dict[str, Any], *, build: Callable[..., Any] | None = None, vae_files=None
) -> Iterator[dict[str, Any]]:
    """Streams the built files back (see stream_output), then the build's stats; a refusal is one error item."""
    builder = runpy.run_path(str(SCRIPTS / "build_reference_asset.py"))
    build = build or builder["build_reference_asset"]
    with tempfile.TemporaryDirectory(prefix="refpack-") as scratch:
        root = Path(scratch)
        run_dir = root / "run"
        workspace = root / "workspace"
        started = time.monotonic()
        warm = bool(_loaded_vaes)
        # A stopped or failed build never reaches the final memory report.
        if gpu := gpu_stats().get("gpu"):
            yield {"stats": {"gpu": gpu}}
        try:
            stage_job(job.get("input"), run_dir)
            link_cached_vaes(workspace, cached_vae_files() if vae_files is None else vae_files)
            build(run_dir, workspace=workspace, vae_factory=remembered_vaes(builder["load_vaes"]))
        except ValueError as error:
            say(f"refused: {error}")
            yield {"error": str(error)}
            return
        stats = {"seconds": round(time.monotonic() - started, 2), "warm": warm, **gpu_stats()}
        say(f"built in {stats}")
        yield from stream_output(run_dir)
        yield {"stats": stats}


def check() -> int:
    """Image build check: the build script, the recipe and the SDK load without a GPU or the weights."""
    import runpod  # ty: ignore  # runpod is only in the worker image

    builder = runpy.run_path(str(SCRIPTS / "build_reference_asset.py"))
    assets = runpy.run_path(str(SCRIPTS / "h3_recipe.py"))["ASSETS"]
    assert callable(builder["build_reference_asset"]) and callable(builder["load_vaes"])
    say(
        f"ready: runpod {runpod.__version__}, VAEs {assets['video_vae_path']}, {assets['audio_vae_path']}"
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="refpack_serverless.py",
        description="Runpod serverless worker: build one RefPack from media sent inline with the job.",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="verify the build script, recipe, and runpod SDK without a GPU",
    )
    return parser


def main(argv: list[str]) -> int:
    if any(arg in ("-h", "--help") for arg in argv):
        build_parser().print_help()
        return 0
    if argv == ["--check"]:
        return check()
    import runpod  # ty: ignore  # runpod is only in the worker image

    # The stream is the result; aggregating it would hit the 10 MB result cap again.
    runpod.serverless.start({"handler": handler, "return_aggregate_stream": False})
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
