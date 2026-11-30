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
from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator

from .errors import Validation, WatchdogStopping
from .settings import Settings
from .supervisor import Supervisor

log = logging.getLogger(__name__)

WatchdogState = Literal["disarmed", "armed", "stopping", "triggered"]
TriggerReason = Literal["budget_cap_reached", "idle_timeout_reached"]

PASSIVE_SERVICES: frozenset[str] = frozenset({"tensorboard", "vllm"})
POD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]{0,63}$")
RUNPOD_API_HOST = "api.runpod.io"
RUNPOD_API_ORIGIN = f"https://{RUNPOD_API_HOST}"

DEFAULT_CHECK_INTERVAL_S = 1.0
DEFAULT_SHUTDOWN_GRACE_S = 8.0
DEFAULT_RETRY_DELAYS_S: tuple[float, ...] = (1.0, 2.0, 4.0)
STOP_HTTP_TIMEOUT_S = 15.0
MAX_IDLE_MINUTES = 10080
RETRYABLE_STOP_STATUSES: frozenset[int] = frozenset({408, 409, 429, *range(500, 600)})
_ERROR_TEXT_LIMIT = 200


def default_runpod_stop_url(pod_id: str) -> str:
    return f"{RUNPOD_API_ORIGIN}/v2/pods/{pod_id}/action"


def _scrub(text: str, secret: str | None) -> str:
    cleaned = " ".join(text.split())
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
    spent_before_arm_usd: float | None = None
    hourly_rate_usd: float | None = None
    idle_minutes: int = Field(default=15, ge=1, le=MAX_IDLE_MINUTES)
    keep_running_when_idle: bool = False
    outputs_unsettled: bool = False
    pod_id: str | None = None
    runpod_api_key: str | None = Field(default=None, repr=False)
    runpod_stop_url: str | None = None
    reset_idle: bool = False

    @field_validator("budget_usd", mode="before")
    @classmethod
    def _reject_bool_budget(cls, value: Any) -> Any:
        if isinstance(value, bool):
            raise ValueError("budget_usd must be a number")
        return value

    @field_validator("budget_usd")
    @classmethod
    def _check_budget(cls, value: float | None) -> float | None:
        if value is not None and (not math.isfinite(value) or value <= 0.0):
            raise ValueError("budget_usd must be a finite number greater than 0")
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
    spent_before_arm_usd: float
    hourly_rate_usd: float | None
    estimated_spent_usd: float
    remaining_usd: float | None
    idle_seconds: float
    idle_minutes: int | None
    keep_running_when_idle: bool
    outputs_unsettled: bool
    pod_id: str | None
    can_self_stop_pod: bool
    triggered_reason: TriggerReason | None
    triggered_at: str | None
    stop_attempt_error: str | None


@dataclass(frozen=True)
class WatchdogOptions:
    monotonic: Callable[[], float] = time.monotonic
    now_utc: Callable[[], datetime] = lambda: datetime.now(UTC)
    check_interval_s: float = DEFAULT_CHECK_INTERVAL_S
    shutdown_grace_s: float = DEFAULT_SHUTDOWN_GRACE_S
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
        self._retry_delays_s = tuple(opts.retry_delays_s)
        self._sleep = opts.sleep
        self._http_transport = opts.http_transport

        self._lock = threading.Lock()
        self._wake: asyncio.Event | None = None
        self._loop: asyncio.AbstractEventLoop | None = None
        self._generation = 0
        self._active_uploads = 0

        self._state: WatchdogState = "disarmed"
        self._budget_usd: float | None = None
        self._hourly_rate_usd: float | None = None
        self._accrued_spent_usd: float = 0.0
        self._spend_epoch: float | None = None
        self._frozen_spent_usd: float | None = None
        self._idle_minutes: int | None = None
        self._keep_running_when_idle: bool = False
        self._outputs_unsettled: bool = False
        self._last_activity_monotonic: float | None = None
        self._frozen_idle_seconds: float | None = None
        self._pod_id: str | None = None
        self._runpod_api_key: str | None = None
        self._runpod_stop_url: str | None = None
        self._triggered_reason: TriggerReason | None = None
        self._triggered_at: datetime | None = None
        self._stop_attempt_error: str | None = None

    def __repr__(self) -> str:
        with self._lock:
            return (
                f"Watchdog(state={self._state!r}, armed={self._state in ('armed', 'stopping')}, "
                f"can_self_stop_pod={bool(self._runpod_api_key and self._pod_id)})"
            )

    def has_active_service(self) -> bool:
        return any(
            service.name not in PASSIVE_SERVICES
            and (service.state in ("running", "stuck") or service.group_alive)
            for service in self._supervisor.states()
        )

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

    def clear_secrets(self) -> None:
        with self._lock:
            self._runpod_api_key = None

    def _wake_loop(self) -> None:
        wake = self._wake
        loop = self._loop
        if wake is None or loop is None or loop.is_closed():
            return
        try:
            running = asyncio.get_running_loop()
        except RuntimeError:
            running = None
        if running is loop:
            wake.set()
        else:
            with contextlib.suppress(RuntimeError):
                loop.call_soon_threadsafe(wake.set)

    def _estimated_spent_locked(self, now_mono: float) -> float:
        if self._state == "disarmed":
            return 0.0
        if self._frozen_spent_usd is not None:
            return self._frozen_spent_usd
        epoch = self._spend_epoch if self._spend_epoch is not None else now_mono
        elapsed_s = max(0.0, now_mono - epoch)
        return self._accrued_spent_usd + (elapsed_s / 3600.0) * (self._hourly_rate_usd or 0.0)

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
        remaining = (
            max(0.0, self._budget_usd - spent)
            if self._budget_usd is not None and self._state != "disarmed"
            else None
        )
        return WatchdogStatus(
            armed=self._state in ("armed", "stopping"),
            state=self._state,
            budget_usd=self._budget_usd,
            spent_before_arm_usd=self._accrued_spent_usd,
            hourly_rate_usd=self._hourly_rate_usd,
            estimated_spent_usd=spent,
            remaining_usd=remaining,
            idle_seconds=idle_s,
            idle_minutes=self._idle_minutes,
            keep_running_when_idle=self._keep_running_when_idle,
            outputs_unsettled=self._outputs_unsettled,
            pod_id=self._pod_id,
            can_self_stop_pod=bool(self._runpod_api_key and self._pod_id),
            triggered_reason=self._triggered_reason,
            triggered_at=_format_utc(self._triggered_at),
            stop_attempt_error=self._stop_attempt_error,
        )

    def status(self, *, active: bool | None = None) -> WatchdogStatus:
        is_active = self.has_active_service() if active is None else active
        with self._lock:
            return self._status_locked(active=is_active)

    def disarm(self) -> WatchdogStatus:
        with self._lock:
            self._generation += 1
            self._state = "disarmed"
            self._budget_usd = None
            self._hourly_rate_usd = None
            self._accrued_spent_usd = 0.0
            self._spend_epoch = None
            self._frozen_spent_usd = None
            self._idle_minutes = None
            self._keep_running_when_idle = False
            self._outputs_unsettled = False
            self._last_activity_monotonic = None
            self._frozen_idle_seconds = None
            self._pod_id = None
            self._runpod_api_key = None
            self._runpod_stop_url = None
            self._triggered_reason = None
            self._triggered_at = None
            self._stop_attempt_error = None
            status = self._status_locked(active=False)
        self._wake_loop()
        return status

    def configure(
        self, req: WatchdogConfigRequest, *, active: bool | None = None
    ) -> WatchdogStatus:
        if not req.enabled:
            return self.disarm()

        assert req.budget_usd is not None
        assert req.hourly_rate_usd is not None
        is_active = self.has_active_service() if active is None else active
        env_pod_id = _valid_pod_id(os.environ.get("RUNPOD_POD_ID"))

        with self._lock:
            if self._state == "stopping":
                raise WatchdogStopping("watchdog is currently stopping the pod")

            if "pod_id" in req.model_fields_set:
                resolved_pod_id = req.pod_id if req.pod_id is not None else env_pod_id
            elif self._state != "disarmed":
                resolved_pod_id = self._pod_id or env_pod_id
            else:
                resolved_pod_id = env_pod_id

            if "runpod_api_key" in req.model_fields_set:
                if req.runpod_api_key is None or req.runpod_api_key == "":
                    resolved_key: str | None = None
                else:
                    resolved_key = req.runpod_api_key
            elif self._state != "disarmed":
                resolved_key = self._runpod_api_key
            else:
                resolved_key = None

            if resolved_key is not None and resolved_pod_id is None:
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
                prior_spent = (
                    self._frozen_spent_usd
                    if self._frozen_spent_usd is not None
                    else self._accrued_spent_usd
                )
                self._accrued_spent_usd = (
                    max(prior_spent, req.spent_before_arm_usd)
                    if req.spent_before_arm_usd is not None
                    else prior_spent
                )
                self._frozen_spent_usd = None
                self._frozen_idle_seconds = None
                self._spend_epoch = now_mono
                self._last_activity_monotonic = now_mono
                self._state = "armed"
                self._triggered_reason = None
                self._triggered_at = None
                self._stop_attempt_error = None
                self._generation += 1
            else:
                self._accrued_spent_usd = req.spent_before_arm_usd or 0.0
                self._frozen_spent_usd = None
                self._frozen_idle_seconds = None
                self._spend_epoch = now_mono
                self._last_activity_monotonic = now_mono
                self._state = "armed"
                self._triggered_reason = None
                self._triggered_at = None
                self._stop_attempt_error = None
                self._generation += 1

            self._budget_usd = req.budget_usd
            self._hourly_rate_usd = req.hourly_rate_usd
            self._idle_minutes = req.idle_minutes
            self._keep_running_when_idle = req.keep_running_when_idle
            self._outputs_unsettled = req.outputs_unsettled
            self._pod_id = resolved_pod_id
            self._runpod_api_key = resolved_key
            self._runpod_stop_url = resolved_stop_url
            status = self._status_locked(active=is_active)

        self._wake_loop()
        return status

    async def tick(self) -> TriggerReason | None:
        active = await run_in_threadpool(self.has_active_service)
        with self._lock:
            if self._state != "armed":
                return None
            now_mono = self._monotonic()
            spent = self._estimated_spent_locked(now_mono)
            idle_s = self._idle_seconds_locked(now_mono, active=active)
            reason: TriggerReason | None = None
            if self._budget_usd is not None and spent >= self._budget_usd:
                reason = "budget_cap_reached"
            elif (
                not self._keep_running_when_idle
                and not self._outputs_unsettled
                and not active
                and self._active_uploads == 0
                and self._idle_minutes is not None
                and idle_s >= self._idle_minutes * 60.0
            ):
                reason = "idle_timeout_reached"
            if reason is None:
                return None

            self._state = "stopping"
            self._triggered_reason = reason
            self._triggered_at = self._now_utc()
            self._frozen_spent_usd = spent
            self._frozen_idle_seconds = idle_s
            self._stop_attempt_error = None
            generation = self._generation
            pod_id = self._pod_id
            api_key = self._runpod_api_key
            stop_url = self._runpod_stop_url
            budget = self._budget_usd or 0.0

        log.warning(
            "watchdog triggered: reason=%s estimated_spent_usd=%.4f budget_usd=%.4f can_self_stop=%s",
            reason,
            spent,
            budget,
            bool(api_key and pod_id),
        )
        await self._execute_stop(
            generation=generation,
            pod_id=pod_id,
            api_key=api_key,
            stop_url=stop_url,
        )
        return reason

    async def _execute_stop(
        self,
        *,
        generation: int,
        pod_id: str | None,
        api_key: str | None,
        stop_url: str | None,
    ) -> None:
        try:
            await run_in_threadpool(self._supervisor.shutdown, self._shutdown_grace_s)
        except Exception:
            log.exception("watchdog failed while stopping local services")

        stop_error: str | None = None
        if api_key and pod_id:
            target = stop_url or default_runpod_stop_url(pod_id)
            stop_error = await self._request_pod_stop(
                generation=generation,
                url=target,
                api_key=api_key,
            )

        with self._lock:
            if self._generation != generation:
                return
            self._state = "triggered"
            self._stop_attempt_error = stop_error

        if stop_error is not None:
            log.error("watchdog pod stop failed: %s", stop_error)
        elif api_key and pod_id:
            log.info("watchdog pod stop accepted by RunPod")
        else:
            log.info("watchdog stopped local services without RunPod credential")

    async def _request_pod_stop(
        self,
        *,
        generation: int,
        url: str,
        api_key: str,
    ) -> str | None:
        delays: tuple[float | None, ...] = (*self._retry_delays_s, None)
        last_error = "RunPod stop failed"
        async with httpx.AsyncClient(
            timeout=httpx.Timeout(STOP_HTTP_TIMEOUT_S, connect=10.0),
            follow_redirects=False,
            trust_env=False,
            transport=self._http_transport,
        ) as client:
            for delay in delays:
                with self._lock:
                    if self._generation != generation:
                        return None
                try:
                    response = await client.post(
                        url,
                        headers={
                            "Authorization": f"Bearer {api_key}",
                            "Content-Type": "application/json",
                        },
                        json={"action": "stop"},
                    )
                except httpx.HTTPError as error:
                    last_error = _scrub(
                        f"RunPod stop request failed ({type(error).__name__}: {error})",
                        api_key,
                    )
                    if delay is not None:
                        await self._sleep(delay)
                        continue
                    return last_error

                if 200 <= response.status_code < 300:
                    return None

                detail = _extract_error_detail(response)
                last_error = _scrub(
                    f"RunPod stop returned {response.status_code}: {detail}", api_key
                )
                if response.status_code in RETRYABLE_STOP_STATUSES and delay is not None:
                    await self._sleep(delay)
                    continue
                return last_error
        return last_error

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
