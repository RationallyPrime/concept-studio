"""One take asks H3Forge for the one-way overlap handoff when the installed pack has it."""

import importlib.util
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

TAKES = Path(__file__).resolve().parents[2] / "custom_nodes" / "ComfyUI-MMH3-ClipLoops" / "takes.py"
PLAN = {"count": 3, "window": 85, "overlap": 21, "stagger": True, "freenoise": True}


def load_takes(forge_node):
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


class WithHandoff:
    def patch(
        self,
        model,
        window_frames,
        overlap_frames,
        stagger,
        blend,
        segment_seams="blend",
        freenoise=True,
        audio_context="auto",
        handoff="off",
        lead=0.5,
    ):
        return ({"model": model, "handoff": handoff, "lead": lead, "window": window_frames},)


class WithoutHandoff:
    def patch(
        self,
        model,
        window_frames,
        overlap_frames,
        stagger,
        blend,
        segment_seams="blend",
        freenoise=True,
    ):
        return ({"model": model, "window": window_frames},)


class LongTakeHandoffTests(unittest.TestCase):
    def test_new_forge_gets_lead_handoff(self):
        patched = load_takes(WithHandoff).windowed("m", PLAN)
        self.assertEqual(
            (patched["handoff"], patched["lead"], patched["window"]), ("lead", 0.5, 85)
        )

    def test_old_forge_is_called_as_before(self):
        self.assertEqual(
            load_takes(WithoutHandoff).windowed("m", PLAN), {"model": "m", "window": 85}
        )

    def test_single_window_is_untouched(self):
        self.assertEqual(load_takes(WithHandoff).windowed("m", {**PLAN, "count": 1}), "m")


if __name__ == "__main__":
    unittest.main()
