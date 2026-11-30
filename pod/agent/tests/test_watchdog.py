from __future__ import annotations

import asyncio
import json
import logging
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
from podagent.gpus import FakeBackend
from podagent.settings import Paths, Settings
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
    retry_delays_s: tuple[float, ...] = (0.0, 0.0, 0.0),
    fake: bool = True,
) -> tuple[Any, FakeClock, list[httpx.Request], list[float]]:
    clock = FakeClock()
    seen: list[httpx.Request] = []
    delays: list[float] = []
    queue = list(responses or [httpx.Response(200, json={"status": "EXITED"})])

    async def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        outcome = queue.pop(0) if len(queue) > 1 else queue[0]
        if isinstance(outcome, Exception):
            raise outcome
        return outcome

    async def fake_sleep(seconds: float) -> None:
        delays.append(seconds)

    effective_settings = settings if fake else replace(settings, fake_gpus=None)
    options = WatchdogOptions(
        monotonic=clock.monotonic,
        now_utc=clock.now_utc,
        check_interval_s=check_interval_s,
        shutdown_grace_s=1.0,
        retry_delays_s=retry_delays_s,
        sleep=fake_sleep,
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
        assert body["triggered_reason"] is None
        assert body["triggered_at"] is None
        assert body["stop_attempt_error"] is None

        armed = client.put("/watchdog", json=arm_payload())
        assert armed.status_code == 200
        assert armed.json()["armed"] is True
        assert armed.json()["can_self_stop_pod"] is True
        assert SECRET_RUNPOD_KEY not in armed.text

        disarmed = client.delete("/watchdog")
        assert disarmed.status_code == 200
        assert disarmed.json()["armed"] is False
        assert disarmed.json()["state"] == "disarmed"
        assert disarmed.json()["can_self_stop_pod"] is False
        assert app.state.watchdog._runpod_api_key is None

        client.put("/watchdog", json=arm_payload())
        via_put = client.put("/watchdog", json={"enabled": False})
        assert via_put.status_code == 200
        assert via_put.json()["state"] == "disarmed"
        assert app.state.watchdog._runpod_api_key is None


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
async def test_stop_retries_transient_errors_and_succeeds(settings: Settings) -> None:
    app, _, seen, delays = make_harness(
        settings,
        responses=[
            httpx.ConnectError("transient network glitch"),
            httpx.Response(503, json={"detail": "temporarily unavailable"}),
            httpx.Response(429, json={"message": "rate limited"}),
            httpx.Response(200, json={"status": "EXITED"}),
        ],
        retry_delays_s=(1.0, 2.0, 4.0),
    )
    watchdog: Watchdog = app.state.watchdog
    watchdog.configure(
        WatchdogConfigRequest.model_validate(arm_payload(budget_usd=1.0, spent_before_arm_usd=1.0))
    )
    assert await watchdog.tick() == "budget_cap_reached"
    assert len(seen) == 4
    assert delays == [1.0, 2.0, 4.0]
    assert watchdog.status().state == "triggered"
    assert watchdog.status().stop_attempt_error is None


@pytest.mark.asyncio
async def test_stop_retries_exhaust_bounded_backoff_and_record_error(settings: Settings) -> None:
    app, _, seen, delays = make_harness(
        settings,
        responses=[httpx.Response(503, json={"detail": f"overloaded {SECRET_RUNPOD_KEY}"})],
        retry_delays_s=(1.0, 2.0, 4.0),
    )
    watchdog: Watchdog = app.state.watchdog
    watchdog.configure(
        WatchdogConfigRequest.model_validate(arm_payload(budget_usd=1.0, spent_before_arm_usd=1.0))
    )
    assert await watchdog.tick() == "budget_cap_reached"
    assert len(seen) == 4
    assert delays == [1.0, 2.0, 4.0]
    status = watchdog.status()
    assert status.state == "triggered"
    assert status.stop_attempt_error is not None
    assert "503" in status.stop_attempt_error
    assert SECRET_RUNPOD_KEY not in status.stop_attempt_error


@pytest.mark.asyncio
async def test_stop_failure_does_not_retry_auth_error_and_scrubs_secret(
    settings: Settings, caplog: pytest.LogCaptureFixture
) -> None:
    app, _, seen, delays = make_harness(
        settings,
        responses=[httpx.Response(401, text=f"unauthorized bearer {SECRET_RUNPOD_KEY}")],
        retry_delays_s=(1.0, 2.0, 4.0),
    )
    watchdog: Watchdog = app.state.watchdog
    watchdog.configure(
        WatchdogConfigRequest.model_validate(arm_payload(budget_usd=1.0, spent_before_arm_usd=1.0))
    )
    with caplog.at_level(logging.INFO, logger="podagent"):
        assert await watchdog.tick() == "budget_cap_reached"

    assert len(seen) == 1
    assert delays == []
    status = watchdog.status()
    assert status.state == "triggered"
    assert status.stop_attempt_error is not None
    assert "401" in status.stop_attempt_error
    assert SECRET_RUNPOD_KEY not in status.stop_attempt_error
    assert "***" in status.stop_attempt_error
    assert SECRET_RUNPOD_KEY not in caplog.text


@pytest.mark.asyncio
async def test_stop_does_not_follow_redirects_and_records_error(settings: Settings) -> None:
    app, _, seen, delays = make_harness(
        settings,
        responses=[httpx.Response(302, headers={"Location": "https://evil.example/steal"})],
        retry_delays_s=(1.0,),
    )
    watchdog: Watchdog = app.state.watchdog
    watchdog.configure(
        WatchdogConfigRequest.model_validate(arm_payload(budget_usd=1.0, spent_before_arm_usd=1.0))
    )
    assert await watchdog.tick() == "budget_cap_reached"
    assert len(seen) == 1
    assert delays == []
    assert watchdog.status().stop_attempt_error is not None
    assert "302" in watchdog.status().stop_attempt_error


@pytest.mark.asyncio
async def test_disarm_during_stopping_cancels_retries_and_returns_409_on_put(
    settings: Settings,
) -> None:
    started_sleep = asyncio.Event()
    release_sleep = asyncio.Event()
    seen: list[httpx.Request] = []
    clock = FakeClock()

    async def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(503, json={"detail": "busy"})

    async def blocking_sleep(_: float) -> None:
        started_sleep.set()
        await release_sleep.wait()

    options = WatchdogOptions(
        monotonic=clock.monotonic,
        now_utc=clock.now_utc,
        check_interval_s=3600.0,
        shutdown_grace_s=1.0,
        retry_delays_s=(1.0, 2.0),
        sleep=blocking_sleep,
        http_transport=httpx.MockTransport(handler),
    )
    app = create_app(settings, FakeBackend(2), watchdog_options=options)
    watchdog: Watchdog = app.state.watchdog
    watchdog.configure(
        WatchdogConfigRequest.model_validate(arm_payload(budget_usd=1.0, spent_before_arm_usd=1.0))
    )

    task = asyncio.create_task(watchdog.tick())
    await started_sleep.wait()
    assert watchdog.status().state == "stopping"

    from podagent.errors import WatchdogStopping

    with pytest.raises(WatchdogStopping):
        watchdog.configure(WatchdogConfigRequest.model_validate(arm_payload(budget_usd=20.0)))

    disarmed = watchdog.disarm()
    assert disarmed.state == "disarmed"
    assert watchdog._runpod_api_key is None

    release_sleep.set()
    await task
    assert len(seen) == 1
    assert watchdog.status().state == "disarmed"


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
def test_ssrf_stop_urls_rejected_in_production_mode(settings: Settings, bad_url: str) -> None:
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
    app, _, _, _ = make_harness(
        settings,
        responses=[httpx.Response(401, json={"detail": "bad key"})],
    )
    with TestClient(app, headers=AUTH) as client:
        client.put("/watchdog", json=arm_payload(budget_usd=3.0, spent_before_arm_usd=3.0))
        deadline = time.monotonic() + 5.0
        while (
            client.get("/watchdog").json()["state"] != "triggered" and time.monotonic() < deadline
        ):
            time.sleep(0.02)
        assert client.get("/watchdog").json()["state"] == "triggered"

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
