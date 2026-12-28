"""Full scene requests contain a shot description and retained media, never executable nodes."""

import base64
import hashlib
import importlib
import json
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[3]


@pytest.fixture
def solar(monkeypatch):
    monkeypatch.syspath_prepend(str(ROOT / "pod/scripts"))
    return importlib.import_module("solar_serverless")


def shot(frames=158):
    return dict(
        frames=frames,
        width=1344,
        height=768,
        seed=49,
        summary="Approach.",
        description="An empty hall.",
    )


@pytest.mark.parametrize("frames", [22, 124, 158, 362, 719, 1433, 1450])
def test_mode(solar, frames):
    long = frames > 158
    mode = "long" if long else "short"
    graph = solar.graph_for(shot(frames), mode, True)
    assert ("causal" in graph["control"]["inputs"]["lora_name"]) == long
    assert ("causal" in graph["4step"]["inputs"]["lora_name"]) == long
    assert ("Tiled" in graph["decode"]["class_type"]) == long
    assert graph["cond"]["inputs"]["first_frame"] == ["look", 0]
    assert graph["71"]["inputs"]["frames"] == frames
    assert "look" not in solar.graph_for(shot(frames), mode, False)
    if long:
        with pytest.raises(ValueError):
            solar.graph_for(shot(frames), "short", True)


@pytest.mark.parametrize(
    "bad", [dict(frames=121), dict(frames=True), dict(seed=-1), dict(extra="run"), dict(width=2048)]
)
def test_reject(solar, bad):
    with pytest.raises(ValueError):
        solar.graph_for(shot() | bad, "short", False)


def test_media(solar, tmp_path, monkeypatch):
    data = b"movie"
    item = dict(
        bytes=len(data),
        data=base64.b64encode(data).decode(),
        sha256=hashlib.sha256(data).hexdigest(),
    )
    payload = dict(graph=shot(), assets={"structure.mp4": item})
    video = dict(width=1344, height=768, codec_type="video", avg_frame_rate="24/1", nb_frames="158")
    monkeypatch.setattr(
        solar.subprocess, "check_output", lambda *a, **kw: json.dumps(dict(streams=[video]))
    )
    assert "look" not in solar.stage(payload, tmp_path, "short")
    video["nb_frames"] = "157"
    sub = tmp_path / "short"
    sub.mkdir()
    with pytest.raises(ValueError, match="24 fps"):
        solar.stage(payload, sub, "short")
    item["sha256"] = "0" * 64
    sub = tmp_path / "wrong"
    sub.mkdir()
    with pytest.raises(ValueError, match="Digest"):
        solar.stage(payload, sub, "short")


def test_app_pins(solar):
    app = (ROOT / "app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift").read_text()
    assert solar.PINS["short"][0] in app
    assert solar.PINS["long"][0] not in app
    recipe = (ROOT / "pod/images/Dockerfile.serverless-solar").read_text()
    assert solar.UPSTREAM in recipe
    assert "/custom_nodes/skills/solarrenderer-caption/conditions.py" in recipe
