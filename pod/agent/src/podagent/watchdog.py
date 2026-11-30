from __future__ import annotations

import asyncio
import contextlib
import logging
import math
import os
import re
import threading
import time
from collections.abc import Awaitable, Callable, Generator, Sequence
from dataclasses import dataclass
from datetime import UTC, datetime
from typing import Any, Literal
from urllib.parse import urlsplit

import httpx
from fastapi.concurrency import run_in_threadpool
from pydantic import BaseModel, ConfigDict, Field, ValidationInfo, field_validator, model_validator

from .catalog import RUN_ID_PATTERN
from .errors import PodIdMismatch, Validation, WatchdogStopping, WatchdogTriggered
from .settings import Settings
from .supervisor import Supervisor

log = logging.getLogger(__name__)

WatchdogState = Literal["disarmed", "armed", "stopping", "triggered"]
TriggerReason = Literal["budget_cap_reached", "idle_timeout_reached"]
CredentialSource = Literal["pod_env", "client", "none"]

PASSIVE_SERVICES: frozenset[str] = frozenset({"tensorboard", "vllm"})
POD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]{0,63}$")
RUNPOD_API_HOST = "api.runpod.io"
RUNPOD_API_ORIGIN = f"https://{RUNPOD_API_HOST}"

DEFAULT_CHECK_INTERVAL_S = 1.0
DEFAULT_SHUTDOWN_GRACE_S = 8.0
DEFAULT_ACTIVITY_PROBE_TIMEOUT_S = 1.0
DEFAULT_RETRY_DELAYS_S: tuple[float, ...] = (2.0, 5.0, 15.0, 30.0, 60.0)
STOP_HTTP_TIMEOUT_S = 15.0
MAX_IDLE_MINUTES = 10080
_ERROR_TEXT_LIMIT = 200


def default_runpod_stop_url(pod_id: str) -> str:
    return f"{RUNPOD_API_ORIGIN}/v2/pods/{pod_id}/action"


def _confirms_stopped_pod(response: httpx.Response, pod_id: str) -> bool:
    if response.status_code != 200:
        return False
    try:
        pod = response.json()
    except ValueError:
        return False
    return isinstance(pod, dict) and pod.get("id") == pod_id and pod.get("status") == "EXITED"


def _scrub(text: str, *secrets: str | None) -> str:
    cleaned = " ".join(text.split())
    for secret in secrets:
        if secret:
            cleaned = cleaned.replace(secret, "***")
    return cleaned[:_ERROR_TEXT_LIMIT]


def _valid_pod_id(value: str | None) -> str | None:
    if value is None:
        return None
    stripped = value.strip()
    if not stripped or not POD_ID_RE.fullmatch(stripped):
        return None
    return stripped


def validate_stop_url(url: str, *, pod_id: str | None, fake: bool) -> str:
    if not url or any(ord(ch) < 33 or ord(ch) == 127 for ch in url):
        raise Validation(
            "runpod_stop_url must be a valid URL without whitespace or control characters",
            detail={"field": "runpod_stop_url"},
        )
    parsed = urlsplit(url)
    try:
        port = parsed.port
    except ValueError as error:
        raise Validation(
            "runpod_stop_url has an invalid port",
            detail={"field": "runpod_stop_url"},
        ) from error
    if (
        parsed.username is not None
        or parsed.password is not None
        or parsed.query != ""
        or parsed.fragment != ""
    ):
        raise Validation(
            "runpod_stop_url must not contain credentials, query parameters, or fragments",
            detail={"field": "runpod_stop_url"},
        )
    if (
        pod_id is not None
        and parsed.scheme == "https"
        and parsed.hostname == RUNPOD_API_HOST
        and port is None
        and url == default_runpod_stop_url(pod_id)
    ):
        return url
    if (
        fake
        and parsed.scheme == "http"
        and parsed.hostname in {"127.0.0.1", "localhost"}
        and port is not None
        and parsed.path.startswith("/")
    ):
        return url
    raise Validation(
        "runpod_stop_url must match RunPod's official pod stop endpoint",
        detail={"field": "runpod_stop_url"},
    )


def _format_utc(value: datetime | None) -> str | None:
    if value is None:
        return None
    return value.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def _extract_error_detail(response: httpx.Response) -> str:
    try:
        parsed = response.json()
    except ValueError:
        parsed = None
    if isinstance(parsed, dict):
        for key in ("detail", "message", "error"):
            value = parsed.get(key)
            if isinstance(value, str) and value.strip():
                return value.strip()
    text = response.text.strip()
    return text or response.reason_phrase or f"HTTP {response.status_code}"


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


@dataclass(frozen=True)
class WatchdogOptions:
    monotonic: Callable[[], float] = time.monotonic
    now_utc: Callable[[], datetime] = lambda: datetime.now(UTC)
    check_interval_s: float = DEFAULT_CHECK_INTERVAL_S
    shutdown_grace_s: float = DEFAULT_SHUTDOWN_GRACE_S
    activity_probe_timeout_s: float = DEFAULT_ACTIVITY_PROBE_TIMEOUT_S
    retry_delays_s: Sequence[float] = DEFAULT_RETRY_DELAYS_S
    sleep: Callable[[float], Awaitable[None]] = asyncio.sleep
    http_transport: httpx.AsyncBaseTransport | None = None


class Watchdog:
    def __init__(
        self,
        settings: Settings,
        supervisor: Supervisor,
        options: WatchdogOptions | None = None,
    ) -> None:
        opts = options or WatchdogOptions()
        self._settings = settings
        self._supervisor = supervisor
        self._monotonic = opts.monotonic
        self._now_utc = opts.now_utc
        self._check_interval_s = opts.check_interval_s
        self._shutdown_grace_s = opts.shutdown_grace_s
        self._activity_probe_timeout_s = opts.activity_probe_timeout_s
        self._retry_delays_s = tuple(opts.retry_delays_s) or (60.0,)
        self._sleep = opts.sleep
        self._http_transport = opts.http_transport

        self._lock = threading.Lock()
        self._wake: asyncio.Event | None = None
        self._retry_wake: asyncio.Event | None = None
        self._loop: asyncio.AbstractEventLoop | None = None
        self._stop_task: asyncio.Task[None] | None = None
        self._activity_task: asyncio.Task[bool] | None = None
        self._generation = 0
        self._active_uploads = 0

        self._state: WatchdogState = "disarmed"
        self._budget: WatchdogBudget | None = None
        self._hourly_rate_usd: float | None = None
        self._accrued_spent_usd: float = 0.0
        self._spend_epoch: float | None = None
        self._frozen_spent_usd: float | None = None
        self._idle_minutes: int | None = None
        self._keep_running_when_idle: bool = False
        self._outputs_unsettled: bool = False
        self._output_hold_until: float | None = None
        self._last_activity_monotonic: float | None = None
        self._frozen_idle_seconds: float | None = None
        self._pod_id: str | None = None
        self._pod_env_key: str | None = settings.runpod_api_key
        self._pod_env_auth_rejected: bool = False
        self._client_api_key: str | None = None
        self._runpod_stop_url: str | None = None
        self._stop_confirmed: bool = False
        self._triggered_reason: TriggerReason | None = None
        self._triggered_at: datetime | None = None
        self._stop_attempt_error: str | None = None

    @property
    def has_pod_env_key(self) -> bool:
        with self._lock:
            return self._pod_env_key is not None

    def __repr__(self) -> str:
        with self._lock:
            _, source = self._active_credential_locked()
            return (
                f"Watchdog(state={self._state!r}, armed={self._state in ('armed', 'stopping')}, "
                f"can_self_stop_pod={self._can_self_stop_locked()}, "
                f"stop_credential_source={source!r}, stop_confirmed={self._stop_confirmed})"
            )

    def _active_credential_locked(self) -> tuple[str | None, CredentialSource]:
        if self._pod_env_key is not None and not (
            self._pod_env_auth_rejected and self._client_api_key is not None
        ):
            return self._pod_env_key, "pod_env"
        if self._client_api_key is not None:
            return self._client_api_key, "client"
        if self._pod_env_key is not None:
            return self._pod_env_key, "pod_env"
        return None, "none"

    def _can_self_stop_locked(self) -> bool:
        if self._state == "disarmed":
            return False
        key, _ = self._active_credential_locked()
        return bool(key and self._pod_id)

    def has_active_service(self) -> bool:
        return self._supervisor.has_active_non_background_work(
            PASSIVE_SERVICES, timeout_s=self._activity_probe_timeout_s
        )

    async def probe_active_work_if_armed(self) -> bool:
        with self._lock:
            if self._state != "armed":
                return False
        return await self._probe_active_work_bounded()

    async def _probe_active_work_bounded(self) -> bool:
        task = self._activity_task
        if task is None:
            task = self._activity_task = asyncio.create_task(
                run_in_threadpool(self.has_active_service)
            )
        try:
            return await asyncio.wait_for(
                asyncio.shield(task), timeout=self._activity_probe_timeout_s
            )
        except TimeoutError:
            return True
        finally:
            if self._activity_task is task and task.done():
                self._activity_task = None

    def note_activity(self) -> None:
        with self._lock:
            if self._state == "armed":
                self._last_activity_monotonic = self._monotonic()

    @contextlib.contextmanager
    def track_upload(self) -> Generator[None]:
        with self._lock:
            self._active_uploads += 1
            if self._state == "armed":
                self._last_activity_monotonic = self._monotonic()
        try:
            yield
        finally:
            with self._lock:
                self._active_uploads = max(0, self._active_uploads - 1)
                if self._state == "armed":
                    self._last_activity_monotonic = self._monotonic()

    def require_service_start_allowed(self) -> None:
        wake = False
        with self._lock:
            if self._state == "stopping":
                raise WatchdogTriggered("watchdog is stopping the pod; service starts are blocked")
            if self._state == "triggered" and self._triggered_reason == "budget_cap_reached":
                raise WatchdogTriggered(
                    "spending cap reached; disarm or raise budget above current spend before starting services"
                )
            if self._state != "disarmed" and not self._stop_confirmed:
                wake = self._budget_reached_locked(self._estimated_spent_locked(self._monotonic()))
        if wake:
            self._wake_loop()
            raise WatchdogTriggered(
                "spending cap reached; disarm or raise budget above current spend before starting services"
            )

    def clear_secrets(self) -> None:
        with self._lock:
            self._client_api_key = None
            self._pod_env_key = None

    async def shutdown(self) -> None:
        with self._lock:
            self._generation += 1
            task = self._stop_task
            self._stop_task = None
            self._client_api_key = None
            self._pod_env_key = None
        if task is not None and not task.done():
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await task
        if self._activity_task is not None:
            self._activity_task.cancel()
            await asyncio.gather(self._activity_task, return_exceptions=True)
            self._activity_task = None

    def _signal_event(self, event: asyncio.Event | None) -> None:
        if event is None:
            return
        loop = self._loop
        if loop is None or loop.is_closed():
            return
        try:
            running = asyncio.get_running_loop()
        except RuntimeError:
            running = None
        if running is loop:
            event.set()
        else:
            with contextlib.suppress(RuntimeError):
                loop.call_soon_threadsafe(event.set)

    def _wake_loop(self) -> None:
        self._signal_event(self._wake)

    def _cancel_task(self, task: asyncio.Task[None] | None) -> None:
        if task is None or task.done():
            return
        task_loop = task.get_loop()
        if task_loop.is_closed():
            return
        try:
            running = asyncio.get_running_loop()
        except RuntimeError:
            running = None
        if running is task_loop:
            task.cancel()
        else:
            with contextlib.suppress(RuntimeError):
                task_loop.call_soon_threadsafe(task.cancel)

    def _estimated_spent_locked(self, now_mono: float) -> float:
        if self._state == "disarmed":
            return 0.0
        if self._frozen_spent_usd is not None:
            return self._frozen_spent_usd
        epoch = self._spend_epoch if self._spend_epoch is not None else now_mono
        elapsed_s = max(0.0, now_mono - epoch)
        return self._accrued_spent_usd + (elapsed_s / 3600.0) * (self._hourly_rate_usd or 0.0)

    def _budget_reached_locked(self, spent: float) -> bool:
        return self._budget is not None and spent >= self._budget.effective_usd

    def _idle_seconds_locked(self, now_mono: float, *, active: bool) -> float:
        if self._state == "disarmed":
            return 0.0
        if self._frozen_idle_seconds is not None:
            return self._frozen_idle_seconds
        if active or self._active_uploads > 0:
            self._last_activity_monotonic = now_mono
            return 0.0
        last = (
            self._last_activity_monotonic if self._last_activity_monotonic is not None else now_mono
        )
        return max(0.0, now_mono - last)

    def _status_locked(self, *, active: bool) -> WatchdogStatus:
        now_mono = self._monotonic()
        spent = self._estimated_spent_locked(now_mono)
        idle_s = self._idle_seconds_locked(now_mono, active=active)
        budget = self._budget
        remaining = max(0.0, budget.effective_usd - spent) if budget else None
        _, source = self._active_credential_locked()
        return WatchdogStatus(
            armed=self._state in ("armed", "stopping"),
            state=self._state,
            budget_usd=budget.effective_usd if budget else None,
            rental_budget_usd=budget.rental_usd if budget else None,
            run_stop_at_usd=budget.run_stop_at_usd if budget else None,
            run_budget_id=budget.run_budget_id if budget else None,
            spent_before_arm_usd=self._accrued_spent_usd,
            hourly_rate_usd=self._hourly_rate_usd,
            estimated_spent_usd=spent,
            remaining_usd=remaining,
            idle_seconds=idle_s,
            idle_minutes=self._idle_minutes,
            keep_running_when_idle=self._keep_running_when_idle,
            outputs_unsettled=self._outputs_unsettled,
            renew_output_hold=self._output_hold_until is not None,
            pod_id=self._pod_id,
            can_self_stop_pod=self._can_self_stop_locked(),
            stop_confirmed=self._stop_confirmed,
            stop_credential_source=source,
            triggered_reason=self._triggered_reason,
            triggered_at=_format_utc(self._triggered_at),
            stop_attempt_error=self._stop_attempt_error,
        )

    def status(self, *, active: bool | None = None) -> WatchdogStatus:
        if active is None:
            with self._lock:
                should_probe = self._state == "armed"
            is_active = self.has_active_service() if should_probe else False
        else:
            is_active = active
        with self._lock:
            return self._status_locked(active=is_active)

    def disarm(self) -> WatchdogStatus:
        with self._lock:
            self._generation += 1
            task_to_cancel = self._stop_task
            self._stop_task = None
            self._state = "disarmed"
            self._budget = None
            self._hourly_rate_usd = None
            self._accrued_spent_usd = 0.0
            self._spend_epoch = None
            self._frozen_spent_usd = None
            self._idle_minutes = None
            self._keep_running_when_idle = False
            self._outputs_unsettled = False
            self._output_hold_until = None
            self._last_activity_monotonic = None
            self._frozen_idle_seconds = None
            self._pod_id = None
            self._client_api_key = None
            self._pod_env_auth_rejected = False
            self._runpod_stop_url = None
            self._stop_confirmed = False
            self._triggered_reason = None
            self._triggered_at = None
            self._stop_attempt_error = None
            status = self._status_locked(active=False)
        self._cancel_task(task_to_cancel)
        self._wake_loop()
        return status

    def configure(
        self, req: WatchdogConfigRequest, *, active: bool | None = None
    ) -> WatchdogStatus:
        if not req.enabled:
            return self.disarm()

        assert req.budget_usd is not None
        assert req.hourly_rate_usd is not None
        if active is None:
            with self._lock:
                should_probe = self._state == "armed"
            is_active = self.has_active_service() if should_probe else False
        else:
            is_active = active
        env_pod_id = _valid_pod_id(os.environ.get("RUNPOD_POD_ID"))
        task_to_cancel: asyncio.Task[None] | None = None
        retry_generation: int | None = None
        wake_retry = False

        with self._lock:
            if self._state == "stopping":
                raise WatchdogStopping("watchdog is currently stopping the pod")

            if "runpod_api_key" in req.model_fields_set:
                if req.runpod_api_key is None or req.runpod_api_key == "":
                    resolved_client_key: str | None = None
                else:
                    resolved_client_key = req.runpod_api_key
            elif self._state != "disarmed":
                resolved_client_key = self._client_api_key
            else:
                resolved_client_key = None

            is_key_bearing = (resolved_client_key is not None) or (self._pod_env_key is not None)

            if not self._settings.fake:
                if "pod_id" in req.model_fields_set and req.pod_id is not None:
                    if env_pod_id is None:
                        if is_key_bearing:
                            raise PodIdMismatch(
                                "RUNPOD_POD_ID is not set; cannot bind key-bearing watchdog to an external pod_id"
                            )
                        resolved_pod_id: str | None = req.pod_id
                    elif req.pod_id != env_pod_id:
                        raise PodIdMismatch("pod_id does not match this pod's RUNPOD_POD_ID")
                    else:
                        resolved_pod_id = env_pod_id
                else:
                    if env_pod_id is None and is_key_bearing:
                        raise PodIdMismatch(
                            "RUNPOD_POD_ID is required for key-bearing watchdog operations"
                        )
                    resolved_pod_id = env_pod_id
            else:
                if "pod_id" in req.model_fields_set:
                    resolved_pod_id = req.pod_id if req.pod_id is not None else env_pod_id
                elif self._state != "disarmed":
                    resolved_pod_id = self._pod_id or env_pod_id
                else:
                    resolved_pod_id = env_pod_id
                if resolved_client_key is not None and resolved_pod_id is None:
                    raise Validation(
                        "pod_id is required when runpod_api_key is provided",
                        detail={"field": "pod_id"},
                    )

            if "runpod_stop_url" in req.model_fields_set:
                resolved_stop_url = (
                    validate_stop_url(
                        req.runpod_stop_url, pod_id=resolved_pod_id, fake=self._settings.fake
                    )
                    if req.runpod_stop_url is not None
                    else None
                )
            elif self._state != "disarmed" and resolved_pod_id == self._pod_id:
                resolved_stop_url = self._runpod_stop_url
            else:
                resolved_stop_url = None

            budget = WatchdogBudget.updated(req, self._budget)
            if budget is None:
                return self._status_locked(active=is_active)
            now_mono = self._monotonic()
            if self._state == "armed":
                current_spent = self._estimated_spent_locked(now_mono)
                self._accrued_spent_usd = (
                    max(current_spent, req.spent_before_arm_usd)
                    if req.spent_before_arm_usd is not None
                    else current_spent
                )
                self._spend_epoch = now_mono
                if req.reset_idle or self._last_activity_monotonic is None:
                    self._last_activity_monotonic = now_mono
            elif self._state == "triggered":
                current_spent = self._estimated_spent_locked(now_mono)
                new_spent = (
                    max(current_spent, req.spent_before_arm_usd)
                    if req.spent_before_arm_usd is not None
                    else current_spent
                )
                if not self._stop_confirmed and budget.effective_usd > new_spent:
                    task_to_cancel = self._stop_task
                    self._stop_task = None
                    self._generation += 1
                    self._state = "armed"
                    self._accrued_spent_usd = new_spent
                    self._spend_epoch = now_mono
                    self._frozen_spent_usd = None
                    self._frozen_idle_seconds = None
                    self._last_activity_monotonic = now_mono
                    self._triggered_reason = None
                    self._triggered_at = None
                    self._stop_attempt_error = None
                    self._stop_confirmed = False
                    self._pod_env_auth_rejected = False
                else:
                    if not self._stop_confirmed:
                        self._accrued_spent_usd = new_spent
                        self._spend_epoch = now_mono
                        if resolved_client_key != self._client_api_key and resolved_client_key:
                            wake_retry = True
                        if (
                            self._stop_task is None
                            and resolved_pod_id
                            and (resolved_client_key or self._pod_env_key)
                        ):
                            retry_generation = self._generation
                    else:
                        status = self._status_locked(active=False)
                        return status
            else:
                self._accrued_spent_usd = req.spent_before_arm_usd or 0.0
                self._frozen_spent_usd = None
                self._frozen_idle_seconds = None
                self._spend_epoch = now_mono
                self._last_activity_monotonic = now_mono
                self._state = "armed"
                self._stop_confirmed = False
                self._pod_env_auth_rejected = False
                self._triggered_reason = None
                self._triggered_at = None
                self._stop_attempt_error = None
                self._generation += 1

            self._budget = budget
            self._hourly_rate_usd = req.hourly_rate_usd
            self._idle_minutes = req.idle_minutes
            self._keep_running_when_idle = req.keep_running_when_idle
            self._outputs_unsettled = req.outputs_unsettled
            self._output_hold_until = (
                now_mono + req.idle_minutes * 60
                if req.outputs_unsettled and req.renew_output_hold
                else None
            )
            self._pod_id = resolved_pod_id
            self._client_api_key = resolved_client_key
            self._runpod_stop_url = resolved_stop_url
            status = self._status_locked(active=is_active)

        self._cancel_task(task_to_cancel)
        if retry_generation is not None:
            self._spawn_retry_only_task(retry_generation)
        elif wake_retry:
            self._signal_event(self._retry_wake)
        self._wake_loop()
        return status

    def _begin_stop_locked(
        self, *, reason: TriggerReason, spent: float, idle_s: float
    ) -> tuple[int, asyncio.Event]:
        self._state = "stopping"
        self._triggered_reason = reason
        self._triggered_at = self._now_utc()
        self._frozen_idle_seconds = idle_s
        self._stop_confirmed = False
        self._stop_attempt_error = None
        first_done = asyncio.Event()
        log.warning(
            "watchdog triggered: reason=%s estimated_spent_usd=%.4f budget_usd=%.4f can_self_stop=%s",
            reason,
            spent,
            self._budget.effective_usd if self._budget else 0.0,
            self._can_self_stop_locked(),
        )
        return self._generation, first_done

    async def tick(self) -> TriggerReason | None:
        previous_stop = None
        with self._lock:
            now_mono = self._monotonic()
            spent = self._estimated_spent_locked(now_mono)
            cap_reached = self._budget_reached_locked(spent)
            if self._state == "triggered" and self._triggered_reason == "idle_timeout_reached":
                if self._stop_confirmed or not cap_reached:
                    return None
                previous_stop = self._stop_task
                self._stop_task = None
                self._generation += 1
            elif self._state != "armed":
                return None
            if cap_reached:
                generation, first_done = self._begin_stop_locked(
                    reason="budget_cap_reached",
                    spent=spent,
                    idle_s=self._idle_seconds_locked(now_mono, active=False),
                )
            else:
                generation = -1
                first_done = None

        if first_done is not None:
            self._cancel_task(previous_stop)
            await self._launch_and_await_first_stop(generation, first_done)
            return "budget_cap_reached"

        active = await self._probe_active_work_bounded()
        with self._lock:
            if self._state != "armed":
                return None
            now_mono = self._monotonic()
            spent = self._estimated_spent_locked(now_mono)
            idle_s = self._idle_seconds_locked(now_mono, active=active)
            output_hold = self._outputs_unsettled and (
                self._output_hold_until is None or now_mono < self._output_hold_until
            )
            reason: TriggerReason | None = None
            if self._budget_reached_locked(spent):
                reason = "budget_cap_reached"
            elif (
                not self._keep_running_when_idle
                and not output_hold
                and not active
                and self._active_uploads == 0
                and self._idle_minutes is not None
                and idle_s >= self._idle_minutes * 60.0
            ):
                reason = "idle_timeout_reached"
            if reason is None:
                return None
            generation, first_done = self._begin_stop_locked(
                reason=reason,
                spent=spent,
                idle_s=idle_s,
            )

        await self._launch_and_await_first_stop(generation, first_done)
        return reason

    async def _launch_and_await_first_stop(
        self, generation: int, first_done: asyncio.Event
    ) -> None:
        retry_wake = asyncio.Event()
        task = asyncio.create_task(self._stop_and_retry_loop(generation, first_done, retry_wake))
        with self._lock:
            if self._generation != generation:
                task.cancel()
                return
            self._stop_task = task
            self._retry_wake = retry_wake
        await first_done.wait()

    def _spawn_retry_only_task(self, generation: int) -> None:
        try:
            asyncio.get_running_loop()
        except RuntimeError:
            return
        retry_wake = asyncio.Event()
        first_done = asyncio.Event()
        first_done.set()
        task = asyncio.create_task(
            self._stop_and_retry_loop(generation, first_done, retry_wake, skip_local_shutdown=True)
        )
        with self._lock:
            if self._generation != generation or self._stop_task is not None:
                task.cancel()
                return
            self._stop_task = task
            self._retry_wake = retry_wake

    def _retry_delay(self, attempt_index: int) -> float:
        idx = min(attempt_index, len(self._retry_delays_s) - 1)
        return self._retry_delays_s[idx]

    async def _wait_retry_delay(self, delay: float, retry_wake: asyncio.Event) -> None:
        if self._sleep is asyncio.sleep:
            retry_wake.clear()
            with contextlib.suppress(TimeoutError):
                await asyncio.wait_for(retry_wake.wait(), timeout=delay)
        else:
            await self._sleep(delay)
            await asyncio.sleep(0)

    async def _stop_and_retry_loop(
        self,
        generation: int,
        first_done: asyncio.Event,
        retry_wake: asyncio.Event,
        *,
        skip_local_shutdown: bool = False,
    ) -> None:
        def still_required() -> bool:
            with self._lock:
                return generation == self._generation

        try:
            if not skip_local_shutdown:
                try:
                    await asyncio.wait_for(
                        run_in_threadpool(
                            self._supervisor.shutdown,
                            self._shutdown_grace_s,
                            still_required=still_required,
                        ),
                        timeout=self._shutdown_grace_s,
                    )
                except TimeoutError:
                    log.warning(
                        "watchdog local service shutdown timed out after %.1fs; proceeding to pod stop",
                        self._shutdown_grace_s,
                    )
                except asyncio.CancelledError:
                    raise
                except Exception:
                    log.exception("watchdog failed while stopping local services")

            confirmed, has_cred = await self._attempt_stop_once(generation)
            first_done.set()
            if confirmed or not has_cred:
                return

            attempt = 0
            while True:
                with self._lock:
                    if (
                        self._generation != generation
                        or self._state != "triggered"
                        or self._stop_confirmed
                        or not self._can_self_stop_locked()
                    ):
                        return
                delay = self._retry_delay(attempt)
                attempt += 1
                await self._wait_retry_delay(delay, retry_wake)
                with self._lock:
                    if (
                        self._generation != generation
                        or self._state != "triggered"
                        or self._stop_confirmed
                    ):
                        return
                confirmed, has_cred = await self._attempt_stop_once(generation)
                if confirmed or not has_cred:
                    return
        except asyncio.CancelledError:
            first_done.set()
            raise
        except Exception as error:
            with self._lock:
                if self._generation == generation:
                    scrubbed = _scrub(
                        f"RunPod stop executor failed ({type(error).__name__}: {error})",
                        self._pod_env_key,
                        self._client_api_key,
                    )
                    self._state = "triggered"
                    self._stop_confirmed = False
                    self._stop_attempt_error = scrubbed
            log.error("watchdog stop executor failed")
        finally:
            first_done.set()
            with self._lock:
                if self._stop_task is asyncio.current_task():
                    self._stop_task = None
                if self._retry_wake is retry_wake:
                    self._retry_wake = None

    async def _post_stop_http(
        self, url: str, pod_id: str, api_key: str
    ) -> tuple[int | None, str | None]:
        try:
            async with httpx.AsyncClient(
                timeout=httpx.Timeout(STOP_HTTP_TIMEOUT_S, connect=10.0),
                follow_redirects=False,
                trust_env=False,
                transport=self._http_transport,
                headers={"Authorization": f"Bearer {api_key}"},
            ) as client:
                response = await client.post(url, json={"action": "stop"})
                if _confirms_stopped_pod(response, pod_id):
                    return response.status_code, None
                if response.status_code == 409 and url == default_runpod_stop_url(pod_id):
                    readback = await client.get(url.removesuffix("/action"))
                    if _confirms_stopped_pod(readback, pod_id):
                        return readback.status_code, None
        except asyncio.CancelledError:
            raise
        except Exception as error:
            return None, _scrub(
                f"RunPod stop request failed ({type(error).__name__}: {error})",
                api_key,
            )

        if 200 <= response.status_code < 300:
            return response.status_code, "RunPod has not confirmed this pod is stopped"
        detail = _extract_error_detail(response)
        return response.status_code, _scrub(
            f"RunPod stop returned {response.status_code}: {detail}",
            api_key,
        )

    async def _attempt_stop_once(self, generation: int) -> tuple[bool, bool]:
        with self._lock:
            if self._generation != generation:
                return False, False
            key, source = self._active_credential_locked()
            pod_id = self._pod_id
            if not pod_id or not key:
                self._state = "triggered"
                self._stop_confirmed = False
                self._stop_attempt_error = None
                log.info("watchdog stopped local services without RunPod credential")
                return False, False
            url = self._runpod_stop_url or default_runpod_stop_url(pod_id)

        status_code, raw_error = await self._post_stop_http(url, pod_id, key)
        key = None

        if raw_error is not None and source == "pod_env" and status_code in (401, 403):
            with self._lock:
                if self._generation == generation and self._client_api_key and self._pod_id:
                    self._pod_env_auth_rejected = True
                    pod_id = self._pod_id
                    fallback_url = self._runpod_stop_url or default_runpod_stop_url(pod_id)
                    fallback_key: str | None = self._client_api_key
                else:
                    fallback_url = None
                    fallback_key = None
            if fallback_url is not None and fallback_key is not None:
                _, raw_error = await self._post_stop_http(fallback_url, pod_id, fallback_key)
                fallback_key = None

        with self._lock:
            if self._generation != generation:
                return False, False
            if raw_error is None:
                self._state = "triggered"
                self._stop_confirmed = True
                self._stop_attempt_error = None
                self._frozen_spent_usd = self._estimated_spent_locked(self._monotonic())
                log.info("watchdog pod stop confirmed by RunPod")
                return True, True
            scrubbed = _scrub(raw_error, self._pod_env_key, self._client_api_key)
            self._state = "triggered"
            self._stop_confirmed = False
            self._stop_attempt_error = scrubbed
            still_has_cred = self._can_self_stop_locked()
        log.error("watchdog pod stop failed: %s", scrubbed)
        return False, still_has_cred

    async def run_loop(self) -> None:
        self._loop = asyncio.get_running_loop()
        self._wake = asyncio.Event()
        try:
            while True:
                self._wake.clear()
                try:
                    await self.tick()
                except asyncio.CancelledError:
                    raise
                except Exception:
                    log.exception("watchdog loop error")
                with contextlib.suppress(TimeoutError):
                    await asyncio.wait_for(self._wake.wait(), timeout=self._check_interval_s)
        finally:
            self._wake = None
            self._loop = None
