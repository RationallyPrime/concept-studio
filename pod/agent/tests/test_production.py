"""CPU evidence for the combined image's charged handoff and retained results."""

from __future__ import annotations

import hashlib
import sys
from dataclasses import replace
from pathlib import Path

import pytest
from conftest import AUTH
from fastapi.testclient import TestClient
from watchdog_fixtures import POD_ID, arm_payload, arm_request, make_harness, run_config

from podagent import production, supervisor
from podagent.catalog import CATALOG
from podagent.errors import GpuBusy
from podagent.settings import Settings
from podagent.watchdog import Watchdog

pytestmark = pytest.mark.usefixtures("simulated_services")

JOB = "9AF6A321-06DF-4A87-9371-7AA58D34F21D"


def test_failed_render_start_keeps_same_budget_and_previous_checkpoint(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    app, clock, stopped, _ = make_harness(settings)
    previous = settings.paths.run_dir("previous") / "output/step10.safetensors"
    previous.parent.mkdir(parents=True)
    previous.write_bytes(b"checkpoint")
    with TestClient(app, headers=AUTH) as client:
        body = {"params": {"run_id": JOB}, "gpus": [0]}
        assert client.post("/services/comfy/start", json=body).status_code == 409
        armed = client.put(
            "/watchdog", json=arm_payload(run_stop_at_usd=5, run_budget_id=JOB)
        ).json()
        clock.advance(18)
        monkeypatch.setitem(
            CATALOG, "comfy", replace(CATALOG["comfy"], argv=lambda *_: ["/no/such/comfy-launcher"])
        )
        refused = client.post("/services/comfy/start", json=body)
        assert refused.status_code == 500 and refused.json()["error"]["code"] == "spawn_failed"
        assert client.get("/services/comfy").json()["run_id"] is None
        after = client.get("/watchdog").json()
        for key in (
            "budget_usd",
            "rental_budget_usd",
            "run_stop_at_usd",
            "run_budget_id",
            "pod_id",
        ):
            assert after[key] == armed[key]
        assert after["armed"] and after["can_self_stop_pod"]
        assert after["estimated_spent_usd"] == pytest.approx(0.01)
        assert not stopped
        assert client.get("/runs/previous/files/step10.safetensors").content == b"checkpoint"


@pytest.mark.asyncio
@pytest.mark.parametrize("expire_cap", [False, True])
async def test_render_preparation_queue_and_idle_or_cap_stop(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, expire_cap: bool
) -> None:
    app, clock, seen, _ = make_harness(settings)
    guard: Watchdog = app.state.watchdog
    sup: supervisor.Supervisor = app.state.supervisor
    busy = None
    monkeypatch.setattr(production, "queue_busy", lambda: busy)
    guard.configure(
        arm_request(
            budget_usd=10, hourly_rate_usd=3.6, idle_minutes=1, run_stop_at_usd=1, run_budget_id=JOB
        )
    )
    try:
        assert sup.start("comfy", [0], {"run_id": JOB}).activity == "preparing"
        for response, reported in [(None, "preparing"), (True, "busy"), (None, "unknown")]:
            busy = response
            clock.advance(61)
            assert await guard.tick() is None
            assert sup.state("comfy").activity == reported
            with pytest.raises(GpuBusy):
                sup.stop("comfy")
        if expire_cap:
            clock.advance(1000)
            assert await guard.tick() == "budget_cap_reached"
        else:
            busy = False
            assert sup.state("comfy").activity == "idle"
            clock.advance(59)
            assert await guard.tick() is None
            clock.advance(1)
            assert await guard.tick() == "idle_timeout_reached"
        assert len(seen) == 1 and seen[0].url.path == f"/v2/pods/{POD_ID}/action"
        assert guard.status().stop_confirmed
    finally:
        sup.shutdown()


def test_stage_verified_checkpoint_and_read_retained_output(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    app, _, _, _ = make_harness(settings)
    resources = Path(__file__).resolve().parents[3] / "app/Sources/ConceptStudio/Resources"
    monkeypatch.setattr(sys, "dont_write_bytecode", True)
    monkeypatch.syspath_prepend(str(resources / "Cockpit"))
    monkeypatch.syspath_prepend(str(resources))
    data = b"collected adapter"
    digest = hashlib.sha256(data).hexdigest()
    headers = {
        "X-Take-ID": JOB,
        "X-Input-Role": "adapter",
        "X-Input-Digest": digest,
        "X-Input-Offset": "0",
        "X-Input-Bytes": str(len(data)),
    }
    with TestClient(app, headers=AUTH) as client:
        assert client.put("/take-input", headers=headers, content=data).status_code == 409
        client.put(
            "/watchdog", json=arm_payload(run_stop_at_usd=2, run_budget_id=JOB)
        ).raise_for_status()
        assert (
            client.put(
                "/take-input", headers=headers | {"X-Take-ID": "other"}, content=data
            ).status_code
            == 409
        )
        wrong = client.put("/take-input", headers=headers, content=b"X" * len(data))
        target = (
            settings.paths.prefix / "ComfyUI/models/loras/conceptstudio" / (digest + ".safetensors")
        )
        assert wrong.status_code == 400 and not target.exists()
        part = client.put("/take-input", headers=headers, content=data[:4]).json()
        assert part == {"received": 4} and not target.exists()
        done = client.put(
            "/take-input", headers=headers | {"X-Input-Offset": "4"}, content=data[4:]
        ).json()
        assert done["name"] == "conceptstudio/" + target.name and done["digest"] == digest
        assert target.read_bytes() == data
        client.delete("/watchdog").raise_for_status()
        file = settings.paths.workspace / "outputs/output/takes/take.mp4"
        file.parent.mkdir(parents=True)
        file.write_bytes(b"retained output")
        params = {"type": "output", "filename": file.name, "subfolder": "takes"}
        assert client.get("/comfy-output", params=params).content == b"retained output"
        assert client.get("/comfy-output", params=params | {"subfolder": ".."}).status_code == 422
        (file.parent / "outside").symlink_to(settings.paths.workspace)
        assert (
            client.get(
                "/comfy-output", params=params | {"subfolder": "takes/outside/outputs/output/takes"}
            ).status_code
            == 404
        )


@pytest.mark.parametrize("next_job", ["next", None])
def test_old_claim_survives_live_renderer_and_expiry_before_next_tick(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, next_job: str | None
) -> None:
    # The runtime exists on the combined image only. A fake clock keeps the evaluator asleep
    # until a later tick: configure itself must honor the old cap and real service admission.
    from podagent import availability

    monkeypatch.setattr(availability, "comfy", lambda _: True)
    busy = None
    monkeypatch.setattr(production, "queue_busy", lambda: busy)
    app, clock, _, _ = make_harness(settings)
    guard = app.state.watchdog
    sup = app.state.supervisor
    old = arm_request(run_budget_id=JOB, run_stop_at_usd=1, hourly_rate_usd=3.6)
    change = arm_request(
        expected_run_budget_id=JOB,
        run_budget_id=next_job,
        run_stop_at_usd=5 if next_job else None,
        hourly_rate_usd=3.6,
    )
    guard.configure(old)
    try:
        sup.start("comfy", [0], {"run_id": JOB})
        for response, reported in [(None, "preparing"), (True, "busy"), (False, "idle")]:
            busy = response
            assert sup.state("comfy").activity == reported
            # Even idle Comfy can take a prompt until its old process group has exited.
            state = guard.configure(change, active=False)
            assert state.run_budget_id == JOB and state.run_stop_at_usd == 1
        sup.stop("comfy")
        with guard.track_upload():
            assert guard.configure(change, active=False).run_budget_id == JOB
        clock.advance(1001)
        state = guard.configure(change, active=False)
        assert state.run_budget_id == JOB and state.estimated_spent_usd >= state.budget_usd
    finally:
        sup.shutdown()


def test_finished_work_can_exchange_its_unexpired_budget_claim(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    from podagent import availability

    monkeypatch.setattr(availability, "comfy", lambda _: True)
    app, _, _, _ = make_harness(settings)
    guard = app.state.watchdog
    guard.configure(arm_request(run_budget_id=JOB, run_stop_at_usd=1))
    state = guard.configure(
        arm_request(run_budget_id="next", run_stop_at_usd=2, expected_run_budget_id=JOB)
    )
    assert state.run_budget_id == "next" and state.budget_usd == 2


def test_failed_spawn_restores_staged_inputs_for_same_job_retry(
    client: TestClient, settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    images = settings.paths.uploads / "frames"
    images.mkdir(parents=True)
    (images / "sample.png").write_bytes(b"original")
    body = {"gpus": [0], "params": {"run_id": JOB, "upload": "frames"}}
    with monkeypatch.context() as broken:
        broken.setitem(
            CATALOG,
            "upscale-media",
            replace(CATALOG["upscale-media"], argv=lambda *_: ["/missing/upscale"]),
        )
        reply = client.post("/services/upscale-media/start", json=body)
    assert reply.status_code == 500 and reply.json()["error"]["code"] == "spawn_failed"
    assert client.get("/services/upscale-media").json()["run_id"] is None
    assert not settings.paths.run_dir(JOB).exists()
    assert (images / "sample.png").read_bytes() == b"original"
    retry = client.post("/services/upscale-media/start", json=body)
    assert retry.status_code == 201
    assert retry.json()["run_id"] == JOB


def test_failed_trainer_restart_preserves_existing_run_and_log(
    client: TestClient, settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    run = settings.paths.run_dir(JOB)
    output = run / "output"
    output.mkdir(parents=True)
    (output / "adapter.safetensors").write_bytes(b"previous weights")
    (run / "trainer.log").write_bytes(b"previous log\n")
    (run / "run.json").write_bytes(b'{"prior":true}')
    body = {"gpus": [0], "params": run_config(settings, run_id=JOB)}
    monkeypatch.setitem(
        CATALOG,
        "trainer-aitoolkit",
        replace(CATALOG["trainer-aitoolkit"], argv=lambda *_: ["/missing/trainer"]),
    )
    reply = client.post("/services/trainer-aitoolkit/start", json=body)
    assert reply.status_code == 500 and reply.json()["error"]["code"] == "spawn_failed"
    assert client.get(f"/runs/{JOB}/files/adapter.safetensors").content == b"previous weights"
    assert (run / "trainer.log").read_bytes() == b"previous log\n"
    assert (run / "run.json").read_bytes() == b'{"prior":true}'
    assert client.get("/services/trainer-aitoolkit").json()["run_id"] is None
