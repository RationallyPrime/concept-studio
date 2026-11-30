from __future__ import annotations

import asyncio
import inspect
import json
import logging
import threading
import time
from dataclasses import replace
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

import httpx
import pytest
from conftest import AUTH, TOKEN
from fastapi.testclient import TestClient
from logfire.testing import CaptureLogfire

from podagent import telemetry
from podagent.app import create_app
from podagent.auth import TENSORBOARD_COOKIE
from podagent.catalog import CATALOG, parse_params
from podagent.errors import WatchdogStopping, WatchdogTriggered
from podagent.gpus import FakeBackend
from podagent.settings import Paths, Settings, load_settings
from podagent.supervisor import Supervisor, child_env
from podagent.watchdog import (
    Watchdog,
    WatchdogConfigRequest,
    WatchdogOptions,
    default_runpod_stop_url,
    validate_stop_url,
)

pytestmark = pytest.mark.usefixtures("tensorboard_port")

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
    use_real_sleep: bool = False,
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
        sleep=asyncio.sleep if use_real_sleep else fake_sleep,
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


def test_watchdog_endpoints_require_bearer_and_reject_tensorboard_cookie(
    settings: Settings,
) -> None:
    app, _, _, _ = make_harness(settings)
    with TestClient(app) as anon:
        for method in ("GET", "PUT", "DELETE"):
            response = anon.request(
                method, "/watchdog", json=arm_payload() if method == "PUT" else None
            )
            assert response.status_code == 401
            assert response.json()["error"]["code"] == "unauthorized"

        session = anon.post("/tensorboard-session", headers=AUTH).json()["value"]
        cookie_header = {"Cookie": f"{TENSORBOARD_COOKIE}={session}"}
        for method in ("GET", "PUT", "DELETE"):
            response = anon.request(
                method,
                "/watchdog",
                headers=cookie_header,
                json=arm_payload() if method == "PUT" else None,
            )
            assert response.status_code == 401


def test_disarmed_default_and_delete_wipes_in_memory_key(settings: Settings) -> None:
    app, _, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        initial = client.get("/watchdog")
        assert initial.status_code == 200
        body = initial.json()
        assert body["armed"] is False
        assert body["state"] == "disarmed"
        assert body["budget_usd"] is None
        assert body["estimated_spent_usd"] == 0.0
        assert body["remaining_usd"] is None
        assert body["idle_seconds"] == 0.0
        assert body["idle_minutes"] is None
        assert body["can_self_stop_pod"] is False
        assert body["stop_confirmed"] is False
        assert body["renew_output_hold"] is False
        assert body["stop_credential_source"] == "none"
        assert body["triggered_reason"] is None
        assert body["triggered_at"] is None
        assert body["stop_attempt_error"] is None

        armed = client.put("/watchdog", json=arm_payload())
        assert armed.status_code == 200
        assert armed.json()["armed"] is True
        assert armed.json()["can_self_stop_pod"] is True
        assert armed.json()["stop_credential_source"] == "client"
        assert armed.json()["stop_confirmed"] is False
        assert SECRET_RUNPOD_KEY not in armed.text

        disarmed = client.delete("/watchdog")
        assert disarmed.status_code == 200
        assert disarmed.json()["armed"] is False
        assert disarmed.json()["state"] == "disarmed"
        assert disarmed.json()["can_self_stop_pod"] is False
        assert disarmed.json()["stop_credential_source"] == "none"
        assert app.state.watchdog._client_api_key is None

        client.put("/watchdog", json=arm_payload())
        via_put = client.put("/watchdog", json={"enabled": False})
        assert via_put.status_code == 200
        assert via_put.json()["state"] == "disarmed"
        assert app.state.watchdog._client_api_key is None


@pytest.mark.asyncio
async def test_budget_cap_overrides_keep_running_outputs_unsettled_and_active_trainer(
    settings: Settings,
) -> None:
    app, clock, seen, _ = make_harness(settings)
    watchdog: Watchdog = app.state.watchdog
    supervisor: Supervisor = app.state.supervisor
    try:
        supervisor.start("trainer-aitoolkit", [0], run_config(settings))
        assert supervisor.state("trainer-aitoolkit").state == "running"

        watchdog.configure(
            WatchdogConfigRequest.model_validate(
                arm_payload(
                    budget_usd=5.0,
                    spent_before_arm_usd=4.0,
                    hourly_rate_usd=2.0,
                    keep_running_when_idle=True,
                    outputs_unsettled=True,
                )
            )
        )
        clock.advance(1799.0)
        assert await watchdog.tick() is None
        assert supervisor.state("trainer-aitoolkit").state == "running"
        assert seen == []

        clock.advance(2.0)
        reason = await watchdog.tick()
        assert reason == "budget_cap_reached"
        assert supervisor.state("trainer-aitoolkit").state == "stopped"

        status = watchdog.status()
        assert status.state == "triggered"
        assert status.armed is False
        assert status.triggered_reason == "budget_cap_reached"
        assert status.triggered_at == "2026-11-30T12:30:01Z"
        assert status.stop_attempt_error is None
        assert status.can_self_stop_pod is True
        assert status.remaining_usd == 0.0

        assert len(seen) == 1
        req = seen[0]
        assert req.method == "POST"
        assert str(req.url) == default_runpod_stop_url(POD_ID)
        assert req.headers["authorization"] == f"Bearer {SECRET_RUNPOD_KEY}"
        assert json.loads(req.content) == {"action": "stop"}
    finally:
        supervisor.shutdown()


@pytest.mark.asyncio
async def test_idle_timeout_ignores_passive_tensorboard_and_vllm(settings: Settings) -> None:
    app, clock, seen, _ = make_harness(settings)
    watchdog: Watchdog = app.state.watchdog
    supervisor: Supervisor = app.state.supervisor
    try:
        supervisor.start("tensorboard", [], {})
        supervisor.start("vllm", [0], {"model": "org/fake-vl-model"})
        watchdog.configure(
            WatchdogConfigRequest.model_validate(
                arm_payload(budget_usd=100.0, hourly_rate_usd=1.0, idle_minutes=10)
            )
        )

        clock.advance(599.0)
        assert await watchdog.tick() is None
        assert watchdog.status().idle_seconds == pytest.approx(599.0)

        clock.advance(1.0)
        reason = await watchdog.tick()
        assert reason == "idle_timeout_reached"
        assert supervisor.state("tensorboard").state == "stopped"
        assert supervisor.state("vllm").state == "stopped"
        assert len(seen) == 1
        assert json.loads(seen[0].content) == {"action": "stop"}
        assert watchdog.status().triggered_reason == "idle_timeout_reached"
    finally:
        supervisor.shutdown()


@pytest.mark.asyncio
async def test_active_service_and_uploads_hold_off_idle_timeout(settings: Settings) -> None:
    app, clock, seen, _ = make_harness(settings)
    watchdog: Watchdog = app.state.watchdog
    supervisor: Supervisor = app.state.supervisor
    try:
        watchdog.configure(
            WatchdogConfigRequest.model_validate(
                arm_payload(budget_usd=100.0, hourly_rate_usd=1.0, idle_minutes=5)
            )
        )
        supervisor.start("trainer-aitoolkit", [0], run_config(settings))

        clock.advance(600.0)
        assert await watchdog.tick() is None
        assert watchdog.status().idle_seconds == 0.0
        assert seen == []

        supervisor.stop("trainer-aitoolkit")
        clock.advance(299.0)
        assert await watchdog.tick() is None

        with watchdog.track_upload():
            clock.advance(400.0)
            assert await watchdog.tick() is None
            assert watchdog.status().idle_seconds == 0.0

        clock.advance(299.0)
        assert await watchdog.tick() is None
        clock.advance(1.0)
        assert await watchdog.tick() == "idle_timeout_reached"
        assert len(seen) == 1
    finally:
        supervisor.shutdown()


@pytest.mark.asyncio
async def test_outputs_unsettled_and_keep_running_hold_off_idle_only(settings: Settings) -> None:
    app, clock, seen, _ = make_harness(settings)
    watchdog: Watchdog = app.state.watchdog

    watchdog.configure(
        WatchdogConfigRequest.model_validate(
            arm_payload(
                budget_usd=100.0,
                hourly_rate_usd=1.0,
                idle_minutes=5,
                outputs_unsettled=True,
            )
        )
    )
    clock.advance(600.0)
    assert await watchdog.tick() is None
    assert watchdog.status().state == "armed"
    assert watchdog.status().idle_seconds == pytest.approx(600.0)
    assert watchdog.status().outputs_unsettled and not watchdog.status().renew_output_hold
    assert seen == []

    watchdog.configure(
        WatchdogConfigRequest.model_validate(
            arm_payload(
                budget_usd=100.0,
                hourly_rate_usd=1.0,
                idle_minutes=5,
                outputs_unsettled=False,
                keep_running_when_idle=True,
            )
        )
    )
    assert await watchdog.tick() is None
    assert seen == []

    watchdog.configure(
        WatchdogConfigRequest.model_validate(
            arm_payload(
                budget_usd=100.0,
                hourly_rate_usd=1.0,
                idle_minutes=5,
                outputs_unsettled=False,
                keep_running_when_idle=False,
            )
        )
    )
    assert await watchdog.tick() == "idle_timeout_reached"
    assert len(seen) == 1


@pytest.mark.asyncio
async def test_live_updates_preserve_monotonic_spend_idle_and_key(settings: Settings) -> None:
    app, clock, _, _ = make_harness(settings)
    watchdog: Watchdog = app.state.watchdog

    watchdog.configure(
        WatchdogConfigRequest.model_validate(
            arm_payload(
                budget_usd=10.0,
                spent_before_arm_usd=1.0,
                hourly_rate_usd=2.0,
                idle_minutes=15,
            )
        )
    )
    clock.advance(1800.0)
    assert watchdog.status().estimated_spent_usd == pytest.approx(2.0)

    updated = watchdog.configure(
        WatchdogConfigRequest.model_validate(
            {
                "enabled": True,
                "budget_usd": 20.0,
                "spent_before_arm_usd": 1.0,
                "hourly_rate_usd": 4.0,
                "idle_minutes": 30,
                "keep_running_when_idle": False,
                "outputs_unsettled": False,
            }
        )
    )
    assert updated.estimated_spent_usd == pytest.approx(2.0)
    assert updated.remaining_usd == pytest.approx(18.0)
    assert updated.can_self_stop_pod is True
    assert updated.pod_id == POD_ID
    assert updated.idle_seconds == pytest.approx(1800.0)

    clock.advance(900.0)
    assert watchdog.status().estimated_spent_usd == pytest.approx(3.0)

    reset = watchdog.configure(
        WatchdogConfigRequest.model_validate(
            {
                "enabled": True,
                "budget_usd": 20.0,
                "spent_before_arm_usd": 3.5,
                "hourly_rate_usd": 4.0,
                "idle_minutes": 30,
                "runpod_api_key": None,
                "reset_idle": True,
            }
        )
    )
    assert reset.estimated_spent_usd == pytest.approx(3.5)
    assert reset.idle_seconds == 0.0
    assert reset.can_self_stop_pod is False


@pytest.mark.asyncio
async def test_community_cloud_without_key_stops_local_services_only(settings: Settings) -> None:
    app, clock, seen, _ = make_harness(settings)
    watchdog: Watchdog = app.state.watchdog
    supervisor: Supervisor = app.state.supervisor
    try:
        supervisor.start("trainer-aitoolkit", [0], run_config(settings))
        status = watchdog.configure(
            WatchdogConfigRequest.model_validate(
                {
                    "enabled": True,
                    "budget_usd": 2.0,
                    "spent_before_arm_usd": 1.5,
                    "hourly_rate_usd": 2.0,
                    "idle_minutes": 15,
                    "pod_id": POD_ID,
                }
            )
        )
        assert status.can_self_stop_pod is False

        clock.advance(900.0)
        assert await watchdog.tick() == "budget_cap_reached"
        assert supervisor.state("trainer-aitoolkit").state == "stopped"
        assert seen == []

        final = watchdog.status()
        assert final.state == "triggered"
        assert final.triggered_reason == "budget_cap_reached"
        assert final.can_self_stop_pod is False
        assert final.stop_attempt_error is None
    finally:
        supervisor.shutdown()


@pytest.mark.asyncio
async def test_slow_retry_continues_with_capped_backoff_until_confirmed(
    settings: Settings,
) -> None:
    app, clock, seen, delays = make_harness(
        settings,
        responses=[
            httpx.ConnectError("transient network glitch"),
            httpx.Response(503, json={"detail": "temporarily unavailable"}),
            httpx.Response(429, json={"message": "rate limited"}),
            httpx.Response(500, json={"detail": "internal"}),
            httpx.Response(401, json={"detail": "transient auth"}),
            httpx.Response(502, json={"detail": "bad gateway"}),
            httpx.Response(200, json={"id": POD_ID, "status": "EXITED"}),
        ],
        retry_delays_s=(2.0, 5.0, 15.0, 30.0, 60.0),
    )
    watchdog: Watchdog = app.state.watchdog
    try:
        watchdog.configure(
            WatchdogConfigRequest.model_validate(
                arm_payload(budget_usd=1.0, spent_before_arm_usd=1.0, hourly_rate_usd=2.0)
            )
        )
        assert await watchdog.tick() == "budget_cap_reached"
        stop_task = watchdog._stop_task
        if stop_task is not None:
            await stop_task

        assert len(seen) == 7
        assert delays == [2.0, 5.0, 15.0, 30.0, 60.0, 60.0]
        status = watchdog.status()
        assert status.state == "triggered"
        assert status.stop_confirmed is True
        assert status.stop_attempt_error is None
        frozen_spent = status.estimated_spent_usd
        clock.advance(3600.0)
        assert watchdog.status().estimated_spent_usd == pytest.approx(frozen_spent)
    finally:
        await watchdog.shutdown()


@pytest.mark.asyncio
async def test_stop_executor_catches_arbitrary_exception_and_never_sticks_in_stopping(
    settings: Settings, caplog: pytest.LogCaptureFixture
) -> None:
    retry_gate = asyncio.Event()
    seen: list[httpx.Request] = []
    delays: list[float] = []
    clock = FakeClock()
    attempts = 0

    async def handler(request: httpx.Request) -> httpx.Response:
        nonlocal attempts
        attempts += 1
        seen.append(request)
        if attempts == 1:
            raise RuntimeError(f"unexpected transport failure {SECRET_RUNPOD_KEY}")
        return httpx.Response(200, json={"id": POD_ID, "status": "EXITED"})

    async def gated_sleep(seconds: float) -> None:
        delays.append(seconds)
        await retry_gate.wait()

    options = WatchdogOptions(
        monotonic=clock.monotonic,
        now_utc=clock.now_utc,
        check_interval_s=3600.0,
        shutdown_grace_s=1.0,
        retry_delays_s=(2.0, 5.0),
        sleep=gated_sleep,
        http_transport=httpx.MockTransport(handler),
    )
    app = create_app(settings, FakeBackend(2), watchdog_options=options)
    watchdog: Watchdog = app.state.watchdog
    try:
        watchdog.configure(
            WatchdogConfigRequest.model_validate(
                arm_payload(budget_usd=1.0, spent_before_arm_usd=1.0)
            )
        )
        with caplog.at_level(logging.INFO, logger="podagent"):
            assert await watchdog.tick() == "budget_cap_reached"

        mid = watchdog.status()
        assert mid.state == "triggered"
        assert mid.stop_confirmed is False
        assert mid.stop_attempt_error is not None
        assert "RuntimeError" in mid.stop_attempt_error
        assert SECRET_RUNPOD_KEY not in mid.stop_attempt_error
        assert "***" in mid.stop_attempt_error
        assert SECRET_RUNPOD_KEY not in caplog.text

        retry_gate.set()
        if watchdog._stop_task is not None:
            await watchdog._stop_task

        final = watchdog.status()
        assert final.state == "triggered"
        assert final.stop_confirmed is True
        assert final.stop_attempt_error is None
        assert delays == [2.0]
        assert len(seen) == 2
    finally:
        await watchdog.shutdown()


@pytest.mark.asyncio
async def test_stop_failure_scrubs_secret_and_keeps_retrying_until_disarmed(
    settings: Settings, caplog: pytest.LogCaptureFixture
) -> None:
    started_sleep = asyncio.Event()
    release_sleep = asyncio.Event()
    seen: list[httpx.Request] = []
    clock = FakeClock()

    async def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(401, text=f"unauthorized bearer {SECRET_RUNPOD_KEY}")

    async def blocking_sleep(_: float) -> None:
        started_sleep.set()
        await release_sleep.wait()

    options = WatchdogOptions(
        monotonic=clock.monotonic,
        now_utc=clock.now_utc,
        check_interval_s=3600.0,
        shutdown_grace_s=1.0,
        retry_delays_s=(2.0, 5.0),
        sleep=blocking_sleep,
        http_transport=httpx.MockTransport(handler),
    )
    app = create_app(settings, FakeBackend(2), watchdog_options=options)
    watchdog: Watchdog = app.state.watchdog
    try:
        watchdog.configure(
            WatchdogConfigRequest.model_validate(
                arm_payload(budget_usd=1.0, spent_before_arm_usd=1.0)
            )
        )
        with caplog.at_level(logging.INFO, logger="podagent"):
            assert await watchdog.tick() == "budget_cap_reached"
            await started_sleep.wait()

        status = watchdog.status()
        assert status.state == "triggered"
        assert status.stop_confirmed is False
        assert status.stop_attempt_error is not None
        assert "401" in status.stop_attempt_error
        assert SECRET_RUNPOD_KEY not in status.stop_attempt_error
        assert "***" in status.stop_attempt_error
        assert SECRET_RUNPOD_KEY not in caplog.text

        stop_task = watchdog._stop_task
        assert stop_task is not None
        coro = stop_task.get_coro()
        assert SECRET_RUNPOD_KEY not in str(inspect.getcoroutinelocals(coro))

        watchdog.disarm()
        assert watchdog._client_api_key is None
        with pytest.raises(asyncio.CancelledError):
            await stop_task
        assert len(seen) == 1
    finally:
        release_sleep.set()
        await watchdog.shutdown()


@pytest.mark.asyncio
async def test_stop_does_not_follow_redirects_and_records_error(settings: Settings) -> None:
    started_sleep = asyncio.Event()
    release_sleep = asyncio.Event()
    seen: list[httpx.Request] = []
    clock = FakeClock()

    async def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(302, headers={"Location": "https://evil.example/steal"})

    async def blocking_sleep(_: float) -> None:
        started_sleep.set()
        await release_sleep.wait()

    options = WatchdogOptions(
        monotonic=clock.monotonic,
        now_utc=clock.now_utc,
        check_interval_s=3600.0,
        shutdown_grace_s=1.0,
        retry_delays_s=(2.0,),
        sleep=blocking_sleep,
        http_transport=httpx.MockTransport(handler),
    )
    app = create_app(settings, FakeBackend(2), watchdog_options=options)
    watchdog: Watchdog = app.state.watchdog
    try:
        watchdog.configure(
            WatchdogConfigRequest.model_validate(
                arm_payload(budget_usd=1.0, spent_before_arm_usd=1.0)
            )
        )
        assert await watchdog.tick() == "budget_cap_reached"
        await started_sleep.wait()
        assert len(seen) == 1
        assert watchdog.status().stop_confirmed is False
        assert watchdog.status().stop_attempt_error is not None
        assert "302" in watchdog.status().stop_attempt_error
    finally:
        watchdog.disarm()
        release_sleep.set()
        await watchdog.shutdown()


@pytest.mark.asyncio
async def test_disarm_during_in_flight_stop_cancels_task_and_put_returns_409_while_stopping(
    settings: Settings,
) -> None:
    in_http = asyncio.Event()
    http_cancelled = asyncio.Event()
    release_http = asyncio.Event()
    seen: list[httpx.Request] = []
    clock = FakeClock()

    async def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        in_http.set()
        try:
            await release_http.wait()
        except asyncio.CancelledError:
            http_cancelled.set()
            raise
        return httpx.Response(200, json={"id": POD_ID, "status": "EXITED"})

    options = WatchdogOptions(
        monotonic=clock.monotonic,
        now_utc=clock.now_utc,
        check_interval_s=3600.0,
        shutdown_grace_s=1.0,
        retry_delays_s=(2.0,),
        http_transport=httpx.MockTransport(handler),
    )
    app = create_app(settings, FakeBackend(2), watchdog_options=options)
    watchdog: Watchdog = app.state.watchdog
    try:
        watchdog.configure(
            WatchdogConfigRequest.model_validate(
                arm_payload(budget_usd=1.0, spent_before_arm_usd=1.0)
            )
        )

        tick_task = asyncio.create_task(watchdog.tick())
        await in_http.wait()
        assert watchdog.status().state == "stopping"

        with pytest.raises(WatchdogStopping):
            watchdog.configure(WatchdogConfigRequest.model_validate(arm_payload(budget_usd=20.0)))

        stop_task = watchdog._stop_task
        assert stop_task is not None
        disarmed = watchdog.disarm()
        assert disarmed.state == "disarmed"
        assert watchdog._client_api_key is None

        await asyncio.wait_for(http_cancelled.wait(), timeout=2.0)
        await asyncio.wait_for(tick_task, timeout=2.0)
        assert stop_task.cancelled()
        assert len(seen) == 1
        assert watchdog.status().state == "disarmed"
    finally:
        release_http.set()
        await watchdog.shutdown()


@pytest.mark.parametrize(
    "bad_pod_id",
    [
        "",
        " ",
        "-leading",
        "../account",
        "pod/123",
        "pod?x=1",
        "pod#frag",
        "pod@evil",
        "pod 123",
        "pod\n123",
        "a" * 65,
    ],
)
def test_invalid_pod_id_rejected_without_echoing_secret(
    settings: Settings, bad_pod_id: str
) -> None:
    app, _, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        response = client.put("/watchdog", json=arm_payload(pod_id=bad_pod_id))
        assert response.status_code == 422
        assert response.json()["error"]["code"] == "validation"
        assert SECRET_RUNPOD_KEY not in response.text


@pytest.mark.parametrize(
    "bad_url",
    [
        "https://evil.example/v2/pods/abc123-xyz/action",
        "http://127.0.0.1:8080/stop",
        "http://localhost:8080/stop",
        "http://169.254.169.254/latest/meta-data",
        "https://api.runpod.io@evil.example/v2/pods/abc123-xyz/action",
        "https://api.runpod.io:8443/v2/pods/abc123-xyz/action",
        "https://api.runpod.io/v2/pods/other-pod/action",
        "https://rest.runpod.io/v1/pods/abc123-xyz/stop",
        "https://api.runpod.io/v2/pods/abc123-xyz/action?x=1",
        "https://api.runpod.io/v2/pods/abc123-xyz/action#frag",
        "http://api.runpod.io/v2/pods/abc123-xyz/action",
        "http://127.0.0.1:badport/stop",
        "https://api.runpod.io/v2/pods/abc123-xyz/action\r\nX-Test: 1",
    ],
)
def test_ssrf_stop_urls_rejected_in_production_mode(
    settings: Settings, bad_url: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("RUNPOD_POD_ID", POD_ID)
    app, _, _, _ = make_harness(settings, fake=False)
    with TestClient(app, headers=AUTH) as client:
        response = client.put("/watchdog", json=arm_payload(runpod_stop_url=bad_url))
        assert response.status_code == 422
        assert response.json()["error"]["code"] == "validation"
        assert SECRET_RUNPOD_KEY not in response.text


def test_pinned_url_accepted_in_prod_and_loopback_only_in_fake_mode() -> None:
    pinned = default_runpod_stop_url(POD_ID)
    assert validate_stop_url(pinned, pod_id=POD_ID, fake=False) == pinned
    assert validate_stop_url("http://127.0.0.1:9999/stop", pod_id=POD_ID, fake=True) == (
        "http://127.0.0.1:9999/stop"
    )
    assert validate_stop_url("http://localhost:9999/stop", pod_id=POD_ID, fake=True) == (
        "http://localhost:9999/stop"
    )
    from podagent.errors import Validation

    with pytest.raises(Validation):
        validate_stop_url("https://evil.example/stop", pod_id=POD_ID, fake=True)


def test_credential_never_leaks_in_repr_disk_logs_telemetry_or_errors(
    settings: Settings,
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
    capfire: CaptureLogfire,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    app, _, _, _ = make_harness(settings)
    telemetry.instrument(app)
    monkeypatch.setenv("RUNPOD_API_KEY", SECRET_RUNPOD_KEY)

    vllm_env = child_env(
        CATALOG["vllm"], [0], parse_params("vllm", {"model": "org/m"}, settings.paths), settings
    )
    assert "RUNPOD_API_KEY" not in vllm_env

    req_model = WatchdogConfigRequest.model_validate(arm_payload())
    assert SECRET_RUNPOD_KEY not in repr(req_model)

    with caplog.at_level(logging.DEBUG, logger="podagent"), TestClient(app, headers=AUTH) as client:
        ok = client.put("/watchdog", json=arm_payload())
        assert ok.status_code == 200
        assert SECRET_RUNPOD_KEY not in ok.text
        assert SECRET_RUNPOD_KEY not in repr(app.state.watchdog)

        got = client.get("/watchdog")
        assert got.status_code == 200
        assert SECRET_RUNPOD_KEY not in got.text

        bad_key = client.put(
            "/watchdog", json=arm_payload(runpod_api_key=f"{SECRET_RUNPOD_KEY}\r\nX")
        )
        assert bad_key.status_code == 422
        assert SECRET_RUNPOD_KEY not in bad_key.text

        bad_missing_pod = client.put("/watchdog", json=arm_payload(pod_id=None))
        assert bad_missing_pod.status_code == 422
        assert SECRET_RUNPOD_KEY not in bad_missing_pod.text

        bad_extra = client.put("/watchdog", json={**arm_payload(), "extra_field": 1})
        assert bad_extra.status_code == 422
        assert SECRET_RUNPOD_KEY not in bad_extra.text

        bad_json = client.put(
            "/watchdog",
            content=f'{{"runpod_api_key": "{SECRET_RUNPOD_KEY}", bad'.encode(),
            headers={"Content-Type": "application/json"},
        )
        assert bad_json.status_code == 400
        assert SECRET_RUNPOD_KEY not in bad_json.text

    assert SECRET_RUNPOD_KEY not in caplog.text
    exported = json.dumps(capfire.exporter.exported_spans_as_dict(), default=str)
    assert SECRET_RUNPOD_KEY not in exported
    get_spans = [
        span
        for span in capfire.exporter.exported_spans_as_dict()
        if span["attributes"].get("http.method") == "GET"
        and span["attributes"].get("http.route") == "/watchdog"
    ]
    assert get_spans == []

    for path in tmp_path.rglob("*"):
        if path.is_file():
            assert SECRET_RUNPOD_KEY.encode() not in path.read_bytes()


def test_background_loop_triggers_automatically_in_lifespan(settings: Settings) -> None:
    app, _, seen, _ = make_harness(settings, check_interval_s=0.02)
    with TestClient(app, headers=AUTH) as client:
        started = client.post(
            "/services/trainer-aitoolkit/start",
            json={"gpus": [0], "params": run_config(settings)},
        )
        assert started.status_code == 201

        armed = client.put(
            "/watchdog",
            json=arm_payload(budget_usd=2.0, spent_before_arm_usd=2.5),
        )
        assert armed.status_code == 200

        deadline = time.monotonic() + 5.0
        final = client.get("/watchdog").json()
        while final["state"] != "triggered" and time.monotonic() < deadline:
            time.sleep(0.02)
            final = client.get("/watchdog").json()

        assert final["state"] == "triggered"
        assert final["triggered_reason"] == "budget_cap_reached"
        assert final["stop_attempt_error"] is None
        assert client.get("/services/trainer-aitoolkit").json()["state"] == "stopped"
        assert len(seen) == 1
        assert json.loads(seen[0].content) == {"action": "stop"}


def test_pod_id_defaults_from_runpod_env(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("RUNPOD_POD_ID", "envpod-42")
    app, _, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        payload = arm_payload()
        del payload["pod_id"]
        response = client.put("/watchdog", json=payload)
        assert response.status_code == 200
        body = response.json()
        assert body["pod_id"] == "envpod-42"
        assert body["can_self_stop_pod"] is True


def test_rearm_after_trigger_preserves_monotonic_spend(settings: Settings) -> None:
    app, _, seen, _ = make_harness(
        settings,
        responses=[httpx.Response(401, json={"detail": "bad key"})],
        retry_delays_s=(60.0,),
        use_real_sleep=True,
    )
    with TestClient(app, headers=AUTH) as client:
        client.put("/watchdog", json=arm_payload(budget_usd=3.0, spent_before_arm_usd=3.0))
        deadline = time.monotonic() + 5.0
        while (
            client.get("/watchdog").json()["state"] != "triggered" and time.monotonic() < deadline
        ):
            time.sleep(0.02)
        triggered = client.get("/watchdog").json()
        assert triggered["state"] == "triggered"
        assert triggered["stop_confirmed"] is False

        rearmed = client.put(
            "/watchdog",
            json={
                "enabled": True,
                "budget_usd": 10.0,
                "spent_before_arm_usd": 1.0,
                "hourly_rate_usd": 2.0,
                "idle_minutes": 15,
            },
        )
        assert rearmed.status_code == 200
        body = rearmed.json()
        assert body["state"] == "armed"
        assert body["armed"] is True
        assert body["estimated_spent_usd"] >= 3.0
        assert body["triggered_reason"] is None
        assert body["stop_attempt_error"] is None
        assert body["can_self_stop_pod"] is True
        assert body["stop_confirmed"] is False
        assert len(seen) == 1


def test_settings_paths_unchanged_for_watchdog(tmp_path: Path) -> None:
    local_settings = Settings(
        token=TOKEN,
        paths=Paths(workspace=tmp_path / "ws", prefix=tmp_path / "opt"),
        fake_gpus=1,
    )
    app = create_app(local_settings, FakeBackend(1))
    with TestClient(app, headers=AUTH) as client:
        health = client.get("/health").json()
        assert health["watchdog"] is True


def test_http_upload_and_service_start_reset_idle_for_active_work_only(settings: Settings) -> None:
    app, clock, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        assert client.put("/watchdog", json=arm_payload(idle_minutes=15)).status_code == 200
        clock.advance(400.0)
        assert client.get("/watchdog").json()["idle_seconds"] == pytest.approx(400.0)

        assert (
            client.post(
                "/services/vllm/start", json={"gpus": [0], "params": {"model": "org/m"}}
            ).status_code
            == 201
        )
        assert client.get("/watchdog").json()["idle_seconds"] == pytest.approx(400.0)

        data = b'{"file_name":"a.png","caption":"NORA7"}\n'
        upload = client.put(
            "/uploads/nora7-set/metadata.jsonl",
            content=data,
            headers={"Content-Length": str(len(data))},
        )
        assert upload.status_code == 200
        assert client.get("/watchdog").json()["idle_seconds"] == 0.0

        clock.advance(250.0)
        assert client.get("/watchdog").json()["idle_seconds"] == pytest.approx(250.0)

        assert (
            client.post(
                "/services/trainer-aitoolkit/start",
                json={"gpus": [1], "params": run_config(settings)},
            ).status_code
            == 201
        )
        assert client.get("/watchdog").json()["idle_seconds"] == 0.0


@pytest.mark.parametrize(
    "bad_override",
    [
        {"budget_usd": True},
        {"budget_usd": 0.0},
        {"budget_usd": -5.0},
        {"run_stop_at_usd": True},
        {"run_stop_at_usd": 0},
        {"run_stop_at_usd": -1},
        {"run_stop_at_usd": "nan"},
        {"run_stop_at_usd": "inf"},
        {"hourly_rate_usd": True},
        {"hourly_rate_usd": -1.0},
        {"spent_before_arm_usd": -0.1},
        {"idle_minutes": True},
        {"idle_minutes": 0},
        {"idle_minutes": 10081},
    ],
)
def test_invalid_numeric_fields_rejected_without_leaking_secret(
    settings: Settings, bad_override: dict[str, Any]
) -> None:
    app, _, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        response = client.put("/watchdog", json=arm_payload(**bad_override))
        assert response.status_code == 422
        assert response.json()["error"]["code"] == "validation"
        assert SECRET_RUNPOD_KEY not in response.text


@pytest.mark.asyncio
async def test_pod_env_key_captured_at_startup_preferred_and_exposed_on_health(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    loaded = load_settings(
        {
            "PODAGENT_TOKEN": TOKEN,
            "PODAGENT_WORKSPACE": str(tmp_path / "workspace"),
            "PODAGENT_PREFIX": str(tmp_path / "opt"),
            "PODAGENT_FAKE_GPUS": "2",
            "RUNPOD_API_KEY": POD_ENV_RUNPOD_KEY,
        }
    )
    monkeypatch.setenv("RUNPOD_POD_ID", POD_ID)
    app, _, seen, _ = make_harness(loaded, pod_env_key=loaded.runpod_api_key)
    with TestClient(app, headers=AUTH) as client:
        health = client.get("/health").json()
        assert health["watchdog"] is True
        assert health["watchdog_pod_key"] is True

        initial = client.get("/watchdog").json()
        assert initial["state"] == "disarmed"
        assert initial["can_self_stop_pod"] is False
        assert initial["stop_credential_source"] == "pod_env"
        assert POD_ENV_RUNPOD_KEY not in json.dumps(initial)

        armed = client.put(
            "/watchdog",
            json={
                "enabled": True,
                "budget_usd": 2.0,
                "spent_before_arm_usd": 0.0,
                "hourly_rate_usd": 2.0,
                "idle_minutes": 15,
            },
        )
        assert armed.status_code == 200
        body = armed.json()
        assert body["can_self_stop_pod"] is True
        assert body["stop_credential_source"] == "pod_env"
        assert body["pod_id"] == POD_ID
        assert POD_ENV_RUNPOD_KEY not in armed.text

        disarmed = client.delete("/watchdog")
        assert disarmed.status_code == 200
        assert disarmed.json()["state"] == "disarmed"
        assert disarmed.json()["can_self_stop_pod"] is False
        assert disarmed.json()["stop_credential_source"] == "pod_env"
        assert POD_ENV_RUNPOD_KEY not in disarmed.text

    app2, _, seen2, _ = make_harness(loaded, pod_env_key=loaded.runpod_api_key)
    watchdog2: Watchdog = app2.state.watchdog
    try:
        watchdog2.configure(
            WatchdogConfigRequest.model_validate(
                {
                    "enabled": True,
                    "budget_usd": 1.0,
                    "spent_before_arm_usd": 1.0,
                    "hourly_rate_usd": 2.0,
                }
            )
        )
        assert await watchdog2.tick() == "budget_cap_reached"
        assert watchdog2.status().stop_confirmed is True
        assert watchdog2.status().stop_credential_source == "pod_env"
        assert len(seen2) == 1
        assert seen2[0].headers["authorization"] == f"Bearer {POD_ENV_RUNPOD_KEY}"
        assert seen == []
    finally:
        await watchdog2.shutdown()


@pytest.mark.asyncio
async def test_pod_env_401_falls_back_to_client_key(settings: Settings) -> None:
    app, _, seen, _ = make_harness(
        settings,
        pod_env_key=POD_ENV_RUNPOD_KEY,
        responses=[
            httpx.Response(401, json={"detail": "pod key rejected"}),
            httpx.Response(200, json={"id": POD_ID, "status": "EXITED"}),
        ],
    )
    watchdog: Watchdog = app.state.watchdog
    try:
        armed = watchdog.configure(
            WatchdogConfigRequest.model_validate(
                arm_payload(budget_usd=1.0, spent_before_arm_usd=1.0)
            )
        )
        assert armed.stop_credential_source == "pod_env"

        assert await watchdog.tick() == "budget_cap_reached"
        final = watchdog.status()
        assert final.state == "triggered"
        assert final.stop_confirmed is True
        assert final.stop_attempt_error is None
        assert final.stop_credential_source == "client"
        assert len(seen) == 2
        assert seen[0].headers["authorization"] == f"Bearer {POD_ENV_RUNPOD_KEY}"
        assert seen[1].headers["authorization"] == f"Bearer {SECRET_RUNPOD_KEY}"
    finally:
        await watchdog.shutdown()


@pytest.mark.asyncio
async def test_blocked_supervisor_lock_does_not_delay_budget_cap_or_runpod_stop(
    settings: Settings,
) -> None:
    app, clock, seen, _ = make_harness(
        settings,
        shutdown_grace_s=0.15,
        activity_probe_timeout_s=0.05,
    )
    watchdog: Watchdog = app.state.watchdog
    supervisor: Supervisor = app.state.supervisor
    lock_acquired = threading.Event()
    release_lock = threading.Event()

    def hold_supervisor_lock() -> None:
        with supervisor._lock:
            lock_acquired.set()
            release_lock.wait(timeout=5.0)

    blocker = threading.Thread(target=hold_supervisor_lock, daemon=True)
    blocker.start()
    assert lock_acquired.wait(timeout=2.0)
    try:
        watchdog.configure(
            WatchdogConfigRequest.model_validate(
                arm_payload(budget_usd=2.0, spent_before_arm_usd=1.0, hourly_rate_usd=2.0)
            ),
            active=False,
        )
        clock.advance(1200.0)
        assert await watchdog.tick() is None
        assert seen == []

        clock.advance(700.0)
        started = time.monotonic()
        reason = await watchdog.tick()
        elapsed = time.monotonic() - started
        assert reason == "budget_cap_reached"
        assert elapsed < 1.5
        assert len(seen) == 1
        assert watchdog.status(active=False).stop_confirmed is True
    finally:
        release_lock.set()
        blocker.join(timeout=2.0)
        await watchdog.shutdown()


def test_service_start_rejected_after_budget_cap_until_disarm_or_valid_rearm(
    settings: Settings,
) -> None:
    app, clock, _, _ = make_harness(settings, check_interval_s=0.02)
    with TestClient(app, headers=AUTH) as client:
        client.put(
            "/watchdog",
            json={
                "enabled": True,
                "budget_usd": 5.0,
                "spent_before_arm_usd": 5.0,
                "hourly_rate_usd": 2.0,
                "idle_minutes": 15,
                "pod_id": POD_ID,
            },
        )
        deadline = time.monotonic() + 5.0
        while (
            client.get("/watchdog").json()["state"] != "triggered" and time.monotonic() < deadline
        ):
            time.sleep(0.02)
        assert client.get("/watchdog").json()["state"] == "triggered"

        blocked_trainer = client.post(
            "/services/trainer-aitoolkit/start",
            json={"gpus": [0], "params": run_config(settings)},
        )
        assert blocked_trainer.status_code == 409
        assert blocked_trainer.json()["error"]["code"] == "watchdog_triggered"

        blocked_vllm = client.post(
            "/services/vllm/start",
            json={"gpus": [0], "params": {"model": "org/m"}},
        )
        assert blocked_vllm.status_code == 409
        assert blocked_vllm.json()["error"]["code"] == "watchdog_triggered"

        clock.advance(3600.0)
        too_low = client.put(
            "/watchdog",
            json={
                "enabled": True,
                "budget_usd": 6.0,
                "hourly_rate_usd": 2.0,
                "idle_minutes": 15,
                "pod_id": POD_ID,
            },
        )
        assert too_low.status_code == 200
        assert too_low.json()["state"] == "triggered"
        assert too_low.json()["estimated_spent_usd"] == pytest.approx(7.0)
        assert (
            client.post(
                "/services/vllm/start",
                json={"gpus": [0], "params": {"model": "org/m"}},
            ).status_code
            == 409
        )

        raised = client.put(
            "/watchdog",
            json={
                "enabled": True,
                "budget_usd": 8.0,
                "hourly_rate_usd": 2.0,
                "idle_minutes": 15,
                "pod_id": POD_ID,
            },
        )
        assert raised.status_code == 200
        assert raised.json()["state"] == "armed"
        assert raised.json()["remaining_usd"] == pytest.approx(1.0)

        allowed = client.post(
            "/services/vllm/start",
            json={"gpus": [0], "params": {"model": "org/m"}},
        )
        assert allowed.status_code == 201


def test_concurrent_service_start_race_blocked_under_supervisor_lock(settings: Settings) -> None:
    app, clock, _, _ = make_harness(settings)
    watchdog: Watchdog = app.state.watchdog
    supervisor: Supervisor = app.state.supervisor
    watchdog.configure(
        WatchdogConfigRequest.model_validate(
            {
                "enabled": True,
                "budget_usd": 2.0,
                "spent_before_arm_usd": 1.0,
                "hourly_rate_usd": 2.0,
                "pod_id": POD_ID,
            }
        )
    )
    entered_inventory = threading.Event()
    release_inventory = threading.Event()
    original_inventory = supervisor._inventory

    def delayed_inventory() -> Any:
        entered_inventory.set()
        release_inventory.wait(timeout=5.0)
        return original_inventory()

    supervisor._inventory = delayed_inventory  # type: ignore[method-assign]
    result: list[Exception] = []

    def try_start() -> None:
        try:
            supervisor.start("vllm", [0], {"model": "org/m"})
        except Exception as error:
            result.append(error)

    worker = threading.Thread(target=try_start, daemon=True)
    worker.start()
    assert entered_inventory.wait(timeout=2.0)
    try:
        clock.advance(1800.0)
        release_inventory.set()
        worker.join(timeout=5.0)
        assert len(result) == 1
        assert isinstance(result[0], WatchdogTriggered)
        assert supervisor.state("vllm").state == "idle"
    finally:
        release_inventory.set()
        supervisor.shutdown()


@pytest.mark.asyncio
async def test_local_only_triggered_pod_keeps_advancing_spend_until_confirmed(
    settings: Settings,
) -> None:
    app, clock, seen, _ = make_harness(settings)
    watchdog: Watchdog = app.state.watchdog
    watchdog.configure(
        WatchdogConfigRequest.model_validate(
            {
                "enabled": True,
                "budget_usd": 5.0,
                "spent_before_arm_usd": 3.0,
                "hourly_rate_usd": 2.0,
                "idle_minutes": 15,
                "pod_id": POD_ID,
            }
        )
    )
    clock.advance(3600.0)
    assert await watchdog.tick() == "budget_cap_reached"
    triggered = watchdog.status()
    assert triggered.state == "triggered"
    assert triggered.stop_confirmed is False
    assert triggered.estimated_spent_usd == pytest.approx(5.0)
    assert seen == []

    clock.advance(3600.0)
    later = watchdog.status()
    assert later.estimated_spent_usd == pytest.approx(7.0)
    assert later.remaining_usd == 0.0

    raised = watchdog.configure(
        WatchdogConfigRequest.model_validate(
            {
                "enabled": True,
                "budget_usd": 8.0,
                "spent_before_arm_usd": 3.0,
                "hourly_rate_usd": 2.0,
                "idle_minutes": 15,
                "pod_id": POD_ID,
            }
        )
    )
    assert raised.state == "armed"
    assert raised.estimated_spent_usd == pytest.approx(7.0)
    assert raised.remaining_usd == pytest.approx(1.0)


def test_production_binds_key_bearing_ops_strictly_to_runpod_pod_id(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.delenv("RUNPOD_POD_ID", raising=False)
    app, _, _, _ = make_harness(settings, fake=False)
    with TestClient(app, headers=AUTH) as client:
        missing_env = client.put("/watchdog", json=arm_payload())
        assert missing_env.status_code == 400
        assert missing_env.json()["error"]["code"] == "pod_id_mismatch"
        assert SECRET_RUNPOD_KEY not in missing_env.text
        assert client.get("/watchdog").json()["state"] == "disarmed"

        keyless = client.put(
            "/watchdog",
            json={
                "enabled": True,
                "budget_usd": 10.0,
                "hourly_rate_usd": 2.0,
                "pod_id": "comm-pod",
            },
        )
        assert keyless.status_code == 200
        assert keyless.json()["can_self_stop_pod"] is False

    monkeypatch.setenv("RUNPOD_POD_ID", "pod-real")
    app2, _, _, _ = make_harness(settings, fake=False)
    with TestClient(app2, headers=AUTH) as client:
        armed = client.put("/watchdog", json=arm_payload(pod_id="pod-real", budget_usd=12.0))
        assert armed.status_code == 200
        assert armed.json()["pod_id"] == "pod-real"
        assert armed.json()["can_self_stop_pod"] is True

        mismatch = client.put(
            "/watchdog",
            json=arm_payload(pod_id="pod-other", budget_usd=99.0, runpod_api_key="rpa_other"),
        )
        assert mismatch.status_code == 400
        assert mismatch.json()["error"]["code"] == "pod_id_mismatch"
        assert "rpa_other" not in mismatch.text

        preserved = client.get("/watchdog").json()
        assert preserved["pod_id"] == "pod-real"
        assert preserved["budget_usd"] == 12.0
        assert preserved["can_self_stop_pod"] is True
        assert app2.state.watchdog._client_api_key == SECRET_RUNPOD_KEY


@pytest.mark.asyncio
async def test_disarmed_skips_activity_checks_and_armed_avoids_availability_probes(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    app, _, _, _ = make_harness(settings)
    watchdog: Watchdog = app.state.watchdog
    supervisor: Supervisor = app.state.supervisor
    probe_calls = 0
    original_probe = supervisor.has_active_non_background_work

    def counting_probe(passive: frozenset[str], *, timeout_s: float) -> bool:
        nonlocal probe_calls
        probe_calls += 1
        return original_probe(passive, timeout_s=timeout_s)

    def forbid_available(_paths: Any) -> bool:
        raise AssertionError("watchdog must not call availability checks")

    monkeypatch.setattr(supervisor, "has_active_non_background_work", counting_probe)
    monkeypatch.setitem(CATALOG, "vllm", replace(CATALOG["vllm"], available=forbid_available))

    assert await watchdog.tick() is None
    assert watchdog.status().state == "disarmed"
    assert await watchdog.probe_active_work_if_armed() is False
    assert probe_calls == 0

    watchdog.configure(
        WatchdogConfigRequest.model_validate(
            arm_payload(budget_usd=100.0, hourly_rate_usd=1.0, idle_minutes=15)
        )
    )
    assert await watchdog.tick() is None
    assert watchdog.status().state == "armed"
    assert probe_calls > 0


@pytest.mark.asyncio
async def test_mac_renews_output_custody_until_disconnected(settings: Settings) -> None:
    app, clock, _, _ = make_harness(settings)
    watchdog = app.state.watchdog
    policy = WatchdogConfigRequest(
        budget_usd=20,
        hourly_rate_usd=1,
        idle_minutes=1,
        outputs_unsettled=True,
        renew_output_hold=True,
    )
    watchdog.configure(policy)
    for _ in range(3):
        clock.advance(50)
        assert await watchdog.tick() is None
        assert watchdog.configure(policy).renew_output_hold
    clock.advance(59)
    assert await watchdog.tick() is None
    clock.advance(1)
    assert await watchdog.tick() == "idle_timeout_reached"
    assert watchdog.status().outputs_unsettled
    assert watchdog.status().renew_output_hold
    await watchdog.shutdown()


@pytest.mark.asyncio
@pytest.mark.parametrize("hold", ["keep_running_when_idle", "outputs_unsettled"])
async def test_active_work_updates_idle_age_while_policy_suppresses_stop(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, hold: str
) -> None:
    app, clock, _, _ = make_harness(settings)
    watchdog = app.state.watchdog
    active = True
    monkeypatch.setattr(watchdog, "has_active_service", lambda: active)
    policy = WatchdogConfigRequest(budget_usd=20, hourly_rate_usd=1, idle_minutes=1)
    watchdog.configure(policy.model_copy(update={hold: True}))
    clock.advance(600)
    assert await watchdog.tick() is None
    active = False
    clock.advance(5)
    assert watchdog.configure(policy).idle_seconds == 5
    assert await watchdog.tick() is None
    clock.advance(55)
    assert await watchdog.tick() == "idle_timeout_reached"
    await watchdog.shutdown()


@pytest.mark.asyncio
async def test_renewable_hold_expires_but_waits_for_active_training(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    app, clock, _, _ = make_harness(settings)
    watchdog = app.state.watchdog
    active = True
    monkeypatch.setattr(watchdog, "has_active_service", lambda: active)
    watchdog.configure(
        WatchdogConfigRequest(
            budget_usd=20,
            hourly_rate_usd=1,
            idle_minutes=1,
            outputs_unsettled=True,
            renew_output_hold=True,
        )
    )
    clock.advance(600)
    assert await watchdog.tick() is None
    active = False
    clock.advance(59)
    assert await watchdog.tick() is None
    clock.advance(1)
    assert await watchdog.tick() == "idle_timeout_reached"
    await watchdog.shutdown()


@pytest.mark.asyncio
async def test_unconfirmed_idle_stop_yields_to_a_later_hard_cap(settings: Settings) -> None:
    app, clock, _, _ = make_harness(settings)
    watchdog, supervisor = app.state.watchdog, app.state.supervisor
    watchdog.configure(
        WatchdogConfigRequest(
            budget_usd=5,
            hourly_rate_usd=2,
            spent_before_arm_usd=1,
            idle_minutes=1,
        )
    )
    try:
        clock.advance(60)
        assert await watchdog.tick() == "idle_timeout_reached"
        assert supervisor.start("cleanup-datasets", [], {}).state == "running"
        clock.advance(7200)
        with pytest.raises(WatchdogTriggered):
            watchdog.require_service_start_allowed()
        assert await watchdog.tick() == "budget_cap_reached"
        assert watchdog.status().triggered_reason == "budget_cap_reached"
        assert supervisor.state("cleanup-datasets").state == "stopped"
        with pytest.raises(WatchdogTriggered):
            supervisor.start("cleanup-datasets", [], {})
    finally:
        await watchdog.shutdown()
        supervisor.shutdown()


@pytest.mark.asyncio
async def test_slow_activity_probes_share_one_worker(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    app, _, _, _ = make_harness(settings, activity_probe_timeout_s=0.02)
    watchdog = app.state.watchdog
    release = threading.Event()
    count = 0

    def probe() -> bool:
        nonlocal count
        count += 1
        release.wait(timeout=3)
        return False

    monkeypatch.setattr(watchdog, "has_active_service", probe)
    watchdog.configure(WatchdogConfigRequest(budget_usd=20, hourly_rate_usd=1), active=False)
    try:
        for _ in range(3):
            assert await watchdog.tick() is None
        assert count == 1
    finally:
        release.set()
        await watchdog.shutdown()


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "first_reply",
    [
        httpx.Response(200, json={"id": POD_ID, "status": "RUNNING"}),
        httpx.Response(200, json={"id": "other-pod", "status": "EXITED"}),
        httpx.Response(200, json={"status": "EXITED"}),
        httpx.Response(200, content=b""),
        httpx.Response(204),
    ],
)
async def test_provider_confirmation_identifies_the_exited_pod(
    settings: Settings, first_reply: httpx.Response
) -> None:
    app, clock, seen, _ = make_harness(
        settings,
        responses=[first_reply, httpx.Response(200, json={"id": POD_ID, "status": "EXITED"})],
        use_real_sleep=True,
        retry_delays_s=(0.05,),
    )
    watchdog = app.state.watchdog
    watchdog.configure(
        WatchdogConfigRequest.model_validate(arm_payload(budget_usd=5, spent_before_arm_usd=5))
    )
    try:
        assert await watchdog.tick() == "budget_cap_reached"
        assert not watchdog.status().stop_confirmed
        clock.advance(3600)
        assert watchdog.status().estimated_spent_usd == 7
        await asyncio.wait_for(watchdog._stop_task, timeout=2)
        assert watchdog.status().stop_confirmed
        clock.advance(3600)
        assert watchdog.status().estimated_spent_usd == 7
        assert [request.method for request in seen] == ["POST", "POST"]
    finally:
        await watchdog.shutdown()


@pytest.mark.asyncio
async def test_conflict_readback_confirms_an_already_stopped_pod(settings: Settings) -> None:
    app, _, seen, _ = make_harness(
        settings,
        responses=[
            httpx.Response(409),
            httpx.Response(200, json={"id": POD_ID, "status": "EXITED"}),
        ],
    )
    watchdog = app.state.watchdog
    watchdog.configure(
        WatchdogConfigRequest.model_validate(arm_payload(budget_usd=5, spent_before_arm_usd=5))
    )
    try:
        assert await watchdog.tick() == "budget_cap_reached"
        assert watchdog.status().stop_confirmed
        assert [(req.method, req.url.path) for req in seen] == [
            ("POST", f"/v2/pods/{POD_ID}/action"),
            ("GET", f"/v2/pods/{POD_ID}"),
        ]
    finally:
        await watchdog.shutdown()


@pytest.mark.asyncio
@pytest.mark.parametrize("service", ["pull-dataset", "upscale-media"])
async def test_cap_during_preparation_rejects_spawn_and_restores_input_stage(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, service: str
) -> None:
    app, clock, _, _ = make_harness(settings, shutdown_grace_s=0.05)
    watchdog, supervisor = app.state.watchdog, app.state.supervisor
    stage = settings.paths.uploads / "ready"
    stage.mkdir(parents=True)
    (stage / "metadata.jsonl").write_text("{}\n")
    (stage / "media.png").write_bytes(b"original")
    args = {"local_name": "ready", "only_metadata": True}
    gpus: list[int] = []
    if service == "upscale-media":
        (stage / "metadata.jsonl").unlink()
        args = {"run_id": "watchdog-upscale", "upload": "ready"}
        gpus = [0]
    prepared = threading.Event()
    release = threading.Event()
    spec = CATALOG[service]

    def paused_prepare(params: Any, paths: Paths) -> None:
        spec.prepare(params, paths)
        prepared.set()
        assert release.wait(timeout=5)

    monkeypatch.setitem(CATALOG, service, replace(spec, prepare=paused_prepare))
    watchdog.configure(
        WatchdogConfigRequest(budget_usd=2, hourly_rate_usd=2, spent_before_arm_usd=1)
    )
    pending = asyncio.create_task(asyncio.to_thread(supervisor.start, service, gpus, args))
    try:
        assert await asyncio.to_thread(prepared.wait, 2)
        clock.advance(1800)
        assert await watchdog.tick() == "budget_cap_reached"
        release.set()
        with pytest.raises(WatchdogTriggered):
            await pending
        assert supervisor.state(service).pid is None
        assert (stage / "media.png").read_bytes() == b"original"
        assert sorted(path.name for path in stage.iterdir()) == (
            ["media.png", "metadata.jsonl"] if service == "pull-dataset" else ["media.png"]
        )
        assert not settings.paths.run_dir("watchdog-upscale").exists()
        watchdog.configure(WatchdogConfigRequest(budget_usd=4, hourly_rate_usd=2))
        assert supervisor.start(service, gpus, args).state == "running"
    finally:
        release.set()
        await watchdog.shutdown()
        supervisor.shutdown()


def test_rejected_repeat_preserves_existing_run_record_and_log(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    app, clock, _, _ = make_harness(settings)
    watchdog, supervisor = app.state.watchdog, app.state.supervisor
    run = run_config(settings)
    run_dir = settings.paths.run_dir(run["run_id"])
    run_dir.mkdir()
    originals = {
        "run.json": b"{}",
        "run-state.json": b'{"state":"stopped"}',
        "trainer.log": b"previous job",
    }
    for name, contents in originals.items():
        (run_dir / name).write_bytes(contents)
    spec = CATALOG["trainer-aitoolkit"]

    def expire_after_preparing(params: Any, paths: Paths) -> None:
        spec.prepare(params, paths)
        clock.advance(3600)

    monkeypatch.setitem(CATALOG, spec.name, replace(spec, prepare=expire_after_preparing))
    watchdog.configure(WatchdogConfigRequest(budget_usd=1, hourly_rate_usd=1))
    with pytest.raises(WatchdogTriggered):
        supervisor.start(spec.name, [0], run)
    for name, contents in originals.items():
        assert (run_dir / name).read_bytes() == contents


@pytest.mark.asyncio
async def test_delayed_shutdown_spares_work_authorized_by_rearm(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    app, _, _, _ = make_harness(settings, shutdown_grace_s=0.05)
    watchdog, supervisor = app.state.watchdog, app.state.supervisor
    original_shutdown = supervisor.shutdown
    release, finished = threading.Event(), threading.Event()

    def delayed_shutdown(grace: float, *, still_required: Any) -> None:
        try:
            assert release.wait(timeout=5)
            original_shutdown(grace, still_required=still_required)
        finally:
            finished.set()

    monkeypatch.setattr(supervisor, "shutdown", delayed_shutdown)
    watchdog.configure(
        WatchdogConfigRequest(budget_usd=1, hourly_rate_usd=1, spent_before_arm_usd=1)
    )
    try:
        assert await watchdog.tick() == "budget_cap_reached"
        assert watchdog.configure(WatchdogConfigRequest(budget_usd=2, hourly_rate_usd=1)).armed
        assert supervisor.start("cleanup-datasets", [], {}).state == "running"
        release.set()
        assert await asyncio.to_thread(finished.wait, 2)
        assert supervisor.state("cleanup-datasets").state == "running"
    finally:
        release.set()
        await watchdog.shutdown()
        original_shutdown()


def put_budget(client: TestClient, rental: float, **fields: Any) -> dict[str, Any]:
    response = client.put("/watchdog", json={"budget_usd": rental, "hourly_rate_usd": 1, **fields})
    assert response.status_code == 200
    return response.json()


def assert_watchdog_budget(state: dict[str, Any], rental: float, run_stop: float | None) -> None:
    assert state["rental_budget_usd"] == rental
    assert state["run_stop_at_usd"] == run_stop
    assert state["budget_usd"] == (min(rental, run_stop) if run_stop is not None else rental)
    assert state["remaining_usd"] == max(0, state["budget_usd"] - state["estimated_spent_usd"])


def test_operator_rental_cap_survives_stale_native_sync_and_equal_run_completion(
    settings: Settings,
) -> None:
    app, _, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        assert client.get("/health").json()["watchdog_scoped_budgets"] is True
        assert_watchdog_budget(put_budget(client, 10, run_stop_at_usd=2), 10, 2)
        last_seen_by_mac = client.get("/watchdog").json()
        assert_watchdog_budget(put_budget(client, 2), 2, 2)
        stale_rental = last_seen_by_mac["rental_budget_usd"]
        assert_watchdog_budget(put_budget(client, stale_rental, run_stop_at_usd=None), 2, None)
        assert_watchdog_budget(put_budget(client, stale_rental, run_stop_at_usd=3), 2, 3)
        assert_watchdog_budget(put_budget(client, stale_rental, run_stop_at_usd=None), 2, None)
        assert_watchdog_budget(client.get("/watchdog").json(), 2, None)
        assert_watchdog_budget(
            put_budget(client, 10, run_stop_at_usd=None, allow_rental_budget_increase=True),
            10,
            None,
        )


def test_adopting_client_preserves_unowned_run_ceiling_and_operator_rental_cap(
    settings: Settings,
) -> None:
    app, _, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        assert_watchdog_budget(put_budget(client, 10, run_stop_at_usd=1), 10, 1)
        assert_watchdog_budget(put_budget(client, 2), 2, 1)
        assert_watchdog_budget(put_budget(client, 10, allow_rental_budget_increase=False), 2, 1)
        assert_watchdog_budget(put_budget(client, 5, allow_rental_budget_increase=True), 5, 1)
        assert_watchdog_budget(put_budget(client, 5, run_stop_at_usd=None), 5, None)


def test_delayed_clear_cannot_release_a_different_runs_equal_ceiling(settings: Settings) -> None:
    app, _, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        first_id = "training.A-1"
        next_id = "training_B-2"
        owned = put_budget(client, 10, run_stop_at_usd=1, run_budget_id=first_id)
        stale_clear = {"run_stop_at_usd": None, "run_budget_id": owned["run_budget_id"]}
        switched = put_budget(
            client, 10, run_stop_at_usd=1, run_budget_id=next_id, expected_run_budget_id=first_id
        )
        assert switched["run_budget_id"] == next_id
        operator = put_budget(client, 2)
        assert_watchdog_budget(operator, 2, 1)
        assert operator["run_budget_id"] == next_id
        adopted = put_budget(client, 10, allow_rental_budget_increase=False, outputs_unsettled=True)
        assert adopted["run_budget_id"] == next_id
        assert_watchdog_budget(adopted, 2, 1)
        ignored = put_budget(
            client, 50, **stale_clear, allow_rental_budget_increase=True, idle_minutes=1
        )
        assert ignored == adopted == client.get("/watchdog").json()
        cleared = put_budget(client, 2, run_stop_at_usd=None, run_budget_id=next_id)
        assert_watchdog_budget(cleared, 2, None)
        assert cleared["run_budget_id"] is None

        put_budget(client, 2, run_stop_at_usd=1, run_budget_id=first_id)
        own_clear = put_budget(client, 2, **stale_clear)
        assert_watchdog_budget(own_clear, 2, None)
        assert own_clear["run_budget_id"] is None
        put_budget(client, 2, run_stop_at_usd=1, run_budget_id=next_id)
        direct_clear = put_budget(client, 2, run_stop_at_usd=None)
        assert direct_clear["run_budget_id"] is None
        assert_watchdog_budget(direct_clear, 2, None)


def test_queued_and_later_heartbeats_cannot_replace_a_different_active_run(
    settings: Settings,
) -> None:
    app, _, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        first = put_budget(
            client, 10, run_stop_at_usd=5, run_budget_id="run-A", expected_run_budget_id=None
        )
        queued = {"run_stop_at_usd": 5, "run_budget_id": first["run_budget_id"]}
        admitted = put_budget(
            client,
            10,
            run_stop_at_usd=1,
            run_budget_id="run-B",
            expected_run_budget_id="run-A",
            idle_minutes=8,
            outputs_unsettled=True,
        )
        assert_watchdog_budget(admitted, 10, 1)
        assert admitted["run_budget_id"] == "run-B"
        assert put_budget(client, 40, **queued, allow_rental_budget_increase=True) == admitted

        observed = client.get("/watchdog").json()
        assert observed == admitted
        assert put_budget(client, 10, run_stop_at_usd=5, run_budget_id="run-A") == observed
        assert put_budget(client, 10, **queued, expected_run_budget_id="run-A") == observed
        assert put_budget(client, 10, **queued, expected_run_budget_id=None) == observed
        assert (
            put_budget(client, 10, run_stop_at_usd=None, expected_run_budget_id="run-A") == observed
        )
        current = put_budget(client, 10, run_stop_at_usd=1.5, run_budget_id="run-B")
        assert_watchdog_budget(current, 10, 1.5)
        assert current["run_budget_id"] == "run-B"


def test_named_claim_of_anonymous_active_scope_requires_explicit_null_expectation(
    settings: Settings,
) -> None:
    app, _, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        anonymous = put_budget(client, 10, run_stop_at_usd=1)
        assert anonymous["run_budget_id"] is None
        assert put_budget(client, 10, run_stop_at_usd=5, run_budget_id="run-B") == anonymous
        named = put_budget(
            client, 10, run_stop_at_usd=5, run_budget_id="run-B", expected_run_budget_id=None
        )
        assert named["run_budget_id"] == "run-B"
        assert_watchdog_budget(named, 10, 5)
        assert put_budget(client, 10, run_stop_at_usd=6) == named
        operator = put_budget(client, 2)
        assert operator["run_budget_id"] == "run-B"
        assert_watchdog_budget(operator, 2, 5)


@pytest.mark.parametrize("field", ["run_budget_id", "expected_run_budget_id"])
@pytest.mark.parametrize("run_id", [".begins-with-dot", "a" * 65, "run name"])
def test_run_budget_id_uses_the_training_run_id_syntax(
    settings: Settings, field: str, run_id: str
) -> None:
    app, _, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        response = client.put(
            "/watchdog",
            json={
                "budget_usd": 10,
                "hourly_rate_usd": 1,
                "run_stop_at_usd": 1,
                field: run_id,
            },
        )
        assert response.status_code == 422
        assert client.get("/watchdog").json()["budget_usd"] is None


def test_run_cap_clears_to_authorized_rental_and_both_raises_preserve_other_limit(
    settings: Settings,
) -> None:
    app, _, _, _ = make_harness(settings)
    with TestClient(app, headers=AUTH) as client:
        assert_watchdog_budget(put_budget(client, 10, run_stop_at_usd=3), 10, 3)
        assert_watchdog_budget(put_budget(client, 10, run_stop_at_usd=None), 10, None)
        assert_watchdog_budget(put_budget(client, 10, run_stop_at_usd=3), 10, 3)
        assert_watchdog_budget(put_budget(client, 2), 2, 3)
        assert_watchdog_budget(put_budget(client, 10, run_stop_at_usd=4), 2, 4)
        assert_watchdog_budget(put_budget(client, 15), 15, 4)
        assert_watchdog_budget(
            put_budget(client, 20, run_stop_at_usd=4, allow_rental_budget_increase=True), 20, 4
        )
        disarmed = client.delete("/watchdog").json()
        assert disarmed["rental_budget_usd"] is None
        assert disarmed["run_stop_at_usd"] is None
        assert disarmed["run_budget_id"] is None
        assert disarmed["budget_usd"] is None
        assert_watchdog_budget(put_budget(client, 9), 9, None)


@pytest.mark.asyncio
async def test_trigger_and_rearm_use_effective_cap_across_scoped_and_operator_updates(
    settings: Settings,
) -> None:
    app, clock, _, _ = make_harness(settings)
    watchdog = app.state.watchdog
    watchdog.configure(WatchdogConfigRequest(budget_usd=10, run_stop_at_usd=2, hourly_rate_usd=1))
    clock.advance(7200)
    try:
        assert await watchdog.tick() == "budget_cap_reached"
        raised_rental = watchdog.configure(WatchdogConfigRequest(budget_usd=15, hourly_rate_usd=1))
        assert raised_rental.state == "triggered"
        assert (raised_rental.budget_usd, raised_rental.rental_budget_usd) == (2, 15)
        raised_run = watchdog.configure(
            WatchdogConfigRequest(budget_usd=15, run_stop_at_usd=4, hourly_rate_usd=1)
        )
        assert raised_run.state == "armed" and raised_run.remaining_usd == 2
        watchdog.configure(WatchdogConfigRequest(budget_usd=2, hourly_rate_usd=1))
        assert await watchdog.tick() == "budget_cap_reached"
        stale = watchdog.configure(
            WatchdogConfigRequest(budget_usd=15, run_stop_at_usd=None, hourly_rate_usd=1)
        )
        assert stale.state == "triggered"
        assert stale.budget_usd == 2 and stale.rental_budget_usd == 2
        with pytest.raises(WatchdogTriggered):
            watchdog.require_service_start_allowed()
    finally:
        await watchdog.shutdown()
