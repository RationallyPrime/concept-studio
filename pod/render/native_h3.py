"""Render a saved H3 Ref2VA take with local Singularity BF16 or Diffusers base weights."""

import argparse
import json
import re
import subprocess
import sys
import tempfile
import time
import wave
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path

import numpy as np
import torch
from diffusers import (
    AutoencoderKLMiniMaxH3,
    AutoencoderKLMiniMaxH3Audio,
    MiniMaxH3Scheduler,
    MiniMaxH3Transformer3DModel,
)
from diffusers.modular_pipelines.minimax_h3.decoders import (
    MiniMaxH3AudioDecodeStep,
    MiniMaxH3VideoDecodeStep,
)
from diffusers.modular_pipelines.minimax_h3.encoders import (
    MiniMaxH3Ref2VATextEncoderStep,
    MiniMaxH3TextEncoderStep,
    encode_vae_condition,
)
from diffusers.modular_pipelines.minimax_h3.modular_pipeline import (
    MiniMaxH3ModularPipeline,
    align_num_frames,
)
from diffusers.modular_pipelines.minimax_h3.references import (
    MiniMaxH3AudioReference,
    MiniMaxH3ImageReference,
)
from diffusers.modular_pipelines.modular_pipeline import PipelineState
from PIL import Image
from safetensors.torch import save_file
from torch.nn.attention import SDPBackend, sdpa_kernel
from transformers import Qwen2TokenizerFast, Qwen3VLForConditionalGeneration, Qwen3VLProcessor

from .h3_sampler import sample
from .h3_workloads import compose_prompt, resolve_aliases

# Import the repository's pure RefPack reader without entering the node registration package.
sys.path.insert(0, str(Path(__file__).parent / "custom_nodes/ComfyUI-H3Forge"))
from h3forge import refpack_set, refpack_windows, refpacks

from .singularity import Singularity

SECTIONS = (
    "subject_definitions",
    "summary",
    "retention_analysis",
    "detailed_description",
    "overall_soundscape",
    "non_diegetic_music",
)


def take(graph, sets, pictures, *, int8=False):
    """Read the connected single-beat Generate lane, including Run's seed and CRF overrides."""

    def inputs(link, kind, slot=0):
        node = graph[link[0]]
        if node["class_type"] != kind or link[1] != slot:
            raise ValueError(f"Expected {kind} output {slot}")
        return node["inputs"]

    (output,) = [n["inputs"] for n in graph.values() if n["class_type"] == "MMH3GenerateTakes"]
    run = inputs(output["run"], "MMH3Run")
    settings = inputs(output["options"], "MMH3EnhanceSettings")
    profile = inputs(settings["options"], "MMH3VRAMProfile", 1)
    speed = inputs(profile["options"], "MMH3SpeedPreset", 1)
    timeline = inputs(speed["options"], "MMH3LongTake")
    size = inputs(timeline["options"], "MMH3ShotSettings", 4)
    refs = inputs(output["references"], "MMH3References", 1)
    loras = inputs(refs["model"], "Lora Loader (LoraManager)")
    models = inputs(output["models"], "MMH3Models", 1)
    model = output["model"]
    if graph[model[0]]["class_type"] == "ModelPreviewOverrideKJ":
        model = inputs(model, "ModelPreviewOverrideKJ")["model"]
    guidance = inputs(model, "H3ForgeGuidance")
    switch = inputs(output["shots"], "Any Switch (rgthree)")
    (selected,) = switch.values()
    prompt = inputs(selected, "MMH3ShotPrompts")
    beats = json.loads(prompt["shots_json"])
    if len(beats) != 1 or timeline["continuity"] != "one take" or timeline["shot_count"] != 1:
        raise ValueError("Expected one beat. Windowed or relay jobs are unsupported.")
    if (
        size["aspect_ratio"] != "custom"
        or size["options"] != [output["run"][0], 1]
        or speed["model"] != [output["references"][0], 0]
        or loras["model"] != [output["models"][0], 0]
        or guidance["model"] != [settings["options"][0], 0]
        or profile["model"] != [profile["options"][0], 0]
    ):
        raise ValueError("Expected the fixed custom-size cockpit model and run connections")
    if (
        output["action"] != "generate"
        or output["color_match"] != "off"
        or run["draft"]
        or run["seed_from_run"]
        or run["validate_only"]
        or loras["loras"]["__value__"]
        or loras["text"]
        or timeline["frozen_steps"]
        or refs.get("refmods_per_beat")
        or any(
            k.startswith(("anchor_images", "anchor_audio", "first_frame", "last_frame"))
            for k in output
        )
        or any(k.endswith("_frame") for k in refs)
    ):
        raise ValueError("Expected a base generation with no LoRAs, anchors or draft controls")
    adapter = None
    if int8:
        from .h3_speed import speed_adapter

        adapter = speed_adapter(speed)
    elif (speed["preset.sampler"], speed["preset.scheduler"], speed["preset.steps"]) != (
        "er_sde",
        "sgm_uniform",
        30,
    ):
        raise ValueError("Only 30-step er_sde / sgm_uniform is supported")
    beat = beats[0]
    if (
        prompt["first_shot"] != 1
        or prompt["trigger_words"] != [refs["model"][0], 2]
        or any(k.startswith("text_") for k in prompt)
    ):
        raise ValueError("Expected a single prompt without linked text overrides")
    sections = prompt["reference_sections"].strip()
    body = beat["text"].strip()
    if not body:
        raise ValueError("Expected a nonempty shot description")
    # Studio keeps the shared glossary, style and sound controls separate.
    # Match MMH3ShotPrompts' inline path for a one-take Ref2VA beat.
    body = compose_prompt(
        re.sub("^detailed_description:", "integrated_multimodal_description:", body),
        style=prompt["style"],
        soundscape=prompt["soundscape"],
        music=prompt["music"],
        hoist=False,
        complete=True,
    )
    if sections:
        body = re.sub("^integrated_multimodal_description:", "detailed_description:", body)
    expected = SECTIONS if sections else ("integrated_multimodal_description", *SECTIONS[-2:])
    width, height = size["aspect_ratio.width"], size["aspect_ratio.height"]
    frames = align_num_frames(
        round((beat.get("seconds") or size["seconds"]) * refpack_set.FPS),
        refpack_set.FRAME_STEP,
        refpack_set.MIN_FRAMES,
    )
    if min(width, height) < 32 or width % 32 or height % 32 or not 124 <= frames <= 362:
        raise ValueError("Expected a 32-pixel grid and 124–362 frames")
    set_names = []
    plain = []
    for key in sorted(refs):
        if key.startswith("item_") and refs[key] != "(none)":
            name = refs[key].removeprefix("refpack: ")
            if not name.endswith(refpack_set.SUFFIX) or name == refs[key]:
                raise ValueError("Expected compiled RefPack sets")
            set_names.append(name)
        if key.startswith("picture_"):
            if key != f"picture_{len(plain) + 1}":
                raise ValueError("Connect pictures from picture_1 without gaps")
            if pictures is None:
                raise ValueError("Supply --pictures for connected LoadImage files")
            with Image.open(pictures / inputs(refs[key], "LoadImage")["image"]) as image:
                plain.append(
                    image.convert("RGB").resize(
                        refpack_set.video_picture_size(*image.size), Image.Resampling.LANCZOS
                    )
                )
    bundles = [refpack_set.load_set(sets / name) for name in dict.fromkeys(set_names)]
    merged = refpack_set.merge_sets(bundles) if bundles else {"groups": []}
    # As in ClipLoops.prepare_set, plain picture sockets are always shared.
    for n, picture in enumerate(plain, 1):
        merged["groups"].append(
            dict(
                name=f"Picture input {n}",
                role="reference",
                role_id=n,
                shared_in_take=True,
                entries=[dict(kind="image", picture=picture)],
            )
        )
    layout = list(refpack_set.reference_layout(merged))
    if bundles:
        # ClipLoops resolves aliases only in the beat, preserving glossary definitions and dialogue.
        table = [
            dict(
                alias=g.get("alias") or f"{g['role'].title()} {g['role_id']}",
                labels=[label for gi, _, _, label in layout if gi == index],
            )
            for index, g in enumerate(merged["groups"][: len(merged["groups"]) - len(plain)])
        ]
        body = resolve_aliases(body, table)
    text = sections + "\n\n" + body if sections else body
    if tuple(re.findall(r"(?m)^([a-z_]+):", text)) != expected:
        raise ValueError("Expected a complete Ref2VA prompt in section order")
    if bundles:
        # Only one beat, so no overlaps. Selection sees the body before scoping
        # the shared glossary, exactly as in ClipLoops' one-take path.
        ((keep, dropped),) = refpack_windows.selection(
            merged, [body], [], declared=[beat.get("refpack_labels")]
        )
        text = refpacks.scoped_text(text, dropped)
        layout = [layout[i] for i in keep]
    images, audio = [], []
    labels = [label for _, _, _, label in layout]
    for _, _, entry, _ in layout:
        if entry["kind"] == "audio":
            audio.append(entry["audio_latent"][0].permute(1, 2, 0).reshape(-1, 32))
        elif "picture" in entry:
            images.append((entry["picture"], None))
        elif entry["kind"] == "image":
            pixels = entry["vision"][0].mul(255).round().byte().numpy()
            images.append(
                (Image.fromarray(pixels), refpack_set.h3_latent(entry["latent"], "image"))
            )
        else:
            raise ValueError("Motion RefPacks are unsupported")
    if set(re.findall(r"<(?:Picture|Audio|Video) \d+>", text)).difference(labels):
        raise ValueError("Missing media for a numbered reference")
    state = PipelineState(
        dict(
            prompt=text,
            width=width,
            height=height,
            num_frames=frames,
            output_type="pt",
            normalized_references=[MiniMaxH3ImageReference(pic) for pic, _ in images]
            + [MiniMaxH3AudioReference(a) for a in audio],
            condition_latents=[latent for _, latent in images],
            audio_condition_latents=audio,
        )
    )
    receipt = dict(
        prompt=text,
        seed=(run["seed"] + beat.get("seed_offset", 0)) % 2**64,
        crf=run["crf"],
        width=width,
        height=height,
        frames=frames,
        fps=refpack_set.FPS,
        steps=speed["preset.steps"],
        sampler=speed["preset.sampler"],
        scheduler=speed["preset.scheduler"],
        pictures=len(images),
        refpack_labels=labels,
        voices=len(audio),
        negative=(beat.get("negative") or "").strip() or prompt["negative"].strip(),
        source_weights=models,
        source_guidance=guidance,
        source_enhancement=settings,
    )
    if adapter:
        receipt["speed_adapter"] = adapter
    return state, receipt


class TakeTokenizer:
    """Diffusers numbers retained media from one. Restore the original Qwen slot labels."""

    def __init__(self, tokenizer, labels):
        self.tokenizer = tokenizer
        self.convert_tokens_to_ids = tokenizer.convert_tokens_to_ids
        self.slots = {}
        for kind in ("Picture", "Audio"):
            selected = [label for label in labels if label.startswith(f"<{kind} ")]
            for index, label in enumerate(selected, 1):
                self.slots[f"<{kind} {index}>: "] = f"{label}: "

    def __call__(self, text, **kwargs):
        return self.tokenizer(self.slots.get(text, text), **kwargs)


def save_latents(path, state):
    # Studio retains normalized video and channel-first stereo audio before VAE decode.
    save_file(
        {
            "video": state.latents.cpu(),
            "audio": state.audio_latents.transpose(0, 1)[None].contiguous().cpu(),
        },
        path,
    )


def _pixels(frames):
    return frames.mul(255).round_().byte()


class MovieWriter:
    """Encode while later frames are still decoding. Takes finished 8-bit RGB frames in order."""

    def __init__(self, directory, clip, audio, rate):
        self.directory, self.clip = directory, clip
        self.size = (clip["height"], clip["width"], 3)
        self.frames = 0
        self.last = None
        if audio.shape[0] != 2:
            raise ValueError("Unexpected decoded audio shape")
        samples = round(clip["frames"] * rate / clip["fps"])
        if abs(audio.shape[1] - samples) > rate // clip["fps"]:
            raise ValueError("Decoded sound and picture durations disagree")
        self.temp = tempfile.TemporaryDirectory(dir=directory)
        wav = Path(self.temp.name) / "audio.wav"
        with wave.open(str(wav), "wb") as out:
            out.setparams((2, 2, rate, 0, "NONE", ""))
            out.writeframes(audio.T.clamp(-1, 1).mul(32767).round().short().cpu().numpy().tobytes())
        self.movie = Path(self.temp.name) / clip["video"]
        self.command = [
            "ffmpeg",
            "-v",
            "error",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "-s",
            f"{clip['width']}x{clip['height']}",
            "-r",
            str(clip["fps"]),
            "-i",
            "pipe:0",
            "-i",
            str(wav),
            "-c:v",
            "libx264",
            "-crf",
            str(clip["crf"]),
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "aac",
            "-b:a",
            "192k",
            "-af",
            f"apad=whole_len={samples},atrim=end_sample={samples}",
            str(self.movie),
        ]
        self.process = subprocess.Popen(self.command, stdin=subprocess.PIPE)
        # One writer thread, so a slow encoder never holds up the GPU.
        self.pool = ThreadPoolExecutor(max_workers=1)
        self.pending = []

    def write(self, frames):
        if frames.shape[1:] != self.size:
            raise ValueError("Unexpected decoded video shape")
        self.frames += len(frames)
        self.last = frames[-1]
        data = memoryview(frames).cast("B")
        self.pending.append(self.pool.submit(self.process.stdin.write, data))

    def finish(self):
        for part in self.pending:
            part.result()
        self.process.stdin.close()
        if self.process.wait():
            raise subprocess.CalledProcessError(self.process.returncode, self.command)
        if self.frames != self.clip["frames"]:
            raise ValueError("Unexpected decoded video length")
        Image.fromarray(self.last).save(self.directory / self.clip["last_frame"])
        self.movie.rename(self.directory / self.clip["video"])

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait()
        self.pool.shutdown(wait=True, cancel_futures=True)
        self.temp.cleanup()


@contextmanager
def movie_writer(directory, clip, audio, rate):
    writer = MovieWriter(directory, clip, audio, rate)
    try:
        yield writer
        writer.finish()
    finally:
        writer.close()


def save_movie(directory, state, clip):
    with movie_writer(directory, clip, state.audio[0], state.sampling_rate) as writer:
        writer.write(_pixels(state.videos[0].movedim(1, -1)).contiguous().cpu().numpy())


BACKENDS = {
    "flash": SDPBackend.FLASH_ATTENTION,
    "cudnn": SDPBackend.CUDNN_ATTENTION,
    "efficient": SDPBackend.EFFICIENT_ATTENTION,
}


def configure(clip, checkpoint, attention):
    guidance = clip["source_guidance"]
    if checkpoint is not None:
        if checkpoint.name != Path(
            clip["source_weights"]["unet_name"]
        ).name or not checkpoint.name.endswith(
            "_Singularity_ref2va_v2_pruned_bf16_was_r2.safetensors"
        ):
            raise ValueError("Supply the exact BF16 Singularity checkpoint named by this job")
        if guidance["feta"] and (guidance["feta_start_percent"], guidance["feta_end_percent"]) != (
            0,
            1,
        ):
            raise ValueError("Singularity supports full-schedule FETA only")
        if clip["negative"] and (not guidance["nag"] or guidance["nag_mode"] != "lite"):
            raise ValueError("Negative prompts require active NAG-lite")
        with torch.device("meta"):
            model = Singularity()
        model.read(checkpoint)
        clip.update(
            comparison="Singularity BF16 with native dense attention and Diffusers Qwen and VAEs. No Sol or Enhance pass.",
            checkpoint=str(checkpoint),
            feta=guidance["feta"],
            nag_lite=bool(clip["negative"]),
        )
    else:
        if clip["negative"]:
            raise ValueError("Negative prompts require Singularity with NAG-lite")
        clip.update(
            comparison="Local Diffusers H3 Ref2VA base, dense attention, no Forge guidance or enhancement",
            feta=False,
            nag_lite=False,
        )
    clip["attention"] = attention


@torch.inference_mode()
def render(state, clip, weights, directory, device):
    """Keep only one large stage on device. Reuse all compiled conditioning."""
    start = time.perf_counter()
    timing = {}

    def lap(name):
        nonlocal start
        if device.type == "cuda":
            torch.cuda.synchronize()
        now = time.perf_counter()
        timing[name] = round(now - start, 3)
        start = now

    directory.mkdir(parents=True, exist_ok=False)
    clip.update(
        video="shot_0001.mp4",
        latent="shot_0001.safetensors",
        last_frame="shot_0001_last.png",
        weights=str(weights),
        timing=timing,
    )
    pipe = MiniMaxH3ModularPipeline()
    pipe.scheduler = MiniMaxH3Scheduler(shift=12)
    pipe.audio_scheduler = MiniMaxH3Scheduler(shift=3)
    video_vae = AutoencoderKLMiniMaxH3.from_pretrained(
        weights / "vae", local_files_only=True, torch_dtype=torch.float16
    )
    if any(tensor is None for tensor in state.condition_latents):
        video_vae.to(device)
        for i, latent in enumerate(state.condition_latents):
            if latent is None:
                pixels = torch.from_numpy(np.array(state.normalized_references[i].image)).to(device)
                state.condition_latents[i] = encode_vae_condition(
                    video_vae,
                    pixels.permute(2, 0, 1)[None, :, None],
                    pipe.pixel_mean,
                    pipe.pixel_std,
                    pipe.keyframe_encode_seed,
                )
        video_vae.cpu()
    lap("prepare_vae")
    tokenizer = Qwen2TokenizerFast.from_pretrained(weights / "tokenizer", local_files_only=True)
    pipe.processor = Qwen3VLProcessor.from_pretrained(weights / "processor", local_files_only=True)
    pipe.text_encoder = Qwen3VLForConditionalGeneration.from_pretrained(
        weights / "text_encoder", dtype=torch.bfloat16, local_files_only=True
    ).eval()
    # H3 consumes hidden_states[50]. Keep one more layer so that state is
    # pre-normalization. Never move later blocks or the unused LM head to CUDA.
    del pipe.text_encoder.model.language_model.layers[pipe.text_encoder_layer + 1 :]
    pipe.text_encoder.model.to(device)
    lap("load_text")
    pipe.tokenizer = TakeTokenizer(tokenizer, clip["refpack_labels"])
    MiniMaxH3Ref2VATextEncoderStep()(pipe, state)
    pipe.tokenizer = tokenizer
    if clip["negative"]:
        negative = PipelineState(dict(prompt=clip["negative"]))
        MiniMaxH3TextEncoderStep()(pipe, negative)
        state.set("negative_embeds", negative.prompt_embeds)
    pipe.text_encoder = None
    lap("condition")
    guidance = None
    if "checkpoint" in clip:
        with torch.device("meta"):
            pipe.transformer_ref = Singularity()
        pipe.transformer_ref.read(clip["checkpoint"], device).eval()
        guidance = clip["source_guidance"]
    else:
        pipe.transformer_ref = (
            MiniMaxH3Transformer3DModel.from_pretrained(
                weights / "transformer_ref", torch_dtype=torch.bfloat16, local_files_only=True
            )
            .to(device)
            .eval()
        )
    lap("load_transformer")
    enabled = (
        list(BACKENDS.values()) if clip["attention"] == "auto" else [BACKENDS[clip["attention"]]]
    )
    with sdpa_kernel(enabled if device.type == "cuda" else [SDPBackend.MATH]):
        sample(pipe, state, clip["seed"], clip["steps"], guidance)
    lap("sample")
    if not torch.isfinite(state.latents).all() or not torch.isfinite(state.audio_latents).all():
        raise ValueError("Non-finite H3 latents")
    save_latents(directory / clip["latent"], state)
    pipe.transformer_ref = None
    lap("retain")
    pipe.vae = video_vae.to(device)
    pipe.audio_vae = AutoencoderKLMiniMaxH3Audio.from_pretrained(
        weights / "audio_vae", local_files_only=True, torch_dtype=torch.float32
    ).to(device)
    lap("load_decoders")
    MiniMaxH3VideoDecodeStep()(pipe, state)
    MiniMaxH3AudioDecodeStep()(pipe, state)
    lap("decode")
    save_movie(directory, state, clip)
    lap("save")
    (directory / "manifest.json").write_text(
        json.dumps({"clips": {"1": clip}}, indent=2, ensure_ascii=False) + "\n"
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("job", type=Path)
    parser.add_argument("--sets", type=Path, required=True)
    parser.add_argument("--pictures", type=Path)
    mode = parser.add_mutually_exclusive_group()
    parser.add_argument(
        "--check",
        action="store_true",
        help="Validate the saved job and read actual references on CPU",
    )
    mode.add_argument(
        "--native-base",
        type=Path,
        metavar="WEIGHTS",
        help="Explicitly replace saved weights and Forge guidance with local dense Diffusers H3 Ref2VA base",
    )
    mode.add_argument(
        "--singularity",
        type=Path,
        metavar="FILE",
        help="Use the saved pruned Singularity BF16 DiT and dense fused attention",
    )
    parser.add_argument(
        "--components", type=Path, help="Local Diffusers Qwen and VAE root for Singularity"
    )
    parser.add_argument("--attention", choices=["auto", *BACKENDS], default="auto")
    parser.add_argument("--output", type=Path, help="Fresh output directory")
    args = parser.parse_args()
    if args.check and args.output:
        parser.error("--check never writes output")
    if args.components and not args.singularity:
        parser.error("--components requires --singularity")
    if not args.check and (not args.output or not (args.native_base or args.components)):
        parser.error(
            "Choose --native-base DIR or --singularity FILE --components DIR, plus --output"
        )
    state, clip = take(json.loads(args.job.read_text()), args.sets, args.pictures)
    if args.singularity or args.native_base:
        configure(clip, args.singularity, args.attention)
    print(json.dumps(clip, indent=2, ensure_ascii=False), flush=True)
    if not args.check:
        if not torch.cuda.is_available():
            parser.error("A CUDA device is required for full H3 weights")
        render(state, clip, args.native_base or args.components, args.output, torch.device("cuda"))


if __name__ == "__main__":
    main()
