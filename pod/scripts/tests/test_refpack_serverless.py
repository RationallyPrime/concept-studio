"""The serverless RefPack worker: job staging, cached VAEs and the returned files."""

from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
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
    result = worker.handler(
        job({"s0001.png": b"picture"}),
        build=fake_build(seen),
        vae_files={"vae/minimax_h3_video_vae_fp16.safetensors": cached},
    )
    assert seen["manifest"]["slug"] == "tairn" and seen["media"] == b"picture"
    assert seen["linked"] == ["models/h3-bf16-quality/vae/minimax_h3_video_vae_fp16.safetensors"]
    files = {item["path"]: item for item in result["files"]}
    assert set(files) == {"receipt.json", "tairn.references.safetensors"}
    pack = files["tairn.references.safetensors"]
    assert base64.b64decode(pack["data"]) == b"pack"
    assert pack["size"] == 4 and pack["sha256"] == hashlib.sha256(b"pack").hexdigest()


@pytest.mark.parametrize(
    ("files", "names", "message"),
    [
        ({"s0001.png": b"x"}, ["s0001.png", "s0002.png"], "do not match"),
        ({"../escape.png": b"x"}, None, "Invalid staged file name"),
        ({"manifest.json": b"x"}, None, "Invalid staged file name"),
    ],
)
def test_a_job_is_refused_when_its_files_and_manifest_disagree(files, names, message) -> None:
    result = worker.handler(job(files, names), build=fake_build({}), vae_files={})
    assert message in result["error"]


def test_bad_base64_is_refused() -> None:
    bad = job({"s0001.png": b"x"})
    bad["input"]["files"]["s0001.png"] = "not base64!"
    assert "not valid base64" in worker.handler(bad, build=fake_build({}), vae_files={})["error"]


def test_a_pack_too_large_to_return_is_refused(tmp_path: Path, monkeypatch) -> None:
    monkeypatch.setattr(worker, "MAX_RESULT_BYTES", 10)
    result = worker.handler(job({"s0001.png": b"picture"}), build=fake_build({}), vae_files={})
    assert "too large to return" in result["error"]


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
