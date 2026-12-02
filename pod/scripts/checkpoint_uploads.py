"""Publish complete native LoRA checkpoints while the supervised trainer is running."""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import os
import re
import runpy
import shutil
import stat
import subprocess
import sys
import threading
import time
from collections.abc import Generator, Iterator, Mapping
from pathlib import Path
from typing import NamedTuple, Protocol

SCAN_SECONDS = 0.25
FINAL_RETRY_SECONDS = 2.0
FINAL_FAILURE_LIMIT = 2
RETRY_SECONDS = 5.0
TRAINERS = ("aitoolkit", "ltx", "musubi")


class CheckpointLocation(NamedTuple):
    source: Path
    pending: Path
    repo_prefix: Path
    fresh_after_ns: int


class CheckpointHub(Protocol):
    def create_repo(self, repo_id: str, *, private: bool) -> str: ...

    def checkpoint_matches(self, repo_id: str, path: str, source: Path) -> bool: ...

    def commit(
        self, repo_id: str, files: list[tuple[str, Path | bytes]], *, commit_message: str
    ) -> str | None: ...


def say(message: str) -> None:
    print(f"checkpoint uploads: {message}", flush=True)


@contextlib.contextmanager
def track(
    python: str,
    env: Mapping[str, str],
    run_dir: Path,
    run_id: str,
    workspace: Path,
    trainer: str,
    checkpoint_dirs: list[Path],
    name: str,
    repo: str,
    private: bool,
) -> Generator[None]:
    """Keep the uploader in the trainer service's process group, including its final drain."""
    argv = [
        python,
        "-I",
        __file__,
        "--run-dir",
        str(run_dir),
        "--run-id",
        run_id,
        "--workspace",
        str(workspace),
        "--trainer",
        trainer,
        "--name",
        name,
        "--started-at-ns",
        str(time.time_ns()),
        "--repo",
        repo,
    ]
    for directory in checkpoint_dirs:
        argv += ["--checkpoint-dir", str(directory)]
    if private:
        argv.append("--private")
    try:
        worker = subprocess.Popen(argv, stdin=subprocess.PIPE, env=env)
    except OSError as error:
        say(f"could not start ({type(error).__name__}); training continues")
        yield
        return

    try:
        yield
    finally:
        assert worker.stdin is not None
        worker.stdin.close()
        # The supervisor owns the whole process group and can still enforce the hard cap.
        if worker.wait() != 0:
            say("worker exited early; the final model push still follows its normal path")


def checkpoint_pattern(trainer: str, name: str) -> re.Pattern[str]:
    name = re.escape(name)
    return re.compile(
        {
            "aitoolkit": rf"{name}(?:_LoRA)?_[0-9]+(?:_(?:high|low)_noise)?\.safetensors",
            "ltx": r"lora_weights_step_[0-9]+\.safetensors",
            "musubi": rf"{name}-(?:step)?[0-9]+\.safetensors",
        }[trainer]
    )


def checkpoint_files(directory: Path, pattern: re.Pattern[str]) -> Iterator[Path]:
    if not directory.is_dir() or directory.resolve() != directory:
        return
    for path in sorted(directory.glob("*.safetensors")):
        if pattern.fullmatch(path.name) and not path.is_symlink() and path.is_file():
            yield path


def complete_safetensors(path: Path, *, require_lora: bool = False) -> bool:
    # Opening parses the full header and verifies buffer length, offsets, shapes and dtypes.
    # No tensor is materialized and the agent does not need torch.
    from safetensors import SafetensorError, safe_open

    try:
        with safe_open(str(path), framework="np") as tensors:
            keys = set(tensors.keys())
            if not require_lora:
                return bool(keys)
            # AI Toolkit can give full-model saves the same name. Check matched adapter
            # parameters in both native Kohya/ComfyUI and PEFT exports.
            return any(
                key.removesuffix(down) + up in keys
                for down, up in (
                    (".lora_down.weight", ".lora_up.weight"),
                    (".lora_A.weight", ".lora_B.weight"),
                    (".lora_A.default.weight", ".lora_B.default.weight"),
                )
                for key in keys
                if key.endswith(down)
            )
    except (OSError, SafetensorError):
        return False


def contents_identity(info: os.stat_result) -> tuple[int, int, int, int]:
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns


def stage(
    source: Path, destination: Path, observed: os.stat_result, *, require_lora: bool = False
) -> bool:
    """Capture independent bytes before a native trainer can prune or rewrite a checkpoint."""
    destination.parent.mkdir(parents=True, exist_ok=True)
    partial = destination.with_suffix(".partial")
    try:
        with os.fdopen(os.open(source, os.O_RDONLY | os.O_NOFOLLOW), "rb") as original:
            opened = os.fstat(original.fileno())
            identity = contents_identity(observed)
            if not stat.S_ISREG(opened.st_mode) or contents_identity(opened) != identity:
                return False
            # Leave space for the next native checkpoint. A full spool must not fail training.
            if shutil.disk_usage(destination.parent).free < 2 * opened.st_size:
                raise OSError("insufficient disk space to stage checkpoint")
            with partial.open("wb") as copy:
                shutil.copyfileobj(original, copy)
            if contents_identity(os.fstat(original.fileno())) != identity:
                return False
        if not complete_safetensors(partial, require_lora=require_lora):
            return False
        partial.replace(destination)
        return True
    finally:
        partial.unlink(missing_ok=True)


def collect(
    locations: list[CheckpointLocation],
    pattern: re.Pattern[str],
    finished: threading.Event,
    *,
    require_lora: bool,
) -> None:
    """Scan independently of Hub requests so native retention can run while uploads retry."""
    checked: dict[Path, tuple[int, int, int, int]] = {}
    failed: dict[Path, tuple[int, int, int, int]] = {}
    while True:
        closing = finished.is_set()
        for location in locations:
            for path in checkpoint_files(location.source, pattern):
                identity = None
                try:
                    info = path.stat()
                    if info.st_mtime_ns < location.fresh_after_ns:
                        continue
                    identity = contents_identity(info)
                    destination = location.pending / path.name
                    if checked.get(path) != identity and not destination.exists():
                        stage(path, destination, info, require_lora=require_lora)
                        checked[path] = identity
                        failed.pop(path, None)
                except OSError as error:
                    if identity is not None and failed.get(path) != identity:
                        failed[path] = identity
                        say(f"could not stage {path.name} ({error.strerror or str(error)})")
        if closing:
            return
        finished.wait(SCAN_SECONDS)


def pending_files(
    locations: list[CheckpointLocation], pattern: re.Pattern[str]
) -> Iterator[tuple[Path, str]]:
    for location in locations:
        for checkpoint in checkpoint_files(location.pending, pattern):
            yield checkpoint, (location.repo_prefix / checkpoint.name).as_posix()


def checkpoint_queue(run_dir: Path, repo: str) -> Path:
    return run_dir / ".checkpoint-uploads" / hashlib.sha256(repo.encode()).hexdigest()


def checkpoint_repo_root(run_id: str) -> Path:
    return Path("checkpoints", run_id)


def publish_checkpoint(checkpoint: Path, repo_path: str, repo: str, hub: CheckpointHub) -> None:
    if hub.checkpoint_matches(repo, repo_path, checkpoint):
        say(f"{repo_path} already on {repo}")
    else:
        commit = hub.commit(
            repo,
            [(repo_path, checkpoint)],
            commit_message=f"Upload LoRA checkpoint {checkpoint.name}",
        )
        say(f"{repo_path} uploaded to {repo}" + (f" ({commit})" if commit else ""))
    checkpoint.unlink(missing_ok=True)


def replay_pending(run_dir: Path, run_id: str, repo: str, hub: CheckpointHub) -> None:
    """The ordinary final publisher can retry stored checkpoints with its current access token."""
    queue = checkpoint_queue(run_dir, repo)
    if not queue.is_dir() or queue.resolve() != queue:
        return
    pending = [
        file
        for file in sorted(queue.rglob("*.safetensors"))
        if file.is_file() and file.resolve() == file
    ]
    for checkpoint in pending:
        if not complete_safetensors(checkpoint):
            say(f"{checkpoint.name} is invalid and remains on the run disk")
            continue
        relative = checkpoint.relative_to(queue)
        try:
            publish_checkpoint(
                checkpoint, (checkpoint_repo_root(run_id) / relative).as_posix(), repo, hub
            )
        except Exception as error:
            say(
                f"final checkpoint upload failed ({type(error).__name__}); pending copies remain on the run disk"
            )
            break


def drain(
    locations: list[CheckpointLocation],
    pattern: re.Pattern[str],
    repo: str,
    private: bool,
    hub: CheckpointHub,
    scanner: threading.Thread,
    finished: threading.Event,
) -> None:
    repo_ready = False
    retry = RETRY_SECONDS
    final_failures = 0
    while True:
        item = next(pending_files(locations, pattern), None)
        if item is None:
            # The last snapshot can have appeared between the scan and the liveness check.
            if not scanner.is_alive() and next(pending_files(locations, pattern), None) is None:
                return
            time.sleep(SCAN_SECONDS / 4)
            continue
        checkpoint, repo_path = item
        try:
            if not repo_ready:
                hub.create_repo(repo, private=private)
                repo_ready = True
            publish_checkpoint(checkpoint, repo_path, repo, hub)
            retry = RETRY_SECONDS
            final_failures = 0
        except Exception as error:
            # Hub errors can include request metadata. Log the class and status, never credentials.
            status = getattr(getattr(error, "response", None), "status_code", None)
            detail = f", HTTP {status}" if isinstance(status, int) else ""
            failure = f"{checkpoint.name} failed ({type(error).__name__}{detail})"
            if finished.is_set():
                final_failures += 1
                if final_failures >= FINAL_FAILURE_LIMIT:
                    scanner.join()
                    remaining = sum(1 for _ in pending_files(locations, pattern))
                    say(f"{failure}; {remaining} checkpoint(s) pending on the run disk")
                    return
                say(f"{failure}; retrying in {FINAL_RETRY_SECONDS:g} s")
                time.sleep(FINAL_RETRY_SECONDS)
            else:
                say(f"{failure}; retrying in {retry:g} s or when training finishes")
                finished.wait(retry)
                retry = min(60.0, retry * 2)


def watch(
    run_dir: Path,
    run_id: str,
    workspace: Path,
    trainer: str,
    sources: list[Path],
    name: str,
    repo: str,
    private: bool,
    hub: CheckpointHub,
    finished: threading.Event,
    started_at_ns: int = 0,
) -> None:
    pattern = checkpoint_pattern(trainer, name)
    queue = checkpoint_queue(run_dir, repo)
    repo_root = checkpoint_repo_root(run_id)
    locations = []
    for source in sources:
        owned = source.is_relative_to(run_dir)
        relative = (
            source.relative_to(run_dir)
            if owned
            else Path("external") / source.relative_to(workspace)
        )
        locations.append(
            CheckpointLocation(
                source,
                queue / relative,
                repo_root / relative,
                0 if owned else started_at_ns,
            )
        )
    scanner = threading.Thread(
        target=collect,
        args=(locations, pattern, finished),
        kwargs={"require_lora": trainer == "aitoolkit"},
        daemon=True,
    )
    scanner.start()
    drain(locations, pattern, repo, private, hub, scanner, finished)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run-dir", required=True, type=Path)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--workspace", required=True, type=Path)
    parser.add_argument("--trainer", required=True, choices=TRAINERS)
    parser.add_argument("--checkpoint-dir", action="append", required=True, type=Path)
    parser.add_argument("--name", required=True)
    parser.add_argument("--started-at-ns", required=True, type=int)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--private", action="store_true")
    args = parser.parse_args()
    finished = threading.Event()

    def finish_on_eof() -> None:
        sys.stdin.buffer.read()
        finished.set()

    threading.Thread(target=finish_on_eof, daemon=True).start()
    publisher = runpy.run_path(str(Path(__file__).with_name("push_lora.py")))
    run_dir, workspace = args.run_dir.resolve(), args.workspace.resolve()
    sources = []
    for source in dict.fromkeys(path.resolve() for path in args.checkpoint_dir):
        root = run_dir if source.is_relative_to(run_dir) else workspace
        # Use the same excluded inputs as the normal final exporter.
        if source.is_relative_to(root) and not publisher["_skipped"](
            root, source / "checkpoint.safetensors"
        ):
            sources.append(source)
        else:
            say("a configured save directory is outside the workspace or under an input cache")
    if not sources:
        return 0

    from httpx import Client, Timeout
    from huggingface_hub import set_client_factory
    from huggingface_hub.utils._http import default_client_factory

    def timed_client() -> Client:
        client = default_client_factory()
        # Bound individual I/O stalls; a progressing transfer can run past this interval.
        client.timeout = Timeout(60.0, connect=10.0)
        return client

    set_client_factory(timed_client)
    token_file = os.environ.get("PODAGENT_CHECKPOINT_TOKEN_FILE")
    watch(
        run_dir,
        args.run_id,
        workspace,
        args.trainer,
        sources,
        args.name,
        args.repo,
        args.private,
        publisher["Hub"](
            publisher["token_from_env"](), token_file=Path(token_file) if token_file else None
        ),
        finished,
        args.started_at_ns,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
