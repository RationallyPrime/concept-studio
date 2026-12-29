"""Run the upstream SolarRenderer BF16 control on the same retained full-scene inputs."""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import sys
import tempfile
import time
from pathlib import Path
from urllib.request import urlopen

if __name__ == "__main__" and "--help" in sys.argv:
    print(__doc__)
    sys.exit()

import solar_serverless as solar

ROOT = Path("/opt/solar")
REVISION = "1c04bcd7fe9c0a032ec0741f1721a526fbcfb9ed"
INVENTORY = "7d244f8c758efc24bfc7f77f090c343a856ec23f161585fb193bf08e6ee8f6fb"


def prepare(cache: Path, model: Path):
    """Relocate component paths in a job-local index. The cache stays read-only."""
    raw = (cache / "inventory.json").read_bytes()
    if hashlib.sha256(raw).hexdigest() != INVENTORY:
        raise ValueError("Unexpected SolarRenderer reference inventory.")
    for item in json.loads(raw):
        src = cache / item["path"]
        if src.stat().st_size != item["bytes"]:
            raise ValueError("Missing model shard.")
    model.mkdir()
    for folder in (
        "transformer_ref",
        "vae",
        "text_encoder",
        "tokenizer",
        "processor",
        "scheduler",
        "audio_scheduler",
        "audio_vae",
        "loras",
    ):
        (model / folder).symlink_to(cache / folder, target_is_directory=True)
    shutil.copyfile(cache / "model_index.json", model / "model_index.json")
    data = json.loads((cache / "modular_model_index.json").read_bytes())
    for component in data.values():
        if isinstance(component, list) and len(component) == 3 and isinstance(component[2], dict):
            component[2]["pretrained_model_name_or_path"] = str(model)
    (model / "modular_model_index.json").write_text(json.dumps(data))
    (model / "ref2va").mkdir()
    for name in ("transformer", "vae", "audio_vae", "processor", "tokenizer", "scheduler"):
        (model / "ref2va" / name).symlink_to(
            model / ("transformer_ref" if name == "transformer" else name)
        )


def render(root: Path, spec: dict, styled: bool):
    import conditions  # ty: ignore
    import render as upstream  # ty: ignore
    import torch

    src = root / "input"
    model = root / "model"
    silent = root / solar.SILENCE
    with urlopen(
        f"https://raw.githubusercontent.com/Enderfga/SolarRenderer/{solar.UPSTREAM}/assets/{solar.SILENCE}",
        timeout=30,
    ) as r:
        silent.write_bytes(r.read(102857))
    solar.worker.verify(silent, solar.SILENCE_SHA)
    upstream.SILENCE = silent
    prompt = conditions.assemble(
        dict(summary=spec["summary"], detailed_description=spec["description"]),
        "full" if styled else "structure",
        "scene_graybox",
    )
    device = "cuda:0"
    torch.cuda.reset_peak_memory_stats()
    started = time.monotonic()
    encoder = upstream.load_encoder(str(model), device)
    sample = upstream.sample_of(
        "scene", prompt, str(src / "structure.mp4"), str(src / "first.png") if styled else None
    )
    encoded = str(root / "member.safetensors")
    upstream.encode_sample(encoder, sample, encoded, spec["frames"])
    del encoder
    upstream.free_cuda()
    prepared = time.monotonic()
    renderer = upstream.load_renderer(
        str(model),
        str(model / "loras/solarrenderer_control_lora.safetensors"),
        str(model / "loras/solarrenderer_4step_lora.safetensors"),
        device,
    )
    loaded = time.monotonic()
    movie = root / "shot_0001.mp4"
    seconds = upstream.render_member(
        renderer, encoded, str(movie), seed=spec["seed"], forwards=4, keep=spec["frames"]
    )
    torch.cuda.synchronize()
    return movie, dict(
        gpu=torch.cuda.get_device_name(),
        allocated_bytes=torch.cuda.max_memory_allocated(),
        reserved_bytes=torch.cuda.max_memory_reserved(),
        encode_s=prepared - started,
        load_s=loaded - prepared,
        sample_s=seconds,
        render_s=time.monotonic() - started,
    )


def handler(job: dict):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        payload = job["input"]
        spec = payload["graph"]
        if (spec["width"], spec["height"], spec["frames"]) != (1344, 768, 158):
            raise ValueError("The reference uses a 158-frame landscape shot at 1344 by 768.")
        yield {"phase": "staging"}
        solar.stage(payload, root, "short")
        prepare(
            solar.worker.CACHE
            / "models--RationallyPrime--h3-solar-short-bf16"
            / "snapshots"
            / REVISION,
            root / "model",
        )
        yield {"phase": "rendering"}
        movie, stats = render(root, spec, "first.png" in payload["assets"])
        yield from solar.worker.stream(movie)
        yield {"stats": stats}


if __name__ == "__main__":
    import runpod  # ty: ignore

    sys.path[:0] = [str(ROOT / "scripts"), str(ROOT / "skills/solarrenderer-caption")]
    os.environ["IMAGEIO_FFMPEG_EXE"] = shutil.which("ffmpeg") or "ffmpeg"
    runpod.serverless.start({"handler": handler, "return_aggregate_stream": False})
