"""Exercise the production nodes with real QuickTime streams and a CPU stand-in for the GPU effects."""

import importlib
import json
import subprocess
import sys
import types
from fractions import Fraction
from pathlib import Path
from unittest.mock import MagicMock

import numpy as np
import pytest
import torch

PACKS = Path(__file__).resolve().parents[2] / "custom_nodes"


@pytest.fixture
def production(tmp_path, monkeypatch):
    package = types.ModuleType("p5cliploops")
    package.__path__ = [str(PACKS / "ComfyUI-MMH3-ClipLoops")]
    monkeypatch.setitem(sys.modules, package.__name__, package)
    for mod in (
        "folder_paths",
        "comfy",
        "comfy.utils",
        "comfy.model_management",
        "nodes",
        "comfy_extras.nodes_frame_interpolation",
        "PIL",
    ):
        monkeypatch.setitem(sys.modules, mod, MagicMock())
    paths = sys.modules["folder_paths"]
    paths.get_input_directory.return_value = str(tmp_path)
    paths.get_output_directory.return_value = str(tmp_path)
    paths.get_filename_list.return_value = ["rife_v4.26_heavy.safetensors"]
    for name in ("runs", "frames", "production_media", "production"):
        monkeypatch.delitem(sys.modules, f"p5cliploops.{name}", raising=False)
    return importlib.import_module("p5cliploops.production")


def ffmpeg(*args):
    return subprocess.check_output(["ffmpeg", "-nostdin", "-v", "error", *args])


def make_take(path, color=None, frames=24):
    picture = f"color=c={color}:s=32x32:r=24" if color else "testsrc2=size=32x32:rate=24"
    ffmpeg(
        "-f",
        "lavfi",
        "-i",
        picture,
        "-f",
        "lavfi",
        "-i",
        "sine=frequency=440:sample_rate=48000",
        "-t",
        str(frames / 24),
        "-c:v",
        "libx264",
        "-c:a",
        "pcm_s16le",
        str(path),
    )


def pixels(path):
    frames = ffmpeg(
        "-i",
        str(path),
        "-map",
        "0:v:0",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgb24",
        "-fps_mode",
        "passthrough",
        "-",
    )
    return np.frombuffer(frames, dtype=np.uint8).reshape(-1, 32, 32, 3)


def sound(path):
    data = ffmpeg("-i", str(path), "-map", "0:a:0", "-f", "f32le", "-")
    return np.frombuffer(data, dtype="<f4")


def collected(tmp_path, history):
    (file,) = history["ui"]["files"]
    assert file["type"] == "output"
    return tmp_path / file["subfolder"] / file["filename"]


def stream(path):
    return json.loads(
        subprocess.check_output(
            ["ffprobe", "-v", "error", "-of", "json", "-show_streams", str(path)]
        )
    )["streams"][0]


@pytest.mark.parametrize("region", [True, False])
def test_collected_repair_preserves_every_unmarked_pixel_and_audio(
    production, tmp_path, monkeypatch, region
):
    monkeypatch.syspath_prepend(str(PACKS / "ComfyUI-H3Forge"))
    from h3forge import renoise

    parent = tmp_path / "original.mov"
    make_take(parent)
    source, name = production.StudioLoadTake().load(parent.name)
    first, end = 6, 13
    window = renoise.plan_window(len(source), first, end - 1, 0, 17, True)
    mask = torch.zeros(32, 32) if region else torch.ones(32, 32)
    mask[8:15, 2:14] = 1
    spatial = renoise.spatial_masks(
        mask, renoise.window_indices(window), len(source), (first, end - 1), 32, 32, 0, 0
    )
    blend = renoise.blend_masks(spatial, window)
    patch = torch.ones_like(renoise.window_frames(source, window))
    stitched = renoise.stitch(source, window, blend, patch)
    child = collected(tmp_path, production.StudioSaveRepair().save(name, stitched))
    original = pixels(parent)
    expected = original.copy()
    expected[first:end, mask.bool().numpy()] = 255
    assert not np.array_equal(original, expected)
    # The child is ProRes 4444 XQ so the Mac can play it. On this 32-pixel test pattern (all edges,
    # the codec's worst case) it stays within a couple of levels on average of the stitched picture.
    error = np.abs(pixels(child).astype(int) - expected.astype(int))
    assert error.mean() <= 2.5 and np.percentile(error, 99) <= 16, (error.mean(), error.max())
    changed = np.abs(pixels(child).astype(int) - original.astype(int))[
        first:end, mask.bool().numpy()
    ]
    assert changed.mean() > 32, "The repaired region must carry the patch."
    np.testing.assert_array_equal(sound(child), sound(parent))


def test_dialogue_replaces_only_recorded_samples_and_copies_picture(production, tmp_path):
    parent, wav = tmp_path / "parent.mov", tmp_path / "line.wav"
    make_take(parent)
    ffmpeg("-f", "lavfi", "-i", "sine=frequency=940:sample_rate=48000:duration=0.25", str(wav))
    child = collected(
        tmp_path, production.StudioRepairDialogue().repair(parent.name, wav.name, 6, 12)
    )
    expected = sound(parent).copy()
    expected[12000:24000] = sound(wav)
    assert not np.array_equal(expected, sound(parent))
    np.testing.assert_array_equal(sound(child), expected)
    np.testing.assert_array_equal(pixels(child), pixels(parent))
    assert stream(child)["duration_ts"] == stream(parent)["duration_ts"]


@pytest.mark.parametrize(
    ("first", "end", "reason"), [(5, 5, "nonempty"), (0, 25, "nonempty"), (4, 6, "exactly")]
)
def test_invalid_dialogue_publishes_no_movie(production, tmp_path, first, end, reason):
    parent, wav = tmp_path / "parent.mov", tmp_path / "line.wav"
    make_take(parent)
    ffmpeg("-f", "lavfi", "-i", "sine=sample_rate=48000:duration=0.25", str(wav))
    with pytest.raises(ValueError, match=reason):
        production.StudioRepairDialogue().repair(parent.name, wav.name, first, end)
    assert not list((tmp_path / "production").glob("*.mov"))


def test_two_placements_never_supply_a_cross_cut_pair(production, tmp_path, monkeypatch):
    inputs = []

    def midpoint(_model, chunk, factor):
        inputs.append(chunk[:, 0, 0, :].clone())
        assert factor == 2
        centers = (chunk[:-1] + chunk[1:]) / 2
        return (torch.cat([torch.stack((chunk[:-1], centers), dim=1).flatten(0, 1), chunk[-1:]]),)

    monkeypatch.setattr(production.frames.FrameInterpolate, "execute", midpoint)
    for color, channel in [("red", 0), ("blue", 2)]:
        movie = tmp_path / f"{color}.mov"
        # Cross at least one of ClipLoops' 24-frame chunk boundaries.
        make_take(movie, color, 29)
        inputs.clear()
        output = collected(
            tmp_path,
            production.StudioInterpolatePlacement().interpolate(
                movie.name, "rife_v4.26_heavy.safetensors", 2
            ),
        )
        assert len(inputs) == 2
        assert all(torch.all(batch[:, channel] > 0.95) for batch in inputs)
        info = stream(output)
        assert Fraction(info["avg_frame_rate"]) == 48
        assert info["nb_frames"] == "58"
        assert int(info["duration_ts"]) * Fraction(info["time_base"]) == Fraction(29, 24)
        assert np.all(pixels(output)[:, :, :, channel] > 245)
        np.testing.assert_array_equal(sound(output), sound(movie))


def test_one_frame_is_held_for_the_full_output_duration(production, tmp_path):
    movie = tmp_path / "last.mov"
    make_take(movie, "blue", 1)
    output = collected(
        tmp_path,
        production.StudioInterpolatePlacement().interpolate(
            movie.name, "rife_v4.26_heavy.safetensors", 2
        ),
    )
    info = stream(output)
    assert info["nb_frames"] == "2" and Fraction(info["avg_frame_rate"]) == 48
    production.frames.FrameInterpolate.execute.assert_not_called()


def test_upscale_only_offered_when_rtx_is_available(production, tmp_path, monkeypatch):
    movie = tmp_path / "placement.mov"
    make_take(movie, "blue")
    cls = production.StudioUpscalePlacement
    assert cls.INPUT_TYPES()["required"]["scale"] == ([],)
    with pytest.raises(ValueError, match="RTX"):
        cls().upscale(movie.name, 2)
    rtx = MagicMock()
    rtx.execute.side_effect = lambda chunk, _resize, _quality: (
        chunk.repeat_interleave(2, 1).repeat_interleave(2, 2),
    )
    monkeypatch.setattr(
        production.frames.nodes, "NODE_CLASS_MAPPINGS", {"RTXVideoSuperResolution": rtx}
    )
    monkeypatch.setattr(torch.cuda, "is_available", lambda: True)
    monkeypatch.setattr(torch.cuda, "get_device_name", lambda: "RTX")
    monkeypatch.setattr(torch.cuda, "synchronize", lambda: None)
    assert cls.INPUT_TYPES()["required"]["scale"] == ([2],)
    output = collected(tmp_path, cls().upscale(movie.name, 2))
    info = stream(output)
    assert (info["width"], info["height"], info["nb_frames"]) == (64, 64, "24")
    np.testing.assert_array_equal(sound(output), sound(movie))
