"""Pixel-space enhancement. SeedVR2 runs on a whole decoded shot; RTX upscaling, interpolation and HDR
run on short chunks that go straight to ffmpeg, so a 4K, interpolated shot never sits in memory whole."""

import subprocess
import tempfile
from pathlib import Path

import comfy.model_management as mm
import comfy.utils
import folder_paths
import nodes
import numpy as np
import torch
from comfy_extras.nodes_frame_interpolation import FrameInterpolate, FrameInterpolationModelLoader

from .runs import Stopwatch

CHUNK_FRAMES = 24
WRITE_FRAMES = 8
SEEDVR2_SLICE, SEEDVR2_BLEND = 72, 8
HDR_TRANSFER = {"HLG": "arib-std-b67", "PQ": "smpte2084"}


def vfx_node(name):
    node = nodes.NODE_CLASS_MAPPINGS.get(name)
    if node is None:
        raise RuntimeError(
            f"{name} is not installed. It comes with ComfyUI Nvidia VFX Nodes 0.2 or later "
            "(custom_nodes/comfyui_nvidia_rtx_nodes) and needs an RTX GPU."
        )
    return node


def enhancement_problems(options):
    """Everything that would stop an enhancement, found before any shot is touched."""
    problems = []

    def need(folder, name, what):
        if name and folder_paths.get_full_path(folder, name) is None:
            problems.append(f"{what} {name} is not in models/{folder}.")

    pixel = options.get("pixel_upscale") or {}
    if options.get("upscale"):
        need("latent_upscale_models", options.get("upscale_model"), "The latent upscaler")
    if pixel.get("method") == "seedvr2":
        need("diffusion_models", pixel["dit"], "The SeedVR2 model")
        need("vae", pixel["vae"], "The SeedVR2 VAE")
    interpolating = options.get("interpolate")
    if interpolating and options.get("interpolation_method", "rife") == "rife":
        need("frame_interpolation", options.get("interpolation_model"), "The interpolation model")
    rtx = [
        name
        for name, used in [
            ("RTXVideoSuperResolution", pixel.get("method") == "rtx_vsr"),
            (
                "RTXVideoFrameGeneration",
                interpolating and options.get("interpolation_method") == "rtx",
            ),
            ("RTXTrueHDR", bool(options.get("hdr"))),
        ]
        if used
    ]
    problems += [
        f"{name} is missing: install ComfyUI Nvidia VFX Nodes 0.2 or later."
        for name in rtx
        if name not in nodes.NODE_CLASS_MAPPINGS
    ]
    if rtx and not torch.cuda.is_available():
        problems.append("RTX Video effects need a CUDA GPU.")
    elif rtx:
        gpu = torch.cuda.get_device_name()
        if "RTX" not in gpu:
            problems.append(f"RTX Video effects need an RTX GPU; this pod has {gpu}.")
        if "RTXVideoFrameGeneration" in rtx and torch.cuda.get_device_capability() < (8, 9):
            problems.append(
                f"RTX Frame Generation needs an RTX 40 series card or later; this pod has {gpu}."
            )
    return problems


def load_interpolator(options):
    if options.get("interpolate") and options.get("interpolation_method", "rife") == "rife":
        return FrameInterpolationModelLoader.execute(options["interpolation_model"])[0]
    return None


def load_seedvr2(settings):
    return nodes.UNETLoader().load_unet(settings["dit"], "default")[0], nodes.VAELoader().load_vae(
        settings["vae"]
    )[0]


def seedvr2_upscale(images, settings, models=None):
    """The core SeedVR2 blueprint, run in code: resize, pad, encode, one sampling step, decode, colour match."""
    from comfy_extras.nodes_seedvr import (
        SeedVR2Conditioning,
        SeedVR2PostProcessing,
        SeedVR2Preprocess,
        SeedVR2TemporalChunk,
        SeedVR2TemporalMerge,
    )

    height, width = images.shape[1:3]
    scale = settings["scale"]
    resized = comfy.utils.common_upscale(
        images.movedim(-1, 1), round(width * scale), round(height * scale), "lanczos", "disabled"
    ).movedim(1, -1)
    padded = SeedVR2Preprocess.execute(resized)[0]
    model, vae = models or load_seedvr2(settings)
    latent = nodes.VAEEncodeTiled().encode(vae, padded, 512, 128, 64, 8)[0]
    del padded
    if settings.get("chunked"):
        chunks, overlap = SeedVR2TemporalChunk.execute(
            latent, settings.get("temporal_overlap", 0), {"chunking_mode": "auto"}
        )[:2]
    else:
        chunks, overlap = [latent], 0
    sampled = []
    for chunk in chunks:
        nodes.before_node_execution()
        positive, negative = SeedVR2Conditioning.execute(model, chunk)[:2]
        sampled.append(
            nodes.common_ksampler(
                model,
                settings.get("seed", 0),
                1,
                1.0,
                "euler",
                "simple",
                positive,
                negative,
                chunk,
                denoise=1.0,
            )[0]
        )
    merged = (
        SeedVR2TemporalMerge.execute(sampled, overlap)[0] if settings.get("chunked") else sampled[0]
    )
    del latent, chunks, sampled
    decoded = nodes.VAEDecodeTiled().decode(vae, merged, 512, 128, 64, 8)[0]
    output = SeedVR2PostProcessing.execute(
        decoded, resized, settings.get("color_correction", "lab")
    )[0]
    del model, vae, merged, decoded, resized
    mm.soft_empty_cache()
    return output.reshape(-1, *output.shape[-3:])[..., :3].float().cpu()


class SeedVR2Frames:
    """SeedVR2 over a long take a slice at a time, each slice crossfaded into the one before over a few frames, so
    the upscaled take never sits in memory whole. It reads like the frame tensor stream_enhanced slices, in order."""

    def __init__(self, images, settings, size=SEEDVR2_SLICE, blend=SEEDVR2_BLEND):
        self.images, self.settings, self.size, self.blend = images, settings, size, blend
        self.models = load_seedvr2(settings)
        self.offset, self.ready, self.tail, self.consumed = 0, images[:0], None, 0

    def __len__(self):
        return len(self.images)

    def _advance(self):
        start = self.consumed - (len(self.tail) if self.tail is not None else 0)
        end = min(start + self.size, len(self.images))
        out = seedvr2_upscale(self.images[start:end], self.settings, self.models)
        if len(out) != end - start:
            raise RuntimeError(
                f"SeedVR2 returned {len(out)} frames for a {end - start}-frame slice."
            )
        if self.tail is not None:
            count = len(self.tail)
            weight = torch.linspace(1 / (count + 1), count / (count + 1), count).view(-1, 1, 1, 1)
            out[:count] = self.tail * (1 - weight) + out[:count] * weight
        keep = len(out) if end == len(self.images) else len(out) - self.blend
        self.tail = None if keep == len(out) else out[keep:].clone()
        self.ready = torch.cat([self.ready, out[:keep]]) if len(self.ready) else out[:keep]
        self.consumed = end

    def __getitem__(self, key):
        start, stop = key.start or 0, min(len(self), len(self) if key.stop is None else key.stop)
        if start < self.offset:
            raise IndexError("SeedVR2Frames is read in order; earlier frames are already released.")
        while self.offset + len(self.ready) < stop:
            self._advance()
        # Nothing before the requested start is read again.
        self.ready, self.offset = self.ready[start - self.offset :], start
        return self.ready[: stop - start]


def write_audio(audio, directory):
    """Raw float32 samples ffmpeg can mux without any audio library."""
    waveform = audio["waveform"][0].float().cpu()
    path = Path(directory) / "audio.f32"
    path.write_bytes(waveform.t().contiguous().numpy().astype("<f4").tobytes())
    return [
        "-f",
        "f32le",
        "-ar",
        str(audio["sample_rate"]),
        "-ac",
        str(waveform.shape[0]),
        "-i",
        str(path),
    ]


class Encoder:
    """Frames are piped as raw RGB; SDR is tagged BT.709, HDR is 10-bit HEVC tagged BT.2020 with HLG or PQ."""

    def __init__(self, path, width, height, fps, crf, audio_args, hdr=None):
        self.hdr = hdr
        self.width, self.height = width, height
        if hdr:
            transfer = HDR_TRANSFER[hdr["colorspace"]]
            video = [
                "-vf",
                "scale=out_color_matrix=bt2020:out_range=tv",
                "-c:v",
                "libx265",
                "-crf",
                str(crf),
                "-preset",
                "medium",
                "-pix_fmt",
                "yuv420p10le",
                "-tag:v",
                "hvc1",
                "-x265-params",
                f"colorprim=bt2020:transfer={transfer}:colormatrix=bt2020nc:log-level=error",
                "-color_primaries",
                "bt2020",
                "-color_trc",
                transfer,
                "-colorspace",
                "bt2020nc",
            ]
        else:
            video = [
                "-vf",
                "scale=out_color_matrix=bt709:out_range=tv",
                "-c:v",
                "libx264",
                "-crf",
                str(crf),
                "-preset",
                "medium",
                "-pix_fmt",
                "yuv420p",
                "-color_primaries",
                "bt709",
                "-color_trc",
                "bt709",
                "-colorspace",
                "bt709",
            ]
        audio = ["-map", "1:a:0", "-c:a", "aac", "-b:a", "320k"] if audio_args else []
        self.command = [
            "ffmpeg",
            "-hide_banner",
            "-loglevel",
            "error",
            "-nostdin",
            "-y",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb48le" if hdr else "rgb24",
            "-video_size",
            f"{width}x{height}",
            "-framerate",
            str(fps),
            "-i",
            "pipe:0",
            *audio_args,
            "-map",
            "0:v:0",
            *video,
            *audio,
            "-movflags",
            "+faststart",
            str(path),
        ]
        self.errors = tempfile.TemporaryFile(mode="w+t")  # noqa: SIM115 - kept until the encoder closes
        self.process = subprocess.Popen(self.command, stdin=subprocess.PIPE, stderr=self.errors)
        self.written = 0

    def write(self, frames):
        # A few frames at a time: converting a whole chunk at once held several full-size copies of it in RAM.
        for start in range(0, len(frames), WRITE_FRAMES):
            part = frames[start : start + WRITE_FRAMES, ..., :3].float().clamp(0, 1)
            if self.hdr:
                pixels = part.mul(65535).round().to(torch.int32).numpy().astype("<u2")
            else:
                pixels = part.mul(255).round().byte().numpy()
            try:
                assert self.process.stdin is not None  # Popen was called with stdin=PIPE.
                self.process.stdin.write(np.ascontiguousarray(pixels).tobytes())
            except BrokenPipeError:
                self.close()
                raise
        self.written += len(frames)

    def close(self):
        if self.process.stdin and not self.process.stdin.closed:
            self.process.stdin.close()
        code = self.process.wait(timeout=600)
        self.errors.seek(0)
        message = self.errors.read()[-3000:]
        self.errors.close()
        if code:
            raise RuntimeError(f"ffmpeg could not encode the enhanced take: {message}")

    def abort(self):
        self.process.kill()
        self.process.wait()
        self.errors.close()


def interpolate(chunk, options, interp_model):
    factor = options["multiplier"]
    if options.get("interpolation_method", "rife") == "rtx":
        generation = {"generation_type": "frame rate multiplier", "multiplier": factor}
        return vfx_node("RTXVideoFrameGeneration").execute(
            chunk,
            generation,
            options.get("rtx_fg_mode", "MEDIUM"),
            options.get("rtx_fg_shot_detection", True),
            False,
        )[0]
    return FrameInterpolate.execute(interp_model, chunk, factor)[0]


def rtx_upscale(chunk, pixel):
    if "width" not in pixel:
        resize = {"resize_type": "scale by multiplier", "scale": pixel["scale"]}
    elif chunk.shape[2] > pixel["width"] or chunk.shape[1] > pixel["height"]:
        # Already past the target, so there is nothing for an upscaler to do.
        return comfy.utils.common_upscale(
            chunk.movedim(-1, 1), pixel["width"], pixel["height"], "lanczos", "disabled"
        ).movedim(1, -1)
    else:
        resize = {
            "resize_type": "target dimensions",
            "width": pixel["width"],
            "height": pixel["height"],
        }
    return vfx_node("RTXVideoSuperResolution").execute(chunk, resize, pixel["quality"])[0]


def per_frame_effects(chunk, options):
    pixel = options.get("pixel_upscale") or {}
    if pixel.get("method") == "rtx_vsr":
        chunk = rtx_upscale(chunk, pixel)
    return chunk


def hdr_effect(chunk, options):
    hdr = options.get("hdr")
    if not hdr:
        return chunk
    colorspace = "HDR PQ" if hdr["colorspace"] == "PQ" else "HDR"
    return vfx_node("RTXTrueHDR").execute(
        chunk,
        hdr["contrast"],
        hdr["saturation"],
        hdr["middle_gray"],
        hdr["luminance"],
        hdr["debanding"],
        colorspace,
    )[0]


def stream_enhanced(path, images, fps, audio, options, crf, interp_model, watch=None):
    """Chunks overlap by one input frame so every interpolated pair is generated exactly once.
    Stage times add up across chunks; 'write' is the time spent waiting on ffmpeg."""
    watch = watch or Stopwatch()
    interp = options.get("interpolate", False) and len(images) > 1
    factor = options["multiplier"] if interp else 1
    total = len(images)
    size = options.get("chunk_frames", CHUNK_FRAMES)
    upscale_last = interp and options.get("interpolate_first", False)
    rtx = (options.get("pixel_upscale") or {}).get("method") == "rtx_vsr"
    starts = range(0, total - 1, size) if interp else range(0, total, size)
    encoder = None
    last = None
    with tempfile.TemporaryDirectory(prefix=".mmh3-enhance-", dir=path.parent) as temporary:
        audio_args = write_audio(audio, temporary) if audio is not None else []
        watch.lap(
            "prepare"
        )  # So the audio write and pending GPU work aren't charged to the first chunk's step.
        try:
            for number, start in enumerate(starts):
                nodes.before_node_execution()
                end = min(start + size, total - 1) + 1 if interp else min(start + size, total)
                chunk = images[start:end]
                if not upscale_last:
                    chunk = per_frame_effects(chunk, options)
                    watch.lap("rtx upscale" if rtx else "frame effects")
                if interp:
                    chunk = interpolate(chunk, options, interp_model)
                    if number:
                        chunk = chunk[1:]
                    watch.lap("interpolate")
                if upscale_last:
                    # After dropping the overlap frame, so each output frame is upscaled exactly once.
                    chunk = per_frame_effects(chunk, options)
                    watch.lap("rtx upscale" if rtx else "frame effects")
                chunk = hdr_effect(chunk, options)
                watch.lap("hdr")
                chunk = chunk.cpu()
                if encoder is None:
                    encoder = Encoder(
                        path,
                        chunk.shape[2],
                        chunk.shape[1],
                        fps * factor,
                        crf,
                        audio_args,
                        options.get("hdr"),
                    )
                encoder.write(chunk)
                last = chunk[-1:].clone()
                del chunk
                watch.lap("write")
            if encoder is None or last is None:
                raise ValueError("There are too few source frames for this enhancement.")
            pad = 0
            if interp and not options.get("trim_rife_padding", True):
                # Legacy layout: N * factor frames, so the shot lasts exactly as long as its audio.
                pad = factor - 1
                encoder.write(last.expand(pad, -1, -1, -1))
            encoder.close()
            watch.lap("write")
        except BaseException:
            if encoder is not None:
                encoder.abort()
            raise
    return {
        "frames": encoder.written,
        "fps": fps * factor,
        "width": encoder.width,
        "height": encoder.height,
        "pad_frames": pad,
    }
