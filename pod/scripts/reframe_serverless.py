"""Repair a cell-aligned rectangle in a rough cut with ReFrame and Pika."""

import hashlib
import json
import os
import sys
import tempfile
import time
from pathlib import Path

if __name__ == "__main__" and "--help" in sys.argv:
    print(__doc__)
    sys.exit()
import solar_serverless as solar

worker = solar.worker


def handler(job):
    start = time.monotonic()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        payload = job["input"]
        post = "10" in payload["graph"]
        if post:
            import reframe_media

            payload, edit = reframe_media.stage(payload, root)
        else:
            solar.stage(payload, root, "short")
        cache = (
            worker.CACHE
            / "models--RationallyPrime--h3-reframe-int8"
            / "snapshots"
            / "02e3d2eb805e9e782c3ead3281f020974878a33d"
        )
        raw = (cache / "inventory.json").read_bytes()
        if (
            hashlib.sha256(raw).hexdigest()
            != "387fdfa0b3828811556f9ab478f3694c5f1aec9f0fb76aedd00af605030fbe58"
        ):
            raise ValueError("Expected pinned repair cache")
        for item in json.loads(raw):
            f = item["path"]
            worker.link_weight(cache / f, root / "models" / f, item["sha256"], item["bytes"])
        graph = repair_graph(payload)
        staged = time.monotonic()
        yield {"phase": "repairing"}
        with solar.measure_gpu(root) as memory:
            movie = worker.render(
                graph, root, deadline=start + int(os.environ["RENDER_TIMEOUT_SECONDS"])
            )
        stats = dict(json.loads((movie.parent / "gpu.json").read_bytes()), **memory)
        if post:
            movie = reframe_media.composite(root, movie, *edit)
        rendered = time.monotonic()
        yield from worker.stream(movie)
        yield {
            "stats": dict(
                stats,
                stage_s=staged - start,
                render_s=rendered - staged,
                stream_s=time.monotonic() - rendered,
            )
        }


def repair_graph(payload):
    spec = payload["graph"]
    if set(payload["assets"]) != {"structure.mp4"}:
        raise ValueError("Expected only a picture-only rough cut")
    graph = {}

    def node(n, t, **kw):
        graph[n] = dict(class_type=t, inputs=kw)
        return [n, 0]

    m = node(
        "model",
        "UNETLoader",
        unet_name="minimax_h3_ref2va_pruned_int8_convrot.safetensors",
        weight_dtype="default",
    )
    for i, name in enumerate(
        ["pika_h3_flex_ref2va_v1_bf16.safetensors", "ReFrameVideo-H3-LoRA-v1.safetensors"]
    ):
        m = node(
            "lora" + str(i), "LoraLoaderModelOnly", model=m, lora_name=name, strength_model=1.0
        )
    clip = node(
        "clip",
        "CLIPLoader",
        clip_name="qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors",
        type="minimax",
        device="default",
    )
    vae = node("vae", "VAELoader", vae_name="minimax_h3_video_vae_fp16.safetensors")
    audio = node("audio", "VAELoader", vae_name="minimax_h3_audio_vae_fp32.safetensors")
    src = node(
        "frames", "GetVideoComponents", video=node("rough", "LoadVideo", file="structure.mp4")
    )
    box = payload["rectangle"]
    x, y, w, h, lo, hi = box
    if not (
        all(type(i) is int and i >= 0 for i in box)
        and all(i % 32 == 0 for i in box[:4])
        and 0 < w <= spec["width"] - x
        and 0 < h <= spec["height"] - y
        and lo < hi <= spec["frames"]
    ):
        raise ValueError("Keep the repair inside the clip on the 32-pixel grid.")
    masked = node(
        "mask",
        "StudioCellMask",
        samples=node("enc", "VAEEncode", pixels=src, vae=vae),
        x=x,
        y=y,
        w=w,
        h=h,
        lo=lo,
        hi=hi,
    )
    pos = node(
        "prompt",
        "MiniMaxH3ReferenceToVideo",
        clip=clip,
        vae=vae,
        audio_vae=audio,
        prompt=spec["description"],
        width=spec["width"],
        height=spec["height"],
        length=spec["frames"],
        ref_image_size="match",
        **{"ref_videos.ref_video_0": src},
    )
    node("av", "LTXVSeparateAVLatent", av_latent=["prompt", 1])
    latent = node("joined", "LTXVConcatAVLatent", video_latent=masked, audio_latent=["av", 1])
    sample = node(
        "sample",
        "SamplerCustomAdvanced",
        noise=node("noise", "RandomNoise", noise_seed=spec["seed"]),
        guider=node("guide", "BasicGuider", model=m, conditioning=pos),
        sampler=node("algo", "KSamplerSelect", sampler_name="res_multistep"),
        sigmas=node(
            "schedule", "BasicScheduler", model=m, scheduler="simple", steps=6, denoise=1.0
        ),
        latent_image=latent,
    )
    images = node(
        "decode",
        "VAEDecode",
        vae=vae,
        samples=node("split", "LTXVSeparateAVLatent", av_latent=sample),
    )
    node("71", "StudioSolarOutput", images=images, frames=spec["frames"])
    return graph


if __name__ == "__main__":
    import runpod  # ty: ignore

    runpod.serverless.start({"handler": handler, "return_aggregate_stream": False})
