"""The serverless RefPack worker: job staging, cached VAEs and the returned files."""

from __future__ import annotations

import array
import base64
import hashlib
import importlib.util
import json
import zlib
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parents[1] / "refpack_serverless.py"
spec = importlib.util.spec_from_file_location("refpack_serverless", SCRIPT)
assert spec is not None and spec.loader is not None
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


def job(files: dict[str, bytes], names: list[str] | None = None) -> dict:
    sources = [{"filename": name, "kind": "image"} for name in (names or list(files))]
    return {
        "input": {
            "manifest": {"slug": "tairn", "sources": sources},
            "files": {name: base64.b64encode(data).decode() for name, data in files.items()},
        }
    }


def run(job_payload: dict, **kwargs) -> list[dict]:
    return list(worker.handler(job_payload, **kwargs))


def reassemble(items: list[dict]) -> dict[str, bytes]:
    parts: dict[str, list[str]] = {}
    for item in items:
        if "chunk" in item:
            parts.setdefault(item["path"], []).append(item["data"])
    files = {path: b"".join(base64.b64decode(d) for d in data) for path, data in parts.items()}
    listed = next(item["files"] for item in items if "files" in item)
    for entry in listed:
        assert entry["encoding"] == "deflate"
        data = files[entry["path"]] = zlib.decompress(files[entry["path"]], -15)
        assert len(data) == entry["size"] and hashlib.sha256(data).hexdigest() == entry["sha256"]
    return files


def fake_build(seen: dict):
    def build(run_dir: Path, *, workspace: Path, vae_factory) -> None:
        seen["manifest"] = json.loads((run_dir / "inputs/manifest.json").read_text())
        seen["media"] = (run_dir / "inputs/s0001.png").read_bytes()
        seen["linked"] = sorted(
            p.relative_to(workspace).as_posix() for p in workspace.rglob("*") if p.is_symlink()
        )
        (run_dir / "output/tairn.references.safetensors").write_bytes(b"pack")
        (run_dir / "output/receipt.json").write_text('{"artifacts": []}')

    return build


def test_a_job_builds_from_its_inline_media_and_returns_every_output_file(tmp_path: Path) -> None:
    cached = tmp_path / "cache-video.safetensors"
    cached.write_bytes(b"vae")
    seen: dict = {}
    items = run(
        job({"s0001.png": b"picture"}),
        build=fake_build(seen),
        vae_files={"vae/minimax_h3_video_vae_fp16.safetensors": cached},
    )
    assert seen["manifest"]["slug"] == "tairn" and seen["media"] == b"picture"
    assert seen["linked"] == ["models/h3-bf16-quality/vae/minimax_h3_video_vae_fp16.safetensors"]
    files = reassemble(items)
    assert set(files) == {"receipt.json", "tairn.references.safetensors"}
    assert files["tairn.references.safetensors"] == b"pack"
    assert "stats" in items[-1]


def test_a_pack_larger_than_one_chunk_streams_in_pieces_under_runpods_item_cap(monkeypatch) -> None:
    monkeypatch.setattr(worker, "CHUNK_BYTES", 3)
    pack = bytes(range(10))

    def build(run_dir, *, workspace, vae_factory):
        (run_dir / "output/receipt.json").write_text("{}")
        (run_dir / "output/tairn.references.safetensors").write_bytes(pack)

    items = run(job({"s0001.png": b"picture"}), build=build, vae_files={})
    pieces = [i for i in items if i.get("path") == "tairn.references.safetensors"]
    expected = -(-len(worker.deflated(pack)) // 3)
    assert expected > 1
    assert [i["chunk"] for i in pieces] == list(range(expected)) and {
        i["chunks"] for i in pieces
    } == {expected}
    assert reassemble(items)["tairn.references.safetensors"] == pack


def test_a_pack_of_float_pixels_streams_back_a_fraction_of_its_size() -> None:
    # A pack is mostly pictures stored as float32 values k/255; they take only 256 bit patterns.
    pixels = array.array("f", ((i * 7919 % 256) / 255 for i in range(200_000))).tobytes()

    def build(run_dir, *, workspace, vae_factory):
        (run_dir / "output/receipt.json").write_text("{}")
        (run_dir / "output/tairn.references.safetensors").write_bytes(pixels)

    items = run(job({"s0001.png": b"picture"}), build=build, vae_files={})
    sent = sum(
        len(base64.b64decode(i["data"]))
        for i in items
        if i.get("path") == "tairn.references.safetensors"
    )
    assert sent < len(pixels) / 4
    assert reassemble(items)["tairn.references.safetensors"] == pixels


@pytest.mark.parametrize(
    ("files", "names", "message"),
    [
        ({"s0001.png": b"x"}, ["s0001.png", "s0002.png"], "do not match"),
        ({"../escape.png": b"x"}, None, "Invalid staged file name"),
        ({"manifest.json": b"x"}, None, "Invalid staged file name"),
    ],
)
def test_a_job_is_refused_when_its_files_and_manifest_disagree(files, names, message) -> None:
    assert message in run(job(files, names), build=fake_build({}), vae_files={})[-1]["error"]


def test_bad_base64_is_refused() -> None:
    bad = job({"s0001.png": b"x"})
    bad["input"]["files"]["s0001.png"] = "not base64!"
    assert "not valid base64" in run(bad, build=fake_build({}), vae_files={})[-1]["error"]


def test_a_warm_worker_loads_each_vae_once(tmp_path: Path) -> None:
    worker._loaded_vaes.clear()
    calls: list[tuple] = []

    def load(workspace, *, need_video, need_audio, device, hf_token=None):
        calls.append((need_video, need_audio))
        return ("video" if need_video else None, "audio" if need_audio else None)

    factory = worker.remembered_vaes(load)
    picture_job = {"need_video": True, "need_audio": False, "device": "cuda"}
    assert factory(tmp_path, **picture_job) == ("video", None)
    assert factory(tmp_path, **picture_job) == ("video", None)
    assert factory(tmp_path, need_video=True, need_audio=True, device="cuda") == ("video", "audio")
    assert factory(tmp_path, need_video=False, need_audio=True, device="cuda") == (None, "audio")
    assert calls == [(True, False), (False, True)]


def test_cached_vaes_are_found_by_h3_recipe_filenames(tmp_path: Path) -> None:
    looked_up: list[dict] = []

    def lookup(**kwargs) -> str:
        looked_up.append(kwargs)
        return str(tmp_path / kwargs["filename"].replace("/", "_"))

    found = worker.cached_vae_files(lookup)
    assert set(found) == {
        "vae/minimax_h3_video_vae_fp16.safetensors",
        "vae/minimax_h3_audio_vae_fp32.safetensors",
    }
    assert {call["repo_id"] for call in looked_up} == {worker.VAE_REPO}


def test_worker_identifies_billed_device_before_a_refusal(monkeypatch) -> None:
    monkeypatch.setattr(worker, "gpu_stats", lambda: {"gpu": "fixture"})
    items = run(job({}), build=fake_build({}), vae_files={})
    assert items[0] == {"stats": {"gpu": "fixture"}}
    assert "error" in items[-1]
