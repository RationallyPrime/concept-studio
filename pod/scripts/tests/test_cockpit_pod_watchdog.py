import importlib.util
import io
import sys
from pathlib import Path
from unittest.mock import patch

import pytest

RESOURCE = (
    Path(__file__).resolve().parents[3]
    / "app/Sources/ConceptStudio/Resources/Cockpit/pod_watchdog.py"
)
spec = importlib.util.spec_from_file_location("cockpit_pod_watchdog", RESOURCE)
assert spec and spec.loader
watchdog = importlib.util.module_from_spec(spec)
# SwiftPM copies this directory verbatim. Keep test bytecode out of app resources.
with patch.object(sys, "dont_write_bytecode", True):
    spec.loader.exec_module(watchdog)


def policy(**overrides):
    return {
        "pod_id": "pod123",
        "starts_at_ms": 1000_000,
        "spending_limit_usd": 1.0,
        "hourly_rate_usd": 3.6,
        "idle_minutes": 1,
        "minimum_spent_usd": 0.0,
        **overrides,
    }


def test_budget_includes_provisioning_and_stops_active_render_at_cap():
    guard = watchdog.Guard(policy(), None, 1100, 50)
    assert guard.spent(50) == pytest.approx(0.10)
    assert guard.observe(949, True) is None
    assert guard.observe(950, True) == "budget"


def test_queued_work_stays_active_and_failed_probe_breaks_idle_continuity():
    guard = watchdog.Guard(policy(), None, 1000, 0)
    assert guard.observe(2, False) is None
    assert guard.observe(61, True) is None
    assert guard.observe(120, None) is None
    assert guard.observe(121, None) is None
    assert guard.observe(179, False) is None
    assert guard.observe(181, False) == "idle"


@pytest.mark.parametrize(
    ("content", "expected"),
    [
        (b'{"exec_info":{"queue_remaining":3}}', True),
        (b'{"exec_info":{"queue_remaining":0}}', False),
        (b'{"exec_info":{"queue_remaining":true}}', None),
        (b'{"exec_info":{}}', None),
    ],
)
def test_comfy_activity_reads_only_the_loopback_queue_counter(monkeypatch, content, expected):
    def open_queue(url, timeout):
        assert url == "http://127.0.0.1:8188/prompt"
        assert timeout == 2
        return io.BytesIO(content)

    monkeypatch.setattr(watchdog.LOCAL, "open", open_queue)
    assert watchdog.queue_busy() is expected


def test_stalled_boot_has_a_bounded_grace():
    guard = watchdog.Guard(policy(spending_limit_usd=10), None, 1000, 0)
    assert guard.observe(watchdog.BOOT_GRACE_SECONDS - 1, None) is None
    assert guard.observe(watchdog.BOOT_GRACE_SECONDS, None) == "idle"


def test_approved_resume_keeps_accrued_spend_and_uses_new_rate():
    earlier = watchdog.Guard(policy(hourly_rate_usd=1.8), None, 1000, 0)
    receipt = earlier.snapshot(now=1100, uptime=100)
    restarted = watchdog.Guard(
        policy(starts_at_ms=10_000_000, hourly_rate_usd=3.6, minimum_spent_usd=0.07),
        receipt,
        10_010,
        500,
    )
    # The old lease is 0.05 USD. Mac's later observation supplies a 0.07 USD
    # floor. Only the ten seconds since the new paid request use the new rate.
    assert restarted.spent(500) == pytest.approx(0.08)
    assert restarted.spent(530) == pytest.approx(0.11)


def test_unplanned_restart_counts_same_paid_start_and_keeps_stop_decision():
    earlier = watchdog.Guard(policy(), None, 1000, 0)
    assert earlier.observe(1, False) is None
    assert earlier.observe(61, False) == "idle"
    receipt = earlier.snapshot(now=1061, uptime=61)
    restarted = watchdog.Guard(policy(), receipt, 4000, 60)
    assert restarted.spent(60) == pytest.approx(3.0)
    assert restarted.observe(61, True) == "idle"


@pytest.mark.parametrize("basename", ["ledger.json", "guard.json"])
def test_status_is_atomic_and_has_no_credential(tmp_path, basename):
    path = tmp_path / basename
    guard = watchdog.Guard(policy(), None, 1000, 0)
    expected = guard.snapshot(now=1001, uptime=1)
    watchdog.write_status(path, expected)
    assert watchdog.load_ledger(path, "pod123") == expected
    assert sorted(p.name for p in tmp_path.iterdir()) == [basename]
    with pytest.raises(ValueError, match="invalid spending ledger"):
        watchdog.load_ledger(path, "other321")


def test_boot_over_cap_skips_comfy_and_calls_only_local_pod_stop(monkeypatch, tmp_path):
    class StopRequested(Exception):
        pass

    commands = []

    def record_stop(command, guard):
        commands.append((command, guard.reason))
        raise StopRequested

    def unexpected_probe():
        pytest.fail("budget was already exhausted before the Comfy probe")

    monkeypatch.setenv("RUNPOD_POD_ID", "exact123")
    monkeypatch.setattr(watchdog.shutil, "which", lambda _name: "/usr/bin/runpodctl")
    monkeypatch.setattr(
        watchdog, "cli_output", lambda *_args, **_opts: b'{"id":"exact123","actions":["stop"]}'
    )
    monkeypatch.setattr(watchdog, "request_stop", record_stop)
    monkeypatch.setattr(watchdog, "queue_busy", unexpected_probe)
    monkeypatch.setattr(watchdog.time, "time", lambda: 1300)
    monkeypatch.setattr(watchdog.time, "monotonic", lambda: 1)

    ledger = tmp_path / "ledger.json"
    visible = tmp_path / "output" / "guard.json"
    with pytest.raises(StopRequested):
        watchdog.run(policy(spending_limit_usd=0.2), "false", ledger=ledger, heartbeat=visible)
    assert commands == [(["/usr/bin/runpodctl", "pod", "stop", "exact123"], "budget")]
    assert watchdog.load_ledger(visible, "exact123")["state"] == "stopping"
    assert watchdog.load_ledger(ledger, "exact123") == watchdog.load_ledger(visible, "exact123")


@pytest.mark.parametrize(
    "reply",
    [
        None,
        b"",
        b'{"id":"wrong123","actions":["stop"]}',
        b'{"id":"only123","desiredStatus":"RUNNING","actions":["restart"]}',
        b'{"id":"only123","desiredStatus":"RUNNING","actions":null}',
        b'{"id":"only123","desiredStatus":"EXITED"}',
        b'{"id":"only123"}',
    ],
)
def test_unverified_native_account_never_arms(monkeypatch, reply):
    monkeypatch.setattr(watchdog.shutil, "which", lambda _: "/usr/bin/runpodctl")
    monkeypatch.setattr(watchdog, "cli_output", lambda *_args, **_opts: reply)
    assert watchdog.stop_command("only123") is None


@pytest.mark.parametrize("stop_verb_available", [True, False])
def test_current_native_cli_uses_its_exact_self_lookup_without_actions(
    monkeypatch, stop_verb_available
):
    command = ["/usr/bin/runpodctl", "pod", "stop", "only123"]

    def query(args, *, capture=False):
        if args == [*command, "--help"]:
            return b"" if stop_verb_available else None
        assert args[1:] == ["pod", "get", "only123", "--output", "json"] and capture
        return b'{"id":"only123","desiredStatus":"RUNNING","runtimeStatus":"initializing"}'

    monkeypatch.setattr(watchdog.shutil, "which", lambda _: "/usr/bin/runpodctl")
    monkeypatch.setattr(watchdog, "cli_output", query)
    assert watchdog.stop_command("only123") == (command if stop_verb_available else None)


def test_legacy_native_cli_uses_its_authenticated_exact_running_row(monkeypatch):
    commands = []

    def query(args, *, capture):
        assert capture
        commands.append(args[1:])
        if args[1] == "pod":
            return None
        return (
            b"ID\tNAME\tGPU\tIMAGE NAME\tSTATUS\n"
            b"absent777\tOther Lab\t1 RTX\tcomfyui\tRUNNING\n"
            b"only123\tH3 Lab\t1 RTX\tcomfyui\tRUNNING\n"
        )

    monkeypatch.setattr(watchdog.shutil, "which", lambda _: "/usr/bin/runpodctl")
    monkeypatch.setattr(watchdog, "cli_output", query)
    assert watchdog.stop_command("only123") == ["/usr/bin/runpodctl", "stop", "pod", "only123"]
    assert watchdog.stop_command("other123") is None
    assert commands[:2] == [
        ["pod", "get", "only123", "--output", "json"],
        ["get", "pod", "only123"],
    ]


def test_stop_retries_legacy_rejection_even_when_cli_exits_zero(monkeypatch):
    class StopRequested(Exception):
        pass

    delays = []
    replies = iter([b'pod "only123" stop failed; status is RUNNING', b'pod "only123" stopped'])

    def sleep(seconds):
        delays.append(seconds)
        if len(delays) == 2:
            raise StopRequested

    monkeypatch.setattr(watchdog.time, "sleep", sleep)
    monkeypatch.setattr(watchdog, "cli_output", lambda *_args, **_opts: next(replies))
    guard = watchdog.Guard(policy(), None, 1000, 0)
    guard.reason = "budget"
    with pytest.raises(StopRequested):
        watchdog.request_stop(["/usr/bin/runpodctl", "stop", "pod", "only123"], guard)
    assert delays == [2, 30]


def test_stale_or_recovered_boot_failure_does_not_stop_a_healthy_comfy(monkeypatch, tmp_path):
    class StopRequested(Exception):
        pass

    class DebugShell:
        def poll(self):
            return None  # Stock /start.sh stays alive after its ComfyUI child crashes.

    boot_log = tmp_path / "boot.log"
    marker = b"12:00:00 ComfyUI exited unexpectedly (exit code 1).\n"
    boot_log.write_bytes(marker)
    probes = iter(["stale", "recovering", "recovered", "waiting", "crashed", "still_down"])
    seen = []

    def queue_status():
        step = next(probes)
        seen.append(step)
        if step in {"recovering", "crashed"}:
            with boot_log.open("ab") as file:
                file.write(marker)
        return True if step == "recovered" else None

    def record_stop(command, guard):
        assert command[-1] == "exact123"
        assert guard.reason == "workload_ended"
        raise StopRequested

    monkeypatch.setenv("RUNPOD_POD_ID", "exact123")
    monkeypatch.setattr(watchdog.subprocess, "Popen", lambda *_args, **_kwargs: DebugShell())
    monkeypatch.setattr(watchdog.time, "sleep", lambda _: None)
    monkeypatch.setattr(watchdog.time, "time", lambda: 1001)
    monkeypatch.setattr(watchdog.time, "monotonic", lambda: 1)
    monkeypatch.setattr(watchdog, "queue_busy", queue_status)
    monkeypatch.setattr(
        watchdog, "stop_command", lambda _: ["runpodctl", "pod", "stop", "exact123"]
    )
    monkeypatch.setattr(watchdog, "request_stop", record_stop)

    with pytest.raises(StopRequested):
        watchdog.run(
            policy(),
            "exec /start.sh",
            boot_log=boot_log,
            ledger=tmp_path / "ledger.json",
            heartbeat=tmp_path / "output" / "guard.json",
        )
    assert seen == ["stale", "recovering", "recovered", "waiting", "crashed", "still_down"]


def test_workload_can_boot_before_native_scope_and_its_exit_stops_exact_pod(monkeypatch, tmp_path):
    class StopRequested(Exception):
        pass

    class Workload:
        def poll(self):
            return next(exit_codes)

    exit_codes = iter([None, None, 7])
    boot_calls = []
    states = []
    commands = iter([None, ["/usr/bin/runpodctl", "pod", "stop", "exact123"]])

    def record_boot(args, *, start_new_session):
        assert start_new_session
        boot_calls.append(args)
        return Workload()

    def record_stop(args, guard):
        assert args == ["/usr/bin/runpodctl", "pod", "stop", "exact123"]
        assert guard.reason == "workload_ended"
        raise StopRequested

    monkeypatch.setenv("RUNPOD_POD_ID", "exact123")
    monkeypatch.setattr(watchdog.subprocess, "Popen", record_boot)
    monkeypatch.setattr(watchdog.time, "sleep", lambda _: None)
    monkeypatch.setattr(watchdog.time, "time", lambda: 1001)
    monkeypatch.setattr(watchdog.time, "monotonic", lambda: 1)
    monkeypatch.setattr(watchdog, "queue_busy", lambda: None)
    monkeypatch.setattr(watchdog, "stop_command", lambda _: next(commands))
    monkeypatch.setattr(
        watchdog, "write_status", lambda path, status: states.append(status["state"])
    )
    monkeypatch.setattr(watchdog, "request_stop", record_stop)

    with pytest.raises(StopRequested):
        watchdog.run(
            policy(),
            "exec /start.sh",
            ledger=tmp_path / "ledger.json",
            heartbeat=tmp_path / "output" / "guard.json",
        )
    assert boot_calls == [["/bin/bash", "-lc", "exec /start.sh"]]
    assert states == ["preparing", "preparing", "armed", "armed", "stopping", "stopping"]
