"""The cockpit's browser extension and the routes it calls, kept for ComfyUI's own UI on a kit pod."""

import importlib
import json
import re
import sys
import types
from pathlib import Path
from unittest import mock

import pytest
from test_cockpit_lazy_model import PACK, _Stub, load_cockpit


def load_runs():
    stubs = {
        name: _Stub()
        for name in (
            "numpy",
            "torch",
            "PIL",
            "PIL.Image",
            "comfy",
            "comfy.model_management",
            "folder_paths",
        )
    }
    package = types.ModuleType("clip_loops")
    package.__path__ = [str(PACK)]
    with mock.patch.dict(sys.modules, {**stubs, "clip_loops": package}):
        return importlib.import_module("clip_loops.runs")


def test_every_route_the_extension_calls_is_served():
    script = (PACK / "web" / "mmh3_cockpit.js").read_text()
    served = set(
        re.findall(r'routes\.\w+\("(/mmh3/[a-z_]+)"\)', (PACK / "__init__.py").read_text())
    )
    called = set(re.findall(r"fetchApi\([`\"'](/mmh3/[a-z_]+)", script))
    assert called
    assert called <= served
    assert '"./web"' in (PACK / "__init__.py").read_text()


@pytest.fixture
def presets(tmp_path, monkeypatch):
    cockpit = load_cockpit()
    monkeypatch.setattr(cockpit, "presets_file", lambda: tmp_path / "speed-presets.json")
    graph = PACK.parents[3] / "app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json"
    monkeypatch.setattr(cockpit, "fixed_graph", lambda: json.loads(graph.read_text()))
    return cockpit


def test_a_saved_speed_preset_round_trips_and_can_be_deleted(presets):
    custom = presets.built_in_presets()["Custom"]
    assert presets.save_speed_preset(" My preset ", {**custom, "steps": 12}) == "My preset"
    assert presets.saved_presets()["My preset"]["steps"] == 12
    presets.delete_speed_preset("My preset")
    assert presets.saved_presets() == {}


def test_a_preset_cannot_take_a_built_in_name_or_a_bad_name(presets):
    custom = presets.built_in_presets()["Custom"]
    with pytest.raises(ValueError, match="built-in"):
        presets.save_speed_preset("pika flex 6-step", custom)
    with pytest.raises(ValueError, match="1 to 60"):
        presets.save_speed_preset("bad/name", custom)
    with pytest.raises(ValueError, match="No saved preset"):
        presets.delete_speed_preset("never saved")


def test_run_status_of_a_missing_run_is_empty(tmp_path, monkeypatch):
    runs = load_runs()
    monkeypatch.setattr(runs, "run_path", lambda run: Path(tmp_path / run))
    assert runs.run_status("none") == {
        "run": "none",
        "exists": False,
        "clips": {},
        "last_clip": 0,
        "suffixes": [],
    }
