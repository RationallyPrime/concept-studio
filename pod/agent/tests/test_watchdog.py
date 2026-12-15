from __future__ import annotations

import json
import threading
from dataclasses import replace
from typing import Any

import pytest
from conftest import AUTH
from fastapi.testclient import TestClient
from watchdog_fixtures import (
    SECRET_RUNPOD_KEY,
    arm_payload,
    arm_request,
    make_harness,
    observe_trigger,
    run_config,
)

from podagent.auth import TENSORBOARD_COOKIE
from podagent.catalog import CATALOG
from podagent.settings import Settings
from podagent.supervisor import Supervisor
from podagent.watchdog import (
    Watchdog,
    WatchdogConfigRequest,
)

pytestmark = pytest.mark.usefixtures("tensorboard_port", "simulated_services")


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
async def test_idle_timeout_ignores_passive_tensorboard_and_vllm(settings: Settings) -> None:
    app, clock, seen, _ = make_harness(settings)
    watchdog: Watchdog = app.state.watchdog
    supervisor: Supervisor = app.state.supervisor
    try:
        supervisor.start("tensorboard", [], {})
        supervisor.start("vllm", [0], {"model": "org/fake-vl-model"})
        watchdog.configure(arm_request(budget_usd=100.0, hourly_rate_usd=1.0, idle_minutes=10))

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
        watchdog.configure(arm_request(budget_usd=100.0, hourly_rate_usd=1.0, idle_minutes=5))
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
        arm_request(
            budget_usd=100.0,
            hourly_rate_usd=1.0,
            idle_minutes=5,
            outputs_unsettled=True,
        )
    )
    clock.advance(600.0)
    assert await watchdog.tick() is None
    assert watchdog.status().state == "armed"
    assert watchdog.status().idle_seconds == pytest.approx(600.0)
    assert watchdog.status().outputs_unsettled and not watchdog.status().renew_output_hold
    assert seen == []

    watchdog.configure(
        arm_request(
            budget_usd=100.0,
            hourly_rate_usd=1.0,
            idle_minutes=5,
            outputs_unsettled=False,
            keep_running_when_idle=True,
        )
    )
    assert await watchdog.tick() is None
    assert seen == []

    watchdog.configure(
        arm_request(
            budget_usd=100.0,
            hourly_rate_usd=1.0,
            idle_minutes=5,
            outputs_unsettled=False,
            keep_running_when_idle=False,
        )
    )
    assert await watchdog.tick() == "idle_timeout_reached"
    assert len(seen) == 1


def test_background_loop_triggers_automatically_in_lifespan(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    app, _, seen, _ = make_harness(settings)
    triggered = observe_trigger(app, monkeypatch)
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

        assert triggered.wait(timeout=5)
        final = client.get("/watchdog").json()
        assert final["state"] == "triggered"
        assert final["triggered_reason"] == "budget_cap_reached"
        assert final["stop_attempt_error"] is None
        assert client.get("/services/trainer-aitoolkit").json()["state"] == "stopped"
        assert len(seen) == 1
        assert json.loads(seen[0].content) == {"action": "stop"}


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

    watchdog.configure(arm_request(budget_usd=100.0, hourly_rate_usd=1.0, idle_minutes=15))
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
