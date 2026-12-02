"""Native checkpoint uploads run without a trainer, GPU, or network."""

from __future__ import annotations

import json
import runpy
import struct
import threading
import time
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parents[1]
uploads = runpy.run_path(str(SCRIPTS / "checkpoint_uploads.py"))


def safetensors(value: int) -> bytes:
    header = json.dumps({"adapter": {"dtype": "U8", "shape": [1], "data_offsets": [0, 1]}}).encode()
    return struct.pack("<Q", len(header)) + header + bytes([value])


def wait_for(predicate) -> None:
    deadline = time.monotonic() + 5
    while not predicate():
        assert time.monotonic() < deadline, "condition was never reached"
        time.sleep(0.01)


@pytest.mark.parametrize(
    ("trainer", "names", "rejected"),
    [
        (
            "aitoolkit",
            ["run_000000250.safetensors", "run_LoRA_000000500.safetensors"],
            [
                "run.safetensors",
                "run_refiner_000000250.safetensors",
                "run_t2i_000000500.safetensors",
            ],
        ),
        (
            "ltx",
            ["lora_weights_step_00250.safetensors"],
            ["model_weights_step_00250.safetensors", "training_state_step_00250.pt"],
        ),
        (
            "musubi",
            ["run-step00000250.safetensors", "run-000001.safetensors"],
            ["run.safetensors", "run-000001-latents.safetensors"],
        ),
    ],
)
def test_matches_only_native_step_and_epoch_adapters(tmp_path, trainer, names, rejected):
    for name in names + rejected:
        (tmp_path / name).write_bytes(safetensors(1))
    (tmp_path / "preprocessed").mkdir()
    (tmp_path / "preprocessed" / names[0]).write_bytes(safetensors(2))
    (tmp_path / names[0]).unlink()
    (tmp_path / names[0]).symlink_to(tmp_path / "preprocessed" / names[0])
    pattern = uploads["checkpoint_pattern"](trainer, "run")
    assert [p.name for p in uploads["checkpoint_files"](tmp_path, pattern)] == sorted(names[1:])


def test_snapshot_validation_covers_entire_payload(tmp_path):
    original = tmp_path / "native.safetensors"
    snapshot = tmp_path / "pending" / original.name
    payload = safetensors(3)
    original.write_bytes(payload[:-1])
    assert not uploads["stage"](original, snapshot, original.stat())
    assert not snapshot.exists()
    assert not snapshot.with_suffix(".partial").exists()

    original.write_bytes(payload)
    assert uploads["stage"](original, snapshot, original.stat())
    original.write_bytes(safetensors(9))
    assert snapshot.read_bytes() == payload


class RecordingHub:
    def __init__(self) -> None:
        self.committed: dict[str, bytes] = {}
        self.commits: list[str] = []
        self.attempts: list[str] = []
        self.created: list[tuple[str, bool]] = []
        self.allow_upload = threading.Event()
        self.upload_active = threading.Event()

    def create_repo(self, repo, *, private):
        self.created.append((repo, private))

    def checkpoint_matches(self, repo, path, source):
        return self.committed.get(path) == source.read_bytes()

    def commit(self, repo, files, *, commit_message):
        ((path, source),) = files
        self.attempts.append(path)
        if len(self.attempts) == 1:
            self.upload_active.set()
            assert self.allow_upload.wait(5), "test never released the Hub call"
            raise OSError("transient connection failure")
        self.committed[path] = source.read_bytes()
        self.commits.append(path)
        return "fake-commit"


def test_uploads_before_finish_and_keeps_pruned_checkpoints_while_retrying(
    tmp_path, capsys, monkeypatch
):
    watcher = uploads["watch"]
    monkeypatch.setitem(watcher.__globals__, "SCAN_SECONDS", 0.02)
    monkeypatch.setitem(watcher.__globals__, "RETRY_SECONDS", 0.02)
    output = tmp_path / "output" / "checkpoints"
    output.mkdir(parents=True)
    names = [f"lora_weights_step_{step:05}.safetensors" for step in (250, 500, 750)]
    first, second, third = (output / name for name in names)
    first.write_bytes(safetensors(1))
    second.write_bytes(safetensors(2)[:-1])
    hub = RecordingHub()
    repo_paths = [f"output/checkpoints/{name}" for name in names]
    hub.committed[repo_paths[2]] = safetensors(3)
    finished = threading.Event()
    worker = threading.Thread(
        target=watcher,
        args=(tmp_path, "ltx", output, "run", "demo/model", True, hub, finished),
        daemon=True,
    )
    worker.start()
    try:
        assert hub.upload_active.wait(5)
        assert hub.attempts == repo_paths[:1]
        second.write_bytes(safetensors(2))
        third.write_bytes(safetensors(3))
        staged_second = f"*/output/checkpoints/{second.name}"
        wait_for(lambda: any((tmp_path / ".checkpoint-uploads").glob(staged_second)))
        second.unlink()  # the native trainer prunes a file while Hub work is blocked
        hub.allow_upload.set()
        wait_for(lambda: len(hub.commits) == 2)
        wait_for(lambda: "already on demo/model" in capsys.readouterr().out)
        assert not finished.is_set()
        assert hub.attempts == [repo_paths[0], *repo_paths[:2]]
        assert hub.committed[repo_paths[1]] == safetensors(2)
        assert hub.created == [("demo/model", True)]
    finally:
        hub.allow_upload.set()
        finished.set()
        worker.join(5)
    assert not worker.is_alive()


def test_external_save_directory_ignores_older_shared_checkpoints(tmp_path, monkeypatch):
    watcher = uploads["watch"]
    monkeypatch.setitem(watcher.__globals__, "SCAN_SECONDS", 0.02)
    output = tmp_path / "shared" / "checkpoints"
    output.mkdir(parents=True)
    prior = output / "lora_weights_step_00001.safetensors"
    prior.write_bytes(safetensors(1))
    current = output / "lora_weights_step_00002.safetensors"
    hub = RecordingHub()
    repo_path = f"output/checkpoints/{current.name}"
    hub.committed[repo_path] = safetensors(2)
    finished = threading.Event()
    finished.set()
    start = time.time_ns()
    current.write_bytes(safetensors(2))
    watcher(
        tmp_path / "runs" / "run", "ltx", output, "run", "demo/model", True, hub, finished, start
    )
    assert hub.created == [("demo/model", True)]
    assert hub.attempts == []
