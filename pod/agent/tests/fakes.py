"""CPU-only inventory and child commands for service lifecycle tests."""

import json
import sys
from pathlib import Path

from podagent.catalog import CATALOG, ServiceParams
from podagent.errors import SECRET_FIELDS
from podagent.gpus import GpuInfo
from podagent.settings import Paths


class FakeBackend:
    kind = "fake"

    def __init__(self, count: int) -> None:
        self.count = count

    def list_gpus(self) -> list[GpuInfo]:
        return [
            GpuInfo(
                index=i,
                name="FAKE GPU",
                memory_total_mib=81920,
                memory_used_mib=0,
                uuid=f"GPU-FAKE-{i}",
            )
            for i in range(self.count)
        ]


def fake_argv(
    name: str, params: ServiceParams, _gpus: list[int], _paths: Paths, **flags: bool
) -> list[str]:
    payload = params.model_dump(mode="json", exclude=set(SECRET_FIELDS))
    if CATALOG[name].port is not None:
        payload.setdefault("port", CATALOG[name].port)
    payload.update(flags)
    return [
        sys.executable,
        str(Path(__file__).with_name("fakeservice.py")),
        name,
        json.dumps(payload),
    ]
