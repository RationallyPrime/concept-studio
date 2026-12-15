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
