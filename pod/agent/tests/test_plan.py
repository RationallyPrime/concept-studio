"""The GPU topology rule (POD-SPEC §2.5): ``plan()`` directly and through ``POST /plan``."""

from __future__ import annotations

from typing import Any

import pytest
from fakes import FakeBackend
from fastapi.testclient import TestClient

from podagent.app import create_app
from podagent.plan import MAX_GPUS, PlanRequest, plan
from podagent.settings import Settings


def client_with_gpus(settings: Settings, count: int) -> TestClient:
    """An authenticated client over an app whose fake inventory has ``count`` GPUs."""
    app = create_app(settings, FakeBackend(count))
    return TestClient(app, headers={"Authorization": f"Bearer {settings.token}"})


@pytest.mark.parametrize(
    ("count", "caption", "train", "mode", "caption_gpus", "trainer_gpus", "order"),
    [
        (1, True, False, "single", [0], None, ["start vllm"]),
        (1, False, True, "single", None, [0], ["start trainer"]),
        (1, True, True, "sequential", [0], [0], ["start vllm", "stop vllm", "start trainer"]),
        (2, True, True, "concurrent", [0], [1], ["start vllm", "start trainer"]),
        (4, True, False, "single", [0], None, ["start vllm"]),
        (4, False, True, "single", None, [1, 2, 3], ["start trainer"]),
        (4, True, True, "concurrent", [0], [1, 2, 3], ["start vllm", "start trainer"]),
    ],
)
def test_service_assignments(
    count: int,
    caption: bool,
    train: bool,
    mode: str,
    caption_gpus: list[int] | None,
    trainer_gpus: list[int] | None,
    order: list[str],
) -> None:
    result = plan(PlanRequest(caption=caption, train=train), count)
    assert result.mode == mode
    assert (result.caption.gpus if result.caption else None) == caption_gpus
    assert (result.train.gpus if result.train else None) == trainer_gpus
    assert [f"{step.action} {step.service}" for step in result.order] == order


def test_hostile_inventory_cannot_inflate_the_plan() -> None:
    result = plan(PlanRequest(train=True), 2_000_000_000)
    assert result.gpu_count == MAX_GPUS
    assert result.train and result.train.gpus == list(range(1, MAX_GPUS))


@pytest.mark.parametrize(
    ("override", "count"),
    [({}, 2), ({"gpu_count": None}, 2), ({"gpu_count": 1}, 1), ({"gpu_count": MAX_GPUS}, MAX_GPUS)],
)
def test_plan_uses_inventory_unless_overridden(
    client: TestClient, override: dict[str, Any], count: int
) -> None:
    response = client.post("/plan", json={"caption": True, "train": True, **override})
    assert response.status_code == 200, response.text
    body = response.json()
    assert body["gpu_count"] == count
    assert body["caption"] == {"service": "vllm", "gpus": [0]}
    assert body["train"]["service"] == "trainer"
    if count == 1:
        assert body["order"][1] == {"action": "stop", "service": "vllm"}
    else:
        assert body["train"]["gpus"] == list(range(1, count))


@pytest.mark.parametrize(("inventory", "request_count"), [(0, None), (2, 0)])
def test_plan_refuses_zero_devices(
    settings: Settings, inventory: int, request_count: int | None
) -> None:
    with client_with_gpus(settings, inventory) as client:
        response = client.post("/plan", json={"train": True, "gpu_count": request_count})
    assert response.status_code == 400
    assert response.json()["error"]["detail"] == {"gpu_count": 0}


@pytest.mark.parametrize(
    "body",
    [{}, {"caption": False, "train": False}, {"caption": False, "train": False, "gpu_count": 4}],
)
def test_plan_route_neither_requested(client: TestClient, body: dict[str, Any]) -> None:
    response = client.post("/plan", json=body)
    assert response.status_code == 400
    error = response.json()["error"]
    assert error["code"] == "bad_request"
    assert "caption" in error["message"] and "train" in error["message"]


@pytest.mark.parametrize(
    "body",
    [
        {"caption": True, "gpu_count": -1},
        {"caption": True, "gpu_count": MAX_GPUS + 1},
        {"train": True, "gpu_count": 2_000_000_000},
        {"caption": True, "gpus": [0]},
        {"caption": "maybe"},
        {"caption": True, "train": 2},
        {"caption": True, "gpu_count": 1.5},
    ],
)
def test_plan_route_rejects_bad_shapes(client: TestClient, body: dict[str, Any]) -> None:
    response = client.post("/plan", json=body)
    assert response.status_code == 422, response.text
    error = response.json()["error"]
    assert error["code"] == "validation"
    assert isinstance(error["detail"], list) and error["detail"]
