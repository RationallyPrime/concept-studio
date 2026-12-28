"""Cockpit graph, saved-run, output and private input contracts with no network or GPU."""

import base64
import hashlib
import importlib
import json
import zipfile
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[3]
GRAPH = ROOT / "app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json"


@pytest.fixture
def cockpit(monkeypatch):
    monkeypatch.syspath_prepend(str(ROOT / "pod/scripts"))
    module = importlib.import_module("cockpit_serverless")
    monkeypatch.setattr(module.worker, "GRAPH", GRAPH)
    monkeypatch.setattr(module, "WEIGHTS", ROOT / "pod/images/render/weights.txt")
    monkeypatch.setenv("RENDER_TIMEOUT_SECONDS", "820")
    return module


def payload(cockpit, stage):
    base = json.loads(GRAPH.read_bytes())["base"]
    base["15"]["inputs"]["next_free"] = False
    for node in ("162", "163"):
        base[node]["inputs"].pop("any_01")
    phases = cockpit.STAGES[stage]
    graph = {}
    previous = "15"
    for node in phases:
        base[node]["inputs"]["run"] = [previous, 0]
        previous = node
    if stage == "assembleOnly":
        base["86"]["inputs"]["options"] = ["15", 1]

    def include(node):
        if node in graph:
            return
        graph[node] = base[node]
        for link in graph[node]["inputs"].values():
            if isinstance(link, list):
                include(link[0])

    include(phases[-1])
    return {"stage": stage, "graph": graph, "assets": {}}


def asset(data):
    return {"sha256": hashlib.sha256(data).hexdigest(), "data": base64.b64encode(data).decode()}


def saved(cockpit, path):
    directory = path / "first"
    directory.mkdir()
    for name in ("shot_0001.mp4", "shot_0001.safetensors", "shot_0001_last.png"):
        (directory / name).write_bytes(name.encode())
    record = {
        "video": "shot_0001.mp4",
        "latent": "shot_0001.safetensors",
        "last_frame": "shot_0001_last.png",
    }
    (directory / "manifest.json").write_text(json.dumps({"clips": {"1": record}}))
    archive = path / "saved.h3run"
    cockpit.archive_run(directory, archive)
    return asset(archive.read_bytes())


@pytest.mark.parametrize(
    "stage",
    [
        "generateOnly",
        "enhanceOnly",
        "assembleOnly",
        "generateAndEnhance",
        "generateAndAssemble",
        "enhanceAndAssemble",
        "all",
    ],
)
def test_stage_roundtrip(cockpit, tmp_path, stage, monkeypatch):
    request = payload(cockpit, stage)
    generating = "71" in request["graph"]
    if not generating:
        request["run"] = saved(cockpit, tmp_path)

    def link_models(cache, models, required):
        rife = models / "frame_interpolation/rife_v4.26_heavy.safetensors"
        rife.parent.mkdir(parents=True)
        rife.write_bytes(b"mounted")

    monkeypatch.setattr(cockpit.worker, "link_models", link_models)

    def run(graph, root, deadline):
        relative = cockpit.run_path(graph)
        folder = root / "output" / relative
        if not generating:
            assert (folder / "shot_0001.safetensors").read_bytes() == b"shot_0001.safetensors"
        else:
            folder.mkdir(parents=True)
            (folder / "manifest.json").write_text('{"clips":{"1":{"video":"shot_0001.mp4"}}}')
        (folder / "shot_0001.mp4").write_bytes(b"movie")
        result = {"filename": "shot_0001.mp4", "subfolder": str(relative), "type": "output"}
        return {
            "status": {"status_str": "success"},
            "outputs": {cockpit.STAGES[stage][-1]: {"images": [result]}},
        }

    monkeypatch.setattr(cockpit, "run_graph", run)
    events = list(cockpit.handler({"input": request}))
    assert [f["path"] for f in events[-1]["files"]] == ["result-0.mp4", "state.h3run"]
    assert events[-1]["cockpit"]["number"] == 1
    assert not events[-1]["cockpit"]["partial"]


def test_reroll_requires_saved_run_and_safe_media(cockpit, tmp_path):
    request = payload(cockpit, "generateOnly")
    request["graph"]["71"]["inputs"]["action"] = "reroll last"
    with pytest.raises(ValueError, match="saved run"):
        cockpit.validate(request, json.loads(GRAPH.read_text()))
    request["run"] = saved(cockpit, tmp_path)
    assert cockpit.validate(request, json.loads(GRAPH.read_text())).name.endswith(".safetensors")
    request["graph"]["15"]["inputs"]["run_name"] = "../elsewhere"
    with pytest.raises(ValueError):
        cockpit.validate(request, json.loads(GRAPH.read_text()))


@pytest.mark.parametrize("bad", ["file", "directory", "latent"])
def test_reject_untrusted_state(cockpit, tmp_path, bad):
    archive = tmp_path / "bad.zip"
    with zipfile.ZipFile(archive, "w") as out:
        record = {"latent": "../other.safetensors" if bad == "latent" else "shot_0001.safetensors"}
        out.writestr("manifest.json", json.dumps({"clips": {"1": record}}))
        if bad == "file":
            out.writestr("models.py", "invalid")
        if bad == "directory":
            out.writestr("../outside.mp4", "invalid")
    with pytest.raises(ValueError):
        cockpit.restore(archive, tmp_path / "run")
    assert not (tmp_path / "outside.mp4").exists()


def test_validate_and_partial(cockpit, monkeypatch):
    request = payload(cockpit, "all")
    request["graph"]["15"]["inputs"]["validate_only"] = True

    def link_models(cache, models, required):
        rife = models / "frame_interpolation/rife_v4.26_heavy.safetensors"
        rife.parent.mkdir(parents=True)
        rife.write_bytes(b"mounted")

    monkeypatch.setattr(cockpit.worker, "link_models", link_models)
    monkeypatch.setattr(
        cockpit,
        "run_graph",
        lambda *_: {"status": {"status_str": "success"}, "outputs": {"71": {"text": ["checked"]}}},
    )
    outcome = list(cockpit.handler({"input": request}))[-1]
    assert not outcome["files"]
    assert outcome["cockpit"]["report"] == "checked"
    request["graph"]["111"] = json.loads(GRAPH.read_text())["optional"]["111"]
    with pytest.raises(ValueError, match="provider"):
        cockpit.validate(request, json.loads(GRAPH.read_text()))


def test_replacement_audio(cockpit, tmp_path):
    request = payload(cockpit, "assembleOnly")
    request["run"] = saved(cockpit, tmp_path)
    audio = asset(b"audio")
    name = audio["sha256"] + ".wav"
    graph = request["graph"]
    graph["106"] = {"class_type": "LoadAudio", "inputs": {"audio": name}}
    graph["86"]["inputs"]["external_audio"] = ["106", 0]
    request["assets"] = {name: audio}
    assert cockpit.validate(request, json.loads(GRAPH.read_text())) is None
    cockpit.stage(request, tmp_path)
    assert (tmp_path / "input" / name).read_bytes() == b"audio"


def test_installed_accelerators_only(cockpit):
    template = json.loads(GRAPH.read_text())
    job = payload(cockpit, "generateOnly")
    settings = job["graph"]["49"]["inputs"]
    for preset in ("Turbo 4-step", "Turbo 8-step", "Pika Flex 6-step"):
        settings["preset"] = preset
        settings["preset.lora"] = template["choices"]["49"]["preset"][preset]["lora"]
        cockpit.validate(job, template)
    settings["preset.lora"] = "MiniMax H3/speed/another.safetensors"
    with pytest.raises(ValueError, match="installed"):
        cockpit.validate(job, template)


def test_seedvr2_and_alternate_interpolator_use_only_pinned_files(cockpit, tmp_path, monkeypatch):
    graph = payload(cockpit, "all")["graph"]
    settings = graph["140"]["inputs"]
    settings["pixel_upscale"] = "SeedVR2"
    choice = json.loads(GRAPH.read_text())["choices"]["140"]["pixel_upscale"]["SeedVR2"]
    settings.update({"pixel_upscale." + field: value for field, value in choice.items()})
    settings["interpolation.model"] = "film_net_fp16.safetensors"
    calls = []

    def download(asset, cache):
        assert len(asset["sha256"]) == 64 and asset["url"].startswith(
            "https://huggingface.co/Comfy-Org/"
        )
        calls.append(asset["url"])
        file = cache / asset["sha256"]
        file.write_bytes(b"verified")
        return file

    monkeypatch.setattr(cockpit.worker, "download", download)
    root = tmp_path / "models"
    cockpit.link_enhancers(graph, root, tmp_path / "cache")
    assert len(calls) == 3
    for folder, name in [
        ("diffusion_models", choice["dit"]),
        ("vae", choice["vae"]),
        ("frame_interpolation", settings["interpolation.model"]),
    ]:
        assert (root / folder / name).read_bytes() == b"verified"
    settings["pixel_upscale.dit"] = "other.safetensors"
    with pytest.raises(ValueError, match="installed"):
        cockpit.link_enhancers(graph, root, tmp_path / "cache")
    assert len(calls) == 3


@pytest.mark.parametrize(
    "field,value",
    [
        ("item_1", "refpack: conceptstudio/" + "a" * 64 + ".references.safetensors"),
        ("picture_1", ["15", 0]),
    ],
)
def test_refuse_unprepared_reference_writing(cockpit, field, value):
    job = payload(cockpit, "generateOnly")
    job["graph"]["192"]["inputs"][field] = value
    job["graph"]["35"]["inputs"]["reference_sections"] = " "
    with pytest.raises(ValueError, match="reference sections"):
        cockpit.validate(job, json.loads(GRAPH.read_text()))


def test_resume_verifies_the_same_pack_in_a_fresh_directory(cockpit, tmp_path):
    data = b"compiled"
    name = "conceptstudio/" + hashlib.sha256(data).hexdigest() + ".references.safetensors"
    revision = []
    for root in (tmp_path / "old", tmp_path / "new"):
        path = root / "models/refpacks/references" / name
        path.parent.mkdir(parents=True)
        path.write_bytes(data)
        revision.append([str(path), [path.stat().st_mtime_ns, len(data)]])
    other = ["/old/" + "a" * 64 + ".references.safetensors", [1, len(data)]]
    picture = ["picture", "abcd"]
    table = [{"name": "saved labels"}]
    refs = [revision[0], other, picture, table]
    manifest = tmp_path / "manifest.json"
    clip = {"references": {"revision": refs}, "take": {"reference_revision": refs}}
    manifest.write_text(json.dumps({"clips": {"1": clip}}))
    cockpit.rebind_packs(manifest, tmp_path / "new", {name: asset(data)})
    restored = json.loads(manifest.read_text())["clips"]["1"]
    expected = [revision[1], other, picture, table]
    assert restored["references"]["revision"] == restored["take"]["reference_revision"] == expected
