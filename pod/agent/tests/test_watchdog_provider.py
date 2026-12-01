from __future__ import annotations

import asyncio
import inspect
import json
import logging
from pathlib import Path

import httpx
import pytest
from conftest import AUTH, TOKEN
from fastapi.testclient import TestClient
from logfire.testing import CaptureLogfire
from watchdog_fixtures import (
    POD_ENV_RUNPOD_KEY,
    POD_ID,
    SECRET_RUNPOD_KEY,
    FakeClock,
    arm_payload,
    arm_request,
    make_harness,
    run_config,
)

from podagent import telemetry
from podagent.app import create_app
from podagent.catalog import CATALOG, parse_params
from podagent.errors import WatchdogStopping
from podagent.gpus import FakeBackend
from podagent.settings import Settings, load_settings
from podagent.supervisor import Supervisor, child_env
from podagent.watchdog import (
    Watchdog,
    WatchdogConfigRequest,
    WatchdogOptions,
    default_runpod_stop_url,
    validate_stop_url,
)

pytestmark = pytest.mark.usefixtures("tensorboard_port")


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
            arm_request(budget_usd=1.0, spent_before_arm_usd=1.0, hourly_rate_usd=2.0)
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

    async def wait_for_retry(_: float) -> None:
        await retry_gate.wait()

    app, _, seen, delays = make_harness(
        settings,
        responses=[
            RuntimeError(f"unexpected transport failure {SECRET_RUNPOD_KEY}"),
            httpx.Response(200, json={"id": POD_ID, "status": "EXITED"}),
        ],
        retry_delays_s=(2.0, 5.0),
        sleep=wait_for_retry,
    )
    watchdog: Watchdog = app.state.watchdog
    try:
        watchdog.configure(arm_request(budget_usd=1.0, spent_before_arm_usd=1.0))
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

    async def blocking_sleep(_: float) -> None:
        started_sleep.set()
        await release_sleep.wait()

    app, _, seen, _ = make_harness(
        settings,
        responses=[httpx.Response(401, text=f"unauthorized bearer {SECRET_RUNPOD_KEY}")],
        retry_delays_s=(2.0, 5.0),
        sleep=blocking_sleep,
    )
    watchdog: Watchdog = app.state.watchdog
    try:
        watchdog.configure(arm_request(budget_usd=1.0, spent_before_arm_usd=1.0))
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

    async def blocking_sleep(_: float) -> None:
        started_sleep.set()
        await release_sleep.wait()

    app, _, seen, _ = make_harness(
        settings,
        responses=[httpx.Response(302, headers={"Location": "https://evil.example/steal"})],
        retry_delays_s=(2.0,),
        sleep=blocking_sleep,
    )
    watchdog: Watchdog = app.state.watchdog
    try:
        watchdog.configure(arm_request(budget_usd=1.0, spent_before_arm_usd=1.0))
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
        watchdog.configure(arm_request(budget_usd=1.0, spent_before_arm_usd=1.0))

        tick_task = asyncio.create_task(watchdog.tick())
        await in_http.wait()
        assert watchdog.status().state == "stopping"

        with pytest.raises(WatchdogStopping):
            watchdog.configure(arm_request(budget_usd=20.0))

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


@pytest.mark.asyncio
async def test_disarm_before_the_stop_task_begins_releases_the_budget_monitor(
    settings: Settings,
) -> None:
    app, _, seen, _ = make_harness(settings)
    watchdog = app.state.watchdog
    at_cap = arm_request(budget_usd=1, spent_before_arm_usd=1)
    watchdog.configure(at_cap)
    tick = asyncio.create_task(watchdog.tick())
    # The tick queues its stop task. This callback then disarms it before that task gets an event-loop turn.
    asyncio.get_running_loop().call_soon(watchdog.disarm)
    try:
        assert await asyncio.wait_for(tick, timeout=1) == "budget_cap_reached"
        assert not seen
        watchdog.configure(at_cap)
        assert await watchdog.tick() == "budget_cap_reached"
        assert watchdog.status().stop_confirmed and len(seen) == 1
    finally:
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

    req_model = arm_request()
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
        armed = watchdog.configure(arm_request(budget_usd=1.0, spent_before_arm_usd=1.0))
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
        sleep=asyncio.sleep,
        retry_delays_s=(0.05,),
    )
    watchdog = app.state.watchdog
    watchdog.configure(arm_request(budget_usd=5, spent_before_arm_usd=5))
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
    watchdog.configure(arm_request(budget_usd=5, spent_before_arm_usd=5))
    try:
        assert await watchdog.tick() == "budget_cap_reached"
        assert watchdog.status().stop_confirmed
        assert [(req.method, req.url.path) for req in seen] == [
            ("POST", f"/v2/pods/{POD_ID}/action"),
            ("GET", f"/v2/pods/{POD_ID}"),
        ]
    finally:
        await watchdog.shutdown()
