"""Local native queue boundary and fused DeCo layout checks. No model files or GPU."""

import base64
import hashlib
import io
import json
import sys
import threading
import zipfile
import zlib
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
import torch
from torch import nn

from pod.render import h3_attention, h3_quant
from pod.render import h3_serverless as server
from pod.render.tests.test_native_h3 import job as job


def test_pinned_snapshot_without_weight_reads(tmp_path, monkeypatch):
    root = tmp_path / ("models--" + server.REPO.replace("/", "--")) / "snapshots" / server.REVISION
    root.mkdir(parents=True)
    inventory = root / "inventory.json"
    with pytest.raises(ValueError, match="not mounted"):
        server.mounted_files(tmp_path)
    weight = root / "tiny.safetensors"
    weight.write_bytes(b"stub")
    pin = dict(path=weight.name, bytes=4, sha256=hashlib.sha256(b"stub").hexdigest())
    monkeypatch.setattr(h3_quant, "WEIGHTS", {"tiny": pin})
    inventory.write_text(json.dumps([pin]))
    with pytest.raises(ValueError, match="inventory"):
        server.mounted_files(tmp_path)
    monkeypatch.setattr(server, "INVENTORY", hashlib.sha256(inventory.read_bytes()).hexdigest())
    original = Path.open

    def metadata_only(path, *args, **kwargs):
        assert path != weight
        return original(path, *args, **kwargs)

    monkeypatch.setattr(Path, "open", metadata_only)
    for _ in range(2):
        assert server.mounted_files(tmp_path) == {"tiny": weight}
    weight.unlink()
    blob = tmp_path / "blobs" / ("0" * 64)
    blob.parent.mkdir()
    blob.write_bytes(b"stub")
    weight.symlink_to(blob)
    with pytest.raises(ValueError, match="inventory"):
        server.mounted_files(tmp_path)


@pytest.mark.parametrize(
    ("role", "keys"),
    [
        ("encoder", {"clip_name"}),
        ("renderer", {"unet_name", "video_vae", "audio_vae"}),
    ],
)
def test_distinct_role_mounts(tmp_path, monkeypatch, role, keys):
    repo, revision, _ = server.snapshot(role)
    assert revision != server.REVISION
    assert revision != server.snapshot("renderer" if role == "encoder" else "encoder")[1]
    root = tmp_path / ("models--" + repo.replace("/", "--")) / "snapshots" / revision
    root.mkdir(parents=True)
    pins = {name: dict(path=name, bytes=1, sha256="b" * 64) for name in h3_quant.WEIGHTS}
    monkeypatch.setattr(h3_quant, "WEIGHTS", pins)
    inventory = root / "inventory.json"
    for name in keys:
        (root / name).write_bytes(b"x")
    inventory.write_text(json.dumps([pins[k] for k in sorted(keys)]))
    checksum = hashlib.sha256(inventory.read_bytes()).hexdigest()
    monkeypatch.setattr(server, "snapshot", lambda _: (repo, revision, checksum))
    assert set(server.mounted_files(tmp_path, role)) == keys
    with pytest.raises(ValueError, match="inventory"):
        h3_quant.check_mount(root, revision, check_headers=False)
    inventory.write_text(json.dumps(list(pins.values())))
    with pytest.raises(ValueError, match="inventory"):
        server.mounted_files(tmp_path, role)
    with pytest.raises(ValueError, match="inventory"):
        h3_quant.check_mount(root, revision, worker=role, check_headers=False)


@pytest.fixture
def payload(job, tmp_path):
    # Use the same synthetic picture + stereo pack as the standalone take tests.
    graph = {
        k: job[k]
        for k in [
            "15",
            "18",
            "27",
            "35",
            "41",
            "49",
            "50",
            "71",
            "140",
            "155",
            "162",
            "190",
            "192",
            "300",
        ]
    }
    graph["41"]["inputs"].update(h3_quant.MODEL_INPUTS)
    graph["192"]["inputs"].pop("picture_1")
    raw = (tmp_path / "bell.references.safetensors").read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    name = f"conceptstudio/{digest}.references.safetensors"
    graph["192"]["inputs"]["item_1"] = "refpack: " + name
    asset = dict(sha256=digest, bytes=len(raw), zlib=base64.b64encode(zlib.compress(raw)).decode())
    return dict(graph=graph, assets={name: asset})


@pytest.mark.parametrize("failure", ["fields", "retain", "relay", "picture", "sparse", "missing"])
def test_invalid_take(payload, tmp_path, failure):
    graph = payload["graph"]
    if failure == "fields":
        payload["other"] = True
    elif failure == "retain":
        payload["retain_latent"] = "1"
    elif failure == "relay":
        graph["27"]["inputs"]["continuity"] = "relay"
    elif failure == "picture":
        graph["192"]["inputs"]["picture_1"] = ["500", 0]
    elif failure == "sparse":
        graph["300"]["inputs"]["sparse_attention"] = "off"
    else:
        payload["assets"].clear()
    with pytest.raises(ValueError):
        server.prepare(payload, tmp_path, None)


@pytest.mark.parametrize("groups", [4, True, 8.0, "1"])
def test_unsupported_deco_groups(payload, tmp_path, groups):
    payload["graph"]["50"]["inputs"]["profile.attention_head_chunks"] = groups
    with pytest.raises(ValueError, match="one or eight"):
        server.prepare(payload, tmp_path, None)


def test_plain_picture_requires_refpack_only_for_retention(payload, tmp_path):
    image = (tmp_path / "plain.png").read_bytes()
    digest = hashlib.sha256(image).hexdigest()
    name = digest + ".png"
    payload["assets"][name] = dict(
        sha256=digest, bytes=len(image), data=base64.b64encode(image).decode()
    )
    graph = payload["graph"]
    graph["88"] = dict(class_type="LoadImage", inputs=dict(image=name))
    graph["192"]["inputs"]["picture_1"] = ["88", 0]
    state, clip = server.prepare(payload, tmp_path, None)
    assert clip["pictures"] == 2 and state.condition_latents[-1] is None
    with pytest.raises(ValueError, match="RefPacks"):
        server.prepare(dict(payload, retain_latent=True), tmp_path, None)


@pytest.mark.parametrize(
    "failure", ["bound", "length", "tail", "short", "invalid", "digest", "mixed"]
)
def test_compressed_refpack_validation(payload, tmp_path, failure):
    (asset,) = payload["assets"].values()
    data = base64.b64decode(asset["zlib"])
    if failure == "bound":
        asset["bytes"] = (64 << 20) + 1
    elif failure == "length":
        asset["bytes"] -= 1
    elif failure == "tail":
        data += zlib.compress(b"more")
    elif failure == "short":
        data = data[:-1]
    elif failure == "invalid":
        data = b"not zlib"
    elif failure == "digest":
        raw = zlib.decompress(data)
        data = zlib.compress(raw[:-1] + bytes([raw[-1] ^ 1]))
    else:
        asset["data"] = "YQ=="
    asset["zlib"] = base64.b64encode(data).decode()
    with pytest.raises(ValueError):
        server.prepare(payload, tmp_path, None)


@pytest.mark.parametrize("retain", [False, True])
def test_stream_native_take(payload, monkeypatch, tmp_path, retain):
    monkeypatch.setattr(server, "KEPT", tmp_path / "kept")
    graph = payload["graph"]
    if retain:
        payload.update(retain_latent=True, reuse=True)
        graph["50"]["inputs"]["profile.attention_head_chunks"] = 8
    else:
        graph["192"]["inputs"]["item_1"] = "(none)"
        prompts = graph["35"]["inputs"]
        prompts["reference_sections"] = ""
        prompts["shots_json"] = prompts["shots_json"].replace("<Audio 1>", "Bell.")
        payload["assets"].clear()
    sampled = threading.Event()

    def memory(index):
        sampled.set()
        return 100, 300

    monkeypatch.setattr(torch.cuda, "mem_get_info", memory)
    monkeypatch.setattr(server.transport, "CHUNK", 1024)
    monkeypatch.setenv("RENDER_TIMEOUT_SECONDS", "60")
    movie = b"movie" * 240

    class FakeWorker:
        role = "combined"
        tokenizer = None

        def run(self, state, clip, directory, *, progress, cancelled, reuse):
            assert len(state.audio_condition_latents) == len(state.condition_latents) == int(retain)
            assert clip["source_profile"]["profile.attention_head_chunks"] == (8 if retain else 1)
            assert reuse is retain and not cancelled()
            progress("sample", 1)
            sampled.clear()
            assert sampled.wait(2)
            clip.update(video="shot_0001.mp4", latent="shot_0001.safetensors", attention=["deco"])
            if reuse:
                clip["reuse"] = {"live_blocks": 6}
            directory.mkdir()
            (directory / clip["video"]).write_bytes(movie)
            (directory / clip["latent"]).write_bytes(b"joint latents")
            (directory / "manifest.json").write_text(json.dumps({"clips": {"1": clip}}))

    def ask(job):
        return list(server.handler(job, FakeWorker(), {"card": "fake"}))

    ask({"id": "take-1", "input": dict(payload)})
    events = ask({"id": "take-1", "input": payload})
    # A lost reply costs another delivery. Nothing renders again.
    assert ask({"id": "take-2", "input": {"resend": "take-1"}}) == events[2:]
    with pytest.raises(ValueError, match="no longer has"):
        ask({"id": "take-3", "input": {"resend": "../take-1"}})
    assert events[:2] == [{"phase": "staging"}, {"phase": "rendering", "bundles": []}]
    native = events[-1]["stats"]["native"]
    assert native["revision"] == server.REVISION and native["attention"] == ["deco"]
    assert native["device_peak_bytes"]["sample"] == 200
    assert "prompt" not in native
    files = {}
    for receipt in events[-2]["files"]:
        name = receipt["path"]
        parts = [event for event in events[2:-2] if event["path"] == name]
        assert [p["chunk"] for p in parts] == list(range(len(parts)))
        assert all(p["chunks"] == len(parts) for p in parts)
        files[name] = b"".join(base64.b64decode(p["data"], validate=True) for p in parts)
        assert len(files[name]) == receipt["size"]
        assert hashlib.sha256(files[name]).hexdigest() == receipt["sha256"]
    assert files.pop("shot_0001.mp4") == movie
    if retain:
        assert native["reuse"] == {"live_blocks": 6}
        with zipfile.ZipFile(io.BytesIO(files.pop("source.h3latent"))) as archive:
            assert archive.read("shot_0001.safetensors") == b"joint latents"
            source = json.loads(archive.read("receipt.json"))["source"]
            assert source["movie"] == hashlib.sha256(movie).hexdigest()
    assert not files


@torch.inference_mode()
def test_deco_fused_qkv_and_head_order(monkeypatch):
    n = 11
    raw = torch.randn(n, 3 * 56 * 128, generator=torch.Generator().manual_seed(31)).bfloat16()
    attn = SimpleNamespace(
        qkv_proj=Mock(side_effect=lambda _: raw.clone()),
        q_norm=nn.RMSNorm(128, eps=1e-5, dtype=raw.dtype).requires_grad_(False),
        k_norm=nn.RMSNorm(128, eps=1e-5, dtype=raw.dtype).requires_grad_(False),
    )
    rope = raw.new_ones((n, 1, 48)), raw.new_zeros((n, 1, 48))
    q, k, v = h3_attention.qkv(attn, raw.clone(), h3_attention.rope_table(rope))
    widths = []

    def kernel(width):
        def run(packed, workspace, destination):
            assert packed.shape == (1, n, 3, width, 128)
            assert packed.stride(-3) == 56 * 128
            assert workspace.numel() == 27 and workspace.dtype == torch.uint8
            widths.append(width)
            a, b, c = packed.unbind(2)
            destination.copy_(a + b - c)

        return SimpleNamespace(run=run, workspace_size=lambda packed: 27)

    small = kernel(7)
    monkeypatch.setitem(sys.modules, "deco_aot", kernel(56))
    monkeypatch.setitem(sys.modules, "deco7", SimpleNamespace(deco_aot=small))
    monkeypatch.setitem(sys.modules, "deco7.deco_aot", small)

    def run(groups):
        policy = dict(attention_head_chunks=groups)
        attention = h3_attention.Attention(policy, "deco", 56, 1, 3, rope)
        return attention(attn, raw, 0, False, True)

    for groups in (1, 8):
        for output, target in zip(run(groups), (q + k - v, q, k, v), strict=True):
            assert torch.equal(output, target)
    assert widths == [56] + [7] * 8 and attn.qkv_proj.call_count == 2
    with pytest.raises(ValueError, match="one or eight"):
        run(4)
