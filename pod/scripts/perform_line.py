"""Perform one recorded line using the official MuseTalk 1.5 checkpoint and an approved mouth box."""

import json
import math
import subprocess
import sys
import tempfile
import time
from functools import lru_cache
from pathlib import Path

if __name__ == "__main__" and "--help" in sys.argv:
    print(__doc__)
    sys.exit()

import reframe_media as media
import render_serverless as worker

REVISION = "b32b9e5e6dcb70f4c9206ca35d094a6e9eec5975"
WHISPER = "openai/whisper-tiny/resolve/169d4a4341b33bc18d8881c4b69c2e104e1cc0af"
VAE = "stabilityai/sd-vae-ft-mse/resolve/31f26fdeee1355a5c34592e401dd41e45d25a493"


def sidecar(root, repo, name, digest):
    dest = root / name
    dest.parent.mkdir(exist_ok=True)
    worker.fetch({"url": f"https://huggingface.co/{repo}/{name}"}, dest)
    worker.verify(dest, digest)


@lru_cache(maxsize=1)
def weights():
    import torch
    from diffusers import AutoencoderKL, UNet2DConditionModel  # ty: ignore[import-not-found]
    from transformers import WhisperFeatureExtractor, WhisperModel  # ty: ignore[import-not-found]

    cache = worker.CACHE / "models--TMElyralab--MuseTalk" / "snapshots" / REVISION / "musetalkV15"
    worker.verify(
        cache / "musetalk.json", "5b6923aee04d71692e0e9846c471e0a4ea07a4f686d39545e472bd4ba17e1b47"
    )
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        model = root / "unet.pth"
        worker.link_weight(
            cache / model.name,
            model,
            "7ebf6c98c181e20838e4c0054e96e944ac60d5d692cc01db42839fe11b787007",
            3400074924,
        )
        sidecar(
            root / "whisper",
            WHISPER,
            "config.json",
            "ffdccec4f3211f4c63310f2b7098f309fe70f3952cedc5e4d11e43f5b2379b98",
        )
        sidecar(
            root / "whisper",
            WHISPER,
            "model.safetensors",
            "7ebd0e69e78190ffe1438491fa05cc1f5c1aa3a4c4db3bc1723adbb551ea2395",
        )
        sidecar(
            root / "vae",
            VAE,
            "config.json",
            "92d3dfb746fca211a2c9e019e285f8597412211728dce3c5bcf4eda0f2d62e7e",
        )
        sidecar(
            root / "vae",
            VAE,
            "diffusion_pytorch_model.safetensors",
            "a1d993488569e928462932c8c38a0760b874d166399b14414135bd9c42df5815",
        )
        whisper = (
            WhisperModel.from_pretrained(root / "whisper", local_files_only=True)
            .encoder.cuda()
            .eval()
        )
        vae = AutoencoderKL.from_pretrained(root / "vae", local_files_only=True).cuda().eval()
        with torch.device("meta"):
            model_net = UNet2DConditionModel.from_config(
                json.loads((cache / "musetalk.json").read_text())
            )
        model_net.load_state_dict(
            torch.load(model, map_location="cpu", weights_only=True), assign=True
        )
        return WhisperFeatureExtractor(), whisper, vae, model_net.half().cuda().eval()


def voice_windows(hidden, count):
    """Pair a 200 ms Whisper window with each 24 fps picture."""
    import torch

    rows = hidden[0, : math.ceil(count * 50 / 24)]
    ids = torch.arange(count, device=rows.device)[:, None] * 50 // 24 + torch.arange(
        10, device=rows.device
    )
    padded = torch.nn.functional.pad(rows, (0, 0, 0, 0, 5, 6))
    return padded[ids].flatten(1, 2)


def patches(source, line, plan):
    import av  # ty: ignore[import-not-found]
    import numpy as np
    import torch
    import torch.nn.functional as f

    processor, encoder, vae, net = weights()
    count = plan.hi - plan.lo
    pcm = subprocess.check_output(
        ["ffmpeg", "-v", "error", "-i", line, "-ac", "1", "-ar", "16000", "-f", "f32le", "-"],
        timeout=30,
    )
    feat = processor(
        np.frombuffer(pcm, dtype="<f4").copy(), sampling_rate=16000, return_tensors="pt"
    ).input_features
    hidden = encoder(feat.cuda(), output_hidden_states=True).hidden_states
    context = voice_windows(torch.stack(hidden, dim=2), count)
    steps = torch.arange(context.shape[1], device="cuda")[:, None]
    angles = steps * torch.exp(torch.arange(0, 384, 2, device="cuda") * (-math.log(10000) / 384))
    context = (context + torch.stack((angles.sin(), angles.cos()), dim=-1).flatten(1)).half()
    x, y, w, h = plan.box
    with av.open(str(source)) as src:
        top = max(0, y - h)
        frames = src.decode(video=0)
        for _ in range(plan.start + plan.lo):
            next(frames)
        for start in range(0, count, 8):
            n = min(count - start, 8)
            rgb = np.stack(
                [next(frames).to_ndarray(format="rgb24")[top : y + h, x : x + w] for _ in range(n)]
            )
            face = torch.from_numpy(rgb).cuda().permute(0, 3, 1, 2).float() / 127.5 - 1
            face = f.interpolate(face, (256, 256), mode="bicubic", align_corners=False).clamp_(
                -1, 1
            )
            mask = face.clone()
            mask[:, :, 128:] = -1
            pair = (
                vae.encode(torch.cat((mask, face))).latent_dist.mode() * vae.config.scaling_factor
            )
            inp = torch.cat(pair.chunk(2), dim=1).half()
            z = net(inp, 0, encoder_hidden_states=context[start : start + n]).sample
            out = vae.decode(z.float() / vae.config.scaling_factor).sample
            out = f.interpolate(out, (y + h - top, w), mode="bilinear", align_corners=False)
            yield from (
                ((out[:, :, -h:] + 1) * 127.5)
                .round()
                .clamp_(0, 255)
                .byte()
                .permute(0, 2, 3, 1)
                .cpu()
                .numpy()
            )


def handler(job):
    import solar_serverless as solar
    import torch

    start = time.monotonic()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        yield {"phase": "staging"}
        _, edit = media.stage(job["input"], root, speech=True)
        source, plan, total, _, line, _ = edit
        if min(plan.box[2:]) < 32 or plan.box[1] < plan.box[3] // 2:
            raise ValueError(
                "Draw around one visible mouth and chin. Include room for the upper face above it."
            )
        staged = time.monotonic()
        yield {"phase": "performing"}
        picture = root / "performed.mp4"
        with solar.measure_gpu(root) as memory, torch.inference_mode():
            media.paste(source, None, picture, plan, total, patches=patches(source, line, plan))
            movie = media.soundtrack(root, picture, *edit)
        rendered = time.monotonic()
        yield from worker.stream(movie)
        yield {
            "stats": dict(
                memory,
                stage_s=staged - start,
                render_s=rendered - staged,
                stream_s=time.monotonic() - rendered,
            )
        }


if __name__ == "__main__":
    import runpod  # ty: ignore

    runpod.serverless.start({"handler": handler, "return_aggregate_stream": False})
