#!/usr/bin/env python3
"""Generate real, matched base/LoRA pairs through the pinned trainer's inference code.

The agent writes generation.json after validating the source checkpoint. Outputs and the
incremental comparison.json manifest live in this generation run's output directory, so
the existing authenticated files/download endpoints serve them. No listener is added.
Which models can be compared, and how, comes from the model table (model_table.py): a row
names a generator hook. ``aitoolkit_image`` uses ai-toolkit's StableDiffusion/GenerateImageConfig
with the row's model settings (FLUX is one such row); ``aitoolkit_arch_image`` uses the model class
ai-toolkit registers for the row's ``arch`` with the trained LoRA bound as a network (Z-Image is one
such row); ``minimax_h3`` uses H3's registered model and the trained LoRASpecialNetwork recipe;
``ltx_one_stage`` uses LTX's official one-stage CLI; ``musubi_krea2_image`` uses musubi-tuner's
own Krea 2 inference (krea2_generate_image.py) with the row's generation weights.
``render_base`` is the base-model-only entry point (no LoRA, no source run): regularization.py
calls it to draw a row's regularisation images with the same model class.
Heavy imports happen only at execution.
"""

from __future__ import annotations

import argparse
import gc
import hashlib
import json
import os
import re
import runpy
import shutil
import signal
import subprocess
import sys
from collections.abc import Callable
from pathlib import Path
from typing import Any

AI_PIN = "5b1670a5b8c411e71c6d32a704e873dee4e74a9f"
LTX_PIN = "be6d6d0a69d11a0a399c462ed92606692e5f8697"
MUSUBI_PIN = "30c658c4f4b0bf05038b3346eff9670259b10fc7"
UPSTREAM_PINS = {"aitoolkit": AI_PIN, "ltx": LTX_PIN, "musubi": MUSUBI_PIN}
RENDER_CHUNK = 8  # images per ``generate_images`` call in ``render_base``

# Generator hook name -> (function that renders the pairs, function that adds the hook's fields to
# the manifest or None). Names, not functions: they are looked up in this module's globals when
# a request runs. ``model_table.HOOKS["generator"]`` registers the same names.
GENERATOR_HOOKS: dict[str, tuple[str, str | None]] = {
    "aitoolkit_image": ("flux_generate", None),
    "aitoolkit_arch_image": ("arch_generate", None),
    "ltx_one_stage": ("ltx_generate", None),
    "minimax_h3": ("h3_generate", "h3_manifest"),
    "musubi_krea2_image": ("musubi_krea2_generate", None),
}


def aitoolkit_directory() -> str:
    """The native toolkit import root, also inspected by the agent before offering generation."""
    return os.environ.get("AI_TOOLKIT_DIR", "/opt/ai-toolkit")


def model_table() -> dict[str, Any]:
    """``model_table.py``'s namespace: the scripts run under ``python -I``, so no sibling import."""
    return runpy.run_path(str(Path(__file__).with_name("model_table.py")))


def source_config(request: dict[str, Any], workspace: Path) -> tuple[dict[str, Any], Path]:
    if any(
        not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", request[key])
        for key in ("source_run_id", "run_id")
    ):
        raise ValueError("invalid source or generation run id")
    relative = request["checkpoint"]
    parts = relative.split("/")
    if any(p in {"", ".", ".."} for p in parts) or "\x00" in relative:
        raise ValueError("checkpoint must be relative to the source run's output")
    if Path(relative).suffix != ".safetensors":
        raise ValueError("checkpoint must be a safetensors file")
    source = workspace / "runs" / request["run_id"]
    if (request.get("source") or {}).get("repo"):
        fetch_published_source(request, source)
    cfg = json.loads((source / "source-run.json").read_text(encoding="utf-8"))
    checkpoint = source / "selected-checkpoint.safetensors"
    if checkpoint.is_symlink() or not checkpoint.is_file():
        raise ValueError("selected checkpoint snapshot is unavailable")
    with checkpoint.open("rb") as file:
        actual = hashlib.file_digest(file, "sha256").hexdigest()
    if actual != request["checkpoint_sha256"]:
        raise ValueError("selected checkpoint snapshot checksum changed")
    return cfg, checkpoint


def fetch_published_source(request: dict[str, Any], destination: Path) -> None:
    """Fetch one published run at a fixed commit, in this stoppable generation process."""
    from huggingface_hub import HfApi, hf_hub_download

    repo = request["source"]["repo"]
    try:
        info = HfApi().model_info(repo)
        names = {entry.rfilename for entry in info.siblings or []}

        def downloaded(name: str) -> Path:
            return Path(hf_hub_download(repo, name, revision=info.sha))

        published = json.loads(downloaded("run.json").read_text(encoding="utf-8"))
        if published.get("run_id") != request["source_run_id"] or published.get(
            "base_model"
        ) != request["source"]["config"].get("base_model"):
            raise ValueError("The model repository now holds a different training run")
        run_id = request["source_run_id"]
        if "README.md" in names:
            # push_lora.model_card declares this commit's uploaded weights oldest first,
            # exactly as select_weights selected them. Older runs' files can remain in the repo.
            card = downloaded("README.md").read_text(encoding="utf-8")
            title = re.search(r"^# (.+)$", card, re.MULTILINE)
            sections = card.split("\n## Files\n\n")
            candidates = (
                re.findall(
                    r"^- `([^`\r\n]+)` — LoRA weights$",
                    sections[1].split("\n## ", 1)[0],
                    re.MULTILINE,
                )
                if title is not None and title[1] == run_id and len(sections) == 2
                else []
            )
            if (
                not candidates
                or len(set(candidates)) != len(candidates)
                or any(
                    name not in names or not name.endswith(".safetensors") for name in candidates
                )
            ):
                raise ValueError(
                    "The model card has no unambiguous weight list for this run. "
                    "Publish this run again"
                )
        else:
            # Older publications without a card can still identify the final AI Toolkit or
            # musubi weight by this run's exact output name; never guess from other runs' files.
            candidates = [
                name
                for name in (
                    f"output/{run_id}/{run_id}.safetensors",
                    f"output/{run_id}.safetensors",
                )
                if name in names
            ]
            if len(candidates) != 1:
                raise ValueError(
                    "The published weight cannot be identified. Publish this run again"
                )
        wanted = request["checkpoint"]
        if wanted == "published.safetensors":
            wanted = candidates[-1]
        else:
            wanted = next((name for name in ("output/" + wanted, wanted) if name in candidates), "")
            if not wanted:
                raise ValueError(
                    "This checkpoint was not published for this run; choose the published LoRA"
                )
        shutil.copyfile(downloaded(wanted), destination / "selected-checkpoint.safetensors")
        if "native-config.json" in names:
            shutil.copyfile(
                downloaded("native-config.json"), destination / "source-native-config.json"
            )
        elif "config.yaml" in names:
            import yaml

            native = yaml.safe_load(downloaded("config.yaml").read_text(encoding="utf-8"))
            (destination / "source-native-config.json").write_text(
                json.dumps(native), encoding="utf-8"
            )
        checkpoint = destination / "selected-checkpoint.safetensors"
        with checkpoint.open("rb") as file:
            request["checkpoint_sha256"] = hashlib.file_digest(file, "sha256").hexdigest()
        request["source_revision"] = info.sha
        (destination / "generation.json").write_text(
            json.dumps(request, indent=2) + "\n", encoding="utf-8"
        )
    except Exception as error:
        raise ValueError(
            f"Cannot fetch this run's published LoRA from {repo}: {error}. "
            "Check Hugging Face access or use the copy saved on this Mac."
        ) from error


def pairs(request: dict[str, Any], trainer: str) -> list[dict[str, Any]]:
    still = trainer in {"aitoolkit", "musubi"} and request.get("num_frames", 1) == 1
    ext = "png" if still else "mp4"
    return [
        {
            "prompt": prompt,
            "seed": seed,
            "base_path": f"pair-{index:03d}-base.{ext}",
            "lora_path": f"pair-{index:03d}-lora.{ext}",
        }
        for index, (prompt, seed) in enumerate(
            (p, s) for p in request["prompts"] for s in request["seeds"]
        )
    ]


def flux_generate(
    cfg: dict[str, Any],
    checkpoint: Path,
    request: dict[str, Any],
    rows: list[dict[str, Any]],
    out: Path,
) -> None:
    """The ``aitoolkit_image`` generator: still images through ai-toolkit's own primitives.

    The model settings (arch, extra model keys, quantisation, precision) come from the model
    table row for the source run's base model; for FLUX that is the call this function always made.
    """
    # Public source: toolkit/stable_diffusion_model.py load_model (fuses model.lora_path
    # before quantization), generate_images; config_modules.py GenerateImageConfig. The
    # built-in GenerateProcess has an invalid self.train_config fallback for legacy FLUX,
    # so call these same concrete primitives with the explicit flowmatch scheduler.
    import torch

    sys.path.insert(0, aitoolkit_directory())
    from toolkit.config_modules import GenerateImageConfig, ModelConfig
    from toolkit.sampler import get_sampler
    from toolkit.stable_diffusion_model import StableDiffusion

    table = model_table()
    spec = table["exact_row"](cfg["base_model"], "aitoolkit")
    architecture = spec["architecture"]
    for variant in ("base", "lora"):
        model = ModelConfig(
            **table["aitoolkit_model_values"](spec, cfg["base_model"]),
            dtype=architecture["dtype"],
            lora_path=str(checkpoint) if variant == "lora" else None,
        )
        sd = StableDiffusion(
            device="cuda:0",
            model_config=model,
            dtype=architecture["dtype"],
            noise_scheduler=get_sampler("flowmatch", arch=architecture["arch"]),
        )
        with torch.no_grad():
            sd.load_model()
            configs = [
                GenerateImageConfig(
                    prompt=row["prompt"],
                    seed=row["seed"],
                    width=request["width"],
                    height=request["height"],
                    num_inference_steps=request["inference_steps"],
                    guidance_scale=request["guidance_scale"],
                    output_path=str(out / row[f"{variant}_path"]),
                    output_ext="png",
                )
                for row in rows
            ]
            # GenerateImageConfig parses '--' as prompt overrides. The API rejects those,
            # preserving the exact same prompt, seed and settings on both sides.
            sd.generate_images(configs, sampler="flowmatch")
        del sd
        gc.collect()
        torch.cuda.empty_cache()


def render_base(
    base_model: str,
    jobs: list[dict[str, Any]],
    out_dir: Path,
    *,
    on_ready: Callable[[list[dict[str, Any]]], None] | None = None,
) -> None:
    """The base model alone: still images for ``jobs``, one model load, no LoRA.

    ``jobs[i]`` is ``{"prompt", "seed", "width", "height", "steps", "guidance_scale", "path"}``;
    the PNG is written at ``path`` (relative paths are under ``out_dir``). The model is the exact
    row's, built the way the trainer builds it: ``get_model_class(ModelConfig(...))`` returns
    ``StableDiffusion`` for the legacy archs (FLUX) and the architecture's own ``BaseModel``
    subclass for the newer ones (Qwen-Image-2.1, Z-Image). Jobs render in chunks of
    ``RENDER_CHUNK``; ``on_ready(chunk)`` runs after each, so a caller can keep finished images
    when the process is stopped later. Used by regularization.py for the regularisation sets.
    """
    import torch

    sys.path.insert(0, aitoolkit_directory())
    from toolkit.config_modules import GenerateImageConfig, ModelConfig
    from toolkit.sampler import get_sampler
    from toolkit.util.get_model import get_model_class

    table = model_table()
    spec = table["exact_row"](base_model, "aitoolkit")
    if spec is None:
        raise ValueError(f"{base_model} is not in the model table; it cannot be rendered here")
    architecture = spec["architecture"]
    out_dir.mkdir(parents=True, exist_ok=True)
    model_values = table["aitoolkit_model_values"](spec, base_model)
    if table["hook"](spec, "generator") == "minimax_h3":
        rules = runpy.run_path(str(Path(__file__).with_name("h3_recipe.py")))
        workspace = Path(os.environ.get("PODAGENT_WORKSPACE", "/workspace"))
        rules["download_assets"](workspace, training_adapter=None)
        model_values = rules["model_config"](workspace, training_adapter=None)
    model = ModelConfig(**model_values, dtype=architecture["dtype"])
    cls = get_model_class(model)
    # A BaseModel subclass names its own scheduler (the trainer's previews use it); the legacy
    # class takes the flow-match sampler, as flux_generate does.
    scheduler = (
        cls.get_train_scheduler()
        if hasattr(cls, "get_train_scheduler")
        else get_sampler("flowmatch", arch=architecture["arch"])
    )
    sd = cls(
        device="cuda:0",
        model_config=model,
        dtype=architecture["dtype"],
        noise_scheduler=scheduler,
    )
    try:
        with torch.no_grad():
            sd.load_model()
            for start in range(0, len(jobs), RENDER_CHUNK):
                chunk = jobs[start : start + RENDER_CHUNK]
                configs = [
                    GenerateImageConfig(
                        prompt=job["prompt"],
                        seed=job["seed"],
                        width=job["width"],
                        height=job["height"],
                        num_inference_steps=job["steps"],
                        guidance_scale=job["guidance_scale"],
                        num_frames=1,
                        output_path=str(out_dir / job["path"]),
                        output_ext="png",
                    )
                    for job in chunk
                ]
                # GenerateImageConfig parses '--' as prompt overrides; regularization.py never
                # plans a prompt that contains one, so the prompt is rendered exactly as written.
                sd.generate_images(configs, sampler="flowmatch")
                if on_ready is not None:
                    on_ready(chunk)
    finally:
        del sd
        gc.collect()
        torch.cuda.empty_cache()


def ltx_command(
    model: dict[str, Any],
    checkpoint: Path,
    request: dict[str, Any],
    row: dict[str, Any],
    variant: str,
    out: Path,
) -> list[str]:
    # Public source: ltx_pipelines/ti2vid_one_stage.py and utils/args.py at LTX_PIN.
    text_encoder = Path(model["text_encoder_path"])
    # The text encoder's form decides the layout: a unified checkpoint (LTX-2, LTX-2.3) pairs
    # with a Gemma root directory, a split pack (LTX-2.5) with a packed .safetensors. VAE paths
    # are passed whenever set: split packs need them, and a unified checkpoint may override them.
    split = not text_encoder.is_dir()
    command = [
        sys.executable,
        "-m",
        "ltx_pipelines.ti2vid_one_stage",
        "--transformer-path" if split else "--checkpoint-path",
        str(model["model_path"]),
        "--text-encoder-path" if split else "--gemma-root",
        str(text_encoder),
    ]
    for key, flag in (
        ("video_vae_path", "--video-vae-path"),
        ("audio_vae_path", "--audio-vae-path"),
    ):
        if model.get(key) is not None:
            command += [flag, str(model[key])]
    command += [
        "--prompt",
        row["prompt"],
        "--seed",
        str(row["seed"]),
        "--width",
        str(request["width"]),
        "--height",
        str(request["height"]),
        "--num-frames",
        str(request["num_frames"]),
        "--frame-rate",
        str(request["frame_rate"]),
        "--num-inference-steps",
        str(request["inference_steps"]),
        "--video-cfg-guidance-scale",
        str(request["guidance_scale"]),
        "--quantization",
        "fp8-cast",
        "--offload",
        "cpu",
        "--output-path",
        str(out / row[f"{variant}_path"]),
    ]
    if variant == "lora":
        command += ["--lora", str(checkpoint), "1.0"]
    return command


def bind_h3_network(sd: Any, network_config: Any, checkpoint: Path, torch: Any) -> Any:
    """The concrete pinned BaseSDTrainProcess construction, without optimizer/training state."""
    from toolkit.lora_special import LoRASpecialNetwork

    target = sd.get_model_to_train()
    network = LoRASpecialNetwork(
        text_encoder=None,
        unet=target,
        lora_dim=network_config.linear,
        multiplier=1.0,
        alpha=network_config.linear_alpha,
        train_unet=True,
        train_text_encoder=False,
        conv_lora_dim=network_config.conv,
        conv_alpha=network_config.conv_alpha,
        dropout=network_config.dropout,
        network_config=network_config,
        network_type=network_config.type,
        transformer_only=network_config.transformer_only,
        is_transformer=sd.is_transformer,
        base_model=sd,
        **{**network_config.network_kwargs, "target_lin_modules": sd.target_lora_modules},
    )
    network.force_to(sd.device_torch, dtype=torch.float32)
    sd.network = network
    network._update_torch_multiplier()
    network.apply_to(None, target, False, True)
    # Use the live network for both arms; do not fuse changing model weights between arms.
    # load_weights uses base_model_ref to convert H3's Comfy diffusion_model + A/B keys.
    network.can_merge_in = False
    network.load_weights(str(checkpoint))
    network.eval()
    return network


def h3_generate(
    cfg: dict[str, Any],
    checkpoint: Path,
    request: dict[str, Any],
    rows: list[dict[str, Any]],
    out: Path,
) -> None:
    import torch

    sys.path.insert(0, aitoolkit_directory())
    from toolkit.config_modules import GenerateImageConfig, ModelConfig, NetworkConfig
    from toolkit.util.get_model import get_model_class

    native = json.loads((checkpoint.parent / "source-native-config.json").read_text())
    process = native["config"]["process"][0]
    model_values = process["model"].copy()
    rules = runpy.run_path(str(Path(__file__).with_name("h3_recipe.py")))
    # A paired reference run trains the Ref2VA transformer; compare on the model it was trained on.
    partition = model_values.get("model_kwargs", {}).get("partition", "fl2va_pruned")
    expected = (
        rules["REFERENCE_ARCH"] if partition == rules["REFERENCE_PARTITION"] else "minimax_h3"
    )
    if model_values.get("arch") != expected or process["network"].get("type") != "lora":
        raise ValueError("H3 comparison requires the trained H3 LoRA recipe")
    # The frozen image-training adapter is disabled by upstream previews. Omit it entirely
    # here on both sides; it is never the trained adapter or a base-only hidden addition.
    for key in ("assistant_lora_path", "inference_lora_path", "lora_path"):
        model_values.pop(key, None)
    rules["download_assets"](
        Path(os.environ.get("PODAGENT_WORKSPACE", "/workspace")),
        training_adapter=None,
        partition=partition,
    )
    model = ModelConfig(**model_values)
    cls = get_model_class(model)
    sd = cls(
        device="cuda:0",
        model_config=model,
        dtype=process["train"].get("dtype", "bf16"),
        noise_scheduler=cls.get_train_scheduler(),
    )
    try:
        with torch.no_grad():
            sd.load_model()
            network_values = process["network"].copy()
            network_values.pop("pretrained_lora_path", None)
            bind_h3_network(sd, NetworkConfig(**network_values), checkpoint, torch)
            for variant, multiplier in (("base", 0.0), ("lora", 1.0)):
                configs = [
                    GenerateImageConfig(
                        prompt=row["prompt"],
                        seed=row["seed"],
                        width=request["width"],
                        height=request["height"],
                        num_inference_steps=request["inference_steps"],
                        guidance_scale=request["guidance_scale"],
                        num_frames=request["num_frames"],
                        fps=24,
                        network_multiplier=multiplier,
                        output_path=str(out / row[f"{variant}_path"]),
                        output_ext="png" if request["num_frames"] == 1 else "mp4",
                    )
                    for row in rows
                ]
                sd.generate_images(configs, sampler="flowmatch")
    finally:
        del sd
        gc.collect()
        torch.cuda.empty_cache()


def h3_manifest(checkpoint: Path, manifest: dict[str, Any]) -> None:
    """The ``minimax_h3`` generator's manifest fields: the recipe actually trained, minus paths."""
    captured = json.loads((checkpoint.parent / "source-native-config.json").read_text())
    rules = runpy.run_path(str(Path(__file__).with_name("h3_recipe.py")))
    manifest["effective_native_config"] = rules["comparison_recipe"](
        captured["config"]["process"][0]
    )
    manifest["comparison_training_adapter"] = False


def arch_generate(
    cfg: dict[str, Any],
    checkpoint: Path,
    request: dict[str, Any],
    rows: list[dict[str, Any]],
    out: Path,
) -> None:
    """The ``aitoolkit_arch_image`` generator: stills from the model class registered for ``arch``.

    ``aitoolkit_image`` builds the legacy ``StableDiffusion`` class, which only serves the older
    architectures (FLUX among them). A newer architecture such as Z-Image is its own ``BaseModel``
    subclass and takes the trained LoRA as a network, the way the trainer's previews do. So the
    model and the network are rebuilt from the source run's captured native config (the
    ``model`` and ``network`` blocks the trainer ran with), the base side renders with the network
    at multiplier 0 and the trained side at 1: one model load, the same weights, prompts and seeds.
    """
    import torch

    sys.path.insert(0, aitoolkit_directory())
    from toolkit.config_modules import GenerateImageConfig, ModelConfig, NetworkConfig
    from toolkit.util.get_model import get_model_class

    native = json.loads((checkpoint.parent / "source-native-config.json").read_text())
    process = native["config"]["process"][0]
    if process["network"].get("type") != "lora":
        raise ValueError("Comparison requires a trained LoRA network")
    dtype = process["train"].get("dtype", "bf16")
    # The trainer sets the model's dtype to the train dtype before building it. ModelConfig's own
    # default is float16, which loads Krea 2's VAE in half while its latents arrive in bf16.
    model_values = {**process["model"], "dtype": dtype}
    # Frozen training adapters (e.g. Ostris's H3 Image training adapter) stay out of inference on
    # both sides, matching h3_generate; never leak them into base or LoRA comparison arms.
    for key in ("assistant_lora_path", "inference_lora_path", "lora_path"):
        model_values.pop(key, None)
    model_kwargs = dict(model_values.get("model_kwargs") or {})
    sample_model = model_kwargs.pop("sample_model", None)
    model_values["model_kwargs"] = model_kwargs
    if sample_model is not None:
        # The captured recipe declares inference weights separately from its training base.
        # Krea 2 comparisons use Turbo, including its fixed schedule, with the trained network.
        model_values.update(sample_model)
        model_values["model_kwargs"] = {**model_kwargs, **sample_model.get("model_kwargs", {})}
    model = ModelConfig(**model_values)
    cls = get_model_class(model)
    sd = cls(
        device="cuda:0",
        model_config=model,
        dtype=dtype,
        noise_scheduler=cls.get_train_scheduler(),
    )
    try:
        with torch.no_grad():
            sd.load_model()
            network_values = process["network"].copy()
            network_values.pop("pretrained_lora_path", None)
            # H3 in name only: this is the trainer's own network construction for any
            # BaseModel architecture, applied here without optimizer or training state.
            bind_h3_network(sd, NetworkConfig(**network_values), checkpoint, torch)
            for variant, multiplier in (("base", 0.0), ("lora", 1.0)):
                configs = [
                    GenerateImageConfig(
                        prompt=row["prompt"],
                        seed=row["seed"],
                        width=request["width"],
                        height=request["height"],
                        num_inference_steps=request["inference_steps"],
                        guidance_scale=request["guidance_scale"],
                        network_multiplier=multiplier,
                        output_path=str(out / row[f"{variant}_path"]),
                        output_ext="png",
                    )
                    for row in rows
                ]
                sd.generate_images(configs, sampler="flowmatch")
    finally:
        del sd
        gc.collect()
        torch.cuda.empty_cache()


def ltx_generate(
    cfg: dict[str, Any],
    checkpoint: Path,
    request: dict[str, Any],
    rows: list[dict[str, Any]],
    out: Path,
) -> None:
    wrapper = runpy.run_path(str(Path(__file__).with_name("launch_ltx.py")))
    # Inference needs the captured model/config/weights, not the source training images.
    # Completed dataset copies may already have been reclaimed by retention.
    normalized = wrapper["validate_run_config"](
        cfg, wrapper["workspace_root"](), allow_missing_dataset=True
    )
    resolved = wrapper["resolve_hub_model"](normalized)
    model = wrapper["build_native_config"](resolved, checkpoint.parent.parent)["model"]
    wrapper["download_hub_model"](normalized)
    for row in rows:
        for variant in ("base", "lora"):
            subprocess.run(ltx_command(model, checkpoint, request, row, variant, out), check=True)


def musubi_krea2_generate(
    cfg: dict[str, Any],
    checkpoint: Path,
    request: dict[str, Any],
    rows: list[dict[str, Any]],
    out: Path,
) -> None:
    """The ``musubi_krea2_image`` generator: stills through musubi-tuner's Krea 2 inference.

    The functions krea2_generate_image.py itself calls, at the pinned musubi-tuner: the text
    encoder loads once; the DiT the row's ``trainer_options.generate.dit`` names (Turbo for a LoRA
    trained on Raw) is built twice, plain for the base side and with the trained LoRA merged at
    load for the other (musubi's only LoRA route). The script's own argument defaults apply, then
    the request's size, steps and guidance and the row's ``generate.args`` (Turbo's fixed shift).
    """
    import torch
    from musubi_tuner import krea2_generate_image as krea2

    wrapper = runpy.run_path(str(Path(__file__).with_name("launch_musubi.py")))
    row = wrapper["run_row"](cfg)
    generation = row["trainer_options"]["generate"]
    roles = (generation["dit"], "vae", "text_encoder")
    wrapper["download_weights"](cfg, row, roles)
    weights = wrapper["weight_paths"](cfg, row, roles)
    argv = sys.argv
    sys.argv = [
        "krea2_generate_image.py",
        "--dit", str(weights[generation["dit"]]),
        "--vae", str(weights["vae"]),
        "--text_encoder", str(weights["text_encoder"]),
        "--save_path", str(out),
        "unused",
    ]  # fmt: skip
    try:
        defaults = krea2.parse_args()
    finally:
        sys.argv = argv
    dtype = torch.bfloat16
    encoder = krea2.load_text_encoder(defaults.text_encoder, dtype)
    for variant, lora in (("base", None), ("lora", [str(checkpoint)])):
        dit, ae = krea2.build_pipeline(
            defaults.dit,
            defaults.vae,
            device=defaults.device,
            dtype=dtype,
            lora_weights=lora,
            lora_multipliers=[1.0] if lora else None,
            attn_mode=defaults.attn_mode,
        )
        try:
            for pair in rows:
                args = krea2.apply_overrides(
                    defaults,
                    {
                        **generation.get("args", {}),
                        "prompt": pair["prompt"],
                        "seed": pair["seed"],
                        "num_images": 1,
                        "width": request["width"],
                        "height": request["height"],
                        "steps": request["inference_steps"],
                        "guidance_scale": request["guidance_scale"],
                    },
                )
                images = krea2.generate(
                    args, dit, ae, encoder, defaults.device, dtype, defaults.device
                )
                images[0].save(out / pair[f"{variant}_path"])
        finally:
            del dit, ae
            gc.collect()
            torch.cuda.empty_cache()


def _stopped(_signum: int, _frame: Any) -> None:
    raise InterruptedError("generation stopped by SIGTERM")


def check_frames(table: dict[str, Any], spec: dict[str, Any], request: dict[str, Any]) -> None:
    """The row's frame law and cadence, the same rules the agent applies before a run starts.

    An image-only row takes one frame; a video row takes ``first + k * step`` frames (and one
    still when it previews stills); a row with a fixed cadence takes exactly that frame rate.
    """
    video = spec["video"]
    fps = video["fixed_fps"] if video is not None else None
    if table["frame_count_ok"](spec, request["num_frames"]) and (
        fps is None or request["frame_rate"] == fps
    ):
        return
    short = spec["short_name"]
    if video is None:
        raise ValueError(f"{short} comparison produces images; num_frames must be 1")
    law = video["frame_law"]
    stills = "1 or " if spec["preview"]["still"] else ""
    cadence = f" at exactly {fps} fps" if fps is not None else ""
    raise ValueError(
        f"{short} comparison needs {stills}{law['step']}n+{law['first']} frames{cadence}"
    )


def generate(config_path: Path, trainer: str) -> int:
    # Own the private copy before reading either config: validation can fail before inference.
    checkpoint = config_path.parent / "selected-checkpoint.safetensors"
    manifest: dict[str, Any] | None = None
    path = config_path.parent / "output" / "comparison.json"
    previous_handler = signal.signal(signal.SIGTERM, _stopped)
    try:
        request = json.loads(config_path.read_text(encoding="utf-8"))
        workspace = Path(os.environ.get("PODAGENT_WORKSPACE", "/workspace"))
        cfg, checkpoint = source_config(request, workspace)
        table = model_table()
        spec = table["exact_row"](cfg["base_model"], trainer)
        hook = table["hook"](spec, "generator") if spec is not None else None
        if spec is None or hook is None:
            raise ValueError(f"Generation supports {table['generation_support']()}")
        check_frames(table, spec, request)
        out = config_path.parent / "output"
        out.mkdir(exist_ok=True)
        rows = pairs(request, trainer)
        manifest = {
            **request,
            "trainer": trainer,
            "base_model": cfg["base_model"],
            "upstream_revision": UPSTREAM_PINS[trainer],
            "source_config": cfg,
            "state": "generating",
            "pairs": rows,
        }
        render, add_to_manifest = GENERATOR_HOOKS[hook]
        if add_to_manifest is not None:
            globals()[add_to_manifest](checkpoint, manifest)
        path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        globals()[render](cfg, checkpoint, request, rows, out)
        missing = [
            row[key]
            for row in rows
            for key in ("base_path", "lora_path")
            if not (out / row[key]).is_file()
        ]
        if missing:
            raise ValueError(
                "Inference ended without the expected output files: " + ", ".join(missing)
            )
        if request.get("style_references"):
            try:
                scorer = runpy.run_path(str(Path(__file__).with_name("style_embedding.py")))
                manifest["style"] = scorer["score_outputs"](
                    request["style_references"]["groups"],
                    config_path.parent / "style-references",
                    [out / row[key] for row in rows for key in ("base_path", "lora_path")],
                    workspace,
                )
            except Exception as error:
                # Keep completed renders; the report displays missing style scores with this reason.
                manifest["style_error"] = f"Style scoring did not complete: {error}"
        manifest["state"] = "complete"
        return 0
    except BaseException:
        if manifest is not None:
            manifest["state"] = "failed"
        raise
    finally:
        try:
            if manifest is not None:
                path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        finally:
            try:
                # The source checkpoint and available outputs remain. SIGKILL cannot run this.
                checkpoint.unlink(missing_ok=True)
            finally:
                signal.signal(signal.SIGTERM, previous_handler)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--config", required=True, type=Path)
    parser.add_argument("--trainer", required=True, choices=tuple(UPSTREAM_PINS))
    args = parser.parse_args()
    try:
        return generate(args.config, args.trainer)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"generation failed: {error}", file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
