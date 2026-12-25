"""Native Ref2VA speed recipes. Keep the INT8 base intact between queue requests."""

import hashlib
import json
import tempfile
from functools import cache
from pathlib import Path
from urllib.request import urlopen

import torch
import torch.nn.functional as F
from safetensors import safe_open
from torch import nn

ROOT = Path(__file__).resolve().parents[2]
PIKA = "Pika Flex 6-step"


@cache
def pika():
    graph = ROOT / "app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json"
    recipe = json.loads(graph.read_bytes())["choices"]["49"]["preset"][PIKA]
    manifest = (ROOT / "pod/images/render/weights.txt").read_text().splitlines()
    (row,) = [line.split("|") for line in manifest if line.startswith("pika|")]
    _, path, digest, source = row
    if (
        path != "loras/" + recipe["lora"]
        or (recipe["shift_video"], recipe["shift_audio"], recipe["strength"]) != (12, 3, 1)
        or (recipe["sampler"], recipe["scheduler"]) != ("lcm", "simple")
    ):
        raise ValueError("Pika recipe and native model disagree")
    return recipe, digest, "https://huggingface.co/" + source


def speed_adapter(speed):
    """Validate the connected preset before staging either encoder or transformer."""
    name = speed["preset"]
    steps = speed["preset.steps"]
    if type(steps) is not int or not 1 <= steps <= 30:
        raise ValueError("Expected 1 to 30 native sampling steps")
    if name == PIKA:
        recipe, digest, _ = pika()
        if any(
            speed.get("preset." + k) != v or isinstance(speed.get("preset." + k), bool)
            for k, v in recipe.items()
        ):
            raise ValueError("Use the exact Pika Flex 6-step recipe")
        return dict(name=PIKA, sha256=digest, strength=recipe["strength"], sigmas=recipe["sigmas"])
    if (
        name not in ("Full 30-step", "Custom")
        or (name == "Full 30-step" and steps != 30)
        or (speed["preset.sampler"], speed["preset.scheduler"])
        not in (("er_sde", "sgm_uniform"), ("euler", "simple"))
        or speed.get("preset.lora", "None") != "None"
        or speed.get("preset.sigmas", "")
        or speed.get("preset.shift_video", 12) != 12
        or speed.get("preset.shift_audio", 3) != 3
    ):
        raise ValueError("Expected Full 30-step, Custom without adapters, or Pika Flex 6-step")


@cache
def download_pika():
    """Read only the public release pin. Cache a path only after the streaming hash matches."""
    _, expected, url = pika()
    # This public file needs no token. Signed storage redirects receive no credentials.
    with tempfile.NamedTemporaryFile(prefix="pika-", suffix=".safetensors", delete=False) as out:
        path = Path(out.name)
        try:
            digest = hashlib.sha256()
            with urlopen(url, timeout=90) as response:
                while chunk := response.read(4 << 20):
                    digest.update(chunk)
                    out.write(chunk)
            if digest.hexdigest() != expected:
                raise ValueError("Pika Flex download differs from the pinned SHA-256")
        except BaseException:
            path.unlink(missing_ok=True)
            raise
    return path


class PikaProjection(nn.Module):
    """A BF16 low-rank update alongside each frozen projection, with alpha already baked in."""

    def __init__(self, base, down, up):
        super().__init__()
        self.base = base
        self.register_buffer("down", down)
        self.register_buffer("up", up)

    def forward(self, x):
        # The fc2 wrapper also makes Block.feedforward execute SwiGLU before
        # both branches. The packed-only fused path would expose pre-gate rows.
        return self.base(x).addmm_(F.linear(x, self.down), self.up.t())


def _targets(model):
    for branch in ("blocks", "token_refiner.blocks"):
        for index in range(len(model.get_submodule(branch))):
            for path in ("attn.qkv_proj", "attn.out_proj", "mlp.fc1", "mlp.fc2"):
                yield f"{branch}.{index}.{path}"


def _projections(model, source):
    keys = set(source.keys())
    updates = {}
    for name in _targets(model):
        base = model.get_submodule(name)
        a, b = (f"diffusion_model.{name}.lora_{side}.weight" for side in "AB")
        if not {a, b} <= keys:
            raise ValueError(f"Missing Pika Flex projection at {name}")
        keys.difference_update((a, b))
        down, up = source.get_tensor(a), source.get_tensor(b)
        rows, cols = base.weight.shape
        if (
            down.dtype != torch.bfloat16
            or up.dtype != torch.bfloat16
            or down.ndim != 2
            or not down.shape[0]
            or down.shape[1] != cols
            or up.shape != (rows, down.shape[0])
        ):
            raise ValueError(f"Invalid Pika Flex projection at {name}")
        updates[name] = PikaProjection(base, down.to(model.device), up.to(model.device))
    if keys:
        raise ValueError("Unexpected Pika Flex weights")
    return updates


def apply_speed(model, clip, files):
    """Swap only validated projections. A full take restores the exact packed modules."""
    requested = clip.get("speed_adapter")
    active = isinstance(model.blocks[0].attn.qkv_proj, PikaProjection)
    if not requested:
        if active:
            for name in _targets(model):
                model.set_submodule(name, model.get_submodule(name).base)
        return
    if active:
        clip["cache_hits"].append("pika")
        return
    if "pika" not in files:
        raise ValueError("Pika Flex needs the verified adapter on the native queue")
    with safe_open(files["pika"](), framework="pt") as source:
        updates = _projections(model, source)
    for name, projection in updates.items():
        model.set_submodule(name, projection)
