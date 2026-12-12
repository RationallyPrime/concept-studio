"""One-take worker contract using the app's graph, a miniature cache and fake Comfy responses."""

import base64
import hashlib
import importlib.util
import io
import json
from contextlib import nullcontext
from pathlib import Path
from types import SimpleNamespace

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


def cache(*names):
    root = worker.snapshot()
    entries = []
    for name in names:
        path = root / "diffusion_models" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        data = name.encode()
        path.write_bytes(data)
        entries.append(dict(path=str(path.relative_to(root)), bytes=len(data), sha256=digest(data)))
    (root / "inventory.json").write_text(json.dumps(entries))
    return root


def test_render_submits_unchanged_graph_and_streams_exact_movie(graph, monkeypatch):
    fl = graph["41"]["inputs"]["unet_name"]
    cache(REF, fl)
    movie = bytes(range(256)) * 4097
    seen = []
    submitted = json.dumps(graph)

    def comfy(root):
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
    cache(REF)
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

    def render(prompt, root):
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


def test_wrong_or_damaged_snapshot_cannot_render(graph, tmp_path, monkeypatch):
    fl = graph["41"]["inputs"]["unet_name"]
    monkeypatch.setenv("RENDER_REVISION", "a" * 40)
    root = cache(REF)
    assert root.name == "a" * 40
    with pytest.raises(ValueError, match="absent"):
        worker.link_models(root, tmp_path / "models", fl)
    (root / "diffusion_models" / REF).write_bytes(b"x" * len(REF))
    with pytest.raises(ValueError, match="digest mismatch"):
        worker.link_models(root, tmp_path / "models", REF)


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
        worker, "comfy", lambda root: nullcontext(SimpleNamespace(poll=lambda: None))
    )
    item = dict(filename=filename, subfolder="", type="output")
    reply = {"id": {"status": {"status_str": status}, "outputs": {"71": {"images": [item]}}}}
    monkeypatch.setattr(
        worker, "api", lambda route, body=None: {"prompt_id": "id"} if body else reply
    )
    with pytest.raises(RuntimeError):
        worker.render(graph, tmp_path)


def test_pinned_mount_checks_inventory_and_lengths_without_rereading_weights(
    graph, monkeypatch, tmp_path
):
    root = cache(REF)
    inv = root / "inventory.json"
    monkeypatch.setenv("RENDER_INVENTORY_SHA256", digest(inv.read_bytes()))

    def no_hash(*args):
        pytest.fail("Cold worker read fixed weights twice")

    monkeypatch.setattr(hashlib, "file_digest", no_hash)
    worker.link_models(root, tmp_path / "models", REF)
    (root / "diffusion_models" / REF).write_bytes(b"x")
    with pytest.raises(ValueError, match="incomplete"):
        worker.link_models(root, tmp_path / "other", REF)
    inv.write_text("[]")
    with pytest.raises(ValueError, match="inventory"):
        worker.link_models(root, tmp_path / "other", REF)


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


def test_headless_lora_manager_can_open_the_staged_basename(graph, tmp_path, monkeypatch):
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
    with worker.comfy(tmp_path, cpu=True):
        pass
