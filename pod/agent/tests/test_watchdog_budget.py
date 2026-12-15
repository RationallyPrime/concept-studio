from __future__ import annotations

import asyncio
import json
import threading
from dataclasses import replace
from typing import Any

import httpx
import pytest
from conftest import AUTH
from fastapi.testclient import TestClient
from watchdog_fixtures import (
    POD_ID,
    SECRET_RUNPOD_KEY,
    arm_payload,
    arm_request,
    make_harness,
    observe_trigger,
    run_config,
)

from podagent.catalog import CATALOG
from podagent.errors import WatchdogTriggered
from podagent.settings import Paths, Settings
from podagent.supervisor import Supervisor
from podagent.watchdog import (
    Watchdog,
    WatchdogConfigRequest,
)

pytestmark = pytest.mark.usefixtures("tensorboard_port", "simulated_services")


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
            arm_request(
                budget_usd=5.0,
                spent_before_arm_usd=4.0,
                hourly_rate_usd=2.0,
                keep_running_when_idle=True,
                outputs_unsettled=True,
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
        assert str(req.url) == f"https://api.runpod.io/v2/pods/{POD_ID}/action"
        assert req.headers["authorization"] == f"Bearer {SECRET_RUNPOD_KEY}"
        assert json.loads(req.content) == {"action": "stop"}
    finally:
        supervisor.shutdown()


@pytest.mark.asyncio
async def test_live_updates_preserve_monotonic_spend_idle_and_key(settings: Settings) -> None:
    app, clock, _, _ = make_harness(settings)
    watchdog: Watchdog = app.state.watchdog

    watchdog.configure(
        arm_request(
            budget_usd=10.0,
            spent_before_arm_usd=1.0,
            hourly_rate_usd=2.0,
            idle_minutes=15,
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


def test_rearm_after_trigger_preserves_monotonic_spend(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    app, _, seen, _ = make_harness(
        settings,
        responses=[httpx.Response(401, json={"detail": "bad key"})],
        retry_delays_s=(60.0,),
        sleep=asyncio.sleep,
    )
    triggered = observe_trigger(app, monkeypatch)
    with TestClient(app, headers=AUTH) as client:
        client.put("/watchdog", json=arm_payload(budget_usd=3.0, spent_before_arm_usd=3.0))
        assert triggered.wait(timeout=5)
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
            arm_request(budget_usd=2.0, spent_before_arm_usd=1.0, hourly_rate_usd=2.0),
            active=False,
        )
        clock.advance(1200.0)
        assert await watchdog.tick() is None
        assert seen == []

        clock.advance(700.0)
        assert await watchdog.tick() == "budget_cap_reached"
        # The provider already answered while shutdown was still blocked on this lock.
        assert blocker.is_alive()
        assert len(seen) == 1
        assert watchdog.status(active=False).stop_confirmed is True
    finally:
        release_lock.set()
        blocker.join(timeout=2.0)
        await watchdog.shutdown()


def test_service_start_rejected_after_budget_cap_until_disarm_or_valid_rearm(
    settings: Settings,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    app, clock, _, _ = make_harness(settings)
    triggered = observe_trigger(app, monkeypatch)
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
        assert triggered.wait(timeout=5)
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


def test_concurrent_service_start_race_blocked_under_supervisor_lock(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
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

    monkeypatch.setattr(supervisor, "_inventory", delayed_inventory)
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
