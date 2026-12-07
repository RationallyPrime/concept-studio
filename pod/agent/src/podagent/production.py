"""Use the render image's own Comfy queue probe and verified take-input installer.

Only the production image places its stdlib pod_watchdog module on the agent's Python path.
Importing it does not launch its standalone watchdog. Podagent owns the one spending policy.
"""

from __future__ import annotations

import importlib
import json
from collections.abc import Mapping
from pathlib import Path
from threading import Lock

from .settings import Paths

_chunk_lock = Lock()


def queue_busy() -> bool | None:
    try:
        return importlib.import_module("pod_watchdog").queue_busy()
    except ImportError:
        return None


def versions(paths: Paths) -> dict[str, str]:
    try:
        data = json.loads((paths.prefix / "render/versions.json").read_bytes())
    except (OSError, ValueError):
        return {}
    if isinstance(data, dict) and all(isinstance(v, str) for v in data.values()):
        return data
    return {}


def install(headers: Mapping[str, str], chunk: bytes, comfy: Path) -> dict[str, str | int]:
    # The original handler serves one upload at a time. Keep offsets, checksum and rename atomic
    # with respect to other chunk writers when using the concurrent agent endpoint.
    with _chunk_lock:
        return importlib.import_module("pod_watchdog").install_take_chunk(headers, chunk, comfy)
