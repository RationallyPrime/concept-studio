"""Spending and idle decisions used by podagent and the standalone H3 boot guard.

This module is also sent to the H3 image in its boot command. Keep it stdlib-only.
"""

from __future__ import annotations

from typing import Literal

TriggerReason = Literal["budget_cap_reached", "idle_timeout_reached"]


def effective_budget(rental: float, job: float | None) -> float:
    return rental if job is None else min(rental, job)


def elapsed_spend(floor: float, elapsed: float, hourly_rate: float) -> float:
    return floor + (max(0.0, elapsed) / 3600.0) * hourly_rate


def stop_reason(
    *,
    spent: float,
    ceiling: float | None,
    idle_seconds: float,
    idle_limit_seconds: float | None,
    hold_idle: bool,
) -> TriggerReason | None:
    if ceiling is not None and spent >= ceiling:
        return "budget_cap_reached"
    if not hold_idle and idle_limit_seconds is not None and idle_seconds >= idle_limit_seconds:
        return "idle_timeout_reached"
    return None


def budget_report(
    *,
    rental: float | None,
    job_ceiling: float | None,
    job_id: str | None,
    floor: float,
    rate: float | None,
    spent: float,
    idle_seconds: float,
    idle_minutes: int | None,
) -> dict:
    ceiling = effective_budget(rental, job_ceiling) if rental is not None else None
    return {
        "budget_usd": ceiling,
        "rental_budget_usd": rental,
        "run_stop_at_usd": job_ceiling,
        "run_budget_id": job_id,
        "spent_before_arm_usd": floor,
        "hourly_rate_usd": rate,
        "estimated_spent_usd": spent,
        "remaining_usd": max(0.0, ceiling - spent) if ceiling is not None else None,
        "idle_seconds": idle_seconds,
        "idle_minutes": idle_minutes,
    }
