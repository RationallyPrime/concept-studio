"""One native H3 Ref2VA take on a RunPod queue worker, with a pinned model mount."""

import base64
import hashlib
import json
import os
import re
import shutil
import tempfile
import threading
import time
import zlib
from pathlib import Path

import torch

from pod.scripts import render_serverless as transport

from . import h3_conditioning
from .h3_components import load_tokenizer
from .h3_int8 import Worker, hardware, read_job
from .h3_quant import check_mount
from .h3_workloads import node

# All roles use the same logical model version for conditioning, even on separate mounts.
REPO = "RationallyPrime/h3-native-ref2va-v2-int8"
REVISION = "7d5c0838587ae55d44e61c91244103015f81550e"
INVENTORY = "254bd975aead057003f5ce3bdfd19520e3d955e078d4f449042de594d2384770"


def snapshot(role):
    if role == "combined":
        return REPO, REVISION, INVENTORY
    if role == "encoder":
        return (
            "RationallyPrime/h3-native-qwen-encoder-nvfp4",
            "af6abeda1bd54b2711925ac7585406d89c3965f1",
            "e34c04a4a6224695036488f0db3278f76ddc2d5b0537c39852803a9a5fd74f28",
        )
    if role == "renderer":
        return (
            "RationallyPrime/h3-native-ref2va-v2-renderer-int8",
            "d877fbd39f3897c3f05aa0f573a7913358cc2ce6",
            "3ae95ce9d9f28cf3570fb208b43e4c5771cd07b753f3d8d55176e450b63d1f97",
        )
    raise ValueError("Unknown native H3 worker role")


def mounted_files(cache, role="combined"):
    repo, revision, expected = snapshot(role)
    root = cache / ("models--" + repo.replace("/", "--")) / "snapshots" / revision
    inventory = root / "inventory.json"
    if not inventory.is_file():
        raise ValueError("The pinned native H3 snapshot is not mounted")
    if hashlib.sha256(inventory.read_bytes()).hexdigest() != expected:
        raise ValueError("Unexpected native H3 inventory")
    return check_mount(root, revision, worker=role, check_headers=False)


def stage(graph, assets, root):
    if (
        node(graph, "MMH3References") is not graph["192"]["inputs"]
        or node(graph, "MMH3LongTake")["continuity"] != "one take"
        or "81" in graph
        or transport.is_post(graph)
    ):
        raise ValueError("Expected one native Ref2VA take")
    # Only allow picture links to staged media. Other graph nodes are never executed.
    for key, link in graph["192"]["inputs"].items():
        if key.startswith("picture_") and link[0] not in {"88", "90", "92", "94", "96", "98"}:
            raise ValueError("Unstaged image link")
    for name, asset in assets.items():
        if "zlib" in asset:
            if not name.endswith(".references.safetensors") or set(asset) != {
                "zlib",
                "sha256",
                "bytes",
            }:
                raise ValueError("Only inline RefPacks can be compressed")
            size = asset["bytes"]
            if type(size) is not int or not 0 < size <= 64 << 20:
                raise ValueError("Invalid inline RefPack size")
            decoder = zlib.decompressobj()
            try:
                raw = decoder.decompress(base64.b64decode(asset["zlib"], validate=True), size + 1)
            except zlib.error as exc:
                raise ValueError("Invalid compressed RefPack") from exc
            if not decoder.eof or decoder.unused_data or len(raw) != size:
                raise ValueError("Invalid compressed RefPack")
            assets[name] = {
                "data": base64.b64encode(raw).decode("ascii"),
                "sha256": asset["sha256"],
                "bytes": size,
            }
    transport.stage_inputs(graph, assets, root)


def prepare(payload, root, tokenizer, *, role="combined"):
    if (role == "renderer") != ("conditioning" in payload):
        raise ValueError("Only the split renderer requires a conditioning file")
    graph = payload["graph"]
    if payload.keys() - {
        "graph",
        "assets",
        "reuse",
        "retain_latent",
        "conditioning",
        "conditioning_upload",
    }:
        raise ValueError("Unsupported native request fields")
    if "conditioning_upload" in payload:
        if role == "renderer":
            raise ValueError("The renderer cannot upload conditioning")
        h3_conditioning.validate_ticket(payload["conditioning_upload"])
    retain = payload.get("retain_latent", False)
    if type(retain) is not bool:
        raise ValueError("Expected a boolean retain_latent")
    # The retained archive records RefPack sets, but strips plain picture links.
    if (retain or role != "combined") and any(
        key.startswith("picture_") for key in graph["192"]["inputs"]
    ):
        raise ValueError(
            "Use RefPacks instead of plain pictures for split workers or retained takes"
        )
    groups = node(graph, "MMH3VRAMProfile")["profile.attention_head_chunks"]
    if type(groups) is not int or groups not in (1, 8):
        raise ValueError("Choose one or eight attention groups for native DeCo")
    stage(graph, dict(payload.get("assets", {})), root)
    request = root / "request.json"
    request.write_text(json.dumps(graph))
    state, clip = read_job(request, tokenizer, root / "models/refpacks/references", root / "input")
    if clip["source_guidance"]["sparse_attention"] != "sol-attn":
        raise ValueError("Native production takes require Sol attention")
    if retain and role != "encoder":
        packs = [
            v.removeprefix("refpack: ")
            for k, v in sorted(graph["192"]["inputs"].items())
            if k.startswith("item_") and v != "(none)"
        ]
        clip["take"] = dict(refpack_sets=list(dict.fromkeys(packs)), references=[], beats=[])
    return state, clip


# RunPod hands each streamed piece over once, so one dropped reply loses it. Keep the last takes to send again.
KEPT = Path(tempfile.gettempdir()) / "native-h3-delivered"
KEEP = 3


def keep(job_id, movie, latent, notes):
    """Move a finished take out of the job's folder. Returns its new paths."""
    folder = KEPT / job_id
    shutil.rmtree(folder, ignore_errors=True)  # RunPod can retry a job on the same worker.
    folder.mkdir(parents=True)
    files = [Path(shutil.move(path, folder)) if path else None for path in (movie, latent)]
    (folder / "notes.json").write_text(json.dumps(notes))
    for old in sorted(KEPT.iterdir(), key=lambda p: p.stat().st_mtime)[:-KEEP]:
        shutil.rmtree(old)
    return files


def resend(job_id):
    folder = KEPT / job_id
    if not re.fullmatch(r"[\w-]+", job_id) or not folder.is_dir():
        raise ValueError("This worker no longer has that take")
    latent = folder / "source.h3latent"
    yield from transport.stream(next(folder.glob("*.mp4")), latent if latent.exists() else None)
    yield from json.loads((folder / "notes.json").read_text())


def handler(job, worker, card):
    start = time.monotonic()
    payload = job["input"]
    if "resend" in payload:
        yield from resend(payload["resend"])
        return
    yield {"phase": "staging"}
    notes = []
    with tempfile.TemporaryDirectory(prefix="native-h3-") as tmp:
        root = Path(tmp)
        role = worker.role
        state, clip = prepare(payload, root, worker.tokenizer, role=role)
        if role != "combined" or "conditioning_upload" in payload:
            key = h3_conditioning.binding(payload, REVISION)
            if role == "renderer":
                h3_conditioning.restore(
                    root, payload["conditioning"], key, state, clip, worker.tokenizer, worker.device
                )
        directory = root / "render"
        current = "setup"
        peaks = {}
        done = threading.Event()

        def monitor():
            while not done.is_set():
                free, total = torch.cuda.mem_get_info(0)
                peaks[current] = max(peaks.get(current, 0), total - free)
                done.wait(0.1)

        def progress(name, index=None):
            nonlocal current
            current = name

        yield {
            "phase": "rendering",
            "bundles": [a["sha256"] for a in payload.get("assets", {}).values() if "layout" in a],
        }
        staged = time.monotonic()
        deadline = start + int(os.getenv("RENDER_TIMEOUT_SECONDS", "1100"))
        tracker = threading.Thread(target=monitor, daemon=True)
        tracker.start()
        try:
            worker.run(
                state,
                clip,
                directory,
                progress=progress,
                cancelled=lambda: time.monotonic() > deadline,
                reuse=payload.get("reuse", False),
            )
        finally:
            done.set()
            tracker.join()
        rendered = time.monotonic()
        if role == "encoder":
            output = directory / h3_conditioning.FILENAME
            h3_conditioning.save(output, state, key)
            if "conditioning_upload" in payload:
                yield {"uploaded": h3_conditioning.upload(output, payload["conditioning_upload"])}
            else:
                yield from transport.stream(output)
        else:
            if "conditioning_upload" in payload:
                # A slow start can outlive the short ticket. Keep the paid movie.
                try:
                    output = directory / h3_conditioning.FILENAME
                    h3_conditioning.save(output, state, key)
                    receipt = h3_conditioning.upload(output, payload["conditioning_upload"])
                except (RuntimeError, ValueError, OSError):
                    yield {"conditioning_unavailable": True}
                else:
                    notes.append({"uploaded": receipt})
                    yield notes[0]
            movie = directory / clip["video"]
            latent = (
                transport.retain_latent(movie, payload["graph"])
                if payload.get("retain_latent")
                else None
            )
            movie, latent = keep(job["id"], movie, latent, notes)
            yield from transport.stream(movie, latent)
        fields = (
            "frames",
            "width",
            "height",
            "pictures",
            "attention",
            "text_attention",
            "text_projection",
            "text_projection_calls",
            "stages",
            "step_times",
            "steps",
            "sampler",
            "scheduler",
            "speed_adapter",
            "residency",
            "reuse",
            "cache_hits",
            "host_memory",
        )
        stats = {
            "stats": {
                "stage_s": staged - start,
                "render_s": rendered - staged,
                "stream_s": time.monotonic() - rendered,
                "native": dict(
                    card=card,
                    role=role,
                    revision=REVISION,
                    cache_revision=snapshot(role)[1],
                    device_peak_bytes=peaks,
                    **{k: clip[k] for k in fields if k in clip},
                ),
            }
        }
        if role != "encoder":
            (KEPT / job["id"] / "notes.json").write_text(json.dumps([*notes, stats]))
        yield stats


def main():
    import runpod

    role = os.getenv("H3_ROLE", "combined")
    card = hardware(encoder=role == "encoder")
    if role != "encoder" and "5090" not in card["card"]:
        raise RuntimeError("The 5090 endpoint received another GPU")
    files = mounted_files(transport.CACHE, role)
    if role != "encoder":
        from .h3_speed import download_pika

        files["pika"] = download_pika
    tokenizer = load_tokenizer(Path("/opt/native/tokenizer"))
    worker = Worker(
        files, tokenizer, torch.device("cuda"), resident=role != "combined", dense="deco", role=role
    )

    def serve(job):
        yield from handler(job, worker, card)

    runpod.serverless.start({"handler": serve, "return_aggregate_stream": False})


if __name__ == "__main__":
    main()
