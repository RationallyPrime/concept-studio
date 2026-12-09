"""The one error envelope every response uses (POD-SPEC §2.2)."""

from __future__ import annotations

from collections.abc import Sequence
from typing import Any

from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse

SECRET_FIELDS: frozenset[str] = frozenset({"hf_token", "api_key", "runpod_api_key"})


def redact_control_body(path: str) -> bool:
    return path == "/watchdog" or path.endswith("/checkpoint-token")


def _redact_value(value: Any) -> Any:
    if isinstance(value, dict):
        return {
            key: "***" if key in SECRET_FIELDS and item is not None else _redact_value(item)
            for key, item in value.items()
        }
    if isinstance(value, list):
        return [_redact_value(item) for item in value]
    return value


def redact_validation_errors(
    errors: Sequence[Any], *, strip_raw_input: bool = False
) -> list[dict[str, Any]]:
    redacted: list[dict[str, Any]] = []
    for raw in errors:
        error = dict(raw)
        loc = tuple(error.get("loc") or ())
        if "input" in error:
            if strip_raw_input or any(part in SECRET_FIELDS for part in loc):
                error["input"] = "***"
            else:
                value = error["input"]
                if isinstance(value, str | bytes):
                    text = (
                        value.decode("utf-8", errors="ignore")
                        if isinstance(value, bytes)
                        else value
                    )
                    if any(name in text for name in SECRET_FIELDS):
                        error["input"] = "***"
                else:
                    error["input"] = _redact_value(value)
        ctx = error.get("ctx")
        if isinstance(ctx, dict):
            error["ctx"] = {
                key: str(val) if isinstance(val, BaseException) else val for key, val in ctx.items()
            }
        redacted.append(error)
    return redacted


class AgentError(Exception):
    """An error with an HTTP status and a stable ``code``."""

    status: int = 500
    code: str = "internal"

    def __init__(self, message: str, *, detail: Any = None) -> None:
        super().__init__(message)
        self.message = message
        self.detail = detail

    def envelope(self) -> dict[str, Any]:
        return {"error": {"code": self.code, "message": self.message, "detail": self.detail}}


class SpawnFailed(AgentError):
    """The supervisor could not launch the executable and rolled back admission."""

    status, code = 500, "spawn_failed"


class BadRequest(AgentError):
    status, code = 400, "bad_request"


class PodIdMismatch(AgentError):
    status, code = 400, "pod_id_mismatch"


class Unauthorized(AgentError):
    status, code = 401, "unauthorized"


class NotFound(AgentError):
    status, code = 404, "not_found"


class AlreadyRunning(AgentError):
    status, code = 409, "already_running"


class PayloadTooLarge(AgentError):
    """A request body above the agent's cap, or one sent chunked (no ``Content-Length``)."""

    status, code = 413, "payload_too_large"


class Unavailable(AgentError):
    """The service's program is not in this image (vLLM on a trainer image without captioning)."""

    status, code = 409, "unavailable"


class GpuBusy(AgentError):
    status, code = 409, "gpu_busy"


class NotRunning(AgentError):
    status, code = 409, "not_running"


class WatchdogStopping(AgentError):
    status, code = 409, "watchdog_stopping"


class WatchdogTriggered(AgentError):
    status, code = 409, "watchdog_triggered"


class InvalidParams(AgentError):
    status, code = 422, "invalid_params"


class GpuCount(AgentError):
    status, code = 422, "gpu_count"


class UnknownGpu(AgentError):
    status, code = 422, "unknown_gpu"


class Validation(AgentError):
    status, code = 422, "validation"


class GpuInventoryUnavailable(AgentError):
    """nvidia-smi could not answer right now; the GPUs may well be present and in use."""

    status, code = 503, "gpu_inventory_unavailable"


def install_handlers(app: FastAPI) -> None:
    @app.exception_handler(AgentError)
    async def _agent_error(_: Request, error: AgentError) -> JSONResponse:
        return JSONResponse(status_code=error.status, content=error.envelope())

    @app.exception_handler(RequestValidationError)
    async def _validation(request: Request, error: RequestValidationError) -> JSONResponse:
        return JSONResponse(
            status_code=422,
            content={
                "error": {
                    "code": "validation",
                    "message": "request validation failed",
                    "detail": redact_validation_errors(
                        error.errors(),
                        strip_raw_input=redact_control_body(request.url.path),
                    ),
                }
            },
        )

    @app.exception_handler(Exception)
    async def _internal(_: Request, error: Exception) -> JSONResponse:
        # The traceback goes to the server log via uvicorn; the client gets no internals.
        return JSONResponse(
            status_code=500,
            content={"error": {"code": "internal", "message": "internal error", "detail": None}},
        )
