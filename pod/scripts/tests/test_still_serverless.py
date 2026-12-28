"""Offline unit tests for pod/scripts/still_serverless.py."""

from __future__ import annotations

import base64
import hashlib
import importlib
import json
import struct
import subprocess
import sys
import zlib
from contextlib import contextmanager, nullcontext
from copy import deepcopy
from pathlib import Path
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "pod/scripts/still_serverless.py"
PREFIX = "still-11111111-2222-4333-8444-555555555555"
REV = "1" * 40


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def make_png(width: int, height: int, fill: int = 128) -> bytes:
    """Build a valid minimal RGB PNG with real IHDR + IDAT + IEND CRCs."""

    def chunk(kind: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(kind + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    row = b"\x00" + bytes([fill, 0, 0]) * width
    idat = zlib.compress(row * height)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def make_safetensors(
    tensors: dict[str, tuple[str, list[int], bytes]], metadata: dict | None = None
) -> bytes:
    header: dict = {}
    if metadata is not None:
        header["__metadata__"] = metadata
    body = bytearray()
    for name, (dtype, shape, payload) in tensors.items():
        start = len(body)
        body.extend(payload)
        header[name] = {"dtype": dtype, "shape": shape, "data_offsets": [start, len(body)]}
    raw_header = json.dumps(header, separators=(",", ":")).encode("utf-8")
    return struct.pack("<Q", len(raw_header)) + raw_header + bytes(body)


@pytest.fixture
def still(monkeypatch, tmp_path):
    monkeypatch.syspath_prepend(str(ROOT / "pod/scripts"))
    module = importlib.import_module("still_serverless")
    monkeypatch.setattr(module.worker, "CACHE", tmp_path)
    monkeypatch.setenv("RENDER_TIMEOUT_SECONDS", "520")
    monkeypatch.setenv("STILL_MODEL_REPO", module.DEFAULT_REPO)
    monkeypatch.setenv("RENDER_REVISION", REV)
    return module


def populate_cache(still, monkeypatch, *, nested_vae: bool = False):
    snap = still.snapshot()
    vae_path = f"vae/{still.DECODER}" if nested_vae else still.DECODER
    entries = []
    for rel in [
        f"diffusion_models/{still.CHECKPOINT}",
        f"text_encoders/{still.ENCODER}",
        vae_path,
    ]:
        target = snap / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        payload = rel.encode()
        target.write_bytes(payload)
        entries.append({"path": rel, "bytes": len(payload), "sha256": sha256(payload)})
    inv_bytes = json.dumps(entries).encode()
    (snap / "inventory.json").write_bytes(inv_bytes)
    monkeypatch.setenv("RENDER_INVENTORY_SHA256", sha256(inv_bytes))
    return snap


def test_qwen_mount_and_warm_image_weights_survive_input_eviction(still, monkeypatch, tmp_path):
    monkeypatch.setenv("STILL_MODEL_REPO", "RationallyPrime/h3-native-qwen-encoder-nvfp4")
    snapshot = still.snapshot()
    encoder = f"text_encoders/{still.ENCODER}"
    (snapshot / encoder).parent.mkdir(parents=True)
    (snapshot / encoder).write_bytes(b"qwen")
    inventory = json.dumps([{"path": encoder, "bytes": 4, "sha256": sha256(b"qwen")}]).encode()
    (snapshot / "inventory.json").write_bytes(inventory)
    monkeypatch.setenv("RENDER_INVENTORY_SHA256", sha256(inventory))

    # Keep the release filenames and the real download verification, with tiny offline weights.
    release = [(name, len(name), sha256(name.encode())) for name, _, _ in still.IMAGE_RELEASE]
    monkeypatch.setattr(still, "IMAGE_RELEASE", release)
    requests = []

    def fetch(asset, destination):
        requests.append(asset["url"])
        destination.write_bytes(asset["url"].removeprefix(still.IMAGE_URL).encode())

    monkeypatch.setattr(still.worker, "fetch", fetch)
    store = tmp_path / "cache"
    store.mkdir()
    models = tmp_path / "first/models"
    still.link_models(snapshot, models, store)
    assert (models / encoder).resolve() == snapshot / encoder
    assert requests == [still.IMAGE_URL + name for name, _, _ in release]

    stale = store / sha256(b"old input")
    stale.write_bytes(b"old input")
    png = make_png(64, 64)
    digest = sha256(png)
    name = digest + ".png"
    spec = {"source_kind": "edit", "source_name": name, "width": 64, "height": 64}
    assets = {name: {"sha256": digest, "data": base64.b64encode(png).decode()}}
    second = tmp_path / "second"
    still.stage_inputs(spec, assets, second, store)
    assert not stale.exists()
    assert (second / "input" / name).read_bytes() == png

    def unexpected_download(*args):
        pytest.fail("Warm weights must be linked without re-downloading or re-hashing them")

    monkeypatch.setattr(still.worker, "download", unexpected_download)
    still.link_models(snapshot, second / "models", store)
    for path in (encoder, f"diffusion_models/{still.CHECKPOINT}", f"vae/{still.DECODER}"):
        assert (second / "models" / path).samefile(models / path)


def test_help_and_check_without_gpu(tmp_path):
    help_run = subprocess.run(
        [sys.executable, "-I", str(SCRIPT), "--help"], capture_output=True, text=True, check=True
    )
    assert "--check" in help_run.stdout

    fake_runpod = tmp_path / "runpod.py"
    fake_runpod.write_text('__version__ = "2.4.1-test"\n')
    env = {"PYTHONPATH": f"{tmp_path}:{ROOT / 'pod/scripts'}"}
    check_run = subprocess.run(
        [sys.executable, str(SCRIPT), "--check"],
        capture_output=True,
        text=True,
        env=env,
        check=True,
    )
    assert "Still worker ready 2.4.1-test" in check_run.stdout


@pytest.mark.parametrize("nested_vae", [False, True])
def test_text_four_stills_links_vae_at_comfy_path_and_streams_in_seed_order(
    still, monkeypatch, nested_vae
):
    populate_cache(still, monkeypatch, nested_vae=nested_vae)
    graph = still.build_graph(
        prompt="Four rainy rooftop portraits.",
        width=64,
        height=64,
        seeds=[10, 11, 12, 13],
        source_kind="text",
        source_name=None,
        prefix=PREFIX,
    )
    pngs = [make_png(64, 64, fill=40 * i) for i in range(4)]
    roots: list[Path] = []

    @contextmanager
    def fake_comfy(root, **options):
        assert not options
        assert (root / "models/diffusion_models" / still.CHECKPOINT).is_file()
        assert (root / "models/text_encoders" / still.ENCODER).is_file()
        # ComfyUI VAELoader resolves DECODER ("vae/minimax_h3_image_vae_fp16.safetensors") under models/vae/.
        assert (root / "models/vae" / still.DECODER).is_file()
        roots.append(root)
        yield SimpleNamespace(poll=lambda: None)

    def fake_api(route, body=None):
        if route == "/prompt":
            assert body == {"prompt": graph}
            return {"prompt_id": "still-prompt-1"}
        assert route == "/history/still-prompt-1"
        out_dir = roots[-1] / "output"
        out_dir.mkdir(parents=True, exist_ok=True)
        outputs = []
        for idx, data in enumerate(pngs, 1):
            name = f"{PREFIX}_{idx:05d}_.png"
            (out_dir / name).write_bytes(data)
            outputs.append({"filename": name, "subfolder": "", "type": "output"})
        return {
            "still-prompt-1": {
                "status": {"status_str": "success"},
                "outputs": {still.OUTPUT_NODE: {"images": outputs}},
            }
        }

    monkeypatch.setattr(still.worker, "comfy", fake_comfy)
    monkeypatch.setattr(still.worker, "api", fake_api)
    monkeypatch.setattr(still.worker, "CHUNK", 64)

    events = list(
        still.handler({"input": {"graph": graph, "assets": {}}}, cache=roots[0] if roots else None)
    )
    manifest = next(e["files"] for e in events if "files" in e)
    assert len(manifest) == 4
    for idx, entry in enumerate(manifest):
        chunks = [base64.b64decode(e["data"]) for e in events if e.get("path") == entry["path"]]
        assembled = b"".join(chunks)
        assert assembled == pngs[idx]
        assert entry["size"] == len(pngs[idx])
        assert entry["sha256"] == sha256(pngs[idx])
    assert "stats" in events[-1]


def test_edit_and_compiled_refpack_assembly_stage_verified_inputs(still, monkeypatch, tmp_path):
    populate_cache(still, monkeypatch)
    original_png = make_png(64, 64, fill=200)
    orig_digest = sha256(original_png)
    edit_graph = still.build_graph(
        prompt="Add rain drops on the glass.",
        width=64,
        height=64,
        seeds=[99],
        source_kind="edit",
        source_name=f"{orig_digest}.png",
        prefix=PREFIX,
    )
    edited_png = make_png(64, 64, fill=250)

    def run_single(graph, assets, expected_file_rel, expected_bytes):
        roots = []

        @contextmanager
        def fake_comfy(root, **options):
            staged = root / expected_file_rel
            assert staged.is_file()
            assert staged.read_bytes() == expected_bytes
            roots.append(root)
            yield SimpleNamespace(poll=lambda: None)

        def fake_api(route, body=None):
            if route == "/prompt":
                return {"prompt_id": "p"}
            out = roots[-1] / "output" / f"{PREFIX}_00001_.png"
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_bytes(edited_png)
            return {
                "p": {
                    "status": {"status_str": "success"},
                    "outputs": {
                        still.OUTPUT_NODE: {
                            "images": [{"filename": out.name, "subfolder": "", "type": "output"}]
                        }
                    },
                }
            }

        monkeypatch.setattr(still.worker, "comfy", fake_comfy)
        monkeypatch.setattr(still.worker, "api", fake_api)
        return list(
            still.handler({"input": {"graph": graph, "assets": assets}}, cache=tmp_path / "c")
        )

    # 1. Edit single still with inline base64 PNG.
    edit_events = run_single(
        edit_graph,
        {
            f"{orig_digest}.png": {
                "sha256": orig_digest,
                "data": base64.b64encode(original_png).decode(),
            }
        },
        Path("input") / f"{orig_digest}.png",
        original_png,
    )
    assert edit_events[0] == {"phase": "rendering", "bundles": []}

    # 2. Compiled RefPack assembled from Hub source via render_serverless layout.
    source_bytes = make_safetensors({"v": ("U8", [4], b"\x01\x02\x03\x04")}, metadata={"src": "1"})
    src_digest = sha256(source_bytes)
    scene_bytes = make_safetensors(
        {"p0": ("U8", [4], b"\x01\x02\x03\x04")}, metadata={"bexplains_references": "{}"}
    )
    scene_digest = sha256(scene_bytes)
    header_len = int.from_bytes(scene_bytes[:8], "little") + 8
    layout = {
        "header": base64.b64encode(scene_bytes[:header_len]).decode(),
        "parts": {"p0": {"digest": src_digest, "key": "v"}},
    }
    ref_name = f"conceptstudio/{scene_digest}.references.safetensors"
    ref_graph = still.build_graph(
        prompt="<Subject 1> looks left.",
        width=64,
        height=64,
        seeds=[5],
        source_kind="references",
        source_name=ref_name,
        prefix=PREFIX,
    )
    src_file = tmp_path / "src.safetensors"
    src_file.write_bytes(source_bytes)
    monkeypatch.setattr(still.worker, "download", lambda asset, cache: src_file)

    ref_events = run_single(
        ref_graph,
        {
            ref_name: {
                "sha256": scene_digest,
                "bytes": len(scene_bytes),
                "layout": layout,
                "sources": {
                    src_digest: {
                        "url": f"https://huggingface.co/datasets/u/p/resolve/{REV}/a.safetensors",
                        "sha256": src_digest,
                        "bytes": len(source_bytes),
                    }
                },
            }
        },
        Path("models/refpacks/references") / ref_name,
        scene_bytes,
    )
    assert ref_events[0] == {"phase": "rendering", "bundles": [scene_digest]}


def test_rejects_arbitrary_graphs_wrong_dimensions_and_mismatched_inventory(still, monkeypatch):
    populate_cache(still, monkeypatch)
    base = still.build_graph(
        prompt="A chair.",
        width=64,
        height=64,
        seeds=[1],
        source_kind="text",
        source_name=None,
        prefix=PREFIX,
    )

    # Extra node / arbitrary graph rejected before Comfy starts.
    extra = deepcopy(base)
    extra["sneaky"] = {"class_type": "UNETLoader", "inputs": {"unet_name": "other.safetensors"}}
    with pytest.raises(ValueError, match="approved H3ImageGraph"):
        still.validate_graph(extra)

    # Video refpack prefix rejected.
    bad_ref = deepcopy(base)
    bad_ref["positive"] = {
        "class_type": "H3ForgeRefPackImageConditioning",
        "inputs": {
            "clip": ["clip", 0],
            "prompt": "x",
            "width": 64,
            "height": 64,
            "references": f"refpack: conceptstudio/{'a' * 64}.references.safetensors",
        },
    }
    with pytest.raises(ValueError, match="still-only RefPack"):
        still.validate_graph(bad_ref)

    # Duplicate seeds rejected.
    four = still.build_graph(
        prompt="Four",
        width=64,
        height=64,
        seeds=[1, 2, 3, 4],
        source_kind="text",
        source_name=None,
        prefix=PREFIX,
    )
    four["sample3"]["inputs"]["seed"] = 1
    with pytest.raises(ValueError, match="four different"):
        still.validate_graph(four)

    # Wrong inventory digest rejected before Comfy starts.
    monkeypatch.setenv("RENDER_INVENTORY_SHA256", "0" * 64)
    monkeypatch.setattr(
        still.worker, "comfy", lambda *a, **k: pytest.fail("Comfy started on bad inventory")
    )
    with pytest.raises(ValueError, match="inventory differs"):
        list(still.handler({"input": {"graph": base, "assets": {}}}))


def test_rejects_edit_png_with_wrong_dimensions_or_short_output_batch(still, monkeypatch):
    populate_cache(still, monkeypatch)
    wrong_png = make_png(96, 64, fill=100)
    wrong_digest = sha256(wrong_png)
    edit_graph = still.build_graph(
        prompt="Change lighting.",
        width=64,
        height=64,
        seeds=[1],
        source_kind="edit",
        source_name=f"{wrong_digest}.png",
        prefix=PREFIX,
    )
    with pytest.raises(ValueError, match="dimensions 96x64 do not match requested 64x64"):
        list(
            still.handler(
                {
                    "input": {
                        "graph": edit_graph,
                        "assets": {
                            f"{wrong_digest}.png": {
                                "sha256": wrong_digest,
                                "data": base64.b64encode(wrong_png).decode(),
                            }
                        },
                    }
                }
            )
        )

    # Short output batch (3 of 4 PNGs) fails cleanly.
    four_graph = still.build_graph(
        prompt="Four",
        width=64,
        height=64,
        seeds=[1, 2, 3, 4],
        source_kind="text",
        source_name=None,
        prefix=PREFIX,
    )
    monkeypatch.setattr(
        still.worker, "comfy", lambda root, **k: nullcontext(SimpleNamespace(poll=lambda: None))
    )
    monkeypatch.setattr(
        still.worker,
        "api",
        lambda route, body=None: (
            {"prompt_id": "p"}
            if route == "/prompt"
            else {
                "p": {
                    "status": {"status_str": "success"},
                    "outputs": {
                        still.OUTPUT_NODE: {
                            "images": [
                                {
                                    "filename": f"{PREFIX}_{i:05d}_.png",
                                    "subfolder": "",
                                    "type": "output",
                                }
                                for i in range(1, 4)
                            ]
                        }
                    },
                }
            }
        ),
    )
    with pytest.raises(RuntimeError, match="Expected 4 H3 Image PNG"):
        list(still.handler({"input": {"graph": four_graph, "assets": {}}}))
