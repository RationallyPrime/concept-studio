"""The cockpit's lazy model inputs: each node must ask for its model on a real run, using its own combo's name."""

import importlib
import sys
import types
from pathlib import Path
from unittest import mock

import pytest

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


@pytest.mark.parametrize(
    "node, combo", [("MMH3SpeedPreset", "preset"), ("MMH3VRAMProfile", "profile")]
)
def test_lazy_model_requested_only_for_a_real_run_without_a_model(node, combo):
    # ComfyUI supplies each dynamic combo under its own input name.
    check = getattr(load_cockpit(), node).check_lazy_status
    inputs = {combo: {"x": 1}}
    assert check(model=None, options={}, **inputs) == ["model"]
    assert check(model=object(), options={}, **inputs) == []
    assert check(model=None, options={"validate_only": True}, **inputs) == []


def test_every_shipped_preset_drives_generation_and_refinement(monkeypatch):
    cockpit = load_cockpit()
    graph = PACK.parents[3] / "app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json"
    monkeypatch.setattr(cockpit, "GRAPH_PATH", graph)
    presets = cockpit.fixed_graph()["choices"]["49"]["preset"]
    saved = cockpit.clean_preset(
        {"strength": 0.75, "shift_video": 9.5, "refine_sampler": "lcm"}, presets["*"]
    )
    assert saved["strength"] == 0.75 and saved["shift_video"] == 9.5
    monkeypatch.setattr(cockpit, "saved_presets", lambda: {"Saved": saved})
    cockpit.MMH3SpeedPreset.define_schema()
    options = cockpit.io.DynamicCombo.Input.call_args.kwargs["options"]
    assert len(options) == len(presets) + 1
    for name, fields in (*presets.items(), ("Saved", saved)):
        name = "Custom" if name == "*" else name
        preset = {"preset": name, **fields}
        cockpit.MMH3SpeedPreset.execute(None, {}, preset)
        result = cockpit.io.NodeOutput.call_args.args[1]
        assert result["generation_steps"] == fields["steps"]
        assert result["refine_steps"] == fields["refine_steps"]
        for field in ("sampler", "scheduler"):
            assert result["generation_" + field] == fields[field]
            refine = fields["refine_" + field]
            assert result["refine_" + field] == (
                fields[field] if refine == "same as generation" else refine
            )
        assert result["refine_denoise"] == fields["refine_denoise"]
