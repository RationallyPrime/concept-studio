"""The watchdog wire records and ownership rules for rental and run spending limits."""

from __future__ import annotations

import math
import re
from dataclasses import dataclass
from typing import Any, Literal

from pydantic import BaseModel, ConfigDict, Field, ValidationInfo, field_validator, model_validator

from .catalog import RUN_ID_PATTERN

POD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]{0,63}$")
MAX_IDLE_MINUTES = 10080
WatchdogState = Literal["disarmed", "armed", "stopping", "triggered"]
TriggerReason = Literal["budget_cap_reached", "idle_timeout_reached"]
CredentialSource = Literal["pod_env", "client", "none"]


class WatchdogConfigRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    enabled: bool = True
    budget_usd: float | None = None
    run_stop_at_usd: float | None = None
    run_budget_id: str | None = Field(default=None, pattern=RUN_ID_PATTERN)
    expected_run_budget_id: str | None = Field(default=None, pattern=RUN_ID_PATTERN)
    allow_rental_budget_increase: bool = False
    spent_before_arm_usd: float | None = None
    hourly_rate_usd: float | None = None
    idle_minutes: int = Field(default=15, ge=1, le=MAX_IDLE_MINUTES)
    keep_running_when_idle: bool = False
    outputs_unsettled: bool = False
    renew_output_hold: bool = False
    pod_id: str | None = None
    runpod_api_key: str | None = Field(default=None, repr=False)
    runpod_stop_url: str | None = None
    reset_idle: bool = False

    @field_validator("budget_usd", "run_stop_at_usd", mode="before")
    @classmethod
    def _reject_bool_budget(cls, value: Any, info: ValidationInfo) -> Any:
        if isinstance(value, bool):
            raise ValueError(f"{info.field_name} must be a number")
        return value

    @field_validator("budget_usd", "run_stop_at_usd")
    @classmethod
    def _check_budget(cls, value: float | None, info: ValidationInfo) -> float | None:
        if value is not None and (not math.isfinite(value) or value <= 0.0):
            raise ValueError(f"{info.field_name} must be a finite number greater than 0")
        return value

    @field_validator("spent_before_arm_usd", "hourly_rate_usd", mode="before")
    @classmethod
    def _reject_bool_nonneg(cls, value: Any) -> Any:
        if isinstance(value, bool):
            raise ValueError("value must be a number")
        return value

    @field_validator("spent_before_arm_usd", "hourly_rate_usd")
    @classmethod
    def _check_nonneg(cls, value: float | None) -> float | None:
        if value is not None and (not math.isfinite(value) or value < 0.0):
            raise ValueError("value must be a finite number >= 0")
        return value

    @field_validator("idle_minutes", mode="before")
    @classmethod
    def _reject_bool_idle(cls, value: Any) -> Any:
        if isinstance(value, bool):
            raise ValueError("idle_minutes must be an integer")
        return value

    @field_validator("pod_id")
    @classmethod
    def _check_pod_id(cls, value: str | None) -> str | None:
        if value is None:
            return None
        if not POD_ID_RE.fullmatch(value):
            raise ValueError("pod_id must contain only ASCII letters, digits, and hyphens")
        return value

    @field_validator("runpod_api_key")
    @classmethod
    def _check_api_key(cls, value: str | None) -> str | None:
        if value is None:
            return None
        stripped = value.strip()
        if not stripped:
            return ""
        if any(ord(ch) < 33 or ord(ch) == 127 for ch in stripped):
            raise ValueError("runpod_api_key contains invalid characters")
        return stripped

    @model_validator(mode="after")
    def _check_enabled_fields(self) -> WatchdogConfigRequest:
        if self.enabled:
            if self.budget_usd is None:
                raise ValueError("budget_usd is required when enabled is true")
            if self.hourly_rate_usd is None:
                raise ValueError("hourly_rate_usd is required when enabled is true")
        return self


class WatchdogStatus(BaseModel):
    armed: bool
    state: WatchdogState
    budget_usd: float | None
    rental_budget_usd: float | None = None
    run_stop_at_usd: float | None = None
    run_budget_id: str | None = None
    spent_before_arm_usd: float
    hourly_rate_usd: float | None
    estimated_spent_usd: float
    remaining_usd: float | None
    idle_seconds: float
    idle_minutes: int | None
    keep_running_when_idle: bool
    outputs_unsettled: bool
    renew_output_hold: bool = False
    pod_id: str | None
    can_self_stop_pod: bool
    stop_confirmed: bool
    stop_credential_source: CredentialSource
    triggered_reason: TriggerReason | None
    triggered_at: str | None
    stop_attempt_error: str | None


@dataclass(frozen=True)
class WatchdogBudget:
    rental_usd: float
    run_stop_at_usd: float | None
    run_budget_id: str | None

    @property
    def effective_usd(self) -> float:
        return (
            self.rental_usd
            if self.run_stop_at_usd is None
            else min(self.rental_usd, self.run_stop_at_usd)
        )

    @classmethod
    def updated(
        cls, request: WatchdogConfigRequest, previous: WatchdogBudget | None
    ) -> WatchdogBudget | None:
        assert request.budget_usd is not None
        rental = request.budget_usd
        updates_run = "run_stop_at_usd" in request.model_fields_set
        conditional = "expected_run_budget_id" in request.model_fields_set
        run_stop = request.run_stop_at_usd
        run_id = request.run_budget_id
        if updates_run:
            owner = previous.run_budget_id if previous else None
            if conditional and request.expected_run_budget_id != owner:
                return None
            if run_stop is None and run_id is not None and owner != run_id:
                return None
            different_active_run = (
                previous is not None and previous.run_stop_at_usd is not None and owner != run_id
            )
            if run_stop is not None and different_active_run and not conditional:
                return None
        if previous is not None:
            scoped = (
                updates_run
                or conditional
                or run_id is not None
                or "allow_rental_budget_increase" in request.model_fields_set
            )
            if scoped and not request.allow_rental_budget_increase:
                rental = min(previous.rental_usd, rental)
            if not updates_run:
                run_stop, run_id = previous.run_stop_at_usd, previous.run_budget_id
        return cls(rental, run_stop, run_id if run_stop is not None else None)
