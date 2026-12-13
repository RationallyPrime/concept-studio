"""FastAPI app factory: the routes of POD-SPEC §2 over the supervisor, plan and events modules.

What a client can observe is decided here and in ``errors.py``:

- ``EdgeGuard``, a pure-ASGI middleware ahead of routing, answers ``401`` from the headers
  alone, before a byte of the body is read, then refuses bodies above ``MAX_BODY_BYTES`` (or
  sent chunked, without a ``Content-Length``) with ``413``. The proxy URL is public (POD-SPEC
  §1), and FastAPI buffers the whole body before any dependency runs, so without this guard an
  anonymous client could fill the pod's RAM with request bodies;
- every route, ``/health`` included, also runs ``require_bearer`` as an app-level dependency:
  the second line of defence, and what keeps ``create_app`` honest without the middleware;
- FastAPI answers two things before that dependency runs (an unmatched path or method, and a
  body that is not JSON); ``_install_edge_handlers`` folds both into the error envelope and
  checks the bearer first, so an unauthenticated client never sees anything but ``401``;
- ``/tensorboard`` proxies the catalog's fixed loopback TensorBoard port; a browser reaches it
  with the derived session cookie that ``POST /tensorboard-session`` issues (``auth.py``);
- ``/runs/{id}/files`` serves the run's output directory and nothing else, and
  ``/runs/{id}/log-files`` its ``trainer.log`` and TensorBoard event files (``artifacts.py``);
- the lifespan's exit stops every running child: the agent is PID 1, so its shutdown is the
  container's.
"""

from __future__ import annotations

import asyncio
import contextlib
import inspect
import json
import os
from collections.abc import AsyncGenerator
from datetime import UTC, datetime
from pathlib import Path
from typing import Annotated, Any, Literal

import httpx
from fastapi import Depends, FastAPI, Query, Request, Response
from fastapi.concurrency import run_in_threadpool
from fastapi.exceptions import RequestValidationError
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel, ConfigDict, Field, SecretStr
from starlette.datastructures import Headers
from starlette.exceptions import HTTPException
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from . import __version__, production, telemetry
from .artifacts import (
    RunFiles,
    RunOutputs,
    list_run_files,
    list_run_logs,
    resolve_comfy_output,
    resolve_log_file,
    resolve_run_file,
)
from .auth import (
    TENSORBOARD_COOKIE,
    TENSORBOARD_PREFIX,
    TENSORBOARD_SESSION_PATH,
    Authenticator,
    require_bearer,
)
from .catalog import CATALOG
from .errors import (
    AgentError,
    BadRequest,
    NotFound,
    NotRunning,
    PayloadTooLarge,
    Unauthorized,
    Unavailable,
    Validation,
    install_handlers,
    redact_control_body,
    redact_validation_errors,
)
from .events import RUN_ID_RE, summarize_run
from .gpus import FakeBackend, GpuBackend, InventoryUnavailable, NvidiaSmiBackend
from .plan import PlanRequest, PlanResponse, plan
from .progress_telemetry import INTERVAL_S, ProgressReporter
from .samples import SampleGrid, keep_checkpoint, sample_grid
from .settings import Settings, load_settings
from .storage import storage_usage
from .supervisor import Supervisor
from .uploads import MAX_UPLOAD_BYTES, UploadWriter
from .watchdog import (
    PASSIVE_SERVICES,
    Watchdog,
    WatchdogConfigRequest,
    WatchdogOptions,
    WatchdogStatus,
)

# pydantic's error type for a request body that does not parse as JSON (POD-SPEC §2.2: 400).
JSON_INVALID = "json_invalid"
# Envelope codes for what the router answers on its own (an unmatched path is 404, a wrong
# method 405); a status the §2.2 table does not name maps by its class.
_ROUTER_CODES = {400: "bad_request", 401: "unauthorized", 404: "not_found", 422: "validation"}
# Ordinary control bodies are small JSON. Binary PUT uploads have a separate streaming cap.
MAX_BODY_BYTES = 1 << 20
# Ceiling of ``timeout_s`` on a stop. The RunPod proxy cuts every request at 100 s (§1), so a
# longer SIGTERM wait would finish unobserved: the client gets a 524, the agent carries on.
MAX_STOP_TIMEOUT_S = 90.0
# Scope key under which ``EdgeGuard`` files the overflow it raised while the body was being
# read; FastAPI turns any error there into a bare 400, and ``_router_error`` restores the 413.
_OVERFLOW_KEY = "podagent.overflow"


class StartRequest(BaseModel):
    """``POST /services/{name}/start`` body: ``gpus`` defaults to ``[]``, ``params`` to ``{}``."""

    model_config = ConfigDict(extra="forbid")

    gpus: list[int] = []
    params: dict[str, Any] = {}


class CheckpointTokenRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    run_id: str
    hf_token: SecretStr = Field(min_length=1, max_length=4096)


class StopRequest(BaseModel):
    """``POST /services/{name}/stop`` body, optional: SIGTERM grace before SIGKILL, 1-90 s.

    The call blocks for the whole wait, so the ceiling keeps it inside the proxy's 100 s.
    """

    model_config = ConfigDict(extra="forbid")

    timeout_s: float = Field(default=30.0, ge=1, le=MAX_STOP_TIMEOUT_S)


def make_backend(settings: Settings) -> GpuBackend:
    if settings.fake_gpus is not None:
        return FakeBackend(settings.fake_gpus)
    return NvidiaSmiBackend()


def _envelope(error: AgentError) -> JSONResponse:
    return JSONResponse(status_code=error.status, content=error.envelope())


def _denied(request: Request, auth: Authenticator) -> JSONResponse | None:
    """The ``401`` envelope when ``request`` carries no valid credential, else ``None``."""
    try:
        auth.check(request.url.path, request.headers.get("authorization"), request.cookies)
    except Unauthorized as error:
        return _envelope(error)
    return None


class EdgeGuard:
    """Pure-ASGI middleware ahead of routing: bearer, then body size, before any body is read.

    Starlette's own middleware stack (and so FastAPI's routing, which buffers the whole body
    before route dependencies run) sits behind this. A request that fails here is answered
    from its headers alone; ``receive`` is never called, so no body is buffered. A request
    that passes gets a ``receive`` that counts what the app actually reads and aborts the
    read past the cap, in case the declared ``Content-Length`` lied (a conforming server never
    delivers more than it declares; this costs nothing). FastAPI reports the aborted read as a
    bare 400, so the error is also filed on the scope for ``_router_error`` to answer as 413.
    """

    def __init__(
        self, app: ASGIApp, *, auth: Authenticator, max_body_bytes: int = MAX_BODY_BYTES
    ) -> None:
        self.app = app
        self.auth = auth
        self.max_body_bytes = max_body_bytes

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        error = self.reject(
            Headers(scope=scope),
            path=scope["path"],
            method=scope["method"],
            cookies=Request(scope).cookies,
        )
        if error is not None:
            await _envelope(error)(scope, receive, send)
            return
        await self.app(scope, self._counted(scope, receive), send)

    def reject(
        self,
        headers: Headers,
        *,
        path: str = "",
        method: str = "GET",
        cookies: dict[str, str] | None = None,
    ) -> AgentError | None:
        """The error this request earns from its headers, or ``None`` to let it through."""
        try:
            self.auth.check(path, headers.get("authorization"), cookies or {})
        except Unauthorized as error:
            return error
        maximum = self._limit(path, method)
        if "chunked" in headers.get("transfer-encoding", "").lower():
            return PayloadTooLarge(
                "chunked request bodies are not accepted; send a Content-Length",
                detail={"max_bytes": maximum},
            )
        declared = headers.get("content-length")
        if declared is None:
            if maximum == MAX_UPLOAD_BYTES:
                return PayloadTooLarge("Uploads require an accurate Content-Length")
            return None
        try:
            length = int(declared)
        except ValueError:
            length = -1
        if length < 0:
            return BadRequest("invalid Content-Length header")
        if length > maximum:
            return PayloadTooLarge(
                f"request body of {length} bytes exceeds the {maximum}-byte limit",
                detail={"content_length": length, "max_bytes": maximum},
            )
        return None

    def _limit(self, path: str, method: str) -> int:
        if method == "PUT" and path == "/take-input":
            return 4 * 1024 * 1024
        parts = path.split("/")
        return (
            MAX_UPLOAD_BYTES
            if method == "PUT" and len(parts) == 4 and parts[1] == "uploads"
            else self.max_body_bytes
        )

    def _counted(self, scope: Scope, receive: Receive) -> Receive:
        received = 0
        maximum = self._limit(scope["path"], scope["method"])

        async def counted() -> Message:
            nonlocal received
            message = await receive()
            if message["type"] == "http.request":
                received += len(message.get("body", b""))
                if received > maximum:
                    error = PayloadTooLarge(
                        f"request body exceeds the {maximum}-byte limit",
                        detail={"max_bytes": maximum},
                    )
                    scope[_OVERFLOW_KEY] = error
                    raise error
            return message

        return counted


def _install_edge_handlers(app: FastAPI, auth: Authenticator) -> None:
    """Envelope and bearer check for the answers FastAPI gives before route dependencies run.

    ``install_handlers`` (errors.py) owns the envelope for agent errors and for validation
    errors; this adds the two cases it cannot see from inside a route and must be installed
    after it, since it wraps the validation handler it registered.
    """
    validation_handler = app.exception_handlers[RequestValidationError]

    @app.exception_handler(HTTPException)
    async def _router_error(request: Request, error: HTTPException) -> Response:
        # An unmatched path or method is answered by the router; no dependency ever ran.
        if (denied := _denied(request, auth)) is not None:
            return denied
        overflow = request.scope.get(_OVERFLOW_KEY)
        if isinstance(overflow, AgentError):
            # FastAPI reports any failure while reading the body as a 400; this one was ours.
            return _envelope(overflow)
        status = error.status_code
        code = _ROUTER_CODES.get(status, "internal" if status >= 500 else "bad_request")
        return JSONResponse(
            status_code=status,
            content={"error": {"code": code, "message": str(error.detail), "detail": None}},
            headers=error.headers,
        )

    @app.exception_handler(RequestValidationError)
    async def _body_error(request: Request, error: RequestValidationError) -> Response:
        if (denied := _denied(request, auth)) is not None:
            return denied
        errors = redact_validation_errors(
            error.errors(),
            strip_raw_input=redact_control_body(request.url.path),
        )
        if any(item.get("type") == JSON_INVALID for item in errors):
            return _envelope(BadRequest("request body is not valid JSON", detail=errors))
        result = validation_handler(request, error)
        return await result if inspect.isawaitable(result) else result


def create_app(
    settings: Settings | None = None,
    backend: GpuBackend | None = None,
    *,
    watchdog_options: WatchdogOptions | None = None,
) -> FastAPI:
    settings = settings or load_settings()
    backend = backend or make_backend(settings)
    settings.paths.ensure()

    @contextlib.asynccontextmanager
    async def lifespan(app: FastAPI) -> AsyncGenerator[None, None]:
        async def report_progress() -> None:
            reporter = ProgressReporter(app.state.supervisor)
            while True:
                await asyncio.sleep(INTERVAL_S)
                try:
                    await run_in_threadpool(reporter.collect)
                except Exception:
                    telemetry.report_collection_failure()

        task = asyncio.create_task(report_progress()) if settings.telemetry is not None else None
        watchdog_task = asyncio.create_task(app.state.watchdog.run_loop())
        try:
            yield
        finally:
            watchdog_task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await watchdog_task
            await app.state.watchdog.shutdown()
            if task is not None:
                task.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await task
        await run_in_threadpool(app.state.supervisor.shutdown)

    app = FastAPI(
        title="podagent",
        version=__version__,
        lifespan=lifespan,
        dependencies=[Depends(require_bearer)],
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
        telemetry={"tracing": False, "metrics": False, "logs": False, "auto_configure": False},
    )
    app.state.settings = settings
    app.state.backend = backend
    app.state.supervisor = Supervisor(settings, backend)
    app.state.watchdog = Watchdog(settings, app.state.supervisor, watchdog_options)
    app.state.supervisor.set_before_spawn(app.state.watchdog.require_service_start_allowed)
    uploads = UploadWriter(settings.paths)
    auth = app.state.auth = Authenticator(settings.token)
    install_handlers(app)
    _install_edge_handlers(app, auth)
    app.add_middleware(EdgeGuard, auth=auth, max_body_bytes=MAX_BODY_BYTES)
    if settings.telemetry is not None:
        telemetry.configure(app, settings.telemetry, __version__)

    def supervisor() -> Supervisor:
        return app.state.supervisor

    def watchdog() -> Watchdog:
        return app.state.watchdog

    def secure_cookie(request: Request) -> bool:
        return settings.fake_gpus is None or request.url.scheme == "https"

    @app.put("/uploads/{name}/{file_name}")
    async def upload(request: Request, name: str, file_name: str) -> dict[str, str | int]:
        try:
            with watchdog().track_upload():
                return await uploads.write(request, name, file_name)
        except OSError as error:
            raise AgentError(
                "Could not write the local upload. Check storage usage and retry."
            ) from error

    def require_render_image() -> None:
        if not settings.fake and not CATALOG["comfy"].available(settings.paths):
            raise Unavailable("This image does not include the managed render runtime.")

    @app.get("/comfy-output")
    def comfy_output(
        filename: str,
        output_type: Annotated[Literal["output"], Query(alias="type")],
        subfolder: str = "",
    ) -> FileResponse:
        require_render_image()
        real = resolve_comfy_output(settings.paths.workspace, subfolder, filename)
        return FileResponse(real, media_type="application/octet-stream", filename=real.name)

    @app.put("/take-input")
    async def stage_take_input(request: Request) -> dict[str, str | int]:
        owner = request.headers.get("X-Take-ID", "")
        watchdog().require_service_start_allowed(owner)
        require_render_image()
        with watchdog().track_upload():
            chunk = await request.body()
            watchdog().require_service_start_allowed(owner)
            try:
                return await run_in_threadpool(
                    production.install, request.headers, chunk, settings.paths.prefix / "ComfyUI"
                )
            except ValueError as error:
                raise BadRequest(str(error)) from error
            except (ImportError, OSError) as error:
                raise Unavailable(
                    "Could not stage the render input. Check the runtime and disk."
                ) from error

    @app.post(TENSORBOARD_SESSION_PATH)
    def tensorboard_session(request: Request, response: Response) -> dict[str, Any]:
        # Bearer only: this path is outside /tensorboard, so a session cannot renew itself.
        session = auth.issue_tensorboard_session()
        secure = secure_cookie(request)
        response.set_cookie(
            TENSORBOARD_COOKIE,
            session.value,
            max_age=session.max_age_s,
            path=TENSORBOARD_PREFIX,
            httponly=True,
            secure=secure,
            samesite="strict",
        )
        return {
            "cookie": TENSORBOARD_COOKIE,
            "value": session.value,
            "path": TENSORBOARD_PREFIX,
            "max_age_s": session.max_age_s,
            "expires_at": datetime.fromtimestamp(session.expires_at, tz=UTC).strftime(
                "%Y-%m-%dT%H:%M:%SZ"
            ),
            "secure": secure,
            "http_only": True,
            "same_site": "strict",
            "url": TENSORBOARD_PREFIX + "/",
        }

    @app.api_route(TENSORBOARD_PREFIX, methods=["GET", "POST", "HEAD"])
    @app.api_route(TENSORBOARD_PREFIX + "/{path:path}", methods=["GET", "POST", "HEAD"])
    async def tensorboard(request: Request, path: str = "") -> Response:
        del path  # the route's original path and query are forwarded to the fixed local service
        target = httpx.URL(
            scheme="http",
            host="127.0.0.1",
            port=CATALOG["tensorboard"].port,
            path=request.url.path,
            query=request.url.query.encode(),
        )
        headers = {
            name: value
            for name, value in request.headers.items()
            if name in {"accept", "content-type", "if-none-match", "if-modified-since"}
        }
        try:
            async with httpx.AsyncClient(timeout=30, trust_env=False) as client:
                upstream = await client.request(
                    request.method, target, headers=headers, content=await request.body()
                )
        except httpx.ConnectError as error:
            # Nothing listens on the catalog port: the service is not started (or has died).
            raise NotRunning("TensorBoard is not running") from error
        except httpx.HTTPError as error:
            raise AgentError("cannot reach local TensorBoard") from error
        return Response(
            upstream.content,
            status_code=upstream.status_code,
            headers={
                name: value
                for name, value in upstream.headers.items()
                if name in {"content-type", "cache-control", "etag", "last-modified", "location"}
            },
        )

    @app.get("/health")
    def health() -> dict[str, Any]:
        try:
            gpu_count: int | None = len(backend.list_gpus())
        except InventoryUnavailable:
            gpu_count = None
        return {
            "status": "ok",
            "version": __version__,
            "workspace": str(settings.paths.workspace),
            "gpu_backend": backend.kind,
            "gpu_count": gpu_count,
            "runpod": {
                "pod_id": os.environ.get("RUNPOD_POD_ID"),
                "public_ip": os.environ.get("RUNPOD_PUBLIC_IP"),
            },
            "time": datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "watchdog": True,
            "watchdog_pod_key": watchdog().has_pod_env_key,
            "watchdog_renewable_output_hold": True,
            "watchdog_scoped_budgets": True,
        }

    @app.get("/watchdog", response_model=WatchdogStatus)
    async def get_watchdog() -> WatchdogStatus:
        active = await watchdog().probe_active_work_if_armed()
        return watchdog().status(active=active)

    @app.put("/watchdog", response_model=WatchdogStatus)
    async def put_watchdog(body: WatchdogConfigRequest) -> WatchdogStatus:
        active = await watchdog().probe_active_work_if_armed()
        return watchdog().configure(body, active=active)

    @app.delete("/watchdog", response_model=WatchdogStatus)
    async def delete_watchdog() -> WatchdogStatus:
        return watchdog().disarm()

    @app.get("/storage")
    def storage() -> dict[str, int | bool]:
        supervisor().states()  # persist newly observed terminal state before planning retention
        return storage_usage(settings.paths)

    @app.get("/gpus")
    def gpus() -> dict[str, Any]:
        return {"gpus": supervisor().inventory()}

    @app.post("/plan", response_model=PlanResponse)
    def plan_route(body: PlanRequest) -> PlanResponse:
        # An explicit gpu_count needs no inventory; otherwise an unreadable one is 503, never
        # "no GPUs".
        count = body.gpu_count if body.gpu_count is not None else supervisor().gpu_count()
        return plan(body, count)

    @app.get("/services")
    def services() -> dict[str, Any]:
        return {"services": [state.model_dump(mode="json") for state in supervisor().states()]}

    @app.get("/services/{name}")
    def service(name: str) -> dict[str, Any]:
        return supervisor().state(name).model_dump(mode="json")

    @app.post("/services/{name}/start", status_code=201)
    def start(name: str, body: StartRequest) -> dict[str, Any]:
        watchdog().require_service_start_allowed()
        started = supervisor().start(name, body.gpus, body.params)
        if name not in PASSIVE_SERVICES:
            watchdog().note_activity()
        return started.model_dump(mode="json")

    @app.put("/services/{name}/checkpoint-token", status_code=204)
    def refresh_checkpoint_token(name: str, body: CheckpointTokenRequest) -> Response:
        token = body.hf_token.get_secret_value()
        if any(character.isspace() for character in token):
            raise Validation("invalid checkpoint access token")
        supervisor().refresh_checkpoint_hf_token(name, body.run_id, token)
        return Response(status_code=204)

    @app.post("/services/{name}/stop")
    def stop(name: str, body: StopRequest | None = None) -> dict[str, Any]:
        timeout = body.timeout_s if body is not None else StopRequest().timeout_s
        return supervisor().stop(name, timeout).model_dump(mode="json")

    @app.get("/services/{name}/logs")
    def logs(name: str, tail: int = Query(default=200, ge=1, le=5000)) -> dict[str, Any]:
        return supervisor().logs(name, tail).model_dump(mode="json")

    def run_dir_or_404(run_id: str) -> Path:
        if not RUN_ID_RE.match(run_id):
            raise Validation("invalid run id", detail={"field": "run_id", "value": run_id})
        run_dir = settings.paths.run_dir(run_id)
        if not run_dir.is_dir():
            raise NotFound(f"no run {run_id!r}")
        return run_dir

    @app.get("/runs/{run_id}/events")
    def events(run_id: str) -> dict[str, Any]:
        logdir = run_dir_or_404(run_id) / "tensorboard"
        return summarize_run(run_id, logdir).model_dump(mode="json")

    @app.get("/runs/{run_id}/config")
    def run_config(run_id: str) -> dict[str, Any]:
        run_dir = run_dir_or_404(run_id)
        path = run_dir / "run.json"
        if not path.is_file():
            raise NotFound(f"no training config for run {run_id!r}")
        config = json.loads(path.read_text())
        for key in ("hf_token", "api_key"):
            config.pop(key, None)
        manifest = run_dir / "dataset-manifest.json"
        dataset = json.loads(manifest.read_text()) if manifest.is_file() else {}
        return {
            "run_id": run_id,
            "config": config,
            "dataset": {
                key: dataset[key] for key in ("repo_id", "revision", "count") if key in dataset
            },
        }

    @app.get("/runs/{run_id}/log")
    def run_log(run_id: str, tail: int = Query(default=200, ge=1, le=5000)) -> dict[str, Any]:
        # The trainer log persists on the volume: readable for runs from earlier agent
        # lifetimes, which /services/trainer-*/logs cannot reach.
        run_dir_or_404(run_id)
        return supervisor().run_log(run_id, tail).model_dump(mode="json")

    @app.get("/runs/{run_id}/files", response_model=RunOutputs)
    def run_files(run_id: str) -> RunOutputs:
        # Sync route: hashing runs in the threadpool, off the event loop.
        return list_run_files(run_id, run_dir_or_404(run_id))

    @app.api_route("/runs/{run_id}/files/{path:path}", methods=["GET", "HEAD"])
    def run_file(run_id: str, path: str) -> FileResponse:
        real = resolve_run_file(run_id, run_dir_or_404(run_id), path)
        return FileResponse(real, media_type="application/octet-stream", filename=real.name)

    @app.get("/runs/{run_id}/samples", response_model=SampleGrid)
    def run_samples(run_id: str) -> SampleGrid:
        return sample_grid(run_id, run_dir_or_404(run_id))

    @app.post("/runs/{run_id}/kept-checkpoints")
    def keep_run_checkpoint(run_id: str, body: dict[str, Any]) -> dict[str, str]:
        path = body.get("path")
        if not isinstance(path, str):
            raise Validation("Name the checkpoint to keep.", detail={"field": "path"})
        return {"path": keep_checkpoint(run_id, run_dir_or_404(run_id), path)}

    @app.get("/runs/{run_id}/log-files", response_model=RunFiles)
    def run_log_files(run_id: str) -> RunFiles:
        return list_run_logs(run_id, run_dir_or_404(run_id))

    @app.api_route("/runs/{run_id}/log-files/{path:path}", methods=["GET", "HEAD"])
    def run_log_file(run_id: str, path: str) -> FileResponse:
        real = resolve_log_file(run_id, run_dir_or_404(run_id), path)
        return FileResponse(real, media_type="application/octet-stream", filename=real.name)

    return app
