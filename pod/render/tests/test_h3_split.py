"""Native Qwen handoff and isolated resident worker checks, offline."""

import base64
import hashlib
import json
from copy import deepcopy
from types import SimpleNamespace

import pytest
import torch
from safetensors.torch import save_file

from pod.render import h3_components as components
from pod.render import h3_conditioning as conditioning
from pod.render import h3_int8
from pod.render import h3_serverless as server
from pod.render.tests.test_h3_components import CPU, _tokenizer
from pod.render.tests.test_h3_components import tiny as tiny
from pod.render.tests.test_h3_int8 import (
    load_tiny,
    no_movie,
    silence,
    small_checkpoint,
    synthetic_take,
)
from pod.render.tests.test_h3_serverless import job as job
from pod.render.tests.test_h3_serverless import payload as payload


def test_same_conditioning_on_reroll_only(payload):
    original = deepcopy(payload)
    key = conditioning.binding(payload, server.REVISION)
    assert original == payload
    graph = payload["graph"]
    graph["15"]["inputs"]["run_name"] = "new-take"
    graph["15"]["inputs"]["seed"] = 17
    graph["71"]["inputs"]["base_seed"] = 17
    prompts = graph["35"]["inputs"]
    beats = json.loads(prompts["shots_json"])
    beats[0]["seed_offset"] += 1
    prompts["shots_json"] = json.dumps(beats)
    asset = next(iter(payload["assets"].values()))
    asset["url"] = "https://example.invalid/renewed"
    assert conditioning.binding(payload, server.REVISION) == key
    assert conditioning.binding(payload, "b" * 40) != key
    asset["sha256"] = "a" * 64
    assert conditioning.binding(payload, server.REVISION) != key
    prompts["negative"] = "Other"
    assert conditioning.binding(dict(payload, assets=original["assets"]), server.REVISION) != key


def test_qwen_queue_round_trip(tiny, payload, tmp_path, monkeypatch):
    monkeypatch.setattr(server, "KEPT", tmp_path / "kept")
    tokenizer = _tokenizer()
    monkeypatch.setattr(components, "QWEN_WIDTH", tiny["hidden_size"])
    monkeypatch.setattr(torch.cuda, "mem_get_info", lambda _: (300, 400))
    monkeypatch.setattr(server.transport, "CHUNK", 4096)
    model = components._qwen().eval()
    path = tmp_path / "stub"
    save_file({"placeholder": torch.ones(1)}, path)
    monkeypatch.setattr(h3_int8, "load", lambda *_: model)
    encoder = h3_int8.Worker(
        {"clip_name": path},
        tokenizer,
        CPU,
        resident=True,
        dense="deco",
        role="encoder",
        qwen="reference",
    )
    payload.update(retain_latent=True)
    payload["graph"]["35"]["inputs"]["negative"] = "ABC"
    payload["graph"]["300"]["inputs"]["nag"] = True
    card = {"card": "fake"}
    for i in range(2):
        events = list(server.handler({"id": "take", "input": payload}, encoder, card))
        stats = events[-1]["stats"]["native"]
        assert stats["role"] == "encoder"
        assert stats["cache_hits"] == (["clip_name"] if i else [])
        assert set(stats["stages"]) == {"load_text", "text"}
        assert list(encoder.models) == ["clip_name"]
        (receipt,) = events[-2]["files"]
        assert receipt["path"] == conditioning.FILENAME
        raw = b"".join(base64.b64decode(e["data"]) for e in events if "data" in e)
        assert len(raw) == receipt["size"] and hashlib.sha256(raw).hexdigest() == receipt["sha256"]
    state, clip = server.prepare(payload, tmp_path, tokenizer)
    components.condition(state, clip, model, tokenizer)
    assert state.get("negative_embeds") is not None
    monkeypatch.setattr(server.transport, "fetch", lambda a, dest: dest.write_bytes(raw))
    payload["conditioning"] = {
        "url": "https://example.invalid/conditioning",
        "bytes": len(raw),
        "sha256": receipt["sha256"],
    }
    payload["graph"]["15"]["inputs"]["seed"] += 1
    with pytest.raises(ValueError, match="split renderer"):
        server.prepare(payload, tmp_path, tokenizer)
    with pytest.raises(ValueError, match="split renderer"):
        server.prepare({"graph": {}}, tmp_path, tokenizer, role="renderer")

    def render(received, clip, directory, **kw):
        assert torch.equal(received.prompt_embeds, state.prompt_embeds.bfloat16())
        assert torch.equal(received.negative_embeds, state.negative_embeds.bfloat16())
        assert torch.equal(received.text_token_tags, state.text_token_tags)
        assert "conditioning" not in clip
        directory.mkdir()
        clip["video"] = "shot.mp4"
        (directory / "shot.mp4").write_bytes(b"movie")

    payload["retain_latent"] = False
    worker = SimpleNamespace(role="renderer", tokenizer=tokenizer, run=render, device=CPU)
    events = list(server.handler({"id": "take", "input": payload}, worker, card))
    assert events[-1]["stats"]["native"]["role"] == "renderer"
    payload["graph"]["35"]["inputs"]["negative"] = "ACB"
    with pytest.raises(ValueError, match="another take"):
        list(server.handler({"id": "take", "input": payload}, worker, card))
    payload["conditioning"]["sha256"] = "1" * 64
    with pytest.raises(ValueError, match="Digest mismatch"):
        list(server.handler({"id": "take", "input": payload}, worker, card))


def test_4090_encoder_only(monkeypatch):
    props = SimpleNamespace(
        name="NVIDIA GeForce RTX 4090",
        major=8,
        minor=9,
        multi_processor_count=128,
        total_memory=24 << 30,
    )
    monkeypatch.setattr(torch.cuda, "get_device_properties", lambda device: props)
    monkeypatch.setattr(torch.cuda, "device_count", lambda: 1)
    assert h3_int8.hardware(encoder=True)["card"] == props.name
    with pytest.raises(RuntimeError, match="Blackwell"):
        h3_int8.hardware()


def test_resident_transformer_releases_decoders_and_discards_failed_state(tmp_path, monkeypatch):
    path = tmp_path / "tiny"
    small_checkpoint(path)
    model = load_tiny(path)
    loads = []

    def load(role, *_):
        loads.append(role)
        return model if role == "unet_name" else torch.nn.Identity()

    monkeypatch.setattr(h3_int8, "load", load)
    monkeypatch.setattr(components, "decode_video", lambda *_: None)
    monkeypatch.setattr(components, "decode_audio", silence)
    monkeypatch.setattr(h3_int8, "movie_writer", no_movie)
    monkeypatch.setattr(h3_int8, "verify_movie", lambda *_: {})
    renderer = h3_int8.Worker(
        dict.fromkeys(["unet_name", "video_vae", "audio_vae"], path),
        None,
        CPU,
        resident=True,
        dense="flash",
        role="renderer",
    )

    def out_of_memory(*args, **kwargs):
        raise torch.OutOfMemoryError()

    for seed in (2, 3, 4):
        state, clip = synthetic_take(seed)
        state.set("prompt_embeds", torch.ones(1, 3, 64, dtype=torch.bfloat16))
        state.set("text_token_tags", torch.ones(3, dtype=torch.long))
        if seed == 4:
            monkeypatch.setattr(h3_int8, "sample", out_of_memory)
            with pytest.raises(torch.OutOfMemoryError):
                renderer.run(state, clip, tmp_path / str(seed))
            assert not renderer.models and not renderer.copies
            break
        result = renderer.run(state, clip, tmp_path / str(seed))
        hits = ["unet_name", "audio_vae", "video_vae"]
        assert result["cache_hits"] == (hits if seed == 3 else [])
        assert not {"text", "load_text"} & result["stages"].keys()
        assert list(renderer.models) == ["unet_name"]
    assert loads == ["unet_name", "audio_vae", "video_vae"]


@pytest.mark.parametrize("defect", ["length", "columns", "nan", "tags", "precision"])
def test_reject_damaged_conditioning(payload, tmp_path, monkeypatch, defect):
    tokenizer = _tokenizer()
    state, clip = server.prepare(payload, tmp_path, tokenizer)
    clip["negative"] = ""
    key = conditioning.binding(payload, server.REVISION)
    ids, _ = components.presentation(state, clip, tokenizer, [4])
    t = torch.ones(1, len(ids), components.QWEN_WIDTH, dtype=torch.bfloat16)
    tensors = {"prompt_embeds": t}
    if defect == "columns":
        tensors["prompt_embeds"] = t[..., :-1].contiguous()
    elif defect == "nan":
        t[..., 0] = torch.nan
    elif defect == "tags":
        tensors["text_token_tags"] = torch.zeros(len(ids))
    elif defect == "precision":
        tensors["prompt_embeds"] = t.float()
    path = tmp_path / "conditioning"
    save_file(tensors, path, metadata={"binding": key})
    raw = path.read_bytes()
    asset = dict(
        bytes=len(raw), sha256=hashlib.sha256(raw).hexdigest(), url="https://example.invalid/frozen"
    )
    if defect == "length":
        asset["bytes"] -= 1
    monkeypatch.setattr(server.transport, "fetch", lambda a, dest: dest.write_bytes(raw))
    with pytest.raises(ValueError, match=r"conditioning|Digest mismatch"):
        conditioning.restore(tmp_path, asset, key, state, clip, tokenizer, CPU)


def test_encoder_upload_only_streams_a_receipt(payload, monkeypatch):
    import sys
    import time
    from pathlib import Path
    from unittest.mock import MagicMock

    ticket = {"token": "test-ephemeral-ticket", "expires": int(time.time()) + 800}
    key = conditioning.binding(payload, server.REVISION)
    payload["conditioning_upload"] = ticket
    assert conditioning.binding(payload, server.REVISION) == key
    monkeypatch.setattr(torch.cuda, "mem_get_info", lambda _: (300, 400))
    session = MagicMock()
    monkeypatch.setitem(sys.modules, "hf_xet", SimpleNamespace(XetSession=lambda: session))
    transaction = session.new_upload_commit.return_value
    commit = transaction.__enter__.return_value
    receipt = {}

    def ingest(filename, sha256):
        data = Path(filename).read_bytes()
        assert hashlib.sha256(data).hexdigest() == sha256
        assert ticket["token"].encode() not in data
        receipt.update(path=conditioning.FILENAME, size=len(data), sha256=sha256)
        info = SimpleNamespace(file_size=len(data), sha256=sha256)
        return SimpleNamespace(result=lambda: SimpleNamespace(xet_info=info))

    commit.start_upload_file.side_effect = ingest

    def encode(state, clip, directory, **kwargs):
        directory.mkdir()
        state.set("prompt_embeds", torch.ones((1, 3, 64)))

    worker = SimpleNamespace(role="encoder", tokenizer=None, run=encode)
    events = list(server.handler({"id": "take", "input": payload}, worker, {}))
    assert events[-2] == {"uploaded": receipt}
    assert receipt and events[-1]["stats"]["native"]["role"] == "encoder"
    assert all(not {"files", "chunk", "data"} & event.keys() for event in events)
    assert ticket["token"] not in json.dumps(events)
    transaction.__exit__.assert_called_once_with(None, None, None)
    session.new_upload_commit.assert_called_once_with(
        endpoint="https://cas-server.xethub.hf.co",
        token=ticket["token"],
        token_expiry_unix_secs=ticket["expires"],
    )
    commit.start_upload_file.side_effect = RuntimeError(ticket["token"])
    with pytest.raises(RuntimeError, match="Private conditioning upload failed") as caught:
        list(server.handler({"id": "take", "input": payload}, worker, {}))
    assert caught.value.__suppress_context__
    assert ticket["token"] not in str(caught.value)


@pytest.mark.parametrize(
    "ticket",
    [
        None,
        {"token": "expired", "expires": 1},
        {"token": "hf_unexpected", "expires": 9999999999},
        {"token": "invalid", "expires": True},
        {"token": "invalid", "expires": 9999999999, "endpoint": "https://example.invalid"},
    ],
)
def test_upload_ticket_rejected_before_inference(payload, ticket, tmp_path):
    payload["conditioning_upload"] = ticket
    with pytest.raises(ValueError, match="ticket"):
        server.prepare(payload, tmp_path, None)
    with pytest.raises(ValueError, match="ticket"):
        server.prepare(payload, tmp_path, None, role="encoder")
    payload["conditioning"] = {}
    with pytest.raises(ValueError, match="renderer cannot upload"):
        server.prepare(payload, tmp_path, None, role="renderer")


@pytest.mark.parametrize("expired", [True, False])
def test_standalone_reroll_cache_keeps_the_movie(payload, tmp_path, monkeypatch, expired):
    import time

    monkeypatch.setattr(server, "KEPT", tmp_path / "kept")
    payload["conditioning_upload"] = {"token": "temporary", "expires": int(time.time()) + 900}
    monkeypatch.setattr(torch.cuda, "mem_get_info", lambda _: (1, 2))

    def run(state, clip, directory, **kwargs):
        directory.mkdir()
        state.set("prompt_embeds", torch.ones(1, 3, 64))
        clip["video"] = "shot.mp4"
        (directory / clip["video"]).write_bytes(b"movie")

    def upload(path, ticket):
        if expired:
            raise ValueError("Expired")
        return {"sha256": hashlib.sha256(path.read_bytes()).hexdigest()}

    monkeypatch.setattr(conditioning, "upload", upload)
    worker = SimpleNamespace(role="combined", tokenizer=None, run=run)
    events = list(server.handler({"id": "take", "input": payload}, worker, {}))
    assert any("files" in row for row in events)
    assert any("uploaded" in row for row in events) != expired
    assert any("conditioning_unavailable" in row for row in events) == expired
    assert "temporary" not in json.dumps(events)
