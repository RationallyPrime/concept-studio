"""The HTTP API end to end (POD-SPEC §2) with ``TestClient`` and test children.

Requests cover route authentication, service lifecycle, GPU assignment, secret redaction,
checkpoint custody and startup refusal. Test children run in a temporary workspace.
"""

from __future__ import annotations

import json
import os
import re
import socket
import subprocess
import sys
import time
from collections.abc import Callable
from pathlib import Path
from typing import Any

import httpx
import pytest
from conftest import AUTH, TOKEN
from fakes import FakeBackend
from fastapi import FastAPI
from fastapi.testclient import TestClient

from podagent import __version__
from podagent.__main__ import main as podagent_main
from podagent.app import MAX_BODY_BYTES, MAX_STOP_TIMEOUT_S, create_app
from podagent.catalog import CATALOG, SERVICE_NAMES
from podagent.checkpoint_spool import checkpoint_queue
from podagent.gpus import InventoryUnavailable
from podagent.settings import Settings

pytestmark = pytest.mark.usefixtures("tensorboard_port", "simulated_services")

WAIT_S = 10.0
POLL_S = 0.02
VLLM_SECRET = "super-secret-key-000"
HF_SECRET = "hf_secret_value_123"

ERROR_KEYS = {"code", "message", "detail"}
ISO_SECONDS_UTC = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
ISO_UTC = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$")


# --- helpers -----------------------------------------------------------------------------------


def free_port() -> int:
    """A free loopback port other than this test's TensorBoard port.

    ``tensorboard_port`` released its port before the test started, so the kernel may hand the
    same one out again; a vLLM fake bound there makes the TensorBoard fake fail to bind.
    """
    while True:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            sock.bind(("127.0.0.1", 0))
            port = int(sock.getsockname()[1])
        if port != CATALOG["tensorboard"].port:
            return port


def wait_until(predicate: Callable[[], bool], what: str, timeout: float = WAIT_S) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(POLL_S)
    raise AssertionError(f"timed out after {timeout} s waiting for {what}")


def wait_for_log(path: str, needle: str) -> str:
    """Block until the service log contains ``needle``; return the log text."""
    file = Path(path)

    def text() -> str:
        return file.read_text(encoding="utf-8", errors="replace") if file.exists() else ""

    try:
        wait_until(lambda: needle in text(), f"{needle!r} in {file.name}")
    except AssertionError as error:
        # Say what the child did print, so a timeout in CI is diagnosable from the log alone.
        raise AssertionError(f"{error}; the log holds:\n{text() or '(nothing)'}") from None
    return text()


def wait_for_exit(client: TestClient, name: str) -> dict[str, Any]:
    """Poll ``GET /services/{name}`` until it is no longer running; return that state."""
    wait_until(
        lambda: client.get(f"/services/{name}").json()["state"] != "running", f"{name} to exit"
    )
    return client.get(f"/services/{name}").json()


def vllm_params(**overrides: Any) -> dict[str, Any]:
    body: dict[str, Any] = {"model": "org/fake-vl-model", "port": free_port()}
    body.update(overrides)
    return body


def run_config(settings: Settings, **overrides: Any) -> dict[str, Any]:
    body: dict[str, Any] = {
        "run_id": "nora7-h3-001",
        "dataset": {"path": str(settings.paths.datasets / "faces")},
        "triggers": ["NORA7"],
        "base_model": "black-forest-labs/FLUX.1-dev",
        "sample_prompts": ["NORA7 woman, studio portrait"],
    }
    body.update(overrides)
    return body


def start(client: TestClient, name: str, gpus: list[int], params: dict[str, Any]) -> dict[str, Any]:
    response = client.post(f"/services/{name}/start", json={"gpus": gpus, "params": params})
    assert response.status_code == 201, response.text
    return response.json()


def in_use(client: TestClient) -> list[str | None]:
    return [gpu["in_use_by"] for gpu in client.get("/gpus").json()["gpus"]]


def expect_error(response: httpx.Response, status: int, code: str) -> dict[str, Any]:
    """Assert the envelope of POD-SPEC §2.2 and return its ``error`` object."""
    assert response.status_code == status, response.text
    body = response.json()
    assert set(body) == {"error"}, body
    error = body["error"]
    assert set(error) == ERROR_KEYS, error
    assert error["code"] == code, error
    assert isinstance(error["message"], str) and error["message"]
    return error


# --- §2.1 authentication -----------------------------------------------------------------------


def test_every_route_requires_credentials(anon_client: TestClient) -> None:
    # No public routes. Only TensorBoard accepts a session in place of a bearer.
    from podagent.auth import TENSORBOARD_COOKIE

    session = anon_client.post("/tensorboard-session", headers=AUTH).json()["value"]
    cookie = {"Cookie": f"{TENSORBOARD_COOKIE}={session}"}
    endpoints = [("GET", "/nope"), ("DELETE", "/health")]
    for route in anon_client.app.routes:
        path = route.url_path_for(route.name, **dict.fromkeys(route.param_convertors, "example"))
        endpoints.extend((method, path) for method in route.methods)
    assert ("PUT", "/watchdog") in endpoints
    for method, path in endpoints:
        headers = [{}, {"Authorization": f"Bearer {TOKEN}x"}]
        if path not in ("/tensorboard", "/tensorboard/example"):
            headers.append(cookie)
        for invalid in headers:
            response = anon_client.request(method, path, headers=invalid)
            assert response.status_code == 401, (method, path)
            assert TOKEN not in response.text and session not in response.text
            assert "set-cookie" not in response.headers
            if method != "HEAD":
                expect_error(response, 401, "unauthorized")


def http_scope(method: str, path: str, headers: dict[str, str]) -> dict[str, Any]:
    """A minimal ASGI 3 HTTP scope, for driving the app without a client in the way."""
    return {
        "type": "http",
        "asgi": {"version": "3.0", "spec_version": "2.3"},
        "http_version": "1.1",
        "method": method,
        "scheme": "http",
        "path": path,
        "raw_path": path.encode(),
        "query_string": b"",
        "root_path": "",
        "headers": [(k.lower().encode(), v.encode()) for k, v in headers.items()],
        "client": ("testclient", 50000),
        "server": ("testserver", 80),
    }


async def call_asgi(
    app: FastAPI, scope: dict[str, Any], receive: Callable[[], Any]
) -> tuple[int, dict[str, Any]]:
    """Run one request through the raw ASGI app; return (status, decoded JSON body)."""
    sent: list[dict[str, Any]] = []

    async def send(message: dict[str, Any]) -> None:
        sent.append(message)

    await app(scope, receive, send)
    assert [m["type"] for m in sent] == ["http.response.start", "http.response.body"], sent
    return sent[0]["status"], json.loads(sent[1]["body"])


JSON_HEADERS = {"Content-Type": "application/json"}


@pytest.mark.parametrize(
    "size", [{"Content-Length": str(MAX_BODY_BYTES + 1)}, {"Transfer-Encoding": "chunked"}]
)
async def test_auth_and_body_limits_run_before_reading(app: FastAPI, size: dict[str, str]) -> None:
    async def receive() -> dict[str, Any]:
        raise AssertionError("read a rejected request body")

    for auth, expected, code in [({}, 401, "unauthorized"), (AUTH, 413, "payload_too_large")]:
        scope = http_scope("POST", "/plan", {**JSON_HEADERS, **size, **auth})
        status, body = await call_asgi(app, scope, receive)
        assert status == expected and body["error"]["code"] == code


async def test_body_longer_than_its_content_length_is_413(app: FastAPI) -> None:
    # The declared length passed the guard; the bytes actually delivered are counted too.
    headers = {**JSON_HEADERS, "Content-Length": "2", **AUTH}
    oversized = b"{" + b" " * MAX_BODY_BYTES + b"}"
    delivered = False

    async def receive() -> dict[str, Any]:
        nonlocal delivered
        if delivered:
            return {"type": "http.disconnect"}
        delivered = True
        return {"type": "http.request", "body": oversized, "more_body": False}

    status, body = await call_asgi(app, http_scope("POST", "/plan", headers), receive)
    assert status == 413, body
    assert body["error"]["code"] == "payload_too_large"
    assert body["error"]["detail"] == {"max_bytes": MAX_BODY_BYTES}


def test_bearer_requires_exact_token_and_case_insensitive_scheme(anon_client: TestClient) -> None:
    for value in ("", "Bearer", f"Basic {TOKEN}", f"Bearer {TOKEN[:-1]}"):
        expect_error(
            anon_client.get("/health", headers={"Authorization": value}), 401, "unauthorized"
        )
    for scheme in ("Bearer", "bearer", "BEARER"):
        response = anon_client.get("/health", headers={"Authorization": f"{scheme} {TOKEN}"})
        assert response.status_code == 200, scheme


# --- §2.2 the envelope -------------------------------------------------------------------------


def test_every_error_uses_the_one_envelope(client: TestClient, settings: Settings) -> None:
    """One request per row of the §2.2 table (the 500 has its own test)."""
    start(client, "tensorboard", [], {})
    start(client, "vllm", [0], vllm_params())
    rows: list[tuple[int, str, httpx.Response]] = [
        (400, "bad_request", client.post("/plan", json={})),
        (401, "unauthorized", client.get("/health", headers={"Authorization": "Bearer nope"})),
        (404, "not_found", client.get("/services/nope")),
        (409, "already_running", client.post("/services/tensorboard/start", json={})),
        (
            409,
            "gpu_busy",
            client.post(
                "/services/trainer-ltx/start",
                json={"gpus": [0, 1], "params": run_config(settings)},
            ),
        ),
        (409, "not_running", client.post("/services/pull-dataset/stop")),
        (
            422,
            "invalid_params",
            client.post("/services/push-lora/start", json={"gpus": [], "params": {}}),
        ),
        (
            422,
            "gpu_count",
            client.post(
                "/services/pull-dataset/start",
                json={"gpus": [1], "params": {"repo_id": "org/faces"}},
            ),
        ),
        (
            422,
            "unknown_gpu",
            client.post(
                "/services/trainer-aitoolkit/start",
                json={"gpus": [9], "params": run_config(settings)},
            ),
        ),
        (422, "validation", client.get("/services/vllm/logs", params={"tail": 0})),
    ]
    for status, code, response in rows:
        expect_error(response, status, code)
    # Nothing in that list changed the world: vllm and tensorboard still run alone.
    assert in_use(client) == ["vllm", None]
    states = {s["name"]: s["state"] for s in client.get("/services").json()["services"]}
    assert states == {
        name: "running" if name in {"vllm", "tensorboard"} else "idle" for name in SERVICE_NAMES
    }


def test_internal_error_is_generic(app: FastAPI) -> None:
    def explode() -> list[dict[str, Any]]:
        raise RuntimeError("driver exploded at /very/private/path")

    app.state.supervisor.inventory = explode
    with TestClient(app, headers=AUTH, raise_server_exceptions=False) as client:
        response = client.get("/gpus")
    error = expect_error(response, 500, "internal")
    assert error == {"code": "internal", "message": "internal error", "detail": None}
    assert "exploded" not in response.text and "private" not in response.text


# --- §2.3 /health ------------------------------------------------------------------------------


def test_health_shape(
    client: TestClient, settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.delenv("RUNPOD_POD_ID", raising=False)
    monkeypatch.delenv("RUNPOD_PUBLIC_IP", raising=False)
    body = client.get("/health").json()
    assert body["status"] == "ok"
    assert body["version"] == __version__
    assert body["workspace"] == str(settings.paths.workspace)
    assert body["gpu_backend"] == "fake"
    assert body["gpu_count"] == 2
    assert body["runpod"] == {"pod_id": None, "public_ip": None}
    assert ISO_SECONDS_UTC.match(body["time"]), body["time"]
    assert body["watchdog"] is True
    assert body["watchdog_pod_key"] is False
    assert body["watchdog_renewable_output_hold"] is True
    assert body["watchdog_scoped_budgets"] is True

    monkeypatch.setenv("RUNPOD_POD_ID", "abc123xyz")
    monkeypatch.setenv("RUNPOD_PUBLIC_IP", "203.0.113.7")
    assert client.get("/health").json()["runpod"] == {
        "pod_id": "abc123xyz",
        "public_ip": "203.0.113.7",
    }


# --- Checkpoint token rotation and custody ------------------------------------------------


def test_checkpoint_credential_refresh_is_run_bound_and_ephemeral(
    client: TestClient, settings: Settings, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    monkeypatch.setattr("podagent.supervisor.CHECKPOINT_RUNTIME", tmp_path)
    name = "trainer-aitoolkit"
    route = f"/services/{name}/checkpoint-token"
    run_id = "nora7-h3-001"
    state = start(
        client,
        name,
        [0],
        run_config(settings, hf_token=HF_SECRET, hub={"repo_id": "org/adapter"}),
    )
    assert state["refreshes_checkpoint_hf_token"]
    credential_slot = client.app.state.supervisor._runs[name].checkpoint_credentials
    assert credential_slot is not None
    slot = Path(credential_slot.name)
    token_path = slot / "token"
    assert not token_path.exists()
    assert not slot.is_relative_to(settings.paths.workspace)
    expect_error(
        client.put(route, json={"run_id": "old-run", "hf_token": HF_SECRET}), 409, "not_running"
    )
    assert not token_path.exists()
    for access in ("rotated-test-access", "next-rotated-test-access"):
        renewed = client.put(route, json={"run_id": run_id, "hf_token": access})
        assert renewed.status_code == 204 and renewed.content == b""
        assert token_path.read_text() == access
        assert token_path.stat().st_mode & 0o777 == 0o600
        assert access not in client.get(f"/services/{name}").text
        assert access not in client.get(f"/runs/{run_id}/config").text
    malformed = client.put(route, json={"run_id": [], "hf_token": [HF_SECRET]})
    expect_error(malformed, 422, "validation")
    assert HF_SECRET not in malformed.text
    assert client.post(f"/services/{name}/stop").json()["state"] == "stopped"
    assert not slot.exists()
    expect_error(
        client.put(route, json={"run_id": run_id, "hf_token": HF_SECRET}), 409, "not_running"
    )


def test_run_files_report_hidden_checkpoint_custody_without_serving_the_spool(
    client: TestClient, settings: Settings
) -> None:
    run = settings.paths.run_dir("native-run")
    pending = checkpoint_queue(run, "org/model") / "external" / "lora.safetensors"
    pending.parent.mkdir(parents=True)
    pending.with_suffix(".partial").write_bytes(b"unfinished")
    url = "/runs/native-run/files"
    assert client.get(url).json()["has_pending_checkpoints"] is False
    pending.write_bytes(b"complete snapshot filename")
    response = client.get(url).json()
    assert response["files"] == [] and response["has_pending_checkpoints"] is True
    assert client.get(f"{url}/{pending.relative_to(run).as_posix()}").status_code == 404


# --- TensorBoard proxy and session cookie ------------------------------------------------


def test_tensorboard_proxy_with_bearer_issues_no_cookie(client: TestClient) -> None:
    state = start(client, "tensorboard", [], {})
    wait_for_log(state["log_path"], f"listening on 127.0.0.1:{state['port']}")
    response = client.get("/tensorboard/")
    assert response.status_code == 200 and response.text == "fakeservice tensorboard ok\n"
    assert "set-cookie" not in response.headers  # only the explicit handshake issues one


def test_tensorboard_session_handshake(client: TestClient) -> None:
    from podagent.auth import TENSORBOARD_COOKIE, TENSORBOARD_SESSION_TTL_S

    state = start(client, "tensorboard", [], {})
    wait_for_log(state["log_path"], "listening on")
    response = client.post("/tensorboard-session")
    assert response.status_code == 200
    body = response.json()
    assert body["cookie"] == TENSORBOARD_COOKIE and body["path"] == "/tensorboard"
    assert body["max_age_s"] == TENSORBOARD_SESSION_TTL_S and body["url"] == "/tensorboard/"
    assert ISO_SECONDS_UTC.match(body["expires_at"])
    session = body["value"]
    # Derived, never the master token, and not reversible into it.
    assert session != TOKEN and TOKEN not in session
    cookie = response.headers["set-cookie"]
    assert cookie.startswith(f"{TENSORBOARD_COOKIE}={session};")
    for attribute in ("HttpOnly", "Path=/tensorboard", "SameSite=strict"):
        assert attribute in cookie
    assert f"Max-Age={TENSORBOARD_SESSION_TTL_S}" in cookie
    assert "Secure" in cookie and body["secure"] is True

    client.headers.pop("authorization")
    client.cookies.clear()
    client.cookies.set(TENSORBOARD_COOKIE, session, path="/tensorboard")
    assert client.get("/tensorboard/").status_code == 200
    assert client.get("/tensorboard/data/plugin/scalars/tags").status_code == 200
    # The master token is not a session: the cookie carries only what the handshake issued.
    for value in (TOKEN, "wrong-token", f"v1.99999999999.{'0' * 64}", session + "0"):
        client.cookies.clear()
        client.cookies.set(TENSORBOARD_COOKIE, value, path="/tensorboard")
        expect_error(client.get("/tensorboard/"), 401, "unauthorized")


def test_tensorboard_proxy_target_and_secure_cookie(
    app: FastAPI, monkeypatch: pytest.MonkeyPatch, tensorboard_port: int
) -> None:
    import podagent.app as app_module

    observed: list[httpx.Request] = []

    def upstream(request: httpx.Request) -> httpx.Response:
        observed.append(request)
        return httpx.Response(
            200,
            content=b"asset",
            headers={"Content-Type": "text/javascript", "Content-Encoding": "identity"},
        )

    original_client = httpx.AsyncClient
    monkeypatch.setattr(
        app_module.httpx,
        "AsyncClient",
        lambda **kwargs: original_client(transport=httpx.MockTransport(upstream), **kwargs),
    )
    with TestClient(app, base_url="https://agent", headers=AUTH) as client:
        # The proxy targets the catalog's port and never asks the supervisor.
        response = client.get(
            "/tensorboard/index.js?name=scalar", headers={"Cookie": "unrelated=secret"}
        )
        assert response.status_code == 200 and response.content == b"asset"
        assert response.headers["content-type"] == "text/javascript"
        assert "content-encoding" not in response.headers and "set-cookie" not in response.headers
        assert len(observed) == 1
        request = observed[0]
        assert (
            str(request.url)
            == f"http://127.0.0.1:{tensorboard_port}/tensorboard/index.js?name=scalar"
        )
        assert "authorization" not in request.headers and "cookie" not in request.headers
        handshake = client.post("/tensorboard-session")
        assert handshake.json()["secure"] is True and "Secure" in handshake.headers["set-cookie"]


# --- §2.6 stop -------------------------------------------------------------------------------------


def test_stop_timeout_is_capped_under_the_proxy_cutoff(client: TestClient) -> None:
    # The call blocks for the whole SIGTERM wait and the RunPod proxy cuts requests at 100 s,
    # so the largest accepted wait stays observable; one second more is refused up front.
    assert MAX_STOP_TIMEOUT_S <= 90
    state = start(client, "tensorboard", [], {})
    wait_for_log(state["log_path"], "listening on")
    error = expect_error(
        client.post("/services/tensorboard/stop", json={"timeout_s": MAX_STOP_TIMEOUT_S + 0.5}),
        422,
        "validation",
    )
    assert error["detail"][0]["loc"] == ["body", "timeout_s"]
    assert client.get("/services/tensorboard").json()["state"] == "running"
    # The cap itself is accepted; a cooperative child exits long before it.
    response = client.post("/services/tensorboard/stop", json={"timeout_s": MAX_STOP_TIMEOUT_S})
    assert response.status_code == 200, response.text
    assert response.json()["state"] == "stopped" and response.json()["exit_code"] == 0


# --- secrets never come back ------------------------------------------------------------------------


def test_params_echo_redacts_secrets_everywhere(client: TestClient, settings: Settings) -> None:
    plan = client.post("/plan", json={"caption": True, "train": True}).json()
    vllm = start(client, "vllm", plan["caption"]["gpus"], vllm_params(api_key=VLLM_SECRET))
    trainer = start(
        client, "trainer-ltx", plan["train"]["gpus"], run_config(settings, hf_token=HF_SECRET)
    )
    assert in_use(client) == ["vllm", "trainer-ltx"]
    pull = start(client, "pull-dataset", [], {"repo_id": "org/faces", "hf_token": HF_SECRET})
    assert vllm["params"]["api_key"] == "***"
    assert trainer["params"]["hf_token"] == "***"
    assert pull["params"]["hf_token"] == "***"
    wait_for_log(vllm["log_path"], "listening on")
    wait_for_log(trainer["log_path"], "sleeping until SIGTERM")
    wait_for_exit(client, "pull-dataset")

    responses = [
        client.get("/services"),
        client.get("/services/vllm"),
        client.get("/services/trainer-ltx"),
        client.get("/runs/nora7-h3-001/config"),
        client.get("/services/pull-dataset"),
        client.get("/services/vllm/logs"),
        client.get("/services/trainer-ltx/logs"),
        client.get("/services/pull-dataset/logs"),
        client.get("/gpus"),
        client.post("/services/vllm/stop"),
        client.post("/services/trainer-ltx/stop"),
        client.get("/services"),
    ]
    for response in responses:
        assert response.status_code == 200, response.text
        assert VLLM_SECRET not in response.text
        assert HF_SECRET not in response.text
    listed = {s["name"]: s for s in responses[-1].json()["services"]}
    assert listed["vllm"]["params"]["api_key"] == "***"
    assert listed["trainer-ltx"]["params"]["hf_token"] == "***"
    # Nor do they land on disk where a push could pick them up.
    run_json = (settings.paths.run_dir("nora7-h3-001") / "run.json").read_text(encoding="utf-8")
    assert HF_SECRET not in run_json
    for log in (vllm["log_path"], trainer["log_path"], pull["log_path"]):
        assert HF_SECRET not in Path(log).read_text() and VLLM_SECRET not in Path(log).read_text()


def test_invalid_params_detail_redacts_secrets(client: TestClient) -> None:
    # A model-level error (name derived from an unusable repo name) echoes the whole input.
    response = client.post(
        "/services/pull-dataset/start",
        json={"gpus": [], "params": {"repo_id": "org/.hidden", "hf_token": HF_SECRET}},
    )
    error = expect_error(response, 422, "invalid_params")
    assert error["detail"][0]["input"]["hf_token"] == "***"
    assert error["detail"][0]["input"]["repo_id"] == "org/.hidden"
    assert HF_SECRET not in response.text
    # A field-level error on the secret itself echoes nothing of it either.
    response = client.post(
        "/services/vllm/start",
        json={"gpus": [0], "params": {"model": "org/m", "api_key": ""}},
    )
    error = expect_error(response, 422, "invalid_params")
    assert error["detail"][0]["loc"] == ["api_key"] and error["detail"][0]["input"] == "***"


# --- lifespan ---------------------------------------------------------------------------------------


def test_lifespan_shutdown_stops_every_running_child(app: FastAPI) -> None:
    with TestClient(app, headers=AUTH) as client:
        vllm = start(client, "vllm", [0], vllm_params())
        tensorboard = start(client, "tensorboard", [], {})
        wait_for_log(vllm["log_path"], "listening on")
        wait_for_log(tensorboard["log_path"], "listening on")
        assert in_use(client) == ["vllm", None]
    states = {s.name: s for s in app.state.supervisor.states()}
    for name in ("vllm", "tensorboard"):
        assert states[name].state == "stopped", name
        assert states[name].stopped_by_request is True and states[name].exit_code == 0
    assert all(s.state == "idle" for n, s in states.items() if n not in ("vllm", "tensorboard"))
    for pid in (vllm["pid"], tensorboard["pid"]):
        with pytest.raises(ProcessLookupError):
            os.kill(pid, 0)
    assert app.state.supervisor.inventory()[0]["in_use_by"] is None


# --- python -m podagent -----------------------------------------------------------------------------


def _clean_env() -> dict[str, str]:
    return {k: v for k, v in os.environ.items() if not k.startswith("PODAGENT_")}


@pytest.mark.parametrize(
    ("env", "needle"),
    [
        ({}, "PODAGENT_TOKEN"),
        ({"PODAGENT_TOKEN": ""}, "PODAGENT_TOKEN"),
        ({"PODAGENT_TOKEN": "short"}, "16 characters"),
    ],
    ids=["unset", "blank", "short"],
)
def test_main_exits_2_without_a_usable_token(
    tmp_path: Path, env: dict[str, str], needle: str
) -> None:
    completed = subprocess.run(
        [sys.executable, "-m", "podagent", "--port", "0"],
        env={**_clean_env(), **env},
        cwd=tmp_path,  # nothing importable here: the installed package is what runs
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    assert completed.returncode == 2, completed
    assert completed.stdout == ""
    assert completed.stderr.startswith("podagent: ")
    assert needle in completed.stderr
    assert "refusing to start" in completed.stderr or "must be" in completed.stderr
    assert "Traceback" not in completed.stderr


def test_main_serves_the_configured_app(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    import uvicorn

    calls: list[tuple[Any, dict[str, Any]]] = []
    monkeypatch.setattr(uvicorn, "run", lambda app, **kwargs: calls.append((app, kwargs)))
    monkeypatch.setenv("PODAGENT_TOKEN", TOKEN)
    monkeypatch.setenv("PODAGENT_FAKE_GPUS", "1")
    monkeypatch.setenv("PODAGENT_WORKSPACE", str(tmp_path / "ws"))
    monkeypatch.setenv("PODAGENT_PREFIX", str(tmp_path / "opt"))

    assert podagent_main(["--host", "127.0.0.1", "--port", "18800"]) == 0

    ((app, kwargs),) = calls
    assert isinstance(app, FastAPI)
    assert app.state.settings.token == TOKEN
    assert app.state.backend.kind == "nvidia-smi"
    monkeypatch.setattr(app.state.backend, "list_gpus", FakeBackend(1).list_gpus)
    assert app.state.settings.paths.workspace == tmp_path / "ws"
    assert kwargs["host"] == "127.0.0.1" and kwargs["port"] == 18800
    assert (tmp_path / "ws" / "logs").is_dir()  # the workspace layout exists before serving
    with TestClient(app, headers=AUTH) as client:
        assert client.get("/health").json()["gpu_count"] == 1


# --- §2.4/§2.5 inventory unavailable is 503, never "no GPUs" ----------------------------------------


class _FlakyBackend:
    kind = "fake"

    def __init__(self, count: int = 1) -> None:
        self.inner = FakeBackend(count)
        self.fail = False

    def list_gpus(self) -> list[Any]:
        if self.fail:
            raise InventoryUnavailable("nvidia-smi did not finish within 10 s")
        return self.inner.list_gpus()


def test_inventory_unavailable_is_503_on_gpus_plan_and_start(settings: Settings) -> None:
    backend = _FlakyBackend(1)
    backend.fail = True
    with TestClient(create_app(settings, backend), headers=AUTH) as client:
        # /health keeps answering: the agent is fine, the count is unknown.
        health = client.get("/health").json()
        assert health["status"] == "ok" and health["gpu_count"] is None

        error = expect_error(client.get("/gpus"), 503, "gpu_inventory_unavailable")
        assert "10 s" in error["message"]
        assert error["detail"] == {"last_known_count": None, "last_known_at": None}
        error = expect_error(
            client.post("/plan", json={"caption": True, "train": True}),
            503,
            "gpu_inventory_unavailable",
        )
        assert "no GPUs" not in error["message"]
        # An explicit gpu_count needs no inventory.
        plan = client.post("/plan", json={"caption": True, "train": True, "gpu_count": 1}).json()
        assert plan["mode"] == "sequential"
        error = expect_error(
            client.post("/services/vllm/start", json={"gpus": [0], "params": vllm_params()}),
            503,
            "gpu_inventory_unavailable",
        )
        assert error["code"] != "unknown_gpu"
        assert client.get("/services/vllm").json()["state"] == "idle"
        # A 0-GPU service does not consult the inventory.
        start(client, "tensorboard", [], {})

        backend.fail = False
        assert client.get("/health").json()["gpu_count"] == 1
        vllm = start(client, "vllm", [0], vllm_params())
        backend.fail = True
        error = expect_error(client.get("/gpus"), 503, "gpu_inventory_unavailable")
        assert error["detail"]["last_known_count"] == 1
        assert ISO_UTC.match(error["detail"]["last_known_at"].replace("+00:00", "Z"))
        # The running service is unaffected by the hiccup.
        assert client.get("/services/vllm").json()["pid"] == vllm["pid"]
        backend.fail = False
        assert in_use(client) == ["vllm"]


# --- §2.8 /runs/{id}/log ---------------------------------------------------------------------------


def test_run_log_serves_the_trainer_log_of_any_run(client: TestClient, settings: Settings) -> None:
    expect_error(client.get("/runs/nora7-h3-001/log"), 404, "not_found")  # no such run
    error = expect_error(client.get("/runs/-leading-dash/log"), 422, "validation")
    assert error["detail"]["field"] == "run_id"
    expect_error(client.get("/runs/nora7-h3-001/log", params={"tail": 0}), 422, "validation")

    # A run from an earlier agent lifetime: only the files on the volume exist.
    run_dir = settings.paths.run_dir("nora7-h3-001")
    run_dir.mkdir(parents=True)
    error = expect_error(client.get("/runs/nora7-h3-001/log"), 404, "not_found")
    assert error["detail"] == {"path": str(run_dir / "trainer.log")}
    (run_dir / "trainer.log").write_text("".join(f"step {i}\n" for i in range(300)))
    body = client.get("/runs/nora7-h3-001/log").json()
    assert set(body) == {"run_id", "path", "lines", "truncated"}
    assert body["run_id"] == "nora7-h3-001" and body["path"] == str(run_dir / "trainer.log")
    assert len(body["lines"]) == 200 and body["truncated"] is True  # default tail
    assert body["lines"][-1] == "step 299"
    two = client.get("/runs/nora7-h3-001/log", params={"tail": 2}).json()
    assert two["lines"] == ["step 298", "step 299"]
    # /services/trainer-*/logs cannot reach it (no run since boot), and says where to look.
    error = expect_error(client.get("/services/trainer-aitoolkit/logs"), 404, "not_found")
    assert "/runs/{id}/log" in error["message"]

    # A run this agent started is the same file through either door.
    state = start(client, "trainer-ltx", [1], run_config(settings))
    wait_for_log(state["log_path"], "sleeping until SIGTERM")
    assert client.post("/services/trainer-ltx/stop").status_code == 200
    via_run = client.get("/runs/nora7-h3-001/log", params={"tail": 5000}).json()["lines"]
    via_service = client.get("/services/trainer-ltx/logs", params={"tail": 5000}).json()["lines"]
    assert via_run == via_service and "fakeservice: name=trainer-ltx" in via_run


def test_service_logs_fall_back_to_the_volume_file(client: TestClient, settings: Settings) -> None:
    (settings.paths.logs / "pull-dataset.log").write_text("from before the restart\n")
    body = client.get("/services/pull-dataset/logs").json()
    assert body["lines"] == ["from before the restart"]
    assert body["path"] == str(settings.paths.logs / "pull-dataset.log")
