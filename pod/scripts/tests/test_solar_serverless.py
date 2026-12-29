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
    assert solar.PINS["fused-int8"][0] in app
    assert "h3-solar-short-fused-int8" in app
    assert solar.PINS["long"][0] not in app
    recipe = (ROOT / "pod/images/Dockerfile.serverless-solar").read_text()
    assert solar.UPSTREAM in recipe
    assert "/custom_nodes/skills/solarrenderer-caption/conditions.py" in recipe


@pytest.mark.parametrize("kind", ["int8", "nvfp4"])
def test_fused_pair_is_never_applied_twice(solar, kind):
    graph = solar.graph_for(shot(), "fused-" + kind, True)
    assert graph["unet"]["inputs"]["unet_name"] == f"solar_{kind}.safetensors"
    assert graph["fast"]["inputs"]["model"] == ["unet", 0]
    assert all(node["class_type"] != "SolarRendererLoraLoader" for node in graph.values())


def test_reference_index_is_local_to_job(solar, monkeypatch, tmp_path):
    native = importlib.import_module("solar_native")
    cache = tmp_path / "cache"
    cache.mkdir()
    data = b"[]"
    (cache / "inventory.json").write_bytes(data)
    (cache / "model_index.json").write_text("{}")
    before = {"vae": ["diffusers", "vae", {"pretrained_model_name_or_path": "source"}]}
    (cache / "modular_model_index.json").write_text(json.dumps(before))
    (cache / "transformer_ref").mkdir()
    model = tmp_path / "model"
    monkeypatch.setattr(native, "INVENTORY", hashlib.sha256(data).hexdigest())
    native.prepare(cache, model)
    assert json.loads((cache / "modular_model_index.json").read_bytes()) == before
    local = json.loads((model / "modular_model_index.json").read_bytes())
    assert local["vae"][2]["pretrained_model_name_or_path"] == str(model)
    assert (model / "ref2va/transformer").resolve() == cache / "transformer_ref"


def test_reframe_receipt_and_bounds(solar):
    repair = importlib.import_module("reframe_serverless")
    payload = {
        "graph": shot(39),
        "assets": {"structure.mp4": {}},
        "rectangle": [320, 320, 288, 192, 13, 39],
    }
    graph = repair.repair_graph(payload)
    assert graph["mask"]["inputs"]["lo"] == 13
    assert graph["mask"]["inputs"]["hi"] == 39
    assert graph["lora1"]["inputs"]["lora_name"] == "ReFrameVideo-H3-LoRA-v1.safetensors"
    assert graph["schedule"]["inputs"]["steps"] == 6
    for box in [
        [321, 320, 288, 192, 13, 39],
        [320, 320, 288, 192, 13, 40],
        [320, 320, 1088, 192, 13, 39],
    ]:
        with pytest.raises(ValueError):
            repair.repair_graph(payload | {"rectangle": box})


def test_reframe_only_changes_the_approved_interval_and_box(solar):
    media = importlib.import_module("reframe_media")
    request = dict(first_frame=126, end_frame=152, box=[352, 352, 224, 160], feather=18)
    plan = media.Window.plan(request, 896, 512, 481)
    assert (plan.start, plan.length, plan.lo, plan.hi) == (113, 39, 13, 39)
    assert plan.redraw == (320, 320, 288, 192)
    assert plan.box == (352, 352, 224, 160)
    for first, end in [(0, 1), (1, 23), (2, 160), (390, 481), (480, 481)]:
        selected = media.Window.plan(
            request | dict(first_frame=first, end_frame=end), 896, 512, 481
        )
        assert selected.start + selected.lo == first and selected.start + selected.hi == end
        assert 0 <= selected.lo < selected.hi <= selected.length <= 158
        assert selected.length % 17 == 5
    for change in [
        dict(first_frame=-1),
        dict(end_frame=285),
        dict(box=[20, 2, 882, 1]),
        dict(feather=81),
    ]:
        with pytest.raises(ValueError):
            media.Window.plan(request | change, 896, 512, 481)


def test_recorded_line_handler_streams_movie_and_closes_monitor(solar, monkeypatch):
    import sys
    from contextlib import nullcontext
    from types import SimpleNamespace

    import perform_line as speech

    monkeypatch.setitem(sys.modules, "torch", SimpleNamespace(inference_mode=nullcontext))
    monkeypatch.setattr(solar.shutil, "which", lambda _: None)
    plan = SimpleNamespace(box=(10, 80, 128, 64))
    edit = ("original", plan, 90, None, "line", None)
    monkeypatch.setattr(
        speech.media, "stage", lambda data, root, speech: (None, edit) if speech else None
    )
    monkeypatch.setattr(speech, "patches", lambda source, line, plan: iter([line]))
    seen = []
    monkeypatch.setattr(speech.media, "paste", lambda *args, patches: seen.extend(patches))
    monkeypatch.setattr(speech.media, "soundtrack", lambda *args: "performed.mov")
    monkeypatch.setattr(speech.worker, "stream", lambda movie: [{"movie": movie}])
    events = list(speech.handler({"input": {}}))
    assert seen == ["line"]
    assert events[:-1] == [
        {"phase": "staging"},
        {"phase": "performing"},
        {"movie": "performed.mov"},
    ]
    assert set(events[-1]["stats"]) == {"stage_s", "render_s", "stream_s"}
