from __future__ import annotations

import asyncio
import threading
from collections.abc import Awaitable, Callable
from dataclasses import replace
from datetime import UTC, datetime, timedelta
from typing import Any

import httpx
import pytest

from podagent.app import create_app
from podagent.gpus import FakeBackend
from podagent.settings import Settings
from podagent.watchdog import (
    WatchdogConfigRequest,
    WatchdogOptions,
)

SECRET_RUNPOD_KEY = "rpa_secret_never_leak_987654321"
POD_ENV_RUNPOD_KEY = "rpa_pod_env_secret_1122334455"
POD_ID = "abc123-xyz"
BASE_UTC = datetime(2026, 11, 30, 12, 0, 0, tzinfo=UTC)


class FakeClock:
    def __init__(self, start_mono: float = 1000.0, start_utc: datetime = BASE_UTC) -> None:
        self.mono = start_mono
        self.utc = start_utc

    def advance(self, seconds: float) -> None:
        self.mono += seconds
        self.utc += timedelta(seconds=seconds)

    def monotonic(self) -> float:
        return self.mono

    def now_utc(self) -> datetime:
        return self.utc


def run_config(settings: Settings, **overrides: Any) -> dict[str, Any]:
    body: dict[str, Any] = {
        "run_id": "nora7-watchdog-001",
        "dataset": {"path": str(settings.paths.datasets / "faces")},
        "triggers": ["NORA7"],
        "base_model": "black-forest-labs/FLUX.1-dev",
        "sample_prompts": ["NORA7 woman, studio portrait"],
    }
    body.update(overrides)
    return body


def make_harness(
    settings: Settings,
    *,
    responses: list[httpx.Response | Exception] | None = None,
    check_interval_s: float = 3600.0,
    shutdown_grace_s: float = 1.0,
    activity_probe_timeout_s: float = 1.0,
    retry_delays_s: tuple[float, ...] = (0.0, 0.0, 0.0),
    fake: bool = True,
    pod_env_key: str | None = None,
    sleep: Callable[[float], Awaitable[None]] | None = None,
) -> tuple[Any, FakeClock, list[httpx.Request], list[float]]:
    clock = FakeClock()
    seen: list[httpx.Request] = []
    delays: list[float] = []
    queue = list(responses or [httpx.Response(200, json={"id": POD_ID, "status": "EXITED"})])

    async def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        outcome = queue.pop(0) if len(queue) > 1 else queue[0]
        if isinstance(outcome, Exception):
            raise outcome
        return outcome

    async def fake_sleep(seconds: float) -> None:
        delays.append(seconds)
        if sleep is not None:
            await sleep(seconds)

    effective_settings = replace(
        settings,
        fake_gpus=settings.fake_gpus if fake else None,
        runpod_api_key=pod_env_key,
    )
    options = WatchdogOptions(
        monotonic=clock.monotonic,
        now_utc=clock.now_utc,
        check_interval_s=check_interval_s,
        shutdown_grace_s=shutdown_grace_s,
        activity_probe_timeout_s=activity_probe_timeout_s,
        retry_delays_s=retry_delays_s,
        sleep=asyncio.sleep if sleep is asyncio.sleep else fake_sleep,
        http_transport=httpx.MockTransport(handler),
    )
    app = create_app(effective_settings, FakeBackend(2), watchdog_options=options)
    return app, clock, seen, delays


def arm_payload(**overrides: Any) -> dict[str, Any]:
    body: dict[str, Any] = {
        "enabled": True,
        "budget_usd": 10.0,
        "spent_before_arm_usd": 0.0,
        "hourly_rate_usd": 2.0,
        "idle_minutes": 15,
        "keep_running_when_idle": False,
        "outputs_unsettled": False,
        "pod_id": POD_ID,
        "runpod_api_key": SECRET_RUNPOD_KEY,
    }
    body.update(overrides)
    return body


def arm_request(**overrides: Any) -> WatchdogConfigRequest:
    return WatchdogConfigRequest.model_validate(arm_payload(**overrides))


def observe_trigger(app: Any, monkeypatch: pytest.MonkeyPatch) -> threading.Event:
    completed = threading.Event()
    tick = app.state.watchdog.tick

    async def observed_tick() -> str | None:
        reason = await tick()
        if reason is not None:
            completed.set()
        return reason

    monkeypatch.setattr(app.state.watchdog, "tick", observed_tick)
    return completed
