"""Dedicated rentals use the same spend floor and idle ceiling as the Mac."""

import json
from pathlib import Path

import pytest
from pydantic import ValidationError

from podagent.compute_policy import elapsed_spend
from podagent.watchdog_models import WatchdogConfigRequest


def test_rental_spend_and_idle_limit():
    path = Path(__file__).resolve().parents[3] / "tests/fixtures/rental-spend.json"
    fixture = json.loads(path.read_text())
    for case in fixture["cases"]:
        assert elapsed_spend(
            case["floor"], case["elapsedSeconds"], case["hourlyRate"]
        ) == pytest.approx(case["spent"])
    maximum = fixture["maxIdleMinutes"]
    WatchdogConfigRequest(enabled=False, idle_minutes=maximum)
    with pytest.raises(ValidationError, match="idle_minutes"):
        WatchdogConfigRequest(enabled=False, idle_minutes=maximum + 1)
