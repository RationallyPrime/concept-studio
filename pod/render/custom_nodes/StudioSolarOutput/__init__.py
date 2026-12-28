"""Save only decoded frames, without prompt or project metadata."""

import json
from fractions import Fraction
from pathlib import Path

import av
import folder_paths
import torch


class StudioSolarOutput:
    @classmethod
    def INPUT_TYPES(cls):
        return {"required": {"images": ("IMAGE",), "frames": ("INT", {"min": 22, "max": 1450})}}

    RETURN_TYPES = ()
    FUNCTION = "save"
    OUTPUT_NODE = True
    CATEGORY = "Studio"

    def save(self, images, frames):
        if len(images) != frames:
            raise ValueError(f"Expected {frames} frames, decoded {len(images)}")
        root = Path(folder_paths.get_output_directory())
        name = "shot_0001.mp4"
        with av.open(str(root / name), "w") as dest:
            stream = dest.add_stream("libx264", rate=Fraction(24, 1))
            stream.width, stream.height = images.shape[2], images.shape[1]
            stream.pix_fmt = "yuv420p"
            stream.options = {"crf": "16", "preset": "fast"}
            for pixels in images:
                rgb = pixels[..., :3].mul(255).round().clamp(0, 255).to(torch.uint8).cpu().numpy()
                dest.mux(stream.encode(av.VideoFrame.from_ndarray(rgb, format="rgb24")))
            dest.mux(stream.encode())
        (root / "gpu.json").write_text(
            json.dumps(
                {
                    "gpu": torch.cuda.get_device_name(0),
                    "allocated_bytes": torch.cuda.max_memory_allocated(),
                    "reserved_bytes": torch.cuda.max_memory_reserved(),
                }
            )
        )
        return {"ui": {"images": [{"filename": name, "subfolder": "", "type": "output"}]}}


NODE_CLASS_MAPPINGS = {"StudioSolarOutput": StudioSolarOutput}
