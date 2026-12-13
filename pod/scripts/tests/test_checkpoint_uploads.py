"""Native checkpoint uploads run without a trainer, GPU, or network."""

from __future__ import annotations

import json
import os
import runpy
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path
from types import SimpleNamespace

import pytest

SCRIPTS = Path(__file__).resolve().parents[1]
uploads = runpy.run_path(str(SCRIPTS / "checkpoint_uploads.py"))


def test_trainer_can_load_the_uploader_without_agent_packages() -> None:
    command = "import runpy, sys; assert callable(runpy.run_path(sys.argv[1])['track'])"
    subprocess.run(
        [sys.executable, "-I", "-S", "-c", command, str(SCRIPTS / "checkpoint_uploads.py")],
        check=True,
    )


def safetensors(value: int, *keys: str) -> bytes:
    names = keys or ("adapter",)
    header = json.dumps(
        {
            key: {"dtype": "U8", "shape": [1], "data_offsets": [index, index + 1]}
            for index, key in enumerate(names)
        }
    ).encode()
    return struct.pack("<Q", len(header)) + header + bytes([value] * len(names))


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
            [
                "run_000000250.safetensors",
                "run_LoRA_000000500.safetensors",
                "run_000000750_high_noise.safetensors",
                "run_000000750_low_noise.safetensors",
            ],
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
    def __init__(self, *, fail_first: bool = True) -> None:
        self.fail_first = fail_first
        self.committed: dict[str, bytes] = {}
        self.commits: list[str] = []
        self.attempts: list[str] = []
        self.created: list[tuple[str, bool]] = []
        self.allow_upload = threading.Event()
        self.upload_active = threading.Event()

    def create_repo(self, repo, *, private):
        self.created.append((repo, private))

    def require_private_model(self, repo):
        assert self.created[-1] == (repo, True)

    def checkpoint_matches(self, repo, path, source):
        return self.committed.get(path) == source.read_bytes()

    def commit(self, repo, files, *, commit_message):
        ((path, source),) = files
        self.attempts.append(path)
        if self.fail_first and len(self.attempts) == 1:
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
    repo_paths = [f"checkpoints/run/output/checkpoints/{name}" for name in names]
    hub.committed[repo_paths[2]] = safetensors(3)
    finished = threading.Event()
    worker = threading.Thread(
        target=watcher,
        args=(tmp_path, "run", tmp_path, "ltx", [output], "run", "demo/model", True, hub, finished),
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
    repo_path = f"checkpoints/run/external/shared/checkpoints/{current.name}"
    hub.committed[repo_path] = safetensors(2)
    finished = threading.Event()
    finished.set()
    start = time.time_ns()
    current.write_bytes(safetensors(2))
    watcher(
        tmp_path / "runs" / "run",
        "run",
        tmp_path,
        "ltx",
        [output],
        "run",
        "demo/model",
        True,
        hub,
        finished,
        start,
    )
    assert hub.created == [("demo/model", True)]
    assert hub.attempts == []


def test_tracker_waits_for_healthy_transfer_after_trainer_exits(tmp_path, monkeypatch):
    uploader = tmp_path / "uploader.py"
    receipt = tmp_path / "uploaded.txt"
    uploader.write_text(
        "import sys, time\nfrom pathlib import Path\n"
        "sys.stdin.buffer.read()\n"
        "time.sleep(0.1)\n"
        f"Path({str(receipt)!r}).write_text('uploaded')\n"
    )
    track = uploads["track"]
    monkeypatch.setitem(track.__wrapped__.__globals__, "__file__", str(uploader))
    monkeypatch.setitem(track.__wrapped__.__globals__, "FINISH_SECONDS", 0.01)
    with track(
        sys.executable,
        os.environ,
        tmp_path,
        "run",
        tmp_path,
        "ltx",
        [tmp_path],
        "run",
        "demo/model",
        True,
    ):
        pass
    assert receipt.read_text() == "uploaded"


def test_outage_drain_returns_with_checkpoint_pending(tmp_path, capsys, monkeypatch):
    watcher = uploads["watch"]
    monkeypatch.setitem(watcher.__globals__, "SCAN_SECONDS", 0.02)
    monkeypatch.setitem(watcher.__globals__, "FINAL_RETRY_SECONDS", 0.01)
    output = tmp_path / "output" / "checkpoints"
    output.mkdir(parents=True)
    checkpoint = output / "lora_weights_step_00250.safetensors"
    checkpoint.write_bytes(safetensors(1))
    finished = threading.Event()
    attempts = []

    class OfflineHub(RecordingHub):
        def create_repo(self, repo, *, private):
            attempts.append(repo)
            # Make a regression terminate the test instead of retrying forever.
            if len(attempts) > 2:
                pytest.fail("outage kept retrying after training ended")
            raise OSError("Hub unavailable")

    finished.set()
    watcher(
        tmp_path,
        "run",
        tmp_path,
        "ltx",
        [output],
        "run",
        "demo/model",
        True,
        OfflineHub(),
        finished,
    )
    assert attempts == ["demo/model", "demo/model"]
    assert "1 checkpoint(s) pending on the run disk" in capsys.readouterr().out
    staged = list(
        (tmp_path / ".checkpoint-uploads").glob(f"*/output/checkpoints/{checkpoint.name}")
    )
    assert len(staged) == 1 and staged[0].read_bytes() == safetensors(1)


def test_collect_captures_a_checkpoint_pruned_before_the_next_scan(tmp_path, monkeypatch):
    output = tmp_path / "output"
    output.mkdir()
    pending = tmp_path / "pending"
    first = output / "run_000000025.safetensors"
    second = output / "run_000000050.safetensors"
    first.write_bytes(safetensors(1))

    class PruneAtNextScan(threading.Event):
        def wait(self, timeout=None):
            if not self.is_set():
                first.unlink()
                second.write_bytes(safetensors(2))
                self.set()
            return True

    finished = PruneAtNextScan()
    collector = uploads["collect"]
    monkeypatch.setitem(collector.__globals__, "time", SimpleNamespace(sleep=finished.wait))
    pattern = uploads["checkpoint_pattern"]("aitoolkit", "run")
    location = uploads["CheckpointLocation"](output, pending, Path(), 0)
    collector([location], pattern, finished, require_lora=False)
    assert (pending / first.name).read_bytes() == safetensors(1)
    assert (pending / second.name).read_bytes() == safetensors(2)


def test_ai_toolkit_publishes_lora_pairs_from_all_native_save_folders(tmp_path, monkeypatch):
    run = tmp_path / "runs" / "run"
    first, second = run / "output" / "run", tmp_path / "shared" / "other-process"
    first.mkdir(parents=True)
    second.mkdir(parents=True)
    kohya = first / "run_000000025.safetensors"
    peft = second / "run_LoRA_000000050.safetensors"
    full = first / "run_000000075.safetensors"
    kohya.write_bytes(safetensors(1, "layer.lora_down.weight", "layer.lora_up.weight"))
    peft.write_bytes(safetensors(2, "layer.lora_A.weight", "layer.lora_B.weight"))
    full.write_bytes(safetensors(3, "model.layer.weight", "model.layer.lora_A.weight"))
    hub = RecordingHub(fail_first=False)
    finished = threading.Event()
    finished.set()
    watcher = uploads["watch"]
    monkeypatch.setitem(watcher.__globals__, "SCAN_SECONDS", 0.02)
    watcher(
        run, "run", tmp_path, "aitoolkit", [first, second], "run", "demo/model", True, hub, finished
    )
    assert hub.committed == {
        f"checkpoints/run/output/run/{kohya.name}": kohya.read_bytes(),
        f"checkpoints/run/external/shared/other-process/{peft.name}": peft.read_bytes(),
    }


def test_ltx_repeat_keeps_identical_step_names_in_distinct_hub_paths(tmp_path, monkeypatch):
    hub = RecordingHub(fail_first=False)
    finished = threading.Event()
    finished.set()
    watcher = uploads["watch"]
    monkeypatch.setitem(watcher.__globals__, "SCAN_SECONDS", 0.02)
    name = "lora_weights_step_00250.safetensors"
    for value, run_id in enumerate(("original", "repeat")):
        run = tmp_path / "runs" / run_id
        output = run / "output" / "checkpoints"
        output.mkdir(parents=True)
        (output / name).write_bytes(safetensors(value))
        watcher(run, run_id, tmp_path, "ltx", [output], run_id, "demo/model", True, hub, finished)
    assert hub.committed == {
        f"checkpoints/original/output/checkpoints/{name}": safetensors(0),
        f"checkpoints/repeat/output/checkpoints/{name}": safetensors(1),
    }
