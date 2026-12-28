"""One-take worker contract using the app's graph, a miniature cache and fake Comfy responses."""

import base64
import hashlib
import importlib.util
import io
import json
import subprocess
import sys
from contextlib import nullcontext
from copy import deepcopy
from pathlib import Path
from types import ModuleType, SimpleNamespace

import pytest

SCRIPT = Path(__file__).parents[1] / "render_serverless.py"
GRAPH = SCRIPT.parents[2] / "app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json"
spec = importlib.util.spec_from_file_location("render_serverless", SCRIPT)
assert spec and spec.loader
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)
REF = "Minimax-h3_Singularity_ref2va_v2_pruned_bf16_was_r2.safetensors"


def digest(data):
    return hashlib.sha256(data).hexdigest()


@pytest.fixture
def graph(monkeypatch, tmp_path):
    monkeypatch.setenv("RENDER_TIMEOUT_SECONDS", "820")
    monkeypatch.setattr(worker, "GRAPH", GRAPH)
    monkeypatch.setattr(worker, "CACHE", tmp_path)
    monkeypatch.delenv("RENDER_REVISION", raising=False)
    base = json.loads(GRAPH.read_text())["base"]
    for key in ("162", "163"):
        base[key]["inputs"].pop("any_01")
    base["71"]["inputs"]["model"] = ["300", 0]
    base["300"]["inputs"]["model"] = ["50", 0]
    nodes = {}

    def include(key):
        if key in nodes:
            return
        nodes[key] = base[key]
        for value in base[key]["inputs"].values():
            if isinstance(value, list) and len(value) == 2 and isinstance(value[0], str):
                include(value[0])

    for output in ("71", "202", "230", "237"):
        include(output)
    return nodes


def cache(monkeypatch, *names, folder="diffusion_models"):
    root = worker.snapshot()
    entries = []
    for name in names:
        path = root / folder / name
        path.parent.mkdir(parents=True, exist_ok=True)
        data = name.encode()
        path.write_bytes(data)
        entries.append(dict(path=str(path.relative_to(root)), bytes=len(data), sha256=digest(data)))
    inventory = json.dumps(entries).encode()
    (root / "inventory.json").write_bytes(inventory)
    monkeypatch.setenv("RENDER_INVENTORY_SHA256", digest(inventory))
    return root


@pytest.mark.parametrize("slow", ["staging", "startup"])
def test_worker_deadline_includes_staging_and_startup(graph, monkeypatch, slow):
    cache(monkeypatch, REF, graph["41"]["inputs"]["unet_name"])
    now = [1000.0]
    monkeypatch.setattr(worker, "time", SimpleNamespace(monotonic=lambda: now[0]))

    def stage(*args):
        now[0] += 821 if slow == "staging" else 720

    def start(root, **kwargs):
        assert slow == "startup"
        now[0] += 101
        return nullcontext(SimpleNamespace(poll=lambda: None))

    monkeypatch.setattr(worker, "stage_inputs", stage)
    monkeypatch.setattr(worker, "comfy", start)
    monkeypatch.setattr(worker, "api", lambda *args: pytest.fail("Submitted an expired job"))
    with pytest.raises(RuntimeError, match="exhausted"):
        list(worker.handler({"input": {"graph": graph}}))


def test_render_submits_unchanged_graph_and_streams_exact_movie(graph, monkeypatch):
    fl = graph["41"]["inputs"]["unet_name"]
    cache(monkeypatch, REF, fl)
    movie = bytes(range(256)) * 4097
    seen = []
    submitted = json.dumps(graph)

    def comfy(root, **kwargs):
        seen.append(root)
        directory = root / "models/diffusion_models"
        assert list(directory.iterdir()) == [directory / fl]
        assert (directory / fl).read_bytes() == fl.encode()
        (root / "output/takes").mkdir(parents=True)
        (root / "output/takes/shot.mp4").write_bytes(movie)
        return nullcontext(SimpleNamespace(poll=lambda: None))

    def api(route, body=None):
        if route == "/prompt":
            assert body == {"prompt": json.loads(submitted)}
            return {"prompt_id": "take"}
        assert route == "/history/take"
        item = dict(filename="shot.mp4", subfolder="takes", type="output")
        return {
            "take": {"status": {"status_str": "success"}, "outputs": {"71": {"images": [item]}}}
        }

    monkeypatch.setattr(worker, "comfy", comfy)
    monkeypatch.setattr(worker, "api", api)
    items = list(worker.handler({"input": {"graph": graph}}))
    assert not seen[0].exists()
    assert [part["chunk"] for part in items[:-2]] == [0, 1, 2]
    assert all(part["chunks"] == 3 and len(json.dumps(part)) < 1_000_000 for part in items[:-2])
    assert b"".join(base64.b64decode(part["data"]) for part in items[:-2]) == movie
    assert items[-2]["files"] == [dict(path="shot.mp4", size=len(movie), sha256=digest(movie))]
    assert "stats" in items[-1]


def test_mixed_take_fetches_hub_pack_signed_adapter_and_inline_keyframe(graph, monkeypatch):
    cache(monkeypatch, REF)
    frame = digest(b"picture") + ".png"
    adapter = f"conceptstudio/{digest(b'adapter')}.safetensors"
    pack = f"conceptstudio/{digest(b'pack')}.references.safetensors"
    graph["41"]["inputs"]["unet_name"] = REF
    graph["192"]["inputs"]["item_1"] = "refpack: " + pack
    graph["155"]["inputs"]["loras"]["__value__"] = [dict(name=adapter, active=True, strength=0.6)]
    graph["88"] = {"class_type": "LoadImage", "inputs": {"image": frame}}
    graph["71"]["inputs"]["first_frame"] = ["88", 0]
    graph["192"]["inputs"]["start_frame"] = ["88", 0]
    assets = {
        frame: dict(sha256=digest(b"picture"), data=base64.b64encode(b"picture").decode()),
        adapter: dict(sha256=digest(b"adapter"), url="https://objects.example/actor?sig=test"),
        pack: dict(
            sha256=digest(b"pack"), url="https://huggingface.co/a/b/resolve/" + "d" * 40 + "/set"
        ),
    }

    def read(request, timeout):
        assert "Authorization" not in request.headers
        if request.host == "huggingface.co":
            assert request.get_header("Authorization") == "Bearer test"
            return io.BytesIO(b"pack")
        assert request.host == "objects.example" and not request.has_header("Authorization")
        return io.BytesIO(b"adapter")

    def render(prompt, root, *, deadline):
        assert (root / "models/refpacks/references" / pack).read_bytes() == b"pack"
        assert (root / "models/loras" / adapter).read_bytes() == b"adapter"
        assert (root / "input" / frame).read_bytes() == b"picture"
        movie = root / "take.mp4"
        movie.write_bytes(b"movie")
        return movie

    monkeypatch.setenv("RENDER_ASSET_HOST", "objects.example")
    monkeypatch.setenv("HF_TOKEN", "test")
    monkeypatch.setattr(worker, "urlopen", read)
    monkeypatch.setattr(worker, "render", render)
    assert (
        list(worker.handler({"input": dict(graph=graph, assets=assets)}))[-2]["files"][0]["size"]
        == 5
    )


@pytest.fixture
def guided(graph):
    graph["27"]["inputs"]["shot_count"] = 1
    graph["35"]["inputs"]["shots_json"] = json.dumps([dict(text="A bell rings.", seconds=209 / 24)])
    graph["71"]["inputs"].update(
        anchor_frame=96,
        anchor_frames=22,
        anchor_images=["anchor-frames", 0],
        anchor_audio=["anchor-sound", 0],
    )
    graph["anchor-motion"] = {
        "class_type": "LoadVideo",
        "inputs": {"file": digest(b"clip") + ".mp4"},
    }
    graph["anchor-frames"] = {
        "class_type": "GetVideoComponents",
        "inputs": {"video": ["anchor-motion", 0]},
    }
    graph["anchor-sound"] = {
        "class_type": "LoadAudio",
        "inputs": {"audio": digest(b"bell") + ".wav"},
    }
    return graph


@pytest.mark.parametrize("reference", [True, False])
def test_timed_guide_keeps_the_pinned_motion_and_inline_sound_at_the_same_frame(
    guided, monkeypatch, reference
):
    if reference:
        guided["41"]["inputs"]["unet_name"] = REF
    cache(monkeypatch, guided["41"]["inputs"]["unet_name"])
    clip = digest(b"clip") + ".mp4"
    audio = digest(b"bell") + ".wav"
    url = f"https://huggingface.co/datasets/owner/takes/resolve/{'a' * 40}/{clip}"
    assets = {
        clip: dict(sha256=digest(b"clip"), url=url, bytes=4),
        audio: dict(sha256=digest(b"bell"), data=base64.b64encode(b"bell").decode()),
    }
    approved = deepcopy(guided)

    def read(request, timeout):
        assert request.full_url == url and request.get_header("Authorization") == "Bearer fixture"
        return io.BytesIO(b"clip")

    def render(prompt, root, *, deadline):
        assert prompt == approved
        assert (root / "input" / clip).read_bytes() == b"clip"
        assert (root / "input" / audio).read_bytes() == b"bell"
        movie = root / "take.mp4"
        movie.write_bytes(b"movie")
        return movie

    monkeypatch.setenv("HF_TOKEN", "fixture")
    monkeypatch.setattr(worker, "urlopen", read)
    monkeypatch.setattr(worker, "render", render)
    result = list(worker.handler({"input": dict(graph=guided, assets=assets)}))
    assert result[-2]["files"][0]["sha256"] == digest(b"movie")


@pytest.mark.parametrize(
    "change",
    [
        lambda g: g["anchor-motion"].update(class_type="LoadImage"),
        lambda g: g.pop("anchor-frames"),
        lambda g: g["anchor-frames"]["inputs"].update(video=["anchor-sound", 0]),
        lambda g: g["71"]["inputs"].update(anchor_images=["anchor-frames", 1]),
        lambda g: g["71"]["inputs"].pop("anchor_audio"),
        lambda g: g["71"]["inputs"].update(anchor_frame=0),
        lambda g: g["71"]["inputs"].update(anchor_frame=188),
        lambda g: g["71"]["inputs"].update(anchor_frames=23),
        lambda g: g["27"]["inputs"].update(shot_count=2),
    ],
)
def test_timed_guide_rejects_rewiring_overflow_and_multiple_windows(guided, change):
    change(guided)
    with pytest.raises(ValueError, match=r"timed guide|Unexpected render node"):
        worker.check_graph(guided, json.loads(GRAPH.read_text()))


def test_timed_guide_respects_the_last_key_and_requires_digest_named_media(guided):
    template = json.loads(GRAPH.read_text())
    guided["71"]["inputs"]["anchor_frame"] = 187
    worker.check_graph(guided, template)
    guided["90"] = template["optional"]["90"]
    with pytest.raises(ValueError, match="span"):
        worker.check_graph(guided, template)
    del guided["anchor-frames"], guided["anchor-motion"], guided["71"]["inputs"]["anchor_images"]
    worker.check_graph(guided, template)
    guided["anchor-sound"]["inputs"]["audio"] = "../sound.wav"
    with pytest.raises(ValueError, match="digest-named"):
        worker.inputs_for(guided)


def test_wrong_or_damaged_snapshot_cannot_render(graph, tmp_path, monkeypatch):
    fl = graph["41"]["inputs"]["unet_name"]
    monkeypatch.setenv("RENDER_REVISION", "a" * 40)
    root = cache(monkeypatch, REF)
    assert root.name == "a" * 40
    with pytest.raises(ValueError, match="absent"):
        worker.link_models(root, tmp_path / "models", Path("diffusion_models") / fl)
    monkeypatch.delenv("RENDER_INVENTORY_SHA256")
    with pytest.raises(ValueError, match="inventory"):
        worker.link_models(root, tmp_path / "other", Path("diffusion_models") / REF)
    monkeypatch.setenv("RENDER_INVENTORY_SHA256", digest((root / "inventory.json").read_bytes()))
    weight = root / "diffusion_models" / REF
    blob = root / "blobs" / ("b" * 64)
    blob.parent.mkdir()
    weight.rename(blob)
    weight.symlink_to(blob)
    with pytest.raises(ValueError, match="digest mismatch"):
        worker.link_models(root, tmp_path / "models", Path("diffusion_models") / REF)


def test_missing_or_corrupt_assets_are_rejected(graph, tmp_path):
    name = digest(b"one") + ".png"
    graph["88"] = {"class_type": "LoadImage", "inputs": {"image": name}}
    with pytest.raises(ValueError, match="exactly"):
        worker.stage_inputs(graph, {}, tmp_path)
    with pytest.raises(ValueError, match="Digest mismatch"):
        worker.stage_inputs(graph, {name: dict(sha256=digest(b"one"), data="dHdv")}, tmp_path)


def test_graph_cannot_switch_node_type_or_run_pack_on_fl(graph):
    template = json.loads(GRAPH.read_text())
    graph["192"]["inputs"]["item_1"] = "refpack: actor"
    with pytest.raises(ValueError, match="Ref2VA"):
        worker.check_graph(graph, template)
    graph["71"]["class_type"] = "SaveImage"
    with pytest.raises(ValueError, match="Unexpected render node"):
        worker.check_graph(graph, template)


@pytest.mark.parametrize(
    "url",
    [
        "https://huggingface.co/a/b/resolve/main/model",
        "http://example.org",
        "https://other.example/a",
    ],
)
def test_only_pinned_hub_or_configured_storage(url, tmp_path, monkeypatch):
    monkeypatch.delenv("RENDER_ASSET_HOST", raising=False)
    with pytest.raises(ValueError):
        worker.fetch({"url": url}, tmp_path / "file")


@pytest.mark.parametrize(
    "status,filename",
    [("error", "take.mp4"), ("success", "../outside.mp4"), ("success", "wrong.wav")],
)
def test_failed_or_unexpected_output_never_streams(graph, tmp_path, monkeypatch, status, filename):
    monkeypatch.setattr(
        worker, "comfy", lambda root, **kwargs: nullcontext(SimpleNamespace(poll=lambda: None))
    )
    item = dict(filename=filename, subfolder="", type="output")
    reply = {"id": {"status": {"status_str": status}, "outputs": {"71": {"images": [item]}}}}
    monkeypatch.setattr(
        worker, "api", lambda route, body=None: {"prompt_id": "id"} if body else reply
    )
    with pytest.raises(RuntimeError):
        worker.render(graph, tmp_path, deadline=float("inf"))


def test_pinned_mount_checks_inventory_and_lengths_without_rereading_weights(
    graph, monkeypatch, tmp_path
):
    root = cache(monkeypatch, REF)
    inv = root / "inventory.json"

    def no_hash(*args):
        pytest.fail("Cold worker read fixed weights twice")

    monkeypatch.setattr(hashlib, "file_digest", no_hash)
    worker.link_models(root, tmp_path / "models", Path("diffusion_models") / REF)
    (root / "diffusion_models" / REF).write_bytes(b"x")
    with pytest.raises(ValueError, match="incomplete"):
        worker.link_models(root, tmp_path / "other", Path("diffusion_models") / REF)
    inv.write_text("[]")
    with pytest.raises(ValueError, match="inventory"):
        worker.link_models(root, tmp_path / "other", Path("diffusion_models") / REF)


def test_bundle_uses_verified_warm_inputs_and_checks_final_bytes(graph, monkeypatch, tmp_path):
    def header(key):
        body = json.dumps(
            {key: dict(data_offsets=[0, 3], shape=[3], dtype="U8"), "__metadata__": {}}
        ).encode()
        return len(body).to_bytes(8, "little") + body

    raw = header("old") + b"abc"
    sha = digest(raw)
    data = header("new") + b"abc"
    name = "conceptstudio/" + digest(data) + ".references.safetensors"
    graph["192"]["inputs"]["item_1"] = "refpack: " + name
    layout = dict(
        header=base64.b64encode(header("new")).decode(), parts={"new": dict(digest=sha, key="old")}
    )
    asset = dict(
        layout=layout,
        sources={sha: dict(sha256=sha, bytes=len(raw), url="https://example.org")},
        sha256=digest(data),
    )
    requests = []

    def fetch(source, dest):
        requests.append(source)
        dest.write_bytes(raw)

    monkeypatch.setattr(worker, "fetch", fetch)
    for run in ("one", "two"):
        worker.stage_inputs(graph, {name: asset}, tmp_path / run, tmp_path / "cache")
        assert (tmp_path / run / "models/refpacks/references" / name).read_bytes() == data
    assert len(requests) == 1
    layout["header"] = base64.b64encode(header("new").replace(b"U8", b"I8")).decode()
    with pytest.raises(ValueError, match="tensor"):
        worker.stage_inputs(graph, {name: asset}, tmp_path / "three", tmp_path / "cache")
    (tmp_path / "cache" / sha).write_bytes(raw[:-1] + b"X")
    with pytest.raises(ValueError, match="Digest mismatch"):
        worker.stage_inputs(graph, {name: asset}, tmp_path / "four", tmp_path / "cache")


@pytest.mark.parametrize("refine", [False, True])
def test_headless_lora_manager_can_open_the_staged_basename(graph, tmp_path, monkeypatch, refine):
    from unittest.mock import MagicMock

    data = b"adapter"
    sha = digest(data)
    name = "conceptstudio/" + sha + ".safetensors"
    graph["155"]["inputs"]["loras"]["__value__"] = [dict(name=name, active=True, strength=0.7)]
    worker.stage_inputs(
        graph, {name: dict(sha256=sha, data=base64.b64encode(data).decode())}, tmp_path
    )

    def launch(args, cwd, env):
        assert Path(args[1]).is_absolute()
        assert (cwd / Path(name).name).read_bytes() == data
        assert "HF_TOKEN" not in env
        process = MagicMock()
        process.__enter__.return_value.poll.return_value = None
        return process

    monkeypatch.setattr(worker.subprocess, "Popen", launch)
    monkeypatch.setattr(worker, "api", lambda route: {})
    monkeypatch.setenv("HF_TOKEN", "test")
    packs = MagicMock()
    monkeypatch.setattr(worker.subprocess, "run", packs)
    with worker.comfy(tmp_path, cpu=True, refinement=refine):
        pass
    if refine:
        packs.assert_called_once()
        assert packs.call_args.args[0] == ["/opt/render/start-comfy.sh", "--runtime-packs-only"]
    else:
        packs.assert_not_called()


def test_comfy_ltx_ic_fetches_only_optional_ltx_runtime_packs_without_credentials(
    tmp_path, monkeypatch
):
    from unittest.mock import MagicMock

    def launch(args, cwd, env):
        assert "HF_TOKEN" not in env and "RUNPOD_API_KEY" not in env
        process = MagicMock()
        process.__enter__.return_value.poll.return_value = None
        return process

    monkeypatch.setattr(worker.subprocess, "Popen", launch)
    monkeypatch.setattr(worker, "api", lambda route: {})
    monkeypatch.setenv("HF_TOKEN", "secret-hf")
    monkeypatch.setenv("RUNPOD_API_KEY", "secret-rp")
    packs = MagicMock()
    monkeypatch.setattr(worker.subprocess, "run", packs)
    with worker.comfy(tmp_path, cpu=True, ltx_ic=True):
        pass
    packs.assert_called_once()
    assert packs.call_args.args[0] == ["/opt/render/start-comfy.sh", "--ltx-runtime-packs-only"]
    assert "HF_TOKEN" not in packs.call_args.kwargs["env"]
    assert "RUNPOD_API_KEY" not in packs.call_args.kwargs["env"]


def repair(source, mask=None):
    """One marked frame. The app supplies the model station values, region, prompt and seed."""
    template = json.loads(GRAPH.read_text())
    graph = template["repair"]["graph"]
    models = template["base"]["41"]["inputs"]
    graph["1"]["inputs"].update(unet_name=models["unet_name"], weight_dtype=models["weight_dtype"])
    graph["2"]["inputs"].update(
        clip_name=models["clip_name"], type=models["clip_type"], device=models["clip_device"]
    )
    graph["3"]["inputs"]["vae_name"] = models["video_vae"]
    graph["10"]["inputs"]["source"] = source
    graph["20"]["inputs"].update(frame_start=24, frame_end=24)
    graph["21"]["inputs"]["prompt"] = "Open the hand."
    graph["30"]["inputs"]["seed"] = 101
    if mask:
        graph["11"]["inputs"]["image"] = mask
    else:
        del graph["11"], graph["20"]["inputs"]["mask"]
        graph["30"]["inputs"]["denoise"] = 0.85
    return graph


@pytest.mark.parametrize("operation", ["span", "region", "dialogue", "upscale", "interpolate"])
def test_post_returns_one_exact_mov_from_the_staged_graph(graph, monkeypatch, operation):
    # A large parent travels as a pin. The returned MOV can span many pages.
    parent = b"sample" * (1_800_001 if operation == "region" else 1)
    movie = digest(parent) + (".mp4" if operation == "region" else ".mov")
    url = f"https://huggingface.co/datasets/owner/clips/resolve/{'a' * 40}/{movie}"
    assets = {movie: dict(url=url, bytes=len(parent), sha256=digest(parent))}
    staged = {movie: parent}
    model = None

    def inline(content, extension):
        name = digest(content) + extension
        staged[name] = content
        assets[name] = dict(data=base64.b64encode(content).decode(), sha256=digest(content))
        return name

    if operation in {"region", "span"}:
        checkpoint = graph["41"]["inputs"]["unet_name"]
        model = Path("diffusion_models") / checkpoint
        cache(monkeypatch, checkpoint, REF)
        prompt = repair(movie, inline(b"mask", ".png") if operation == "region" else None)
    else:
        settings = {"source": movie}
        if operation == "dialogue":
            node = "StudioRepairDialogue"
            settings.update(audio=inline(b"line", ".wav"), first_frame=24, end_frame=25)
        elif operation == "upscale":
            node = "StudioUpscalePlacement"
            settings["scale"] = 2
        else:
            node = "StudioInterpolatePlacement"
            rife = "rife_v4.26_heavy.safetensors"
            model = Path("frame_interpolation") / rife
            cache(monkeypatch, rife, folder="frame_interpolation")
            settings.update(model_name=rife, multiplier=2)
        prompt = {"71": {"class_type": node, "inputs": settings}}

    def read(request, timeout):
        assert request.full_url == url
        return io.BytesIO(parent)

    child = b"child" + parent

    def comfy(root, **kwargs):
        assert {p.name: p.read_bytes() for p in (root / "input").iterdir()} == staged
        linked = list((root / "models").rglob("*.safetensors"))
        assert linked == ([root / "models" / model] if model else [])
        folder = root / "output/production"
        folder.mkdir(parents=True)
        (folder / "child.mov").write_bytes(child)
        return nullcontext(SimpleNamespace(poll=lambda: None))

    frozen = json.dumps(prompt)

    def api(route, body=None):
        if route == "/prompt":
            assert body == {"prompt": json.loads(frozen)}
            return {"prompt_id": "post"}
        assert route == "/history/post"
        item = dict(filename="child.mov", subfolder="production", type="output")
        return {"post": {"status": {"status_str": "success"}, "outputs": {"71": {"files": [item]}}}}

    monkeypatch.setattr(worker, "urlopen", read)
    monkeypatch.setattr(worker, "comfy", comfy)
    monkeypatch.setattr(worker, "api", api)
    payload = dict(graph=prompt, assets=assets)
    assert len(json.dumps(payload)) < 9 * 1024 * 1024
    stream = worker.handler({"input": payload})
    received = hashlib.sha256()
    count = (len(child) + worker.CHUNK - 1) // worker.CHUNK
    for index in range(count):
        page = next(stream)
        assert (page["path"], page["chunk"], page["chunks"]) == ("child.mov", index, count)
        assert len(json.dumps(page)) < 1_000_000
        received.update(base64.b64decode(page["data"]))
    assert next(stream) == {
        "files": [dict(path="child.mov", size=len(child), sha256=digest(child))]
    }
    assert received.hexdigest() == digest(child)
    assert "stats" in next(stream)
    assert next(stream, None) is None


@pytest.mark.parametrize(
    "change",
    [
        lambda g: g.update(extra={"class_type": "SaveImage", "inputs": {}}),
        lambda g: g["20"]["inputs"].pop("mask"),
        lambda g: g["20"]["inputs"].update(frame_end=23),
        lambda g: g["30"]["inputs"].update(steps=999),
        lambda g: g["1"]["inputs"].update(unet_name=REF),
        lambda g: g["71"]["inputs"].update(images=["32", 0]),
        lambda g: g["11"].update(class_type="LoadImage"),
        lambda g: g.pop("10"),
    ],
)
def test_worker_refuses_to_change_repair_wiring_or_fixed_controls(change):
    graph = repair("a" * 64 + ".mov", "b" * 64 + ".png")
    change(graph)
    with pytest.raises(ValueError):
        worker.check_graph(graph, json.loads(GRAPH.read_text()))


def test_rejects_wrong_media_stale_pin_and_invalid_dialogue_before_comfy(tmp_path):
    source, line = digest(b"parent") + ".mov", digest(b"line") + ".wav"
    args = dict(source=source, audio=line, first_frame=1, end_frame=1)
    graph = {"71": {"class_type": "StudioRepairDialogue", "inputs": args}}
    with pytest.raises(ValueError, match="interval"):
        worker.check_graph(graph, json.loads(GRAPH.read_text()))
    args.update(end_frame=2, audio="../" + line)
    with pytest.raises(ValueError, match="audio"):
        worker.inputs_for(graph)
    args["audio"] = line
    with pytest.raises(ValueError, match="exactly"):
        worker.stage_inputs(graph, {}, tmp_path)
    assets = {
        source: dict(sha256=digest(b"parent"), url="https://huggingface.co/a/b/resolve/main/movie"),
        line: dict(sha256=digest(b"line"), data=base64.b64encode(b"line").decode()),
    }
    with pytest.raises(ValueError, match="byte count"):
        worker.stage_inputs(graph, assets, tmp_path)
    assets[source]["bytes"] = 6
    with pytest.raises(ValueError, match="commit"):
        worker.stage_inputs(graph, assets, tmp_path)


@pytest.mark.parametrize("slot,filename", [("images", "take.mov"), ("files", "take.mp4")])
def test_post_must_deliver_a_production_mov(tmp_path, monkeypatch, slot, filename):
    graph = {
        "71": {
            "class_type": "StudioUpscalePlacement",
            "inputs": {"source": "f" * 64 + ".mov", "scale": 2},
        }
    }
    (tmp_path / "output").mkdir()
    (tmp_path / "output" / filename).write_bytes(b"video")
    item = dict(filename=filename, subfolder="", type="output")
    result = {"id": {"status": {"status_str": "success"}, "outputs": {"71": {slot: [item]}}}}
    monkeypatch.setattr(
        worker, "comfy", lambda _, **kwargs: nullcontext(SimpleNamespace(poll=lambda: None))
    )
    monkeypatch.setattr(
        worker, "api", lambda route, body=None: {"prompt_id": "id"} if body else result
    )
    with pytest.raises(RuntimeError):
        worker.render(graph, tmp_path, deadline=float("inf"))


def saved_guide_take(root, packs=None):
    folder = root / "output/MMH3_sequences/first"
    folder.mkdir(parents=True)
    movie = folder / "shot_0001.mp4"
    movie.write_bytes(b"parent")
    (folder / "shot_0001.safetensors").write_bytes(b"audio+video" * 54000)
    (folder / "shot_0001_first.png").write_bytes(b"opening")
    (folder / "shot_0001_beat2_end.png").write_bytes(b"closing")
    (folder / "unrelated.png").write_bytes(b"not needed")
    record = dict(
        video=movie.name,
        latent="shot_0001.safetensors",
        first_frame="shot_0001_first.png",
        take=dict(
            beats=[dict(end_frame=None), dict(end_frame="shot_0001_beat2_end.png")],
            refpack_sets=packs or [],
            references=[],
            plan={"window": 90},
        ),
    )
    (folder / "manifest.json").write_text(json.dumps({"clips": {"1": record}}))
    return movie


def refinement(graph, name):
    template = json.loads(GRAPH.read_text())["base"]
    draft = {k: deepcopy(v) for k, v in graph.items() if k in worker.LATENT_ENGINE | {"15", "140"}}
    draft["15"]["inputs"].update(run_name=name, run_number=0, next_free=False)
    draft["81"] = template["81"]
    draft["81"]["inputs"].update(model=["300", 0], run=["15", 0], if_exists="error")
    draft["140"]["inputs"] = {
        k: v
        for k, v in template["140"]["inputs"].items()
        if not k.startswith(("pixel_upscale.", "interpolation."))
    }
    draft["140"]["inputs"].update(interpolation="off", pixel_upscale="off")
    return draft


def test_keep_latent_then_refine_in_another_worker_with_a_hub_pack(graph, monkeypatch):
    cache(monkeypatch, REF)
    pack = f"conceptstudio/{digest(b'pack')}.references.safetensors"
    graph["41"]["inputs"]["unet_name"] = REF
    graph["192"]["inputs"]["item_1"] = "refpack: " + pack
    assets = {pack: dict(sha256=digest(b"pack"), data=base64.b64encode(b"pack").decode())}

    def generate(_, root, *, deadline):
        return saved_guide_take(root, [pack])

    with monkeypatch.context() as generate_only:
        generate_only.setattr(worker, "render", generate)
        pages = list(
            worker.handler({"input": dict(graph=graph, assets=assets, retain_latent=True)})
        )
    movie, latent = pages[-2]["files"]
    assert movie == dict(path="shot_0001.mp4", size=6, sha256=digest(b"parent"))
    assert latent["path"] == "source.h3latent"
    parts = [p for p in pages if p.get("path") == latent["path"]]
    assert [(p["chunk"], p["chunks"]) for p in parts] == [(0, 2), (1, 2)]
    data = b"".join(base64.b64decode(p["data"]) for p in parts)
    assert digest(data) == latent["sha256"] and len(data) == latent["size"]
    name = digest(data) + ".h3latent"
    draft = refinement(graph, name)
    assets[name] = dict(sha256=digest(data), data=base64.b64encode(data).decode())

    def enhance(root, *, refinement):
        assert refinement
        folder = root / "output" / "MMH3_sequences" / name
        assert {f.name for f in folder.iterdir()} == {
            "shot_0001.safetensors",
            "shot_0001_first.png",
            "shot_0001_beat2_end.png",
            "manifest.json",
        }
        assert (folder / "shot_0001_first.png").read_bytes() == b"opening"
        assert (folder / "shot_0001_beat2_end.png").read_bytes() == b"closing"
        assert (folder / "shot_0001.safetensors").read_bytes() == b"audio+video" * 54000
        assert (root / "models/refpacks/references" / pack).read_bytes() == b"pack"
        assert json.loads((folder / "manifest.json").read_bytes())["clips"]["1"]["take"][
            "plan"
        ] == dict(window=90)
        child = folder / "refined.mp4"
        child.write_bytes(b"refined")
        return nullcontext(SimpleNamespace(poll=lambda: None))

    def api(route, body=None):
        if route == "/prompt":
            assert body == {"prompt": draft}
            return {"prompt_id": "child"}
        assert route == "/history/child"
        item = dict(filename="refined.mp4", subfolder="MMH3_sequences/" + name, type="output")
        return {
            "child": {"status": {"status_str": "success"}, "outputs": {"81": {"images": [item]}}}
        }

    monkeypatch.setattr(worker, "comfy", enhance)
    monkeypatch.setattr(worker, "api", api)
    payload = dict(graph=draft, assets=assets, parent_sha256=movie["sha256"])
    child = list(worker.handler(dict(input=payload)))
    assert child[-2]["files"] == [dict(path="refined.mp4", size=7, sha256=digest(b"refined"))]
    with pytest.raises(ValueError, match="source movie"):
        list(worker.handler(dict(input=dict(payload, parent_sha256=digest(b"other")))))
    with pytest.raises(ValueError, match="Only a new"):
        list(worker.handler(dict(input=dict(payload, retain_latent=True))))
    for node, field, replacement in [
        ("81", "model", ["41", 0]),
        ("81", "models", ["41", 0]),
        ("81", "options", ["15", 1]),
        ("140", "options", ["15", 1]),
        ("140", "interpolation", "on"),
        ("49", "preset.refine_denoise", 0),
        ("49", "preset.refine_denoise", 1.01),
    ]:
        altered = deepcopy(draft)
        altered[node]["inputs"][field] = replacement
        with pytest.raises(ValueError, match="only the standard"):
            worker.check_graph(altered, json.loads(GRAPH.read_text()))


def test_refinement_must_use_the_saved_engine_and_its_wiring(graph, tmp_path):
    graph["155"]["inputs"]["loras"]["__value__"] = [
        dict(name=f"conceptstudio/{digest(b'lora')}.safetensors", active=True, strength=0.8)
    ]
    graph["192"]["inputs"].update(start_frame=["88", 0], end_frame=["90", 0])
    movie = saved_guide_take(tmp_path)
    saved = worker.retain_latent(movie, graph)
    name = digest(saved.read_bytes()) + ".h3latent"
    (tmp_path / "input").mkdir()
    saved.rename(tmp_path / "input" / name)
    draft = refinement(graph, name)
    del draft["192"]["inputs"]["start_frame"], draft["192"]["inputs"]["end_frame"]
    for node, field, replacement in [
        ("15", "seed", 987),
        ("15", "seed_from_run", True),
        ("15", "crf", 21),
        ("41", "weight_dtype", "fp16"),
        ("155", "loras", {"__value__": []}),
        ("192", "model", ["41", 0]),
        ("192", "start_frame", ["41", 0]),
        ("49", "preset.refine_denoise", 0.7),
        ("49", "options", ["15", 1]),
        ("50", "profile.feedforward_chunks", 99),
        ("300", "sparse_attention", "off"),
    ]:
        altered = deepcopy(draft)
        altered[node]["inputs"][field] = replacement
        with pytest.raises(ValueError, match="engine settings"):
            worker.restore_latent(tmp_path, altered, digest(b"parent"))
    worker.restore_latent(tmp_path, draft, digest(b"parent"))


def test_retained_source_rejects_bad_paths_and_other_takes(graph, tmp_path):
    movie = saved_guide_take(tmp_path)
    receipt = movie.parent / "manifest.json"
    for field, value in [
        ("first_frame", "../../other.png"),
        ("video", "shot_0002.mp4"),
        ("latent", "../bad.safetensors"),
    ]:
        original = receipt.read_bytes()
        manifest = json.loads(original)
        manifest["clips"]["1"][field] = value
        receipt.write_text(json.dumps(manifest))
        with pytest.raises(ValueError):
            worker.retain_latent(movie, graph)
        receipt.write_bytes(original)
    with pytest.raises(ValueError, match="scratch"):
        worker.inputs_for(refinement(graph, "../take.h3latent"))


@pytest.mark.parametrize("flag", ["--help", "-h"])
def test_isolated_help_runs_without_runpod(flag: str):
    result = subprocess.run(
        [sys.executable, "-I", "-S", str(SCRIPT), flag],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    assert "render_serverless.py" in result.stdout
    assert "--check" in result.stdout


def test_main_preserves_check_and_serverless_start(monkeypatch, capsys):
    started = []
    fake_runpod = ModuleType("runpod")
    fake_runpod.__version__ = "0.0-test"
    fake_runpod.serverless = SimpleNamespace(start=started.append)
    monkeypatch.setitem(sys.modules, "runpod", fake_runpod)
    monkeypatch.setattr(worker, "GRAPH", GRAPH)

    assert worker.main(["--check"]) == 0
    assert "Render worker ready 0.0-test" in capsys.readouterr().out
    assert started == []

    assert worker.main([]) == 0
    assert worker.main(["--rp_serve_api"]) == 0
    assert len(started) == 2
    assert all(
        callable(item["handler"]) and item["return_aggregate_stream"] is False for item in started
    )


def test_only_a_requested_partial_refine_can_discard_pika(graph, tmp_path):
    template = json.loads(GRAPH.read_text())
    recipe = "Pika Flex 6-step"
    speed = template["choices"]["49"]["preset"][recipe]
    graph["49"]["inputs"].update({f"preset.{k}": v for k, v in speed.items()}, preset=recipe)
    graph["41"]["inputs"]["unet_name"] = REF
    graph["155"]["inputs"]["loras"]["__value__"] = [
        dict(name=f"conceptstudio/{digest(b'cast')}.safetensors", active=True, strength=0.75)
    ]
    movie = saved_guide_take(tmp_path)
    saved = worker.retain_latent(movie, graph)
    name = digest(saved.read_bytes()) + ".h3latent"
    (tmp_path / "input").mkdir()
    saved.rename(tmp_path / "input" / name)
    draft = refinement(graph, name)
    draft["49"]["inputs"].update(
        {
            "preset": "Custom",
            "preset.lora": "None",
            "preset.sigmas": "",
            "preset.refine_steps": 8,
            "preset.refine_denoise": 0.25,
            "preset.refine_sampler": "euler",
            "preset.refine_scheduler": "simple",
        }
    )
    worker.check_graph(draft, template)
    parent = digest(b"parent")
    with pytest.raises(ValueError, match="engine settings"):
        worker.restore_latent(tmp_path, draft, parent)
    for node, field, value in [
        ("49", "preset.refine_steps", 30),
        ("49", "preset.refine_denoise", 1),
        ("49", "preset.refine_sampler", "lcm"),
        ("49", "preset.lora", speed["lora"]),
        ("41", "unet_name", "other.safetensors"),
        ("155", "loras", {"__value__": []}),
        ("300", "sparse_attention", "changed"),
    ]:
        wrong = deepcopy(draft)
        wrong[node]["inputs"][field] = value
        with pytest.raises(ValueError, match="engine settings"):
            worker.restore_latent(tmp_path, wrong, parent, without_speed=True)
    with pytest.raises(ValueError, match="source movie"):
        worker.restore_latent(tmp_path, draft, digest(b"changed"), without_speed=True)
    worker.restore_latent(tmp_path, draft, parent, without_speed=True)
    assert graph["49"]["inputs"]["preset.lora"] == speed["lora"]


def _png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    import zlib

    crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
    return len(data).to_bytes(4, "big") + chunk_type + data + crc.to_bytes(4, "big")


def _png_frame_stream(width: int, height: int, fill: int = 0) -> bytes:
    import zlib

    row = b"\x00" + bytes([fill]) * (width * 3)
    return zlib.compress(row * height)


def _fctl_payload(seq: int, width: int, height: int) -> bytes:
    return (
        seq.to_bytes(4, "big")
        + width.to_bytes(4, "big")
        + height.to_bytes(4, "big")
        + (0).to_bytes(8, "big")
        + (1).to_bytes(2, "big")
        + (24).to_bytes(2, "big")
        + bytes([0, 0])
    )


def _make_mask_png(
    width: int = 32,
    height: int = 32,
    frames: int = 1,
    *,
    fctl_override: int | None = None,
    include_fdat: bool = True,
    split_fdat: bool = False,
    separate_default_image: bool = False,
    frame_payload_override: bytes | None = None,
    seq_gap_at: int | None = None,
) -> bytes:
    ihdr = width.to_bytes(4, "big") + height.to_bytes(4, "big") + bytes([8, 2, 0, 0, 0])
    chunks = [_png_chunk(b"IHDR", ihdr)]
    if frames == 1 and fctl_override is None and not separate_default_image:
        payload = (
            _png_frame_stream(width, height, 255)
            if frame_payload_override is None
            else frame_payload_override
        )
        chunks.append(_png_chunk(b"IDAT", payload))
        chunks.append(_png_chunk(b"IEND", b""))
        return b"\x89PNG\r\n\x1a\n" + b"".join(chunks)

    chunks.append(_png_chunk(b"acTL", frames.to_bytes(4, "big") + (0).to_bytes(4, "big")))
    seq = 0
    fctl_n = frames if fctl_override is None else fctl_override
    if separate_default_image:
        chunks.append(_png_chunk(b"IDAT", _png_frame_stream(width, height, 0)))
    for index in range(fctl_n):
        if seq_gap_at is not None and seq == seq_gap_at:
            seq += 1
        chunks.append(_png_chunk(b"fcTL", _fctl_payload(seq, width, height)))
        seq += 1
        payload = (
            _png_frame_stream(width, height, (index * 17) % 256)
            if frame_payload_override is None
            else frame_payload_override
        )
        if index == 0 and not separate_default_image:
            chunks.append(_png_chunk(b"IDAT", payload))
        elif include_fdat:
            if split_fdat and len(payload) > 4:
                mid = len(payload) // 2
                chunks.append(_png_chunk(b"fdAT", seq.to_bytes(4, "big") + payload[:mid]))
                seq += 1
                chunks.append(_png_chunk(b"fdAT", seq.to_bytes(4, "big") + payload[mid:]))
                seq += 1
            else:
                chunks.append(_png_chunk(b"fdAT", seq.to_bytes(4, "big") + payload))
                seq += 1
    chunks.append(_png_chunk(b"IEND", b""))
    return b"\x89PNG\r\n\x1a\n" + b"".join(chunks)


def test_f39_moving_mask_repair_validates_apng_frames_and_rejects_static_fallback(
    graph, monkeypatch, tmp_path
):
    checkpoint = graph["41"]["inputs"]["unet_name"]
    cache(monkeypatch, checkpoint, REF)
    parent = b"source-take-mov"
    movie = digest(parent) + ".mov"
    apng = _make_mask_png(32, 32, frames=12)
    mask_name = digest(apng) + ".png"
    mask_sha256 = "e" * 64
    prompt = repair(movie, mask_name)
    prompt["20"]["inputs"].update(frame_start=95, frame_end=106, mask_sha256=mask_sha256)
    assets = {
        movie: dict(sha256=digest(parent), data=base64.b64encode(parent).decode()),
        mask_name: dict(sha256=digest(apng), data=base64.b64encode(apng).decode()),
    }

    def comfy(root, **kwargs):
        assert (root / "input" / mask_name).read_bytes() == apng
        folder = root / "output/production"
        folder.mkdir(parents=True)
        (folder / "moving.mov").write_bytes(b"repaired-moving")
        return nullcontext(SimpleNamespace(poll=lambda: None))

    def api(route, body=None):
        if route == "/prompt":
            assert body == {"prompt": prompt}
            return {"prompt_id": "moving"}
        item = dict(filename="moving.mov", subfolder="production", type="output")
        return {
            "moving": {"status": {"status_str": "success"}, "outputs": {"71": {"files": [item]}}}
        }

    monkeypatch.setattr(worker, "comfy", comfy)
    monkeypatch.setattr(worker, "api", api)
    events = list(worker.handler({"input": dict(graph=prompt, assets=assets)}))
    assert events[-2]["files"] == [
        dict(path="moving.mov", size=len(b"repaired-moving"), sha256=digest(b"repaired-moving"))
    ]

    # Single-frame moving mask and multi-chunk fdAT APNG stage cleanly.
    for label, good_bytes, end_frame in [
        ("single", _make_mask_png(32, 32, frames=1), 95),
        ("split-fdat", _make_mask_png(32, 32, frames=12, split_fdat=True), 106),
    ]:
        ok_prompt = deepcopy(prompt)
        ok_prompt["20"]["inputs"].update(frame_start=95, frame_end=end_frame)
        ok_mask = digest(good_bytes) + ".png"
        ok_prompt["11"]["inputs"]["image"] = ok_mask
        ok_root = tmp_path / f"moving-mask-{label}"
        ok_root.mkdir()
        worker.stage_inputs(
            ok_prompt,
            {
                movie: assets[movie],
                ok_mask: dict(
                    sha256=digest(good_bytes), data=base64.b64encode(good_bytes).decode()
                ),
            },
            ok_root,
        )

    # Damaged/static/incomplete moving masks fail before Comfy starts.
    corrupt_crc = bytearray(apng)
    corrupt_crc[-1] ^= 0xFF
    import zlib

    short_stream = zlib.compress(b"\x00" * 16)
    monkeypatch.setattr(worker, "render", lambda *a, **k: pytest.fail("started Comfy on bad mask"))
    bad_cases = [
        ("static_fallback", _make_mask_png(32, 32, frames=1)),
        ("wrong_frame_count", _make_mask_png(32, 32, frames=11)),
        ("truncated_fctl", _make_mask_png(32, 32, frames=12, fctl_override=5)),
        ("missing_fdat_payloads", _make_mask_png(32, 32, frames=12, include_fdat=False)),
        ("empty_fdat_payload", _make_mask_png(32, 32, frames=12, frame_payload_override=b"")),
        ("corrupt_zlib_payload", _make_mask_png(32, 32, frames=12, frame_payload_override=b"\x00")),
        (
            "truncated_scanlines",
            _make_mask_png(32, 32, frames=12, frame_payload_override=short_stream),
        ),
        ("out_of_order_seq", _make_mask_png(32, 32, frames=12, seq_gap_at=3)),
        ("separate_default_image", _make_mask_png(32, 32, frames=12, separate_default_image=True)),
        ("bad_dimensions", _make_mask_png(30, 32, frames=12)),
        ("corrupt_crc", bytes(corrupt_crc)),
        ("not_png", b"not-a-png-at-all"),
    ]
    for label, bad_bytes in bad_cases:
        bad_mask = digest(bad_bytes) + ".png"
        bad_prompt = deepcopy(prompt)
        bad_prompt["11"]["inputs"]["image"] = bad_mask
        bad_assets = {
            movie: assets[movie],
            bad_mask: dict(sha256=digest(bad_bytes), data=base64.b64encode(bad_bytes).decode()),
        }
        with pytest.raises(ValueError) as exc_info:
            list(worker.handler({"input": dict(graph=bad_prompt, assets=bad_assets)}))
        assert str(exc_info.value), label

    bad_digest_prompt = deepcopy(prompt)
    bad_digest_prompt["20"]["inputs"]["mask_sha256"] = "not-sha256"
    with pytest.raises(ValueError, match="moving mask digest"):
        worker.check_graph(bad_digest_prompt, json.loads(GRAPH.read_text()))

    span_prompt = repair(movie)
    span_prompt["20"]["inputs"]["mask_sha256"] = mask_sha256
    with pytest.raises(ValueError):
        worker.check_graph(span_prompt, json.loads(GRAPH.read_text()))


@pytest.mark.parametrize("recipe", ["Pika Flex 6-step", "Turbo 4-step", "Turbo 8-step"])
def test_f43_handler_runs_speed_free_refinement_and_refuses_unaccelerated_source(
    graph, monkeypatch, tmp_path, recipe
):
    template = json.loads(GRAPH.read_text())
    speed = template["choices"]["49"]["preset"][recipe]
    graph["49"]["inputs"].update({f"preset.{k}": v for k, v in speed.items()}, preset=recipe)
    graph["41"]["inputs"]["unet_name"] = REF
    cast = f"conceptstudio/{digest(b'cast')}.safetensors"
    graph["155"]["inputs"]["loras"]["__value__"] = [dict(name=cast, active=True, strength=0.75)]
    cache(monkeypatch, REF)

    movie = saved_guide_take(tmp_path)
    saved = worker.retain_latent(movie, graph)
    latent_bytes = saved.read_bytes()
    latent_name = digest(latent_bytes) + ".h3latent"
    draft = refinement(graph, latent_name)
    draft["49"]["inputs"].update(
        {
            "preset": "Custom",
            "preset.lora": "None",
            "preset.sigmas": "",
            "preset.refine_steps": 8,
            "preset.refine_denoise": 0.25,
            "preset.refine_sampler": "euler",
            "preset.refine_scheduler": "simple",
        }
    )
    assets = {
        cast: dict(sha256=digest(b"cast"), data=base64.b64encode(b"cast").decode()),
        latent_name: dict(
            sha256=digest(latent_bytes), data=base64.b64encode(latent_bytes).decode()
        ),
    }

    def enhance(root, *, refinement):
        assert refinement is True
        assert (root / "models/loras" / cast).read_bytes() == b"cast"
        folder = root / "output/MMH3_sequences" / latent_name
        assert (folder / "shot_0001.safetensors").is_file()
        (folder / "clean.mp4").write_bytes(b"clean-refined")
        return nullcontext(SimpleNamespace(poll=lambda: None))

    def api(route, body=None):
        if route == "/prompt":
            assert body == {"prompt": draft}
            return {"prompt_id": "clean"}
        item = dict(filename="clean.mp4", subfolder="MMH3_sequences/" + latent_name, type="output")
        return {
            "clean": {"status": {"status_str": "success"}, "outputs": {"81": {"images": [item]}}}
        }

    monkeypatch.setattr(worker, "comfy", enhance)
    monkeypatch.setattr(worker, "api", api)
    payload = dict(
        graph=draft,
        assets=assets,
        parent_sha256=digest(b"parent"),
        refine_without_speed=True,
    )
    events = list(worker.handler({"input": payload}))
    assert events[-2]["files"] == [
        dict(path="clean.mp4", size=len(b"clean-refined"), sha256=digest(b"clean-refined"))
    ]

    # Full 30-step parent has no speed adapter and must fail before Comfy starts.
    full_graph = deepcopy(graph)
    full = template["choices"]["49"]["preset"]["Full 30-step"]
    full_graph["49"]["inputs"] = {
        "model": graph["49"]["inputs"]["model"],
        "options": graph["49"]["inputs"]["options"],
        "preset": "Full 30-step",
        **{f"preset.{k}": v for k, v in full.items()},
    }
    full_movie = saved_guide_take(tmp_path / "full")
    full_saved = worker.retain_latent(full_movie, full_graph)
    full_bytes = full_saved.read_bytes()
    full_name = digest(full_bytes) + ".h3latent"
    full_draft = refinement(full_graph, full_name)
    full_assets = {
        cast: assets[cast],
        full_name: dict(sha256=digest(full_bytes), data=base64.b64encode(full_bytes).decode()),
    }
    monkeypatch.setattr(worker, "render", lambda *a, **k: pytest.fail("started Comfy"))
    with pytest.raises(ValueError, match="no active speed adapter"):
        list(
            worker.handler(
                {
                    "input": dict(
                        graph=full_draft,
                        assets=full_assets,
                        parent_sha256=digest(b"parent"),
                        refine_without_speed=True,
                    )
                }
            )
        )
