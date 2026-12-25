"""Single-take, untimed Comfy / native parity probes. All files are private."""

import json
import math
from pathlib import Path

import torch
from safetensors.torch import load_file, save_file

# One-based, including both possible boundaries at Sol's 20% threshold.
PROBES = (1, 6, 7, 8, 15, 30)


def metrics(reference, actual):
    """Relative to the saved reference, reducing large decoded movies in chunks."""
    if reference.shape != actual.shape:
        raise ValueError(
            f"Tensor shape mismatch: {tuple(reference.shape)} vs {tuple(actual.shape)}"
        )
    error = left = right = dot = 0.0
    for a, b in zip(
        reference.flatten().split(1 << 20), actual.flatten().split(1 << 20), strict=True
    ):
        a, b = a.double(), b.double()
        left += torch.dot(a, a).item()
        right += torch.dot(b, b).item()
        dot += torch.dot(a, b).item()
        delta = a - b
        error += torch.dot(delta, delta).item()
    if not math.isfinite(error):
        raise ValueError("Non-finite tensor in parity comparison")
    return {
        "relative_l2": math.sqrt(error / left) if left else (None if right else 0.0),
        "cosine": dot / math.sqrt(left * right) if left and right else None,
    }


class Parity:
    """Keep exact RNG verification, forced replay and common-input probes separate."""

    def __init__(self, directory, mode="capture"):
        self.directory = Path(directory)
        self.mode = mode
        self.draws = []
        self.video_elements = 0
        self.measured = {}
        self.seen = set()
        self.pending_heads = {}
        self.manifest = self.directory / "trace.json"
        if mode == "capture":
            self.directory.mkdir(mode=0o700, parents=True)
        elif mode in ("compare", "replay", "denoiser", "decode", "noise"):
            self.reference = json.loads(self.manifest.read_text())
            if mode != "decode" and (
                self.reference["torch"] != torch.__version__
                or self.reference["cuda"] != torch.version.cuda
            ):
                raise ValueError("Parity requires the same PyTorch and CUDA build")
        else:
            raise ValueError(f"Unknown parity mode {mode}")

    def load(self, name):
        return load_file(self.directory / f"{name}.safetensors")["value"]

    def _save(self, name, x):
        save_file({"value": x.detach().cpu().contiguous()}, self.directory / f"{name}.safetensors")

    def noise(self, name, value, seed):
        """Compare unpermuted draws *before* packing, preserving generator identity and order."""
        device = value.device
        entry = dict(name=name, seed=seed, device=device.type)
        if device.type == "cuda":
            entry["card"] = torch.cuda.get_device_name(device)
        index = len(self.draws)
        key = f"noise_{name}"
        if self.mode == "capture":
            self._save(key, value)
        else:
            expected = self.reference["draws"][index : index + 1]
            if expected != [entry]:
                raise ValueError(
                    f"Noise mismatch at draw {index + 1}: expected {expected}, got {entry}"
                )
            saved = self.load(key)
            if saved.shape != value.shape or saved.dtype != value.dtype:
                raise ValueError(f"Noise shape or dtype mismatch at {name}")
            if self.mode == "replay":
                value = saved.to(device)
            elif not torch.equal(saved, actual := value.cpu()):
                stream = ""
                if name.startswith("er_sde_"):
                    # Comfy packs native video memory before native audio memory.
                    n = self.video_elements
                    stream = " audio" if torch.equal(saved[..., :n], actual[..., :n]) else " video"
                raise ValueError(f"Noise mismatch at {name}{stream} (draw {index + 1})")
        if name == "initial_video":
            self.video_elements = value.numel()
        self.draws.append(entry)
        return value

    def tensor(self, name, value):
        if name in self.seen:
            raise ValueError(f"Repeated parity tensor {name}. Expected one take")
        self.seen.add(name)
        if self.mode == "capture":
            self._save(name, value)
        else:
            saved = self.load(name)
            actual = value.detach().cpu()
            if name in ("text", "negative"):
                # Comfy casts Qwen features to the DiT dtype at the refiner boundary.
                actual = actual.to(saved.dtype)
            self.measured[name] = metrics(saved, actual)
            if self.mode == "denoiser" and (
                name in ("text", "negative") or name.startswith("reference_")
            ):
                return saved.to(value.device)
        return value

    def conditioning(self, state):
        state.set("prompt_embeds", self.tensor("text", state.prompt_embeds))
        if state.get("negative_embeds") is not None:
            state.set("negative_embeds", self.tensor("negative", state.negative_embeds))
        for kind, latents in (
            ("video", state.condition_latents),
            ("audio", state.audio_condition_latents),
        ):
            for i, latent in enumerate(latents, 1):
                latents[i - 1] = self.tensor(f"reference_{kind}_{i}", latent)

    def inputs(self, step, timestep, video, audio):
        # Sol reuses per-layer statistics from the preceding forward. Restore
        # the whole trajectory even when only a subset of heads is measured.
        clock = f"timestep_{step}"
        if self.mode == "capture":
            self._save(clock, timestep)
        elif not torch.equal(self.load(clock), timestep.cpu()):
            raise ValueError(f"Timestep mismatch at step {step}")
        for kind, target in (("video", video), ("audio", audio)):
            key = f"input_{kind}_{step}"
            if self.mode == "capture":
                self._save(key, target)
            elif self.mode == "denoiser":
                saved = self.load(key)
                if saved.shape != target.shape or saved.dtype != target.dtype:
                    raise ValueError(f"Denoiser input mismatch at {key}")
                target.copy_(saved)

    def outputs(self, step, video, audio):
        if step not in PROBES:
            return
        for name, value in (("video", video), ("audio", audio)):
            key = f"raw_{name}_{step}"
            if self.mode == "capture":
                self.tensor(key, value)
            elif self.mode == "denoiser":
                # A late generator mismatch invalidates *all* output comparisons.
                self.pending_heads[key] = value.detach().to("cpu", copy=True)

    def finish(self):
        """Only a completed capture is usable. Report forced runs separately from exact draws."""
        if self.mode == "capture":
            result = dict(
                torch=torch.__version__,
                cuda=torch.version.cuda,
                draws=self.draws,
                tensors=sorted(self.seen),
            )
            self.manifest.write_text(json.dumps(result, indent=2))
        else:
            if self.mode != "decode" and self.draws != self.reference["draws"]:
                missing = self.reference["draws"][len(self.draws)]
                raise ValueError(f"Missing noise draw {missing}")
            for name, value in self.pending_heads.items():
                self.tensor(name, value)
            self.pending_heads.clear()
            required = set(self.reference["tensors"])
            if self.mode == "noise":
                required = set()
            elif self.mode == "decode":
                required = {"decoded_video", "decoded_audio"}
            elif self.mode != "denoiser":
                required = {name for name in required if not name.startswith("raw_")}
            if required != self.seen:
                raise ValueError(f"Parity coverage mismatch: {sorted(required ^ self.seen)}")
        report = dict(
            mode=self.mode,
            draws=len(self.draws),
            verified_draws=self.mode in ("noise", "compare", "denoiser") and bool(self.draws),
            metrics=self.measured,
        )
        if self.mode == "denoiser":
            raw = [v["relative_l2"] for k, v in self.measured.items() if k.startswith("raw_")]
            report["within_0.5_percent"] = bool(raw) and all(
                value is not None and value <= 0.005 for value in raw
            )
        return report
