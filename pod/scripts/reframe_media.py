"""Stage a short masked section and paste only the approved pixels into the original take."""

import base64
import json
import re
import subprocess
import sys
from dataclasses import asdict, dataclass

if __name__ == "__main__" and "--help" in sys.argv:
    print(__doc__)
    sys.exit()

import render_serverless as worker


def probe(file):
    data = subprocess.check_output(
        [
            "ffprobe",
            "-v",
            "error",
            "-protocol_whitelist",
            "file",
            "-show_streams",
            "-of",
            "json",
            file,
        ],
        timeout=25,
    )
    return json.loads(data)["streams"]


def ffmpeg(*args):
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", *args], check=True, timeout=180)


def receive(root, assets, name, suffix):
    if not re.fullmatch(r"[a-f0-9]{64}\." + suffix, name):
        raise ValueError("Expected a frozen file name")
    item = assets[name]
    if item["sha256"] != name.split(".")[0]:
        raise ValueError("Wrong media reference")
    dst = root / name
    if "data" in item:
        dst.write_bytes(base64.b64decode(item["data"], validate=True))
    else:
        worker.fetch(item, dst)
    worker.verify(dst, item["sha256"], item.get("bytes"))
    return dst


@dataclass(frozen=True)
class Window:
    start: int
    length: int
    lo: int
    hi: int
    box: tuple[int, int, int, int]
    redraw: tuple[int, int, int, int]
    feather: int

    @classmethod
    def plan(cls, spec, width, height, frames):
        first, end = spec["first_frame"], spec["end_frame"]
        x, y, w, h = spec["box"]
        feather = spec["feather"]
        if not (
            all(type(n) is int for n in (first, end, x, y, w, h, feather))
            and 0 <= first < end <= frames
            and end - first <= 158
            and 0 <= x < x + w <= width
            and 0 <= y < y + h <= height
            and 0 <= feather <= min(w, h) // 2
        ):
            raise ValueError("Mark a region inside the shot for at most 158 frames.")
        lead = min(13, first, 158 - (end - first))
        length = next(n for n in range(22, 159, 17) if n >= end - first + lead)
        start = max(0, min(first - lead, frames - length))
        left, top = max(0, x // 32 * 32 - 32), max(0, y // 32 * 32 - 32)
        right = min(width, (x + w + 31) // 32 * 32 + 32)
        bottom = min(height, (y + h + 31) // 32 * 32 + 32)
        return cls(
            start,
            length,
            first - start,
            end - start,
            (x, y, w, h),
            (left, top, right - left, bottom - top),
            feather,
        )


def stage(payload, root, *, speech=False):
    node = payload["graph"]["10"]
    if node["class_type"] != "StudioReFrame":
        raise ValueError("Expected a ReFrame repair")
    spec = node["inputs"]
    source = receive(root, payload["assets"], spec["source"], "(mp4|mov)")
    streams = probe(source)
    (video,) = [s for s in streams if s["codec_type"] == "video"]
    tracks = [s for s in streams if s["codec_type"] == "audio"]
    width, height, total = video["width"], video["height"], int(video["nb_frames"])
    if (
        video["avg_frame_rate"] != "24/1"
        or width % 32
        or height % 32
        or width * height > 1344 * 768
        or len(tracks) > 1
        or not 0 < total <= 3601
    ):
        raise ValueError("Use a 24 fps H3 picture of at most 1344 × 768 pixels.")
    plan = Window.plan(spec, width, height, total)
    x, y, w, h = plan.box
    dst = root / "input"
    dst.mkdir()
    line = None
    track = tracks[0] if tracks else None
    if bool(spec.get("audio")) != speech:
        raise ValueError("Choose the recording worker only for a performed line.")
    if speech:
        line = receive(root, payload["assets"], spec["audio"], "wav")
        (info,) = probe(line)
        track = track or info
        if track["channels"] not in (1, 2):
            raise ValueError("Use a mono or stereo soundtrack.")
        if (
            not info["codec_name"].startswith("pcm_")
            or info["channels"] not in (1, 2)
            or float(info["duration"]) > (plan.hi - plan.lo) / 24 + 0.0001
        ):
            raise ValueError("Choose a mono or stereo PCM WAV that fits the marks.")
        return spec, (source, plan, total, bool(tracks), line, track)
    ffmpeg(
        "-i",
        source,
        "-vf",
        f"trim=start_frame={plan.start}:end_frame={plan.start + plan.length},setpts=PTS-STARTPTS,tpad=stop_mode=clone:stop={max(0, plan.start + plan.length - total)},drawbox=x={x}:y={y}:w={w}:h={h}:color=0x808080:t=fill:enable='between(n,{plan.lo},{plan.hi - 1})'",
        "-an",
        "-c:v",
        "libx264",
        "-threads",
        "4",
        "-crf",
        "6",
        "-pix_fmt",
        "yuv444p",
        dst / "structure.mp4",
    )
    text = spec["change"]
    if (
        not isinstance(text, str)
        or not 0 < len(text.strip()) <= 12000
        or type(spec["seed"]) is not int
        or not 0 <= spec["seed"] < 2**63
    ):
        raise ValueError("Expected a repair direction and seed")
    prompt = (
        "<Video 1> is a rough cut with a grey gap. Restore the missing region in the same shot. "
        + text
        + "\nintegrated_multimodal_description: [Shot 1] "
        + text
        + "\noverall_soundscape: "
        + "N/A"
        + "\nnon_diegetic_music: N/A"
    )
    return dict(
        graph=dict(
            width=width, height=height, frames=plan.length, seed=spec["seed"], description=prompt
        ),
        rectangle=[*plan.redraw, plan.lo, plan.hi],
        assets={"structure.mp4": {}},
    ), (source, plan, total, bool(tracks), line, track)


def paste(source, movie, target, plan, total, *, patches=None):
    """Pair pictures by ordinal, independent of the two decoders' timestamps."""
    from fractions import Fraction

    import av  # ty: ignore[import-not-found]  # Installed in the render environment.
    import numpy as np

    x, y, w, h = plan.box
    from contextlib import nullcontext

    with (
        av.open(source) as base,
        av.open(movie) if patches is None else nullcontext() as edit,
        av.open(target, "w") as dest,
    ):
        stream = dest.add_stream("libx264", rate=Fraction(24, 1))
        stream.width, stream.height = base.streams.video[0].width, base.streams.video[0].height
        stream.pix_fmt = "yuv420p"
        for key in ("color_primaries", "color_trc", "colorspace", "color_range"):
            setattr(stream.codec_context, key, getattr(base.streams.video[0].codec_context, key))
        stream.options = {"crf": "12", "preset": "fast", "threads": "4"}

        def ramp(start, n, bound):
            row = np.arange(n, dtype=np.float32)
            d = np.full(n, plan.feather + 1, dtype=np.float32)
            if start > 0:
                d = np.minimum(d, row + 1)
            if start + n < bound:
                d = np.minimum(d, n - row)
            return d / (plan.feather + 1)

        alpha = np.minimum(ramp(x, w, stream.width)[None, :], ramp(y, h, stream.height)[:, None])[
            ..., None
        ]
        if patches is None:
            assert edit is not None
            frames = edit.decode(video=0)
            for _ in range(plan.lo):
                next(frames)
            patches = (frame.to_ndarray(format="rgb24")[y : y + h, x : x + w] for frame in frames)
        count = 0
        for i, frame in enumerate(base.decode(video=0)):
            if plan.lo <= i - plan.start < plan.hi:
                original = frame.to_ndarray(format="rgb24").copy()
                box = original[y : y + h, x : x + w]
                patch = next(patches)
                box[:] = np.rint(box * (1 - alpha) + patch * alpha)
                frame = av.VideoFrame.from_ndarray(original, format="rgb24")
            frame.pts = i
            frame.time_base = Fraction(1, 24)
            dest.mux(stream.encode(frame))
            count += 1
        dest.mux(stream.encode())
        if count != total:
            raise ValueError(f"Source decoded {count} frames instead of {total}")


def composite(root, movie, source, plan, total, has_audio, line, track):
    picture = root / "picture.mp4"
    subprocess.run(
        [worker.PYTHON, __file__, source, movie, picture, json.dumps(asdict(plan)), str(total)],
        check=True,
        timeout=220,
    )
    return soundtrack(root, picture, source, plan, total, has_audio, line, track)


def soundtrack(root, picture, source, plan, total, has_audio, line, track):
    first, end = plan.start + plan.lo, plan.start + plan.hi
    args = ["-i", source, "-i", picture]
    audio = ["-map", "0:a?", "-c:a", "copy"]
    if line is not None:
        # The speech encoder uses a separate guide. Cut the approved
        # recording into the original mix at the soundtrack's own sample rate.
        args += ["-i", line]
        rate = int(track["sample_rate"])
        layout = "mono" if track["channels"] == 1 else "stereo"
        a, b, n = (round(f * rate / 24) for f in (first, end, total))
        fmt = f"aformat=sample_fmts=fltp:sample_rates={rate}:channel_layouts={layout}"
        filters = f"[2:a]{fmt},atrim=end_sample={b - a},asetpts=PTS-STARTPTS,adelay={a}S:all=1,apad,atrim=end_sample={n}[line]"
        if has_audio:
            filters += f";[0:a]{fmt},aeval='if(between(n,{a},{b - 1}),0,val(ch))':c=same[base];[line][base]amix=inputs=2:duration=first:normalize=0[a]"
        audio = ["-map", "[a]" if has_audio else "[line]", "-c:a", "pcm_f32le"]
    result = root / "shot_0001.mov"
    ffmpeg(
        *args,
        *(["-filter_complex", filters] if line is not None else []),
        "-map",
        "1:v:0",
        *audio,
        "-c:v",
        "copy",
        "-movflags",
        "+faststart",
        result,
    )
    streams = probe(result)
    (video,) = [s for s in streams if s["codec_type"] == "video"]
    tracks = sum(s["codec_type"] == "audio" for s in streams)
    if int(video["nb_frames"]) != total or tracks != int(has_audio or line is not None):
        raise ValueError(
            f"Repair changed the shot duration or track count: {video['nb_frames']}/{total} frames, {tracks} sound tracks"
        )
    return result


if __name__ == "__main__":
    paste(*sys.argv[1:4], Window(**json.loads(sys.argv[4])), int(sys.argv[5]))
