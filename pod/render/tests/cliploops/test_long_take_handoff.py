"""One take asks H3Forge for the one-way overlap handoff from its shipped pack."""

import importlib.util
import sys
import types
from pathlib import Path
from unittest import mock

TAKES = Path(__file__).resolve().parents[2] / "custom_nodes" / "ComfyUI-MMH3-ClipLoops" / "takes.py"


def load_takes(forge_node=None):
    """takes.py with ComfyUI stubbed out and `forge_node` registered as H3ForgeContextWindows."""
    h3 = types.ModuleType("comfy_extras.nodes_minimax_h3")
    for name in (
        "MiniMaxH3AddGuide",
        "MiniMaxH3ReferenceToVideo",
        "_empty_av_latent",
        "align_frame_count",
        "video_latent_t",
    ):
        setattr(h3, name, object())
    comfy = types.ModuleType("comfy")
    comfy.model_management = types.ModuleType("comfy.model_management")
    stubs = {
        "comfy": comfy,
        "comfy.model_management": comfy.model_management,
        "comfy_extras": types.ModuleType("comfy_extras"),
        "comfy_extras.nodes_minimax_h3": h3,
        "nodes": types.SimpleNamespace(NODE_CLASS_MAPPINGS={"H3ForgeContextWindows": forge_node}),
    }
    with mock.patch.dict(sys.modules, stubs):
        spec = importlib.util.spec_from_file_location("takes_under_test", TAKES)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    return module


def test_single_window_skips_context_patching():
    model = object()
    assert load_takes().windowed(model, {"count": 1}) is model


def test_interior_guide_uses_one_global_onset_after_both_endpoints():
    takes = load_takes()
    encoder = mock.Mock()
    encoder.encode_from_tokens_scheduled.return_value = "base"
    latent = object()
    takes._empty_av_latent = mock.Mock(return_value=(latent, 209))
    images = types.SimpleNamespace(shape=(22, 64, 64, 3))
    audio = {"sample_rate": 48000, "waveform": types.SimpleNamespace(shape=(1, 2, 44000))}
    for video, sound, length in (
        (images, audio, 22),
        (images, None, 22),
        (None, audio, 22),
        (types.SimpleNamespace(shape=(1, 64, 64, 3)), None, 1),
    ):
        takes.check_anchor(209, 96, length, video, sound)
        takes.MiniMaxH3AddGuide = mock.Mock()
        guide = takes.MiniMaxH3AddGuide.execute
        guide.side_effect = [("first",), ("last",), ("interior",)]
        positive, _ = takes.take_condition(
            encoder,
            "vae",
            ["beat"],
            [209 / 24],
            640,
            384,
            209,
            [(0, "a"), (208, "b")],
            {},
            anchor=(96, length, video, sound),
            audio_vae="audio-vae",
        )
        assert positive == "interior"
        assert guide.call_args_list == [
            mock.call("base", latent, 0, vae="vae", image="a"),
            mock.call("first", latent, 208, vae="vae", image="b"),
            mock.call(
                "last", latent, 96, vae="vae", audio_vae="audio-vae", image=video, audio=sound
            ),
        ]


def test_interior_guide_refuses_silent_trim_and_wrong_sound_span():
    import pytest

    takes = load_takes()
    audio = {"sample_rate": 48000, "waveform": types.SimpleNamespace(shape=(1, 2, 44000))}
    video = types.SimpleNamespace(shape=(22,))
    takes.check_anchor(209, 187, 22, None, audio, last_key=True)
    takes.check_anchor(209, 186, 22, video, audio, last_key=True)
    with pytest.raises(ValueError, match="overlaps"):
        takes.check_anchor(209, 187, 22, video, audio, last_key=True)
    for start, length, count in ((0, 22, 22), (188, 22, 22), (96, 23, 23), (96, 22, 25)):
        with pytest.raises(ValueError):
            takes.check_anchor(209, start, length, types.SimpleNamespace(shape=(count,)), None)
    with pytest.raises(ValueError):
        takes.check_anchor(209, 96, 21, None, audio)
