"""Supervisor end-to-end with real ``fakeservice`` children (POD-SPEC §2.6, §9).

``FakeBackend(2)`` and a tmp workspace; every start spawns a real subprocess, so these tests
cover the process-group signalling, exit-code capture and log truncation for real. Fixture
triggers are NORA7 / IVAN9; nothing here names a real concept.
"""

from __future__ import annotations

import json
import os
import signal
import socket
import time
from collections.abc import Callable, Iterator
from pathlib import Path
from typing import Any

import pytest
from fakes import FakeBackend

from podagent.catalog import CATALOG
from podagent.errors import (
    AgentError,
    AlreadyRunning,
    GpuBusy,
    NotRunning,
)
from podagent.settings import Settings
from podagent.supervisor import ServiceState, Supervisor, tail_file

pytestmark = pytest.mark.usefixtures("tensorboard_port")

WAIT_S = 10.0
POLL_S = 0.02


# --- helpers ---------------------------------------------------------------------------------------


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


def wait_for_log(path: str | Path, needle: str, timeout: float = WAIT_S) -> str:
    """Block until the service log contains ``needle``; return the log text."""
    file = Path(path)

    def text() -> str:
        return file.read_text(encoding="utf-8", errors="replace") if file.exists() else ""

    try:
        wait_until(lambda: needle in text(), f"{needle!r} in {file.name}", timeout)
    except AssertionError as error:
        # Say what the child did print, so a timeout in CI is diagnosable from the log alone.
        raise AssertionError(f"{error}; the log holds:\n{text() or '(nothing)'}") from None
    return text()


def wait_for_exit(sup: Supervisor, name: str, timeout: float = WAIT_S) -> ServiceState:
    wait_until(lambda: sup.state(name).state != "running", f"{name} to exit", timeout)
    return sup.state(name)


def run_config(settings: Settings, **overrides: Any) -> dict[str, Any]:
    datasets = settings.paths.datasets
    body: dict[str, Any] = {
        "run_id": "nora7-h3-001",
        "dataset": {"path": str(datasets / "faces")},
        "triggers": ["NORA7"],
        "base_model": "black-forest-labs/FLUX.1-dev",
        "sample_prompts": ["NORA7 woman, studio portrait"],
    }
    body.update(overrides)
    return body


def vllm_params(**overrides: Any) -> dict[str, Any]:
    body: dict[str, Any] = {"model": "org/fake-vl-model", "port": free_port()}
    body.update(overrides)
    return body


# --- fixtures --------------------------------------------------------------------------------------


@pytest.fixture
def sup(settings: Settings, simulated_services: None) -> Iterator[Supervisor]:
    supervisor = Supervisor(settings, FakeBackend(2))
    yield supervisor
    supervisor.shutdown()


# --- the happy path: start, status, logs, stop ------------------------------------------------------


def test_trainer_runs_in_its_run_dir_with_assigned_gpus(
    sup: Supervisor, settings: Settings
) -> None:
    cfg = run_config(settings, hf_token="hf_secret_value_123")
    state = sup.start("trainer-aitoolkit", [1], cfg)
    run_dir = settings.paths.run_dir("nora7-h3-001")

    assert state.run_id == "nora7-h3-001"
    assert state.log_path == str(run_dir / "trainer.log")
    assert state.port is None
    assert state.params is not None and state.params["hf_token"] == "***"
    assert (run_dir / "run.json").is_file()  # prepare() ran before the spawn
    assert "hf_token" not in json.loads((run_dir / "run.json").read_text())

    text = wait_for_log(state.log_path, "sleeping until SIGTERM")
    assert f"cwd={run_dir}" in text
    assert "CUDA_VISIBLE_DEVICES='1'" in text
    assert "HF_TOKEN=set" in text and "hf_secret_value_123" not in text
    assert sup.inventory()[1]["in_use_by"] == "trainer-aitoolkit"
    assert sup.stop("trainer-aitoolkit").state == "stopped"


# --- the check order -------------------------------------------------------------------------------


def test_double_booking_refused(sup: Supervisor, settings: Settings) -> None:
    sup.start("vllm", [0], vllm_params())
    with pytest.raises(GpuBusy) as excinfo:
        sup.start("trainer-ltx", [0, 1], run_config(settings))
    assert excinfo.value.detail == {"gpu": 0, "service": "vllm"}
    assert sup.state("trainer-ltx").state == "idle"

    # The other GPU is free: both run concurrently.
    sup.start("trainer-ltx", [1], run_config(settings))
    inventory = sup.inventory()
    assert [g["in_use_by"] for g in inventory] == ["vllm", "trainer-ltx"]
    with pytest.raises(GpuBusy):
        sup.start("trainer-aitoolkit", [1], run_config(settings, run_id="ivan9-flux-001"))

    # Per the spec's order a restart of a running service on its own GPU is "busy" first ...
    with pytest.raises(GpuBusy) as excinfo:
        sup.start("vllm", [0], vllm_params())
    assert excinfo.value.detail["service"] == "vllm"
    # ... and "already running" is what a 0-GPU service reports.
    sup.start("tensorboard", [], {})
    with pytest.raises(AlreadyRunning):
        sup.start("tensorboard", [], {})

    sup.stop("vllm")
    assert sup.inventory()[0]["in_use_by"] is None
    # Released: the trainer can now take GPU 0 as well on a fresh run.
    sup.stop("trainer-ltx")
    sup.start("trainer-ltx", [0, 1], run_config(settings))
    assert [g["in_use_by"] for g in sup.inventory()] == ["trainer-ltx", "trainer-ltx"]


# --- exits the supervisor did not ask for ----------------------------------------------------------


def test_failed_exit_is_captured_and_releases_gpus(sup: Supervisor, settings: Settings) -> None:
    cfg = run_config(settings, extra={"fail": True})
    started = sup.start("trainer-ltx", [1], cfg)
    state = wait_for_exit(sup, "trainer-ltx")
    assert state.state == "failed"
    assert state.exit_code == 3
    assert state.stopped_by_request is False
    assert state.ended_at is not None and state.started_at == started.started_at
    assert state.pid == started.pid
    assert sup.inventory()[1]["in_use_by"] is None
    with pytest.raises(NotRunning):
        sup.stop("trainer-ltx")
    # The GPU really is free again.
    assert sup.start("vllm", [1], vllm_params()).state == "running"
    # A failed service can be started again; the exit bookkeeping resets.
    again = sup.start("trainer-ltx", [0], run_config(settings))
    assert again.state == "running" and again.exit_code is None and again.ended_at is None


# --- stop: SIGTERM, then SIGKILL ---------------------------------------------------------------------


@pytest.mark.usefixtures("stubborn_vllm")
def test_stop_escalates_to_sigkill(sup: Supervisor) -> None:
    state = sup.start("vllm", [0], vllm_params())
    wait_for_log(state.log_path, "sleeping until SIGTERM")
    t0 = time.monotonic()
    stopped = sup.stop("vllm", timeout_s=1.0)
    elapsed = time.monotonic() - t0
    assert stopped.state == "stopped"
    assert stopped.exit_code == -9  # SIGKILL
    assert stopped.stopped_by_request is True
    assert 1.0 <= elapsed < WAIT_S
    assert "ignoring SIGTERM" in Path(state.log_path).read_text()
    assert sup.inventory()[0]["in_use_by"] is None


def test_stop_finalizes_its_own_incarnation(
    sup: Supervisor, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A restart that lands while ``stop()`` waits outside the lock is not mistaken for the old child."""
    first = sup.start("tensorboard", [], {})
    wait_for_log(first.log_path, "listening on")
    proc = sup._runs["tensorboard"].proc  # white-box: the Popen of the first incarnation
    assert proc is not None
    real_wait = proc.wait
    restarted: list[ServiceState] = []

    def wait_then_restart(timeout: float | None = None) -> int:
        code = real_wait(timeout=timeout)
        # The old child is gone: a status poll reaps it, and a new start lands before stop()
        # re-acquires the lock.
        assert sup.state("tensorboard").state == "stopped"
        restarted.append(sup.start("tensorboard", [], {}))
        return code

    monkeypatch.setattr(proc, "wait", wait_then_restart)
    stopped = sup.stop("tensorboard")
    assert stopped.state == "stopped" and stopped.stopped_by_request is True
    assert stopped.pid == first.pid and stopped.exit_code == 0
    current = sup.state("tensorboard")
    assert current.state == "running" and current.pid == restarted[0].pid != first.pid


# --- logs --------------------------------------------------------------------------------------------


def test_log_is_truncated_at_every_start(sup: Supervisor) -> None:
    first = sup.start("tensorboard", [], {})
    wait_for_log(first.log_path, "listening on")
    sup.stop("tensorboard")
    assert Path(first.log_path).read_text().count("fakeservice: name=tensorboard") == 1

    second = sup.start("tensorboard", [], {})
    assert second.log_path == first.log_path
    wait_for_log(second.log_path, "listening on")
    text = Path(second.log_path).read_text()
    assert text.count("fakeservice: name=tensorboard") == 1
    assert f"pid={second.pid}" in text and f"pid={first.pid}" not in text


def test_tail_file(tmp_path: Path) -> None:
    path = tmp_path / "x.log"
    path.write_bytes(b"")
    assert tail_file(path, 5) == ([], False)

    path.write_text("".join(f"line {i}\n" for i in range(10)))
    assert tail_file(path, 3) == (["line 7", "line 8", "line 9"], True)
    assert tail_file(path, 10) == ([f"line {i}" for i in range(10)], False)
    assert tail_file(path, 50) == ([f"line {i}" for i in range(10)], False)
    assert tail_file(path, 1) == (["line 9"], True)

    # A line still being written (no newline yet) is the last line.
    path.write_text("a\nb\npartial")
    assert tail_file(path, 2) == (["b", "partial"], True)
    assert tail_file(path, 3) == (["a", "b", "partial"], False)

    # Windows line ends and undecodable bytes do not break it.
    path.write_bytes(b"one\r\ntwo\r\n\xff\xfe\n")
    lines, truncated = tail_file(path, 10)
    assert lines[:2] == ["one", "two"] and len(lines) == 3 and truncated is False

    # Chunked reverse reads: chunks smaller than a line, cuts on and off newline boundaries.
    body = "".join(f"{i:04d} {'x' * (i % 7)}\n" for i in range(500))
    path.write_text(body)
    expected = body.splitlines()
    for chunk in (1, 2, 3, 5, 8, 13, 64, 1024):
        for n in (1, 2, 7, 100, 499, 500, 501):
            lines, truncated = tail_file(path, n, chunk_bytes=chunk)
            assert lines == expected[-n:], (chunk, n)
            assert truncated is (n < 500), (chunk, n)

    with pytest.raises(ValueError, match="tail"):
        tail_file(path, 0)


# --- real (non-fake) argv that cannot be spawned ------------------------------------------------------


def test_spawn_failure_is_reported_not_swallowed(settings: Settings) -> None:
    """Installed executable files can still fail at spawn (for example, a broken shebang)."""
    for name in ("python", "tensorboard"):
        program = Path(settings.paths.venv_bin("agent", name))
        program.parent.mkdir(parents=True, exist_ok=True)
        program.write_text("#!/missing-interpreter\n")
        program.chmod(0o755)
    sup = Supervisor(settings, FakeBackend(2))
    assert CATALOG["tensorboard"].argv  # sanity: the real builder is what will be used
    with pytest.raises(AgentError) as excinfo:
        sup.start("tensorboard", [], {})
    assert excinfo.value.code == "spawn_failed"
    assert "could not spawn tensorboard" in excinfo.value.message
    state = sup.state("tensorboard")
    assert state.state == "failed" and state.pid is None and state.exit_code is None
    assert state.ended_at is not None
    assert "could not spawn tensorboard" in sup.logs("tensorboard").lines[0]
    assert all(g["in_use_by"] is None for g in sup.inventory())
    # The failed attempt does not block a later one.
    with pytest.raises(AgentError):
        sup.start("tensorboard", [], {})
    sup.shutdown()


# --- orphaned process groups ----------------------------------------------------------------------------


def orphan_pid(log_path: str | Path) -> int:
    text = wait_for_log(log_path, "orphan pid=")
    line = next(line for line in text.splitlines() if "orphan pid=" in line)
    return int(line.split("pid=")[1].split()[0])


def test_orphaned_group_keeps_gpus_booked_until_it_is_gone(
    sup: Supervisor, settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A dead wrapper whose trainer lives on: GPUs stay booked, SIGTERM then SIGKILL the group."""
    monkeypatch.setattr("podagent.supervisor.ORPHAN_KILL_GRACE_S", 0.5)
    cfg = run_config(settings, extra={"orphan": True, "ignore_sigterm": True})
    started = sup.start("trainer-ltx", [1], cfg)
    orphan = orphan_pid(started.log_path)
    assert os.getpgid(orphan) == started.pid  # same group as the direct child

    state = wait_for_exit(sup, "trainer-ltx")
    assert state.state == "failed" and state.exit_code == 3
    assert state.group_alive is True
    assert state.holds_gpus()
    assert sup.inventory()[1]["in_use_by"] == "trainer-ltx"
    with pytest.raises(GpuBusy) as excinfo:
        sup.start("vllm", [1], vllm_params())
    assert excinfo.value.detail == {"gpu": 1, "service": "trainer-ltx"}
    with pytest.raises(AlreadyRunning) as excinfo:
        sup.start("trainer-ltx", [0], run_config(settings))
    assert excinfo.value.detail["group_alive"] is True
    os.kill(orphan, 0)  # still there: it ignores SIGTERM

    # After the grace a poll escalates to SIGKILL; once the group is empty the GPUs are free.
    wait_until(lambda: sup.state("trainer-ltx").group_alive is False, "the orphan group to die")
    final = sup.state("trainer-ltx")
    assert final.state == "failed" and final.exit_code == 3 and final.pid == started.pid
    assert sup.inventory()[1]["in_use_by"] is None
    with pytest.raises(ProcessLookupError):
        os.kill(orphan, 0)
    assert sup.start("vllm", [1], vllm_params()).state == "running"


def test_orphaned_group_that_honours_sigterm_is_released_promptly(
    sup: Supervisor, settings: Settings
) -> None:
    cfg = run_config(settings, extra={"orphan": True})
    started = sup.start("trainer-aitoolkit", [0, 1], cfg)
    orphan = orphan_pid(started.log_path)
    wait_for_exit(sup, "trainer-aitoolkit")
    # The reap SIGTERMed the group; the orphan dies on it and the next polls release the GPUs.
    wait_until(
        lambda: sup.state("trainer-aitoolkit").group_alive is False, "the orphan to honour SIGTERM"
    )
    with pytest.raises(ProcessLookupError):
        os.kill(orphan, 0)
    assert all(g["in_use_by"] is None for g in sup.inventory())


def test_stop_kills_an_orphaned_group_at_once(sup: Supervisor, settings: Settings) -> None:
    """``stop`` is the app's way out: no 409 while something of the service is still alive."""
    cfg = run_config(settings, extra={"orphan": True, "ignore_sigterm": True})
    started = sup.start("trainer-ltx", [1], cfg)
    orphan = orphan_pid(started.log_path)
    state = wait_for_exit(sup, "trainer-ltx")
    assert state.group_alive is True
    t0 = time.monotonic()
    stopped = sup.stop("trainer-ltx")
    assert time.monotonic() - t0 < 3.0
    assert stopped.group_alive is False
    assert stopped.state == "failed" and stopped.exit_code == 3  # the exit stays as filed
    with pytest.raises(ProcessLookupError):
        os.kill(orphan, 0)
    assert sup.inventory()[1]["in_use_by"] is None
    with pytest.raises(NotRunning):
        sup.stop("trainer-ltx")


# --- a child that survives SIGKILL --------------------------------------------------------------------


class _Swallow:
    """Wraps ``Supervisor._killpg`` so SIGKILL is dropped while ``active``; records every call."""

    def __init__(self) -> None:
        self.active = True
        self.calls: list[tuple[int, int]] = []
        self.real = Supervisor._killpg

    def __call__(self, pgid: int, sig: int) -> None:
        self.calls.append((pgid, int(sig)))
        if self.active and sig == signal.SIGKILL:
            return
        self.real(pgid, sig)


@pytest.mark.usefixtures("stubborn_vllm")
def test_stop_files_stuck_when_sigkill_does_not_end_the_child(
    sup: Supervisor, settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr("podagent.supervisor.SIGKILL_WAIT_S", 0.3)
    swallow = _Swallow()
    monkeypatch.setattr(Supervisor, "_killpg", staticmethod(swallow))
    started = sup.start("vllm", [0], vllm_params())
    wait_for_log(started.log_path, "sleeping until SIGTERM")

    t0 = time.monotonic()
    state = sup.stop("vllm", timeout_s=0.5)
    elapsed = time.monotonic() - t0
    assert 0.8 <= elapsed < 3.0  # SIGTERM grace + the bounded post-SIGKILL wait, not forever
    assert state.state == "stuck" and state.pid == started.pid
    assert state.stopped_by_request is True and state.exit_code is None
    assert state.holds_gpus()
    assert [sig for _, sig in swallow.calls] == [signal.SIGTERM, signal.SIGKILL]

    # The GPU stays booked and the service is not restartable while it is stuck.
    assert sup.inventory()[0]["in_use_by"] == "vllm"
    with pytest.raises(GpuBusy):
        sup.start("trainer-ltx", [0], run_config(settings))
    with pytest.raises(AlreadyRunning) as excinfo:
        sup.start("vllm", [1], vllm_params())  # on the free GPU: the stuck incarnation blocks it
    assert excinfo.value.detail == {"pid": started.pid, "state": "stuck"}
    assert sup.state("vllm").state == "stuck"

    # Another stop re-sends SIGKILL and waits the bounded time again.
    t0 = time.monotonic()
    assert sup.stop("vllm").state == "stuck"
    assert time.monotonic() - t0 < 2.0
    assert swallow.calls[-1] == (started.pid, signal.SIGKILL)

    # When the kill finally lands the incarnation is filed as stopped and the GPU released.
    swallow.active = False
    final = sup.stop("vllm")
    assert final.state == "stopped" and final.exit_code == -9 and final.pid == started.pid
    assert sup.inventory()[0]["in_use_by"] is None
    assert sup.start("vllm", [0], vllm_params()).state == "running"


def test_stuck_child_that_dies_later_is_filed_by_a_poll(
    sup: Supervisor, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr("podagent.supervisor.SIGKILL_WAIT_S", 0.2)
    swallow = _Swallow()
    monkeypatch.setattr(Supervisor, "_killpg", staticmethod(swallow))
    started = sup.start("tensorboard", [], {})
    wait_for_log(started.log_path, "listening on")
    # The fake honours SIGTERM, so make the stop's SIGTERM disappear as well.
    swallow.active = True
    monkeypatch.setattr(swallow, "real", lambda _pgid, _sig: None)
    assert sup.stop("tensorboard", timeout_s=0.3).state == "stuck"
    os.killpg(started.pid, signal.SIGKILL)  # the driver lets go
    wait_until(lambda: sup.state("tensorboard").state == "stopped", "the stuck child to be filed")
    assert sup.state("tensorboard").exit_code == -9


# --- shutdown: everything at once, one deadline -------------------------------------------------------


@pytest.mark.usefixtures("stubborn_vllm")
def test_shutdown_signals_everything_at_once_within_one_deadline(
    sup: Supervisor, settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr("podagent.supervisor.SHUTDOWN_GRACE_S", 1.0)
    swallow = _Swallow()
    swallow.active = False  # record only
    monkeypatch.setattr(Supervisor, "_killpg", staticmethod(swallow))

    vllm = sup.start("vllm", [0], vllm_params())
    trainer = sup.start("trainer-ltx", [1], run_config(settings))
    tb = sup.start("tensorboard", [], {})
    for state in (vllm, trainer, tb):
        wait_for_log(state.log_path, "SIGTERM")  # "sleeping until SIGTERM" / "listening on"
    wait_for_log(tb.log_path, "listening on")

    t0 = time.monotonic()
    sup.shutdown()
    elapsed = time.monotonic() - t0
    # vLLM ignores SIGTERM, so the whole thing takes the grace plus a fast SIGKILL: nowhere
    # near 3 x 10 s. Everything else would have finished long before the deadline.
    assert 1.0 <= elapsed < 2.5

    terms = [pgid for pgid, sig in swallow.calls if sig == signal.SIGTERM]
    kills = [pgid for pgid, sig in swallow.calls if sig == signal.SIGKILL]
    assert terms[0] == trainer.pid  # the trainer has the only state worth flushing
    assert set(terms) == {vllm.pid, trainer.pid, tb.pid}
    assert kills == [vllm.pid]
    # Every SIGTERM went out before any SIGKILL.
    assert swallow.calls.index((vllm.pid, signal.SIGKILL)) > max(
        swallow.calls.index((pid, signal.SIGTERM)) for pid in terms
    )

    states = {s.name: s for s in sup.states()}
    assert states["vllm"].state == "stopped" and states["vllm"].exit_code == -9
    assert states["trainer-ltx"].state == "stopped" and states["trainer-ltx"].exit_code == 0
    assert states["tensorboard"].state == "stopped" and states["tensorboard"].exit_code == 0
    assert all(s.stopped_by_request for s in states.values() if s.state == "stopped")
    assert all(g["in_use_by"] is None for g in sup.inventory())
    for pid in (vllm.pid, trainer.pid, tb.pid):
        with pytest.raises(ProcessLookupError):
            os.kill(pid, 0)


@pytest.mark.usefixtures("stubborn_vllm")
def test_shutdown_is_bounded_even_when_sigkill_does_not_land(
    sup: Supervisor, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr("podagent.supervisor.SHUTDOWN_GRACE_S", 0.5)
    monkeypatch.setattr("podagent.supervisor.SIGKILL_WAIT_S", 0.3)
    swallow = _Swallow()
    monkeypatch.setattr(Supervisor, "_killpg", staticmethod(swallow))
    started = sup.start("vllm", [0], vllm_params())
    wait_for_log(started.log_path, "sleeping until SIGTERM")
    t0 = time.monotonic()
    sup.shutdown()
    assert time.monotonic() - t0 < 2.0
    assert sup.state("vllm").state == "stuck"
    assert sup.inventory()[0]["in_use_by"] == "vllm"
    swallow.active = False
    sup.shutdown()  # a second pass kills it for real
    assert sup.state("vllm").state == "stopped" and sup.state("vllm").exit_code == -9
