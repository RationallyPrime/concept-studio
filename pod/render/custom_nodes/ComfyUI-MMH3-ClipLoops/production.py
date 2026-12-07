"""ComfyUI operations for one production take or one already-trimmed placement."""

import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

import folder_paths
import torch

from . import frames
from .production_media import (
    FFMPEG,
    FPS,
    TakeVideo,
    input_file,
    output_movie,
    replace_dialogue,
    result,
    save_stitched,
)

SOURCE = ("STRING",)


class StudioLoadTake:
    CATEGORY = "video/production"
    RETURN_TYPES = ("IMAGE", "STRING")
    FUNCTION = "load"

    @classmethod
    def INPUT_TYPES(cls):
        return {"required": {"source": SOURCE}}

    def load(self, source):
        video = TakeVideo.open(input_file(source))
        if video.width % 32 or video.height % 32:
            raise ValueError("H3 repair needs both image dimensions to be multiples of 32.")
        images = torch.empty((video.count, video.height, video.width, 3), dtype=torch.float32)
        with video.decode() as decoded:
            for i, frame in enumerate(decoded):
                images[i] = frame
        return images, source


class StudioSaveRepair:
    CATEGORY = "video/production"
    RETURN_TYPES = ()
    OUTPUT_NODE = True
    FUNCTION = "save"

    @classmethod
    def INPUT_TYPES(cls):
        return {"required": {"source": ("STRING", {"forceInput": True}), "images": ("IMAGE",)}}

    def save(self, source, images):
        with output_movie() as output:
            save_stitched(TakeVideo.open(input_file(source)), images, output)
            return result(output)


class StudioRepairDialogue:
    CATEGORY = "video/production"
    RETURN_TYPES = ()
    OUTPUT_NODE = True
    FUNCTION = "repair"

    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "source": SOURCE,
                "audio": SOURCE,
                "first_frame": ("INT", {"min": 0, "default": 0}),
                "end_frame": ("INT", {"min": 1, "default": 1}),
            }
        }

    def repair(self, source, audio, first_frame, end_frame):
        with output_movie() as output:
            replace_dialogue(
                TakeVideo.open(input_file(source)),
                input_file(audio),
                first_frame,
                end_frame,
                output,
            )
            return result(output)


class PlacementFrames:
    """Only retain the one overlapping source frame requested by ClipLoops' chunked interpolator."""

    def __init__(self, decoded, count):
        self.decoded = decoded
        self.count = count
        self.position = 0
        self.last = None

    def __len__(self):
        return self.count

    def __getitem__(self, span):
        start, stop, _ = span.indices(self.count)
        if start == self.position:
            chunk = []
        elif self.last is not None and start == self.position - 1:
            chunk = [self.last]
        else:
            raise ValueError("Placement frames must be consumed in order.")
        chunk.extend(next(self.decoded) for _ in range(self.position, stop))
        self.position, self.last = stop, chunk[-1]
        return torch.stack(chunk)


def finish(source, options):
    problems = frames.enhancement_problems(options)
    if problems:
        raise ValueError(" ".join(problems))
    video = TakeVideo.open(input_file(source))
    scale = (options.get("pixel_upscale") or {}).get("scale", 1)
    if scale > 1 and (scale * video.width % 8 or scale * video.height % 8):
        raise ValueError("The requested RTX output dimensions must be multiples of eight.")
    factor = options.get("multiplier", 1)
    with (
        output_movie() as output,
        TemporaryDirectory(dir=output.parent) as tmp,
        video.decode() as decoded,
    ):
        encoded = Path(tmp) / "picture.mp4"
        images = PlacementFrames(decoded, video.count)
        fps = FPS
        if factor > 1 and video.count == 1:
            # A single frame still occupies a full source frame's duration at the new cadence.
            images = images[:1].expand(factor, -1, -1, -1)
            options = {}
            fps *= factor
        model = frames.load_interpolator(options)
        info = frames.stream_enhanced(encoded, images, fps, None, options, 16, model)
        if next(decoded, None) is not None or (
            info["frames"],
            info["fps"],
            info["width"],
            info["height"],
        ) != (video.count * factor, FPS * factor, video.width * scale, video.height * scale):
            raise ValueError(
                "The finish did not preserve the placement's duration or requested format."
            )
        subprocess.run(
            [
                *FFMPEG,
                "-i",
                str(encoded),
                "-i",
                str(video.path),
                "-map",
                "0:v:0",
                "-map",
                "1:a?",
                "-c",
                "copy",
                str(output),
            ],
            check=True,
        )
        return result(output)


class StudioInterpolatePlacement:
    CATEGORY = "video/production"
    RETURN_TYPES = ()
    FUNCTION = "interpolate"
    OUTPUT_NODE = True

    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "source": SOURCE,
                "model_name": (folder_paths.get_filename_list("frame_interpolation"),),
                "multiplier": ("INT", {"min": 2, "max": 4, "default": 2}),
            }
        }

    def interpolate(self, source, model_name, multiplier):
        return finish(
            source,
            {
                "interpolate": True,
                "interpolation_model": model_name,
                "multiplier": multiplier,
                "trim_rife_padding": False,
            },
        )


class StudioUpscalePlacement:
    CATEGORY = "video/production"
    RETURN_TYPES = ()
    FUNCTION = "upscale"
    OUTPUT_NODE = True

    @classmethod
    def INPUT_TYPES(cls):
        capable = not frames.enhancement_problems({"pixel_upscale": {"method": "rtx_vsr"}})
        return {"required": {"source": SOURCE, "scale": ([2] if capable else [],)}}

    def upscale(self, source, scale):
        return finish(
            source, {"pixel_upscale": {"method": "rtx_vsr", "quality": "HIGH", "scale": scale}}
        )
