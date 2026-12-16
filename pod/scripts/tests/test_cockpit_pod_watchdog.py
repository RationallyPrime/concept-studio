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
with (
    patch.object(sys, "dont_write_bytecode", True),
    patch.object(
        sys, "path", [str(Path(__file__).resolve().parents[2] / "agent/src/podagent"), *sys.path]
    ),
):
    spec.loader.exec_module(watchdog)


@pytest.fixture(autouse=True)
def no_pod_api_key(monkeypatch):
    # Tests never reach RunPod: the GraphQL route needs the pod's injected key.
    monkeypatch.delenv("RUNPOD_API_KEY", raising=False)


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


@pytest.mark.parametrize("temporary", [True, False])
def test_boot_over_cap_skips_comfy_and_calls_only_local_pod_stop(monkeypatch, tmp_path, temporary):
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
        monkeypatch.setattr(watchdog, "LEDGER", ledger)
        monkeypatch.setattr(watchdog, "has_output_mount", lambda: False)
        plan = policy(spending_limit_usd=0.2)
        if temporary:
            plan["temporary_outputs"] = True
        watchdog.run(plan, "false", ledger=ledger, heartbeat=visible)
    if not temporary:
        assert commands[0][1] == "guard_error"
        assert not ledger.exists()
        return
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


def job_policy(**changes):
    return {
        "pod_id": "pod123",
        "starts_at_ms": 1_000_000,
        "run_budget_id": "take-a",
        "expected_run_budget_id": None,
        "run_stop_at_usd": 0.12,
        **changes,
    }


def test_lower_job_ceiling_survives_same_start_reboot_and_beats_active_work():
    guard = watchdog.Guard(policy(keep_running_when_idle=True), None, 1000, 0)
    guard.approve_job(job_policy(), 10, armed=True, busy=False)
    acknowledgment = guard.snapshot(1010, 10)
    assert acknowledgment["watchdog"]["budget_usd"] == 0.12
    assert acknowledgment["watchdog"]["run_budget_id"] == "take-a"
    restarted = watchdog.Guard(policy(), acknowledgment, 1119, 200)
    assert restarted.observe(200, True) is None
    assert restarted.observe(202, True) == "budget"
    assert restarted.snapshot(1121, 202)["watchdog"]["stop_confirmed"] is False


@pytest.mark.parametrize(
    "changes",
    [
        {"pod_id": "other"},
        {"starts_at_ms": 3},
        {"run_stop_at_usd": True},
        {"run_stop_at_usd": float("nan")},
        {"run_stop_at_usd": 1.01},
        {"run_stop_at_usd": 0.009},
        {"expected_run_budget_id": "stale"},
    ],
)
def test_rejects_changed_job_authority_or_unapproved_ceiling(changes):
    guard = watchdog.Guard(policy(), None, 1000, 0)
    with pytest.raises(ValueError):
        guard.approve_job(job_policy(**changes), 10, armed=True, busy=False)
    assert guard.job_id is None and guard.limit == 1


@pytest.mark.parametrize("busy", [True, None])
def test_successor_cannot_replace_cap_while_activity_is_busy_or_unknown(busy):
    guard = watchdog.Guard(policy(), None, 1000, 0)
    guard.approve_job(job_policy(), 5, armed=True, busy=False)
    successor = job_policy(
        run_budget_id="take-b", expected_run_budget_id="take-a", run_stop_at_usd=0.4
    )
    with pytest.raises(ValueError):
        guard.approve_job(successor, 10, armed=True, busy=busy)
    assert guard.job_id == "take-a" and guard.limit == 0.12
    guard.approve_job(successor, 10, armed=True, busy=False)
    assert guard.job_id == "take-b" and guard.limit == 0.4


def test_explicit_keep_idle_does_not_disable_boot_deadline_or_spend_ceiling():
    setup = policy(keep_running_when_idle=True)
    boot = watchdog.Guard(setup, None, 1000, 0)
    assert boot.observe(900, None) == "idle"
    running = watchdog.Guard(setup, None, 1000, 0)
    assert running.observe(1, False) is None
    assert running.observe(901, False) is None
    assert running.observe(1001, False) == "budget"


def test_approval_handler_requires_lease_token_before_reading_or_applying_body():
    from types import SimpleNamespace

    seen = []

    class Handler:
        path = "/watchdog"
        headers = {"Authorization": "Bearer wrong"}
        server = SimpleNamespace(token_digest=watchdog.hashlib.sha256(b"correct").hexdigest())

        def send_error(self, code):
            seen.append(code)

    watchdog.JobPolicyHandler.do_PUT(Handler())
    assert seen == [403]


@pytest.mark.parametrize(
    "prior", ["damaged", {"run_stop_at_usd": -3, "run_budget_id": "job"}, {"run_stop_at_usd": 0.6}]
)
def test_damaged_job_ledger_is_rejected_before_rebooting_work(tmp_path, prior):
    guard = watchdog.Guard(policy(), None, 1000, 0)
    receipt = guard.snapshot(now=1010, uptime=10)
    receipt["watchdog"] = prior
    path = tmp_path / "ledger.json"
    watchdog.write_status(path, receipt)
    with pytest.raises(ValueError, match="invalid spending ledger"):
        watchdog.load_ledger(path, "pod123")


def test_authenticated_job_control_persists_ack_before_offline_cap_stop(monkeypatch, tmp_path):
    acknowledgment = {}
    policy_installed = watchdog.threading.Event()
    ledger = tmp_path / "ledger.json"
    heartbeat = tmp_path / "output" / "guard.json"

    class Server:
        def __init__(self, *_):
            pass

        def serve_forever(self):
            # Exercise the attached control callback with its real atomic ledger writes.
            status = self.apply(job_policy(pod_id="exact123"))
            acknowledgment.update(watchdog.load_ledger(ledger, "exact123"))
            assert acknowledgment == status
            policy_installed.set()

    class StopRequested(Exception):
        pass

    def stop(command, guard):
        assert command[-1] == "exact123" and guard.reason == "budget"
        raise StopRequested

    class Workload:
        def poll(self):
            # Hold the main probe at boot until the simulated client received its acknowledgment.
            assert policy_installed.wait(3)
            return None

    monkeypatch.setattr(watchdog, "JobPolicyServer", Server)
    monkeypatch.setenv("RUNPOD_POD_ID", "exact123")
    monkeypatch.setattr(watchdog.subprocess, "Popen", lambda *_, **__: Workload())
    monkeypatch.setattr(
        watchdog, "stop_command", lambda _: ["runpodctl", "pod", "stop", "exact123"]
    )
    monkeypatch.setattr(watchdog, "request_stop", stop)
    monkeypatch.setattr(watchdog, "queue_busy", lambda: False)
    monkeypatch.setattr(watchdog.time, "time", lambda: 1000)
    monkeypatch.setattr(watchdog.time, "monotonic", lambda: 121 if policy_installed.is_set() else 0)

    with pytest.raises(StopRequested):
        watchdog.run(
            policy(control_digest="fixture", control_port=8801),
            "fixture",
            ledger=ledger,
            heartbeat=heartbeat,
        )
    assert acknowledgment["watchdog"]["run_budget_id"] == "take-a"
    assert acknowledgment["watchdog"]["budget_usd"] == 0.12
    stopped = watchdog.load_ledger(heartbeat, "exact123")
    assert stopped["reason"] == "budget" and stopped["watchdog"]["stop_confirmed"] is False


@pytest.mark.parametrize(
    ("role", "location", "suffix"),
    [
        ("adapter", "models/loras", ".safetensors"),
        ("refpack", "models/refpacks/references", ".references.safetensors"),
        ("placement", "input", ".mov"),
        ("source", "input", ".mp4"),
        ("dialogue", "input", ".wav"),
    ],
)
def test_take_input_install_verifies_promoted_bytes_and_returns_comfy_name(
    tmp_path, role, location, suffix
):
    content = b"frozen input"
    digest = watchdog.hashlib.sha256(content).hexdigest()
    headers = {
        "X-Input-Role": role,
        "X-Input-Format": suffix.lstrip("."),
        "X-Input-Digest": digest,
        "X-Input-Offset": "0",
        "X-Input-Bytes": str(len(content)),
    }
    first = watchdog.install_take_chunk(headers, content[:3], tmp_path)
    assert first == {"received": 3}
    destination = tmp_path / location / f"conceptstudio/{digest}{suffix}"
    assert not destination.exists()
    with pytest.raises(ValueError, match="offset"):
        watchdog.install_take_chunk({**headers, "X-Input-Offset": "2"}, content[3:], tmp_path)
    result = watchdog.install_take_chunk({**headers, "X-Input-Offset": "3"}, content[3:], tmp_path)
    assert result == {
        "received": len(content),
        "name": f"conceptstudio/{digest}{suffix}",
        "digest": digest,
    }
    assert destination.read_bytes() == content
    with pytest.raises(ValueError, match="digest mismatch"):
        watchdog.install_take_chunk(headers, b"X" * len(content), tmp_path)
    assert destination.read_bytes() == content
    with pytest.raises(ValueError):
        watchdog.install_take_chunk({**headers, "X-Input-Role": "../other"}, content, tmp_path)


@pytest.mark.parametrize(
    ("role", "location"), [("adapter", "models/loras"), ("placement", "input")]
)
def test_large_take_input_stages_in_proxy_sized_requests(tmp_path, role, location):
    chunk = b"H" * (4 * 1024 * 1024)
    count = 26
    checksum = watchdog.hashlib.sha256()
    for _ in range(count):
        checksum.update(chunk)
    digest = checksum.hexdigest()
    headers = {
        "X-Input-Role": role,
        "X-Input-Format": "mov",
        "X-Input-Digest": digest,
        "X-Input-Bytes": str(len(chunk) * count),
    }
    for index in range(count):
        reply = watchdog.install_take_chunk(
            {**headers, "X-Input-Offset": str(index * len(chunk))}, chunk, tmp_path
        )
    assert reply["digest"] == digest
    assert (tmp_path / location / reply["name"]).stat().st_size == len(chunk) * count


def test_staging_a_take_input_counts_as_activity_but_not_past_the_cap():
    guard = watchdog.Guard(policy(), None, 1000, 0)
    guard.approve_job(job_policy(), 0, armed=True, busy=False)
    guard.observe(1, False)
    headers = {"X-Take-ID": "take-a"}

    watchdog.admit_take_input(guard, headers, 50)
    guard.observe(100, False)
    assert guard.reason is None

    with pytest.raises(ValueError, match="different job"):
        watchdog.admit_take_input(guard, {"X-Take-ID": "take-b"}, 105)
    guard.observe(111, False)
    assert guard.reason == "idle"

    capped = watchdog.Guard(policy(), None, 1000, 0)
    capped.approve_job(job_policy(), 0, armed=True, busy=False)
    with pytest.raises(ValueError, match="different job"):
        watchdog.admit_take_input(capped, headers, 130)


def test_heartbeat_names_why_the_stop_command_is_missing(monkeypatch):
    def query(args, *, capture=False):
        watchdog.STOP_PROBE["cli"] = f"{' '.join(args[1:3])} exit 1: unauthorized"
        if args[1] == "pod":
            return None
        return b"ID\tNAME\tGPU\tIMAGE NAME\tSTATUS\tPOD TYPE\nonly123\tH3 Lab\t1 RTX\tcomfyui\tRUNNING\tRESERVED\n"

    monkeypatch.setattr(watchdog.shutil, "which", lambda _: "/usr/bin/runpodctl")
    monkeypatch.setattr(watchdog, "cli_output", query)
    assert watchdog.stop_command("only123") is None
    detail = watchdog.Guard(policy(), None, 1000, 1).snapshot(1000, 1, armed=False)["stop_probe"]
    assert "pod get exit 1: unauthorized" in detail and "6 columns" in detail

    monkeypatch.setattr(watchdog.shutil, "which", lambda _: None)
    assert watchdog.stop_command("only123") is None
    assert watchdog.STOP_PROBE["detail"] == "no RUNPOD_API_KEY; no runpodctl on PATH"


def test_the_pods_own_key_arms_through_graphql_before_runpodctl(monkeypatch):
    # 2026-12-11: the injected key read and stopped its pod through GraphQL; runpodctl got Unauthorized.
    queries = []

    def answer(query):
        queries.append(query)
        return {"data": {"pod": {"id": "only123", "desiredStatus": "RUNNING"}}}

    monkeypatch.setattr(watchdog, "graphql", answer)
    monkeypatch.setattr(
        watchdog, "runpodctl_stop_command", lambda _: pytest.fail("GraphQL armed the guard")
    )
    assert watchdog.stop_command("only123") is watchdog.API_STOP
    assert queries == ['query { pod(input: {podId: "only123"}) { id desiredStatus } }']
    assert watchdog.STOP_PROBE["detail"] == "armed through the pod's RunPod API key"


@pytest.mark.parametrize(
    "reply",
    [
        None,
        {"errors": [{"message": "Unauthorized"}]},
        {"data": {"pod": {"id": "other123", "desiredStatus": "RUNNING"}}},
        {"data": {"pod": {"id": "only123", "desiredStatus": "EXITED"}}},
    ],
)
def test_a_refused_or_foreign_graphql_answer_falls_back_to_runpodctl(monkeypatch, reply):
    monkeypatch.setattr(watchdog, "graphql", lambda _query: reply)
    monkeypatch.setattr(watchdog, "runpodctl_stop_command", lambda _: None)
    assert watchdog.stop_command("only123") is None


def test_an_api_stop_retries_until_runpod_accepts_the_pods_own_stop(monkeypatch):
    class Stopped(Exception):
        pass

    replies = iter(
        [None, {"errors": [{"message": "busy"}]}, {"data": {"podStop": {"id": "only123"}}}]
    )
    mutations = []
    sleeps = []

    def answer(query):
        mutations.append(query)
        return next(replies)

    def sleep(seconds):
        sleeps.append(seconds)
        if seconds == 30:
            raise Stopped

    monkeypatch.setenv("RUNPOD_POD_ID", "only123")
    monkeypatch.setattr(watchdog, "graphql", answer)
    monkeypatch.setattr(watchdog.time, "sleep", sleep)
    with pytest.raises(Stopped):
        watchdog.request_stop(watchdog.API_STOP, watchdog.Guard(policy(), None, 1000, 1))
    assert mutations == ['mutation { podStop(input: {podId: "only123"}) { id desiredStatus } }'] * 3
    assert sleeps == [2, 4, 30]


def test_graphql_sends_the_injected_key_and_reports_a_refusal_without_it(monkeypatch):
    sent = []

    class Reply:
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return False

        def read(self, _limit):
            return b'{"data": {"pod": null}}'

    def urlopen(request, timeout):
        sent.append((request.full_url, request.get_header("Authorization"), timeout))
        return Reply()

    monkeypatch.setattr(watchdog.urllib.request, "urlopen", urlopen)
    assert watchdog.graphql("query { x }") is None
    assert watchdog.STOP_PROBE["api"] == "no RUNPOD_API_KEY" and sent == []
    monkeypatch.setenv("RUNPOD_API_KEY", "pod-scoped-test-key")
    assert watchdog.graphql("query { x }") == {"data": {"pod": None}}
    assert sent == [("https://api.runpod.io/graphql", "Bearer pod-scoped-test-key", 10)]


def test_refpack_probe_verifies_all_existing_bytes_without_sending_them(tmp_path):
    body = b"person outfit room"
    digest = watchdog.hashlib.sha256(body).hexdigest()
    headers = {
        "X-Input-Role": "refpack",
        "X-Input-Digest": digest,
        "X-Input-Offset": "0",
        "X-Input-Bytes": str(len(body)),
    }
    assert watchdog.install_take_chunk(headers, b"", tmp_path) == {"received": 0}
    installed = watchdog.install_take_chunk(headers, body, tmp_path)
    assert watchdog.install_take_chunk(headers, b"", tmp_path) == installed
    destination = tmp_path / "models/refpacks/references" / installed["name"]
    destination.write_bytes(b"x" * len(body))
    assert watchdog.install_take_chunk(headers, b"", tmp_path) == {"received": 0}
    assert watchdog.install_take_chunk(headers, body, tmp_path) == installed
    for invalid in ({"X-Input-Offset": "1"}, {"X-Input-Role": "adapter"}, {"X-Input-Bytes": "0"}):
        with pytest.raises(ValueError):
            watchdog.install_take_chunk(headers | invalid, b"", tmp_path)
