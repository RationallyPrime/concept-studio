"""Assembly of saved shots into one movie with FFmpeg. Only file references are accumulated."""

import json
import subprocess
import tempfile
from pathlib import Path

import folder_paths
import nodes

from .frames import write_audio
from .runs import (
    latest_suffix,
    now_iso,
    parse_selection,
    read_manifest,
    run_directory,
    saved_indices,
    write_json,
)
from .slate import render_slate

HDR_TRANSFERS = ("arib-std-b67", "smpte2084")
LOUDNORM = "loudnorm=I=-16:TP=-1.5:LRA=11,aresample=48000"


def probe_assembly_streams(path):
    result = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-show_entries",
            (
                "stream=codec_type,codec_name,profile,width,height,pix_fmt,time_base,r_frame_rate,sample_rate,channels,"
                "channel_layout,color_transfer"
            ),
            "-of",
            "json",
            str(path),
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    return json.loads(result.stdout)["streams"]


def probe_audio_duration(path):
    result = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "a:0",
            "-show_entries",
            "stream=duration",
            "-of",
            "json",
            str(path),
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    streams = json.loads(result.stdout)["streams"]
    return float(streams[0]["duration"]) if streams and "duration" in streams[0] else None


def frame_rate(streams):
    numerator, denominator = next(s for s in streams if s["codec_type"] == "video")[
        "r_frame_rate"
    ].split("/")
    return int(numerator) / int(denominator)


def padding_frames(original, enhanced):
    """Frames an enhancement repeated after its true last frame. Old records predate pad_frames, so infer it."""
    if enhanced is None:
        return 0
    if "pad_frames" in enhanced:
        return enhanced["pad_frames"]
    factor = round(enhanced["fps"] / original["fps"])
    if factor < 2:
        return 0
    return max(0, enhanced["frames"] - ((original["frames"] - 1) * factor + 1))


def codec_args(codec, crf, hdr_transfer):
    if codec == "prores":
        video = ["-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le"]
    elif codec == "h265" or hdr_transfer:
        params = "log-level=error"
        if hdr_transfer:
            params += f":colorprim=bt2020:transfer={hdr_transfer}:colormatrix=bt2020nc"
        video = [
            "-c:v",
            "libx265",
            "-crf",
            str(crf),
            "-preset",
            "medium",
            "-tag:v",
            "hvc1",
            "-pix_fmt",
            "yuv420p10le" if hdr_transfer else "yuv420p",
            "-x265-params",
            params,
        ]
    else:
        video = ["-c:v", "libx264", "-crf", str(crf), "-preset", "medium", "-pix_fmt", "yuv420p"]
    if hdr_transfer:
        video += [
            "-color_primaries",
            "bt2020",
            "-color_trc",
            hdr_transfer,
            "-colorspace",
            "bt2020nc",
        ]
    audio = ["-c:a", "pcm_s24le"] if codec == "prores" else ["-c:a", "aac", "-b:a", "320k"]
    return video, audio


def seam_crossfades(items, fps):
    """Audio crossfade at each seam equal to the video removed there, so picture and sound stay locked.

    Shot i's audio is placed so its sample at the first kept frame lines up with that frame on the timeline;
    the overlap with the previous shot's audio is then exactly what the crossfade has to absorb."""
    starts, timeline = [], 0.0
    for item in items:
        starts.append(timeline - item["first"] / fps)
        timeline += (item["last"] - item["first"]) / fps
    return [
        max(0.002, starts[i - 1] + items[i - 1]["audio"] - starts[i]) for i in range(1, len(items))
    ]


def write_metadata_file(path, metadata):
    """Writes the comment tag as an FFmetadata file. A workflow's JSON easily passes Linux's 128 KiB limit on a
    single command-line argument (E2BIG, 'Argument list too long'), so it never goes on the command line."""
    value = json.dumps(metadata)
    for char in ("\\", "=", ";", "#", "\n"):
        value = value.replace(char, "\\" + char)
    Path(path).write_text(f";FFMETADATA1\ncomment={value}\n", encoding="utf-8")
    return path


def with_metadata(command, metadata_path):
    """Adds the metadata file as the last input and returns (command, output arguments). Without a file,
    every tag from the shots is dropped."""
    if metadata_path is None:
        return command, ["-map_metadata", "-1"]
    index = command.count("-i")
    return [*command, "-f", "ffmetadata", "-i", str(metadata_path)], ["-map_metadata", str(index)]


def build_command(
    items,
    destination,
    seamless,
    codec,
    crf,
    loudnorm,
    external_audio_args,
    metadata_path,
    hdr,
    slate_path=None,
    slate_frames=0,
):
    """items carry path, frames, first/last kept frame and audio length. Copy when nothing needs re-encoding.
    metadata_path is an FFmetadata file from write_metadata_file, or None to strip metadata."""
    video_args, audio_args = codec_args(codec, crf, hdr)
    source_codecs = {item["codec"] for item in items}
    has_slate = bool(slate_path and slate_frames > 0)
    copyable = (
        not has_slate
        and not seamless
        and not loudnorm
        and not external_audio_args
        and source_codecs == {"hevc" if codec == "h265" else "h264"}
        and codec != "prores"
    )
    command = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-nostdin", "-y"]
    if copyable:
        # Video packets are copied; audio is decoded per shot and joined, because copied AAC keeps every
        # shot's encoder priming and drifts about 20-35 ms per seam.
        concat = Path(destination).parent / "clips.ffconcat"
        concat.write_text(
            "ffconcat version 1.0\n"
            + "".join("file '" + str(item["path"]).replace("'", "'\\''") + "'\n" for item in items),
            encoding="utf-8",
        )
        command += ["-f", "concat", "-safe", "0", "-i", str(concat)]
        if not all(item["has_audio"] for item in items):
            command, metadata_args = with_metadata(command, metadata_path)
            return [
                *command,
                "-map",
                "0:v:0",
                "-c",
                "copy",
                *metadata_args,
                "-movflags",
                "+faststart",
                str(destination),
            ]
        for item in items:
            command += ["-i", str(item["path"])]
        command, metadata_args = with_metadata(command, metadata_path)
        audio = (
            "".join(f"[{i + 1}:a:0]" for i in range(len(items)))
            + f"concat=n={len(items)}:v=0:a=1[aout]"
        )
        return [
            *command,
            "-filter_complex",
            audio,
            "-map",
            "0:v:0",
            "-map",
            "[aout]",
            "-c:v",
            "copy",
            "-c:a",
            "aac",
            "-b:a",
            "320k",
            *metadata_args,
            "-movflags",
            "+faststart",
            str(destination),
        ]
    for item in items:
        command += ["-i", str(item["path"])]
    next_input = len(items)
    audio_input = None
    if external_audio_args:
        audio_input = next_input
        command += external_audio_args
        next_input += 1
    slate_input = None
    fps, width, height = items[0]["fps"], items[0]["width"], items[0]["height"]
    if has_slate:
        slate_input = next_input
        command += ["-loop", "1", "-framerate", f"{fps:.6f}", "-i", str(slate_path)]
        next_input += 1
    command, metadata_args = with_metadata(command, metadata_path)

    filters = []
    video_parts = []
    if has_slate:
        filters.append(
            f"[{slate_input}:v:0]trim=end_frame={slate_frames},fps={fps:.6f},"
            f"scale={width}:{height}:flags=lanczos,setsar=1,setpts=PTS-STARTPTS[vslate]"
        )
        video_parts.append("[vslate]")
    for i, item in enumerate(items):
        trim = (
            ""
            if (item["first"], item["last"]) == (0, item["frames"])
            else f"trim=start_frame={item['first']}:end_frame={item['last']},"
        )
        filters.append(f"[{i}:v:0]{trim}setsar=1,setpts=PTS-STARTPTS[v{i}]")
        video_parts.append(f"[v{i}]")
    filters.append("".join(video_parts) + f"concat=n={len(video_parts)}:v=1:a=0[vout]")

    body_label = "abody" if has_slate else "aout"
    has_any_audio = bool(external_audio_args) or any(item["has_audio"] for item in items)
    if not has_any_audio:
        movflags = [] if codec == "prores" else ["-movflags", "+faststart"]
        return [
            *command,
            "-filter_complex",
            ";".join(filters),
            "-map",
            "[vout]",
            *video_args,
            *metadata_args,
            *movflags,
            str(destination),
        ]
    if external_audio_args:
        filters.append(
            f"[{audio_input}:a:0]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,"
            f"apad[{body_label}]"
        )
    else:
        for i, item in enumerate(items):
            if not item["has_audio"]:
                raise ValueError(
                    f"Shot {item['index']} has no audio; connect external audio to replace it."
                )
            normalize = f",{LOUDNORM}" if loudnorm else ""
            filters.append(
                f"[{i}:a:0]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo"
                f"{normalize},asetpts=PTS-STARTPTS[a{i}]"
            )
        if seamless and len(items) > 1:
            last = "a0"
            for i, fade in enumerate(seam_crossfades(items, fps), 1):
                filters.append(f"[{last}][a{i}]acrossfade=d={fade:.6f}:c1=tri:c2=tri[cross{i}]")
                last = f"cross{i}"
            filters.append(f"[{last}]anull[{body_label}]")
        else:
            filters.append(
                "".join(f"[a{i}]" for i in range(len(items)))
                + f"concat=n={len(items)}:v=0:a=1[{body_label}]"
            )
    if has_slate:
        slate_samples = max(1, round(48000 * slate_frames / fps))
        filters.append(
            f"anullsrc=channel_layout=stereo:sample_rate=48000,"
            f"aformat=sample_fmts=fltp:channel_layouts=stereo,"
            f"atrim=end_sample={slate_samples},asetpts=PTS-STARTPTS[aslate]"
        )
        filters.append("[aslate][abody]concat=n=2:v=0:a=1[aout]")
    movflags = [] if codec == "prores" else ["-movflags", "+faststart"]
    return [
        *command,
        "-filter_complex",
        ";".join(filters),
        "-map",
        "[vout]",
        "-map",
        "[aout]",
        *video_args,
        *audio_args,
        "-shortest",
        *metadata_args,
        *movflags,
        str(destination),
    ]


def run_ffmpeg(command, what):
    result = subprocess.run(command, capture_output=True, text=True, check=False)
    if result.returncode:
        raise RuntimeError(f"FFmpeg could not {what}: {result.stderr.strip()[-3000:]}")


class MMH3AssembleScene:
    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "run": ("MMH3_RUN",),
                "source": (
                    ["auto", "original", "enhanced"],
                    {
                        "tooltip": "auto uses the enhancement if every selected take has it, otherwise the originals."
                    },
                ),
                "selection": (
                    "STRING",
                    {"default": "all", "tooltip": '"all", or shots and ranges such as "1,3-5".'},
                ),
                "enhancement_suffix": (
                    "STRING",
                    {"default": "auto", "tooltip": "auto picks the newest enhancement."},
                ),
                "filename_prefix": ("STRING", {"default": "scene"}),
            },
            "optional": {
                "seamless": ("BOOLEAN", {"default": False}),
                "embed_metadata": ("BOOLEAN", {"default": True}),
                "codec": (
                    ["h264", "h265", "prores"],
                    {"tooltip": "ProRes writes a .mov. HDR takes always get 10-bit HEVC."},
                ),
                "crf": ("INT", {"default": 10, "min": 0, "max": 51}),
                "loudnorm": (
                    "BOOLEAN",
                    {
                        "default": False,
                        "tooltip": "Normalise each take to -16 LUFS before joining.",
                    },
                ),
                "compare": (
                    "BOOLEAN",
                    {"default": False, "tooltip": "Also write original | enhanced side by side."},
                ),
                "delete_latents": (
                    "BOOLEAN",
                    {
                        "default": False,
                        "tooltip": (
                            "Delete the selected takes’ latents after a successful assembly. They can’t be enhanced again."
                        ),
                    },
                ),
                # Last among widgets, so graphs saved before slate_frames existed keep their widget values in place.
                "slate_frames": (
                    "INT",
                    {
                        "default": 1,
                        "min": 0,
                        "max": 600,
                        "tooltip": (
                            "Prepend this many frames of a full workflow spec sheet at frame 0 (with matching silent audio). "
                            "1 sets the poster/scrub frame (42 ms at 24 fps); 24 holds ~1 s; 0 turns the slate off."
                        ),
                    },
                ),
                "external_audio": ("AUDIO", {"tooltip": "Replaces the generated audio."}),
                "options": ("MMH3_OPTIONS",),
            },
            "hidden": {
                "prompt": "PROMPT",
                "extra_pnginfo": "EXTRA_PNGINFO",
            },
        }

    RETURN_TYPES = ("MMH3_RUN",)
    FUNCTION = "assemble"
    CATEGORY = "MMH3/Shots"
    OUTPUT_NODE = True

    @classmethod
    def IS_CHANGED(cls, **kwargs):
        return float("nan")

    def assemble(self, run, *args, options=None, **kwargs):
        try:
            return self.assemble_run(run, *args, options=options, **kwargs)
        except (ValueError, FileExistsError) as error:
            if (options or {}).get("validate_only"):
                return {
                    "ui": {"text": [f"Validate only: assembly would fail. {error}"]},
                    "result": (run,),
                }
            raise

    def assemble_run(
        self,
        run,
        source,
        selection,
        enhancement_suffix,
        filename_prefix,
        seamless=False,
        embed_metadata=True,
        codec="h264",
        crf=10,
        loudnorm=False,
        compare=False,
        delete_latents=False,
        slate_frames=0,
        external_audio=None,
        prompt=None,
        extra_pnginfo=None,
        options=None,
    ):
        directory = run_directory(run)
        manifest = read_manifest(directory)
        # Run's crf and Enhance settings' suffix, when set, hold for every stage.
        if options and options.get("crf") is not None:
            crf = options["crf"]
        if options and options.get("enhancement_suffix"):
            enhancement_suffix = options["enhancement_suffix"]
        if (
            not filename_prefix
            or Path(filename_prefix).name != filename_prefix
            or filename_prefix in (".", "..")
        ):
            raise ValueError("Use a filename prefix without folders.")
        indices = parse_selection(selection, saved_indices(manifest))
        missing = [index for index in indices if str(index) not in manifest["clips"]]
        if missing:
            raise ValueError(f"Shots {missing} are not saved in this run.")
        suffix = enhancement_suffix.strip()
        if suffix == "auto":
            suffix = latest_suffix(manifest, indices)
        have = suffix is not None and all(
            suffix in manifest["clips"][str(i)].get("enhancements", {}) for i in indices
        )
        if source == "auto":
            source = "enhanced" if have else "original"
        elif source == "enhanced" and not have:
            lacking = [
                i
                for i in indices
                if suffix not in manifest["clips"][str(i)].get("enhancements", {})
            ]
            raise ValueError(
                f"Shots {lacking} have no {suffix!r} enhancement."
                if suffix
                else "No selected take has been enhanced yet."
            )
        items = self.items(directory, manifest, indices, source, suffix, seamless)
        hdr = items[0]["hdr"]
        if hdr and codec == "h264":
            codec = "h265"
        slate_frames = max(0, int(slate_frames or 0))
        slate_note = f" + {slate_frames}f slate" if slate_frames else ""
        label = (
            f"{len(items)} {source} takes"
            + (f" ({suffix})" if source == "enhanced" else "")
            + slate_note
        )
        if (options or {}).get("validate_only"):
            return {
                "ui": {"text": [f"Validate only: would assemble {label} from {run} with {codec}."]},
                "result": (run,),
            }

        metadata = {}
        if embed_metadata:
            if prompt is not None:
                metadata["prompt"] = prompt
            if isinstance(extra_pnginfo, dict):
                metadata.update(extra_pnginfo)
        output_root = Path(folder_paths.get_output_directory()).resolve()
        prefix = str(directory.relative_to(output_root) / filename_prefix)
        folder, name, counter, subfolder, _ = folder_paths.get_save_image_path(
            prefix, str(output_root)
        )
        extension = "mov" if codec == "prores" else "mp4"
        filename = f"{name}_{counter:05}_.{extension}"
        outputs = [filename]
        with tempfile.TemporaryDirectory(prefix=".mmh3-assemble-", dir=folder) as temporary:
            temporary = Path(temporary)
            audio_args = (
                write_audio(external_audio, temporary) if external_audio is not None else []
            )
            metadata_path = (
                write_metadata_file(temporary / "metadata.txt", metadata) if metadata else None
            )
            slate_path = None
            if slate_frames:
                slate_path = render_slate(
                    temporary / "slate.png",
                    items[0]["width"],
                    items[0]["height"],
                    run,
                    directory,
                    manifest,
                    indices,
                    items,
                    source,
                    suffix,
                    seamless,
                    codec,
                    crf,
                    prompt,
                    extra_pnginfo,
                )
            movie = temporary / f"assembled.{extension}"
            nodes.before_node_execution()
            run_ffmpeg(
                build_command(
                    items,
                    movie,
                    seamless,
                    codec,
                    crf,
                    loudnorm,
                    audio_args,
                    metadata_path,
                    hdr,
                    slate_path=slate_path,
                    slate_frames=slate_frames,
                ),
                "assemble the scene",
            )
            if compare and source == "enhanced" and not hdr:
                originals = self.items(directory, manifest, indices, "original", None, seamless)
                plain = temporary / "originals.mp4"
                run_ffmpeg(
                    build_command(originals, plain, seamless, "h264", 10, loudnorm, [], None, None),
                    "assemble the originals for comparison",
                )
                side = temporary / "compare.mp4"
                width, height, fps = items[0]["width"], items[0]["height"], items[0]["fps"]
                if slate_frames:
                    orig_slate = render_slate(
                        temporary / "slate_orig.png",
                        width,
                        height,
                        run,
                        directory,
                        manifest,
                        indices,
                        originals,
                        "original",
                        None,
                        seamless,
                        "h264",
                        10,
                        prompt,
                        extra_pnginfo,
                    )
                    compare_inputs = [
                        "-loop",
                        "1",
                        "-framerate",
                        f"{fps:.6f}",
                        "-i",
                        str(orig_slate),
                        "-i",
                        str(plain),
                        "-i",
                        str(movie),
                    ]
                    compare_filter = (
                        f"[0:v]trim=end_frame={slate_frames},fps={fps:.6f},setsar=1,setpts=PTS-STARTPTS[os];"
                        f"[1:v]scale={width}:{height}:flags=bicubic,fps={fps},setsar=1,setpts=PTS-STARTPTS[ob];"
                        "[os][ob]concat=n=2:v=1:a=0[o];[2:v]setsar=1[e];[o][e]hstack=inputs=2[v]"
                    )
                    audio_map = "2:a:0?"
                else:
                    compare_inputs = ["-i", str(plain), "-i", str(movie)]
                    compare_filter = (
                        f"[0:v]scale={width}:{height}:flags=bicubic,fps={fps},setsar=1[o];"
                        "[1:v]setsar=1[e];[o][e]hstack=inputs=2[v]"
                    )
                    audio_map = "1:a:0?"
                run_ffmpeg(
                    [
                        "ffmpeg",
                        "-hide_banner",
                        "-loglevel",
                        "error",
                        "-nostdin",
                        "-y",
                        *compare_inputs,
                        "-filter_complex",
                        compare_filter,
                        "-map",
                        "[v]",
                        "-map",
                        audio_map,
                        "-c:v",
                        "libx264",
                        "-crf",
                        str(crf),
                        "-preset",
                        "medium",
                        "-pix_fmt",
                        "yuv420p",
                        "-c:a",
                        "aac",
                        "-b:a",
                        "320k",
                        "-shortest",
                        "-movflags",
                        "+faststart",
                        str(side),
                    ],
                    "write the side-by-side comparison",
                )
                compare_name = f"{name}_{counter:05}_compare.mp4"
                side.replace(Path(folder) / compare_name)
                outputs.append(compare_name)
            nodes.before_node_execution()
            movie.replace(Path(folder) / filename)
        notes = [f"Assembled {label} into {filename}."]
        if delete_latents:
            removed = 0
            for index in indices:
                record = manifest["clips"][str(index)]
                if record.get("latent"):
                    (directory / record["latent"]).unlink(missing_ok=True)
                    record["latent"], record["latent_deleted"] = None, now_iso()
                    removed += 1
            write_json(directory / "manifest.json", manifest)
            notes.append(f"Deleted {removed} latents.")
        return {
            "ui": {
                "images": [
                    {"filename": f, "subfolder": subfolder, "type": "output"} for f in outputs
                ],
                "animated": tuple(True for _ in outputs),
                "text": notes,
            },
            "result": (run,),
        }

    @staticmethod
    def items(directory, manifest, indices, source, suffix, seamless):
        """Per shot: which file, how many frames, which to keep at a seamless seam, and how long its audio runs."""
        items, expected = [], None
        for position, index in enumerate(indices):
            nodes.before_node_execution()
            original = manifest["clips"][str(index)]
            enhanced = (
                original.get("enhancements", {}).get(suffix) if source == "enhanced" else None
            )
            record = enhanced or original
            path = (directory / record["video"]).resolve()
            if not path.is_relative_to(directory) or not path.is_file():
                raise ValueError(f"Shot {index} video is missing from the run folder.")
            if "\n" in str(path) or "\r" in str(path):
                raise ValueError("FFmpeg paths cannot contain line breaks.")
            streams = probe_assembly_streams(path)
            if not any(s["codec_type"] == "video" for s in streams):
                raise ValueError(f"Shot {index} has no video stream.")
            if expected is not None and streams != expected:
                raise ValueError(
                    f"Shot {index} has different video/audio settings. "
                    "Assemble takes from the same output version."
                )
            expected = streams
            video = next(s for s in streams if s["codec_type"] == "video")
            fps = frame_rate(streams)
            factor = max(1, round(fps / original["fps"]))
            frames = record["frames"]
            pad = padding_frames(original, enhanced)
            tail = pad + (
                original.get("anchor_offset", 0) * factor if position < len(indices) - 1 else 0
            )
            items.append(
                {
                    "index": index,
                    "path": path,
                    "frames": frames,
                    "fps": fps,
                    "codec": video["codec_name"],
                    "width": video["width"],
                    "height": video["height"],
                    "hdr": video.get("color_transfer")
                    if video.get("color_transfer") in HDR_TRANSFERS
                    else None,
                    "first": 1 if seamless and position else 0,
                    "last": frames - tail if seamless else frames,
                    "has_audio": any(s["codec_type"] == "audio" for s in streams),
                    "audio": probe_audio_duration(path) or original["frames"] / original["fps"],
                }
            )
        return items
