"""Native four-step SolarRenderer. Packed transformer, AWQ Qwen and temporal VAE."""

import gc
import sys
import tempfile
import time
from pathlib import Path

import numpy as np
import torch
from diffusers.modular_pipelines.minimax_h3.references import MiniMaxH3VideoReference
from diffusers.modular_pipelines.modular_pipeline import PipelineState
from PIL import Image
from safetensors import safe_open
from safetensors.torch import load_file

from . import h3_components as components
from .h3_int8 import MiniMaxH3ModularPipeline, MiniMaxH3Scheduler
from .h3_sampler import sample
from .singularity import Singularity


def presentation(videos):
    """Show Qwen 2 fps, two pictures per temporal patch, including the held still."""
    blocks, times = [], []
    for video in videos:
        sampled = video[::12]
        stamp = torch.arange(len(sampled)).float() / 2
        if len(sampled) % 2:
            sampled = torch.cat([sampled, sampled[-1:]])
            stamp = torch.cat([stamp, stamp[-1:]])
        times.append(stamp.view(-1, 2).mean(1).tolist())
        _, h, w, _ = sampled.shape
        patches = sampled.float().div_(127.5).sub_(1).view(-1, 2, h // 32, 2, 16, w // 32, 2, 16, 3)
        blocks.append(patches.permute(0, 2, 5, 3, 6, 8, 1, 4, 7).reshape(-1, 1536))
    return torch.cat(blocks), times


def condition(state, text, tokenizer):
    videos = [r.frames for r in state.normalized_references]
    patches, times = presentation(videos)
    h, w = state.height, state.width
    ids, tags = components.MiniMaxH3Ref2VATextEncoderStep._build_presentation(
        tokenizer,
        state.prompt,
        state.normalized_references,
        [],
        [h * w // 1024] * len(videos),
        times,
    )
    tokens = torch.tensor([ids], device="cuda")
    # Each time-stamped pair is a separate vision block, never an extra time
    # dimension in the language model's rotary positions.
    vision = tokens == tokenizer.convert_tokens_to_ids("<|video_pad|>")
    tokens[vision] = tokenizer.convert_tokens_to_ids("<|image_pad|>")
    grids = torch.tensor([[1, h // 16, w // 16]] * sum(map(len, times)), device="cuda")
    with torch.nn.attention.sdpa_kernel([torch.nn.attention.SDPBackend.FLASH_ATTENTION]):
        out = text(
            input_ids=tokens,
            use_cache=False,
            pixel_values=patches.cuda(),
            image_grid_thw=grids,
            mm_token_type_ids=vision.long(),
        )
    state.set("prompt_embeds", out.last_hidden_state)
    state.set("text_token_tags", torch.tensor(tags))
    text.rope_deltas = None


def encode(vae, video):
    x = video.permute(3, 0, 1, 2)[None].to(device="cuda", dtype=torch.float16) / 255
    x = (x - x.new_tensor(components._PIXEL_MEAN).view(1, 3, 1, 1, 1)) / x.new_tensor(
        components._PIXEL_STD
    ).view(1, 3, 1, 1, 1)
    z = vae.encode(x).latent_dist.mode().float()
    return ((z - vae.latent_mean.view(1, -1, 1, 1, 1)) / vae.latent_std.view(1, -1, 1, 1, 1)).cpu()


def load(root, role):
    name = {
        "clip_name": "text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors",
        "video_vae": "vae/minimax_h3_video_vae_fp16.safetensors",
        "unet_name": "diffusion_models/solar_int8.safetensors",
    }[role]
    with safe_open(root / "models" / name, framework="pt") as src:
        device = torch.device("cuda")
        if role == "unet_name":
            with torch.device("meta"):
                model = Singularity()
            return model.read_int8(src, device, prefix="")
        model = components.load_component(role, src, device, solar=True)
        if role == "clip_name":
            components.configure_qwen(model, "bf16")
        return model


def save(movie, frames):
    import av

    with av.open(str(movie), "w") as dest:
        stream = dest.add_stream("libx264", rate=24)
        stream.width, stream.height = frames.shape[-1], frames.shape[-2]
        stream.pix_fmt = "yuv420p"
        stream.options = {"crf": "16", "preset": "fast"}
        for image in frames:
            rgb = image.permute(1, 2, 0).mul(255).round().byte().numpy()
            dest.mux(stream.encode(av.VideoFrame.from_ndarray(rgb, format="rgb24")))
        dest.mux(stream.encode())


@torch.inference_mode()
def render(root, spec, models, silence):
    import av
    import conditions

    times = {}
    start = time.monotonic()

    def lap(name):
        nonlocal start
        torch.cuda.synchronize()
        times[name] = time.monotonic() - start
        start = time.monotonic()

    resident = torch.cuda.get_device_properties(0).total_memory > 70 * 1024**3

    def model(role):
        if role not in models:
            models[role] = load(root, role)
        return models[role]

    def release():
        if not resident:
            models.clear()
            gc.collect()
            torch.cuda.empty_cache()

    with av.open(str(root / "input" / "structure.mp4")) as src:
        guide = torch.from_numpy(
            np.stack([f.to_ndarray(format="rgb24") for f in src.decode(video=0)])
        )
    if len(guide) != spec["frames"]:
        raise ValueError("Incomplete blocking")
    videos = [guide]
    look = root / "input" / "first.png"
    if look.exists():
        with Image.open(look) as img:
            videos.append(
                torch.from_numpy(np.array(img.convert("RGB")))[None].expand(13, -1, -1, -1)
            )
    prompt = conditions.assemble(
        dict(
            summary=spec["summary"],
            detailed_description=spec["description"],
            overall_soundscape="N/A",
        ),
        "full" if look.exists() else "structure",
        "scene_graybox",
    )
    state = PipelineState(
        dict(
            prompt=prompt,
            width=spec["width"],
            height=spec["height"],
            num_frames=spec["frames"],
            output_type="pt",
            normalized_references=[MiniMaxH3VideoReference(frames=x, fps=24.0) for x in videos],
            audio_condition_latents=[],
        )
    )
    tokenizer = components.load_tokenizer(Path("/opt/native/tokenizer"))
    condition(state, model("clip_name"), tokenizer)
    lap("prompt_s")
    release()
    vae = model("video_vae")
    anchors = [encode(vae, guide)]
    if look.exists():
        anchors.append(encode(vae, videos[1][:1]))
    state.set("condition_latents", anchors)
    del vae
    release()
    lap("encode_s")
    pipe = MiniMaxH3ModularPipeline()
    pipe.scheduler = MiniMaxH3Scheduler(shift=12)
    pipe.audio_scheduler = MiniMaxH3Scheduler(shift=3)
    pipe.transformer_ref = model("unet_name")
    lap("load_s")
    guidance = dict(
        feta=False,
        feta_weight=0.0,
        feta_weight_per_frame=False,
        feta_max_gain=1.0,
        feta_first_layer=0,
        feta_last_layer=49,
        dense_kernel="deco",
        feedforward_chunks=8,
        attention_head_chunks=1 if resident else 8,
        sparse_attention="off",
        dispatch=[],
    )
    sample(
        pipe,
        state,
        spec["seed"],
        4,
        guidance,
        sampler="lcm",
        scheduler="solar",
        inference_dtype=torch.bfloat16,
        solar_silence=silence,
    )
    del pipe
    release()
    lap("sample_s")
    components.decode_video(state, model("video_vae"))
    release()
    movie = root / "shot_0001.mp4"
    save(movie, state.videos[0])
    lap("decode_s")
    return movie, dict(
        times,
        attention=guidance["dispatch"],
        resident=resident,
        gpu=torch.cuda.get_device_name(),
        allocated_bytes=torch.cuda.max_memory_allocated(),
    )


def handler(job, models):
    import solar_serverless as solar

    start = time.monotonic()
    try:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            yield {"phase": "staging"}
            solar.stage(job["input"], root, "fused-int8")
            solar.models("fused-int8", root, native=True)
            silence = load_file(root / solar.SILENCE)["silence_170f"].permute(1, 0, 2).unsqueeze(0)
            staged = time.monotonic()
            yield {"phase": "rendering"}
            torch.cuda.reset_peak_memory_stats()
            with solar.measure_gpu(root) as memory:
                movie, stats = render(root, job["input"]["graph"], models, silence)
            rendered = time.monotonic()
            yield from solar.worker.stream(movie)
            yield {
                "stats": dict(
                    stats,
                    **memory,
                    stage_s=staged - start,
                    render_s=rendered - staged,
                    stream_s=time.monotonic() - rendered,
                )
            }
    except Exception:
        models.clear()
        raise


if __name__ == "__main__":
    import runpod

    sys.path[:0] = ["/opt/solar", "/opt/solar/skills/solarrenderer-caption"]
    resident_models = {}

    def serve(job):
        yield from handler(job, resident_models)

    runpod.serverless.start({"handler": serve, "return_aggregate_stream": False})
