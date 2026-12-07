"""The cockpit's lazy model inputs: each node must ask for its model on a real run, using its own combo's name."""

import importlib
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

PACK = Path(__file__).resolve().parents[2] / "custom_nodes" / "ComfyUI-MMH3-ClipLoops"


class _Stub(mock.MagicMock):
    """Stands in for ComfyUI: any attribute works, and any attribute can be used as a base class."""


def load_cockpit():
    io = _Stub()
    io.ComfyNode = type("ComfyNode", (), {})
    stubs = {
        name: _Stub()
        for name in (
            "numpy",
            "torch",
            "PIL",
            "PIL.Image",
            "PIL.ImageDraw",
            "comfy",
            "comfy.samplers",
            "comfy.model_management",
            "folder_paths",
            "nodes",
            "comfy_api",
            "comfy_extras",
            "comfy_extras.nodes_minimax_h3",
        )
    }
    stubs["comfy_api.latest"] = types.SimpleNamespace(io=io)
    package = types.ModuleType("clip_loops")
    package.__path__ = [str(PACK)]
    with mock.patch.dict(sys.modules, {**stubs, "clip_loops": package}):
        return importlib.import_module("clip_loops.cockpit")


class LazyModelTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cockpit = load_cockpit()
        # ComfyUI passes a dynamic combo to check_lazy_status under the input's own name.
        cls.nodes = (
            (cls.cockpit.MMH3SpeedPreset, "preset"),
            (cls.cockpit.MMH3VRAMProfile, "profile"),
        )

    def test_real_run_requests_the_model(self):
        for node, combo in self.nodes:
            with self.subTest(node=node.__name__):
                self.assertEqual(
                    node.check_lazy_status(model=None, options={}, **{combo: {"x": 1}}), ["model"]
                )

    def test_loaded_model_is_not_requested_again(self):
        for node, combo in self.nodes:
            with self.subTest(node=node.__name__):
                self.assertEqual(
                    node.check_lazy_status(model=object(), options={}, **{combo: {"x": 1}}), []
                )

    def test_validate_only_never_loads_the_model(self):
        for node, combo in self.nodes:
            with self.subTest(node=node.__name__):
                options = {"validate_only": True}
                self.assertEqual(
                    node.check_lazy_status(model=None, options=options, **{combo: {"x": 1}}), []
                )


if __name__ == "__main__":
    unittest.main()
