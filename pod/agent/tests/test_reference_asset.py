"""The build-reference-asset service: admission, staging, artifacts, fakeservice, and watchdog."""

from __future__ import annotations

import asyncio
import hashlib
import json
import struct
import threading
import time
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest
from fakes import FakeBackend
from fastapi.testclient import TestClient
from pydantic import ValidationError

from podagent.app import create_app
from podagent.catalog import CATALOG, parse_params
from podagent.errors import InvalidParams, WatchdogTriggered
from podagent.settings import Paths, Settings
from podagent.uploads import INSTALLING
from podagent.watchdog import WatchdogConfigRequest, WatchdogOptions

AUTH = {"Authorization": "Bearer test-token-0123456789"}


@pytest.fixture
def paths(tmp_path: Path) -> Paths:
    return Paths(workspace=tmp_path / "workspace", prefix=tmp_path / "opt")


def sample_manifest(**overrides: Any) -> dict[str, Any]:
    base: dict[str, Any] = {
        "schema_version": 1,
        "slug": "nora-portrait",
        "name": "Nora Portrait",
        "trigger": "NORA7",
        "role": "character",
        "concept_type": "identity",
        "description": "Studio portrait of NORA7.",
        "formats": ["refpack", "refmod"],
        "reference_megapixels": 0.3,
        "refmod_resolution": 1024,
        "refmod_max_tokens": 5120,
        "refmod_background_retention": 0.0,
        "video_frame_policy": "pad final frame",
        "sources": [
            {"filename": "s0001.png", "kind": "image", "mask_filename": "m0001.png"},
            {"filename": "voice.wav", "kind": "audio"},
        ],
    }
    base.update(overrides)
    return base


def stage_reference_upload(
    paths: Paths,
    name: str = "refasset-001",
    *,
    manifest: dict[str, Any] | None = None,
    files: dict[str, bytes] | None = None,
) -> Path:
    folder = paths.uploads / name
    folder.mkdir(parents=True)
    payload = sample_manifest() if manifest is None else manifest
    (folder / "manifest.json").write_text(json.dumps(payload), encoding="utf-8")
    media = (
        {"s0001.png": b"png-data", "m0001.png": b"mask-data", "voice.wav": b"wav-data"}
        if files is None
        else files
    )
    for filename, data in media.items():
        (folder / filename).write_bytes(data)
    return folder


def read_safetensors_header(data: bytes) -> dict[str, Any]:
    header_len = struct.unpack("<Q", data[:8])[0]
    return json.loads(data[8 : 8 + header_len].decode("utf-8"))


def test_prepare_moves_upload_and_strips_hf_token(paths: Paths) -> None:
    stage_reference_upload(paths)
    parsed = parse_params(
        "build-reference-asset",
        {"run_id": "refasset-001", "upload": "refasset-001", "hf_token": "hf_secret_123"},
        paths,
    )
    assert parsed.public()["hf_token"] == "***"
    CATALOG["build-reference-asset"].prepare(parsed, paths)

    run = paths.run_dir("refasset-001")
    assert sorted(p.name for p in (run / "inputs").iterdir()) == [
        "m0001.png",
        "manifest.json",
        "s0001.png",
        "voice.wav",
    ]
    assert not (paths.uploads / "refasset-001").exists()
    raw_saved = (run / "reference-asset.json").read_text(encoding="utf-8")
    saved = json.loads(raw_saved)
    assert "hf_token" not in saved
    assert "hf_secret_123" not in raw_saved
    assert saved == {"run_id": "refasset-001", "upload": "refasset-001"}

    argv = CATALOG["build-reference-asset"].argv(parsed, [0], paths)
    assert argv[0].endswith("venvs/aitoolkit/bin/python")
    assert argv[1].endswith("scripts/build_reference_asset.py")
    assert argv[-2:] == ["--run", str(run)]


def test_prepare_leaves_a_newly_claimed_upload_for_its_owner(paths: Paths) -> None:
    stage = stage_reference_upload(paths)
    parsed = parse_params("build-reference-asset", {"run_id": "asset", "upload": stage.name}, paths)
    (stage / INSTALLING).touch()
    with pytest.raises(InvalidParams, match="Wait for every upload to finish"):
        CATALOG["build-reference-asset"].prepare(parsed, paths)
    assert (stage / "s0001.png").read_bytes() == b"png-data"
    assert not paths.run_dir("asset").exists()


def test_failed_prepare_preserves_the_upload_for_retry(
    paths: Paths, monkeypatch: pytest.MonkeyPatch
) -> None:
    stage = stage_reference_upload(paths)
    parsed = parse_params("build-reference-asset", {"run_id": "asset", "upload": stage.name}, paths)
    spec = CATALOG["build-reference-asset"]

    def disk_full(*args: Any, **kwargs: Any) -> int:
        raise OSError("disk full")

    with monkeypatch.context() as patch:
        patch.setattr(Path, "write_text", disk_full)
        with pytest.raises(OSError, match="disk full"):
            spec.prepare(parsed, paths)
    assert (stage / "s0001.png").read_bytes() == b"png-data"
    spec.prepare(parsed, paths)
    assert (paths.run_dir("asset") / "inputs/s0001.png").read_bytes() == b"png-data"


@pytest.mark.parametrize(
    ("setup", "manifest_override", "loc"),
    [
        ("none", None, ("upload",)),
        ("partial", None, ("upload",)),
        ("no_manifest", None, ("upload",)),
        ("missing_media", None, ("upload",)),
        ("existing_run", None, ("run_id",)),
        ("ok", {"slug": "bad.references"}, ("upload",)),
        ("ok", {"role": ["character"]}, ("upload",)),
        (
            "ok",
            {"role": "character", "sources": [{"filename": "clip.mp4", "kind": "video"}]},
            ("upload",),
        ),
        (
            "ok",
            {
                "role": "audio",
                "sources": [{"filename": "voice.wav", "kind": "audio", "mask_filename": "m.png"}],
            },
            ("upload",),
        ),
    ],
)
def test_refuses_invalid_reference_asset_requests(
    paths: Paths,
    setup: str,
    manifest_override: dict[str, Any] | None,
    loc: tuple[str, ...],
) -> None:
    if setup == "partial":
        stage_reference_upload(paths)
        (paths.uploads / "refasset-001" / "extra.png.part").write_bytes(b"partial")
    elif setup == "no_manifest":
        folder = paths.uploads / "refasset-001"
        folder.mkdir(parents=True)
        (folder / "s0001.png").write_bytes(b"png")
    elif setup == "missing_media":
        stage_reference_upload(paths, files={"s0001.png": b"png"})
    elif setup == "existing_run":
        stage_reference_upload(paths)
        paths.run_dir("refasset-001").mkdir(parents=True)
    elif setup == "ok":
        manifest = sample_manifest(**(manifest_override or {}))
        files = {
            "s0001.png": b"png",
            "m0001.png": b"mask",
            "voice.wav": b"wav",
            "clip.mp4": b"mp4",
            "m.png": b"m",
        }
        stage_reference_upload(paths, manifest=manifest, files=files)

    with pytest.raises(ValidationError) as exc:
        parse_params(
            "build-reference-asset",
            {"run_id": "refasset-001", "upload": "refasset-001"},
            paths,
        )
    assert tuple(exc.value.errors()[0]["loc"]) == loc


def test_end_to_end_upload_start_poll_and_fetch_artifacts(
    client: TestClient, settings: Settings
) -> None:
    manifest = sample_manifest(refmod_max_tokens=8192, video_frame_policy="trim tail")
    uploads = {
        "manifest.json": json.dumps(manifest).encode("utf-8"),
        "s0001.png": b"synthetic-image-bytes",
        "m0001.png": b"synthetic-mask-bytes",
        "voice.wav": b"synthetic-audio-bytes",
    }
    for file_name, content in uploads.items():
        resp = client.put(f"/uploads/ref-e2e/{file_name}", content=content)
        assert resp.status_code == 200, resp.text

    start = client.post(
        "/services/build-reference-asset/start",
        json={
            "gpus": [0],
            "params": {
                "run_id": "ref-e2e-run",
                "upload": "ref-e2e",
                "hf_token": "hf_ephemeral_token",
            },
        },
    )
    assert start.status_code == 201, start.text
    assert start.json()["params"]["hf_token"] == "***"
    assert "hf_ephemeral_token" not in start.text

    # Stage was consumed; reusing it is refused.
    reuse = client.post(
        "/services/build-reference-asset/start",
        json={"gpus": [1], "params": {"run_id": "ref-e2e-run-2", "upload": "ref-e2e"}},
    )
    assert reuse.status_code == 422

    deadline = time.monotonic() + 5.0
    state = start.json()
    while state["state"] == "running" and time.monotonic() < deadline:
        time.sleep(0.05)
        state = client.get("/services/build-reference-asset").json()
    assert state["state"] == "exited" and state["exit_code"] == 0

    listing = client.get("/runs/ref-e2e-run/files")
    assert listing.status_code == 200
    listed_paths = {item["path"]: item for item in listing.json()["files"]}
    expected_paths = {
        "preview.png",
        "receipt.json",
        "refmod/nora-portrait.safetensors",
        "refpack/nora-portrait-audio.safetensors",
        "refpack/nora-portrait.safetensors",
    }
    assert expected_paths <= set(listed_paths)

    receipt_resp = client.get("/runs/ref-e2e-run/files/receipt.json")
    assert receipt_resp.status_code == 200
    receipt = receipt_resp.json()
    assert receipt["schema_version"] == 1
    assert receipt["slug"] == "nora-portrait"
    assert receipt["model_family"] == "minimax-h3"
    assert receipt["refmod_masked"] is True
    assert receipt["refmod_max_tokens"] == 8192
    assert receipt["video_frame_policy"] == "trim tail"
    assert receipt["preview_path"] == "preview.png"
    assert {a["kind"] for a in receipt["artifacts"]} == {
        "refpack_visual",
        "refpack_audio",
        "refmod",
    }

    for artifact in receipt["artifacts"]:
        rel = artifact["path"]
        blob = client.get(f"/runs/ref-e2e-run/files/{rel}")
        assert blob.status_code == 200
        assert len(blob.content) == artifact["size_bytes"]
        assert hashlib.sha256(blob.content).hexdigest() == artifact["sha256"]
        header = read_safetensors_header(blob.content)
        meta = header["__metadata__"]
        if artifact["kind"].startswith("refpack_"):
            parsed_meta = json.loads(meta["bexplains_refpack"])
            assert parsed_meta["format"] == "bexplains.refpack"
            assert parsed_meta["version"] == 1
        else:
            parsed_meta = json.loads(meta["refmod_meta"])
            assert parsed_meta["_format_version"] == 5
            assert parsed_meta["kind"] == "bundle"
            assert len(parsed_meta["members"]) == 2

    preview = client.get("/runs/ref-e2e-run/files/preview.png")
    assert preview.status_code == 200
    assert preview.content.startswith(b"\x89PNG\r\n\x1a\n")

    log_resp = client.get("/runs/ref-e2e-run/log")
    assert log_resp.status_code == 200
    log_text = "\n".join(log_resp.json()["lines"])
    assert "[refasset] starting nora-portrait" in log_text
    assert "[refasset] complete nora-portrait" in log_text
    assert "hf_ephemeral_token" not in log_text


@pytest.mark.usefixtures("simulated_services")
def test_watchdog_triggered_rejects_start_with_409(settings: Settings) -> None:
    now = 100.0
    app = create_app(
        settings,
        FakeBackend(2),
        watchdog_options=WatchdogOptions(monotonic=lambda: now, check_interval_s=3600.0),
    )
    with TestClient(app, headers=AUTH) as client:
        stage_reference_upload(settings.paths, name="wd-stage")
        arm = client.put(
            "/watchdog",
            json={"budget_usd": 1.0, "hourly_rate_usd": 1.0, "spent_before_arm_usd": 1.5},
        )
        assert arm.status_code == 200
        resp = client.post(
            "/services/build-reference-asset/start",
            json={"gpus": [0], "params": {"run_id": "wd-run", "upload": "wd-stage"}},
        )
        assert resp.status_code == 409
        assert resp.json()["error"]["code"] == "watchdog_triggered"
        assert (settings.paths.uploads / "wd-stage" / "manifest.json").is_file()
        assert not settings.paths.run_dir("wd-run").exists()


@pytest.mark.asyncio
@pytest.mark.usefixtures("simulated_services")
async def test_watchdog_cap_during_prepare_restores_reference_asset_stage(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    clock = [100.0]
    app = create_app(
        settings,
        FakeBackend(2),
        watchdog_options=WatchdogOptions(
            monotonic=lambda: clock[0],
            check_interval_s=3600.0,
            shutdown_grace_s=0.05,
        ),
    )
    watchdog, supervisor = app.state.watchdog, app.state.supervisor
    stage = stage_reference_upload(settings.paths, name="wd-mid")
    prepared = threading.Event()
    release = threading.Event()
    spec = CATALOG["build-reference-asset"]

    def paused_prepare(params: Any, p: Paths) -> None:
        spec.prepare(params, p)
        prepared.set()
        assert release.wait(timeout=5)

    monkeypatch.setitem(CATALOG, "build-reference-asset", replace(spec, prepare=paused_prepare))
    watchdog.configure(
        WatchdogConfigRequest(budget_usd=2, hourly_rate_usd=2, spent_before_arm_usd=1)
    )
    pending = asyncio.create_task(
        asyncio.to_thread(
            supervisor.start,
            "build-reference-asset",
            [0],
            {"run_id": "wd-mid-run", "upload": "wd-mid"},
        )
    )
    try:
        assert await asyncio.to_thread(prepared.wait, 2)
        clock[0] += 1800
        assert await watchdog.tick() == "budget_cap_reached"
        release.set()
        with pytest.raises(WatchdogTriggered):
            await pending
        assert (stage / "manifest.json").is_file()
        assert (stage / "s0001.png").read_bytes() == b"png-data"
        assert not settings.paths.run_dir("wd-mid-run").exists()
    finally:
        release.set()
        await watchdog.shutdown()
        supervisor.shutdown()
