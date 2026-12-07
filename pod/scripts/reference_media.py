"""Decode staged stills, masks, video and audio for the MiniMax H3 VAE builder."""

from __future__ import annotations

import json
import math
import subprocess
import tempfile
import threading
import wave
from collections.abc import Callable
from pathlib import Path
from typing import Any

VIDEO_DECODE_TIMEOUT_S = 600


def load_image_tensor(path: Path) -> Any:
    import torch
    from PIL import Image, ImageOps

    with Image.open(path) as img:
        rgb = ImageOps.exif_transpose(img).convert("RGB")
        w, h = rgb.size
        arr = torch.frombuffer(bytearray(rgb.tobytes()), dtype=torch.uint8).reshape(h, w, 3)
    return (arr.float() / 255.0).unsqueeze(0).clamp(0.0, 1.0).contiguous()


def load_mask_tensor(path: Path) -> Any:
    import torch
    from PIL import Image, ImageOps

    with Image.open(path) as img:
        gray = ImageOps.exif_transpose(img).convert("L")
        w, h = gray.size
        arr = torch.frombuffer(bytearray(gray.tobytes()), dtype=torch.uint8).reshape(h, w)
    return (arr.float() / 255.0).unsqueeze(0).clamp(0.0, 1.0).contiguous()


def _parse_rate(raw: Any) -> float:
    if raw is None:
        return 0.0
    text = str(raw).strip()
    if not text:
        return 0.0
    try:
        if "/" in text:
            num_s, den_s = text.split("/", 1)
            numer, denom = float(num_s), float(den_s)
            if not math.isfinite(numer) or not math.isfinite(denom) or numer <= 0 or denom <= 0:
                return 0.0
            return numer / denom
        value = float(text)
    except ValueError:
        return 0.0
    return value if math.isfinite(value) and value > 0 else 0.0


def _stream_rotation_degrees(stream: dict[str, Any]) -> int:
    side_data = stream.get("side_data_list")
    if isinstance(side_data, list):
        for entry in side_data:
            if isinstance(entry, dict) and entry.get("rotation") is not None:
                try:
                    angle = float(entry["rotation"])
                except (TypeError, ValueError):
                    continue
                if math.isfinite(angle):
                    return round(angle)
    tags = stream.get("tags")
    if isinstance(tags, dict):
        for key, value in tags.items():
            if isinstance(key, str) and key.lower() == "rotate" and value is not None:
                try:
                    angle = float(value)
                except (TypeError, ValueError):
                    continue
                if math.isfinite(angle):
                    return round(angle)
    return 0


def load_video_tensor(
    path: Path, *, decode_size: Callable[[int, int], tuple[int, int]] | None = None
) -> tuple[Any, float]:
    """Decodes a clip to float RGB frames in [0, 1].

    `decode_size` maps the displayed source size to the size to decode at; ffmpeg scales while
    decoding and frames are read one at a time, so peak memory follows the decoded size.
    """
    import torch

    probe_out = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_streams",
            "-of",
            "json",
            str(path),
        ],
        capture_output=True,
        text=True,
        check=True,
        timeout=120,
    ).stdout
    streams = json.loads(probe_out).get("streams") or []
    if not streams:
        raise ValueError(f"{path.name} contains no video stream")
    stream = streams[0]
    width, height = int(stream["width"]), int(stream["height"])
    # ffmpeg auto-rotates rawvideo output using display rotation metadata.
    if abs(_stream_rotation_degrees(stream)) % 180 == 90:
        width, height = height, width
    fps = _parse_rate(stream.get("avg_frame_rate"))
    if fps <= 0:
        fps = _parse_rate(stream.get("r_frame_rate"))
    if fps <= 0:
        raise ValueError(
            f"{path.name} has no valid frame rate "
            f"(avg_frame_rate={stream.get('avg_frame_rate')!r}, "
            f"r_frame_rate={stream.get('r_frame_rate')!r})"
        )
    out_w, out_h = decode_size(width, height) if decode_size else (width, height)
    command = ["ffmpeg", "-nostdin", "-v", "error", "-i", str(path)]
    if (out_w, out_h) != (width, height):
        command += ["-vf", f"scale={out_w}:{out_h}:flags=lanczos"]
    command += ["-f", "rawvideo", "-pix_fmt", "rgb24", "-"]
    frame_bytes = out_w * out_h * 3
    if frame_bytes <= 0:
        raise ValueError(f"{path.name} has invalid dimensions {out_w}x{out_h}")
    raw_frames: list[Any] = []
    # Drain diagnostics to a file: a full stderr pipe can otherwise block ffmpeg's stdout.
    with (
        tempfile.TemporaryFile() as errors,
        subprocess.Popen(command, stdout=subprocess.PIPE, stderr=errors) as proc,
    ):
        assert proc.stdout is not None
        expired = threading.Event()

        def abort() -> None:
            expired.set()
            proc.kill()

        deadline = threading.Timer(VIDEO_DECODE_TIMEOUT_S, abort)
        deadline.start()
        try:
            while chunk := proc.stdout.read(frame_bytes):
                if len(chunk) != frame_bytes:
                    if expired.is_set():
                        break
                    raise ValueError(f"{path.name} decoded to an unexpected byte length")
                raw_frames.append(torch.frombuffer(bytearray(chunk), dtype=torch.uint8))
            status = proc.wait()
        except BaseException:
            proc.kill()
            raise
        finally:
            deadline.cancel()
            deadline.join()
        if expired.is_set():
            raise subprocess.TimeoutExpired(command, VIDEO_DECODE_TIMEOUT_S)
        if status:
            errors.seek(0)
            raise subprocess.CalledProcessError(status, command, stderr=errors.read())
    if not raw_frames:
        raise ValueError(f"{path.name} decoded to an unexpected byte length")
    frames = torch.empty((len(raw_frames), out_h, out_w, 3), dtype=torch.float32)
    for index in range(len(raw_frames)):
        frames[index] = raw_frames[index].reshape(out_h, out_w, 3).float() / 255.0
        raw_frames[index] = None
    return frames, fps


def _load_wav_stdlib(path: Path) -> tuple[Any, int]:
    import struct

    import torch

    with wave.open(str(path), "rb") as wf:
        channels = wf.getnchannels()
        sampwidth = wf.getsampwidth()
        sample_rate = wf.getframerate()
        n_frames = wf.getnframes()
        raw = wf.readframes(n_frames)
    if channels not in (1, 2) or n_frames < 1:
        raise ValueError(f"{path.name} must be a non-empty mono or stereo WAV file")
    if sampwidth == 2:
        values = struct.unpack(f"<{n_frames * channels}h", raw)
        tensor = torch.tensor(values, dtype=torch.float32) / 32768.0
    elif sampwidth == 4:
        values = struct.unpack(f"<{n_frames * channels}i", raw)
        tensor = torch.tensor(values, dtype=torch.float32) / 2147483648.0
    elif sampwidth == 1:
        values = struct.unpack(f"<{n_frames * channels}B", raw)
        tensor = (torch.tensor(values, dtype=torch.float32) - 128.0) / 128.0
    else:
        raise ValueError(f"unsupported WAV sample width {sampwidth} bytes in {path.name}")
    waveform = tensor.reshape(n_frames, channels).transpose(0, 1).unsqueeze(0).contiguous()
    return waveform, int(sample_rate)


def load_audio_tensor(path: Path) -> tuple[Any, int]:
    import torch

    try:
        probe_out = subprocess.run(
            [
                "ffprobe",
                "-v",
                "error",
                "-select_streams",
                "a:0",
                "-show_entries",
                "stream=sample_rate,channels",
                "-of",
                "json",
                str(path),
            ],
            capture_output=True,
            text=True,
            check=True,
            timeout=120,
        ).stdout
        streams = json.loads(probe_out).get("streams") or []
        if not streams:
            raise ValueError(f"{path.name} contains no audio stream")
        source_sr = int(streams[0]["sample_rate"])
        channels = min(2, max(1, int(streams[0].get("channels", 1))))
        decoded = subprocess.run(
            [
                "ffmpeg",
                "-nostdin",
                "-v",
                "error",
                "-i",
                str(path),
                "-ac",
                str(channels),
                "-ar",
                str(source_sr),
                "-f",
                "f32le",
                "-",
            ],
            capture_output=True,
            check=True,
            timeout=600,
        ).stdout
        if len(decoded) < 4 * channels or len(decoded) % (4 * channels) != 0:
            raise ValueError(f"{path.name} decoded to an unexpected audio byte length")
        n_samples = len(decoded) // (4 * channels)
        tensor = torch.frombuffer(bytearray(decoded), dtype=torch.float32).reshape(
            n_samples, channels
        )
        return tensor.transpose(0, 1).unsqueeze(0).contiguous(), source_sr
    except FileNotFoundError:
        if path.suffix.lower() == ".wav":
            return _load_wav_stdlib(path)
        raise


if __name__ == "__main__":
    import argparse

    argparse.ArgumentParser(description=__doc__).parse_args()
