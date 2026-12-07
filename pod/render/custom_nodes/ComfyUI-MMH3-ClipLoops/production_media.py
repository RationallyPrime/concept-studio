"""Frame-accurate media IO for Take review and placement finishes. All frame ranges are half-open."""

import json
import subprocess
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path
from uuid import uuid4

import folder_paths
import numpy as np
import torch

FPS = 24
FFMPEG = ("ffmpeg", "-nostdin", "-v", "error")


def input_file(name: str) -> Path:
    root = Path(folder_paths.get_input_directory()).resolve()
    file = (root / name).resolve()
    if not file.is_relative_to(root) or not file.is_file():
        raise ValueError("Restore the staged production input.")
    return file


def probe(path: Path, *options: str) -> dict:
    command = ["ffprobe", "-v", "error", "-of", "json", *options, str(path)]
    return json.loads(subprocess.check_output(command))


@dataclass
class TakeVideo:
    path: Path
    width: int
    height: int
    count: int
    audio: list[dict]

    @classmethod
    def open(cls, path: Path):
        streams = probe(path, "-show_streams")["streams"]
        (video,) = (s for s in streams if s["codec_type"] == "video")
        frames = probe(
            path, "-select_streams", "v:0", "-show_entries", "frame=best_effort_timestamp"
        )["frames"]
        tick = Fraction(video["time_base"])
        # FFprobe and AVFoundation can round a PTS to the container's clock.
        if (
            not frames
            or any(
                abs(int(frame["best_effort_timestamp"]) * tick - Fraction(i, FPS))
                > Fraction(1, 1000)
                for i, frame in enumerate(frames)
            )
            or abs(int(video["duration_ts"]) * tick - Fraction(len(frames), FPS))
            > Fraction(1, 1000)
        ):
            raise ValueError("Production media must start at zero and run at 24 frames per second.")
        if any(side.get("rotation", 0) for side in video.get("side_data_list", [])):
            raise ValueError("Production media must have upright stored pixels.")
        return cls(
            path,
            video["width"],
            video["height"],
            len(frames),
            [s for s in streams if s["codec_type"] == "audio"],
        )

    @contextmanager
    def decode(self):
        args = [
            *FFMPEG,
            "-noautorotate",
            "-i",
            str(self.path),
            "-map",
            "0:v:0",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "-fps_mode",
            "passthrough",
            "pipe:1",
        ]
        with subprocess.Popen(args, stdout=subprocess.PIPE) as process:
            channel = process.stdout
            assert channel is not None
            size = self.width * self.height * 3

            def frames() -> Iterator[torch.Tensor]:
                for _ in range(self.count):
                    rgb = channel.read(size)
                    if len(rgb) != size:
                        raise ValueError(
                            "The source frame stream ended before its recorded out-point."
                        )
                    pixels = np.frombuffer(rgb, dtype=np.uint8).reshape(self.height, self.width, 3)
                    yield torch.from_numpy(pixels.copy()).float().div_(255)
                if channel.read(1) or process.wait():
                    raise ValueError("Could not decode exactly the recorded frames.")

            try:
                yield frames()
            finally:
                process.kill()


@contextmanager
def output_movie():
    folder = Path(folder_paths.get_output_directory()) / "production"
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / f"{uuid4()}.mov"
    try:
        yield path
    except BaseException:
        path.unlink(missing_ok=True)
        raise


def result(path):
    return {"ui": {"files": [{"filename": path.name, "subfolder": "production", "type": "output"}]}}


def save_stitched(video, images, output):
    if images.shape != (video.count, video.height, video.width, 3):
        raise ValueError("The stitched take does not cover its parent's complete picture.")
    # The child must play natively on the Mac (AVFoundation cannot decode RGB or 4:4:4 AVC),
    # and survive another repair with no visible loss: ProRes 4444 XQ keeps full-resolution
    # chroma at 10 bits, within a level or two of the stitched RGB. Copy the source's audio.
    args = [
        *FFMPEG,
        "-f",
        "rawvideo",
        "-pixel_format",
        "rgb24",
        "-video_size",
        f"{video.width}x{video.height}",
        "-framerate",
        str(FPS),
        "-i",
        "pipe:0",
        "-i",
        str(video.path),
        "-map",
        "0:v:0",
        "-map",
        "1:a?",
        "-c:v",
        "prores_ks",
        "-profile:v",
        "5",
        "-pix_fmt",
        "yuv444p10le",
        "-vendor",
        "apl0",
        "-c:a",
        "copy",
        str(output),
    ]
    with subprocess.Popen(args, stdin=subprocess.PIPE) as process:
        assert process.stdin is not None
        try:
            for group in images.split(4):
                pixels = group.detach().cpu().clamp(0, 1).mul(255).round().byte().contiguous()
                process.stdin.write(pixels.numpy().tobytes())
            process.stdin.close()
            if process.wait():
                raise ValueError("Could not save the repaired take.")
        finally:
            process.kill()


def pcm(path, rate, channels):
    args = [
        *FFMPEG,
        "-i",
        str(path),
        "-map",
        "0:a:0",
        "-ar",
        str(rate),
        "-ac",
        str(channels),
        "-f",
        "f32le",
        "pipe:1",
    ]
    return subprocess.check_output(args)


def replace_dialogue(video, recording, first, end, output):
    if not 0 <= first < end <= video.count:
        raise ValueError("Mark a nonempty dialogue interval inside this take.")
    if len(video.audio) != 1:
        raise ValueError("Dialogue replacement needs one original audio track.")
    source = video.audio[0]
    line = probe(recording, "-show_streams", "-show_format")
    if line["format"]["format_name"] != "wav" or len(line["streams"]) != 1:
        raise ValueError("Supply the replacement as a PCM WAV recording.")
    wav = line["streams"][0]
    if not wav["codec_name"].startswith("pcm_") or wav["channels"] not in (1, 2):
        raise ValueError("Supply a mono or stereo PCM WAV recording.")
    if source["channels"] not in (1, 2) or int(source.get("start_pts", 0)) != 0:
        raise ValueError("The source soundtrack must be mono or stereo and start with the picture.")
    duration = Fraction(end - first, FPS)
    if abs(wav["duration_ts"] * Fraction(wav["time_base"]) - duration) > Fraction(
        1, int(wav["sample_rate"])
    ):
        raise ValueError("The recording must fill exactly the marked interval.")
    rate, channels = int(source["sample_rate"]), source["channels"]
    sample_bytes = channels * 4
    a, b = (round(Fraction(i * rate, FPS)) for i in (first, end))
    length = round(int(source["duration_ts"]) * Fraction(source["time_base"]) * rate)
    original = bytearray(pcm(video.path, rate, channels)[: length * sample_bytes])
    if b * sample_bytes > len(original):
        raise ValueError("The marked line runs beyond the original soundtrack.")
    replace = pcm(recording, rate, channels)
    # Rounding each absolute boundary at the source rate may differ from rounding
    # the relative recording length by one sample. Pad that one sample with silence.
    count = (b - a) * sample_bytes
    if abs(len(replace) - count) > sample_bytes:
        raise ValueError("The decoded replacement length differs from the marked interval.")
    original[a * sample_bytes : b * sample_bytes] = replace[:count].ljust(count, b"\0")
    args = [
        *FFMPEG,
        "-i",
        str(video.path),
        "-f",
        "f32le",
        "-ar",
        str(rate),
        "-ac",
        str(channels),
        "-i",
        "pipe:0",
        "-map",
        "0:v:0",
        "-map",
        "1:a:0",
        "-c:v",
        "copy",
        "-c:a",
        "pcm_f32le",
        str(output),
    ]
    subprocess.run(args, input=original, check=True)
