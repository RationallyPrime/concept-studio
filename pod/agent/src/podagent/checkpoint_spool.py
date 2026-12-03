"""On-disk checkpoint custody shared by the agent and standalone publishing scripts."""

from __future__ import annotations

import hashlib
from collections.abc import Iterator
from pathlib import Path

CHECKPOINT_UPLOADS_DIR = ".checkpoint-uploads"


def checkpoint_queue(run_dir: Path, repo: str) -> Path:
    return run_dir / CHECKPOINT_UPLOADS_DIR / hashlib.sha256(repo.encode()).hexdigest()


def staged_checkpoints(queue: Path) -> Iterator[Path]:
    if queue.is_dir() and queue.resolve() == queue:
        yield from (
            path
            for path in sorted(queue.rglob("*.safetensors"))
            if path.is_file() and path.resolve() == path
        )
