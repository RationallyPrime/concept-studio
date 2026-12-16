"""Spending and idle guard launched before the H3 Lab boot command."""

from __future__ import annotations

import contextlib
import hashlib
import hmac
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

from compute_policy import budget_report, effective_budget, elapsed_spend, stop_reason

CHECK_SECONDS = 5
BOOT_GRACE_SECONDS = 15 * 60
LEDGER = Path("/outputs/.conceptstudio-h3-ledger.json")
HEARTBEAT = Path("/outputs/output/.conceptstudio-h3-guard.json")
BOOT_LOG = Path("/workspace/boot.log")
WORKLOAD_FAILURES = (b"ComfyUI exited unexpectedly (exit code ", b"!! boot failed at line ")


class StayLocal(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


LOCAL = urllib.request.build_opener(urllib.request.ProxyHandler({}), StayLocal())


def queue_busy() -> bool | None:
    """Comfy's queue_remaining includes pending and running prompts."""
    try:
        with LOCAL.open("http://127.0.0.1:8188/prompt", timeout=2) as response:
            count = json.loads(response.read(8192))["exec_info"]["queue_remaining"]
    except (OSError, ValueError, KeyError, TypeError):
        return None
    if type(count) is int and count >= 0:
        return count != 0
    return None


def prompt_ids():
    """Identify the front of each queue and the most recent completed prompt."""

    def local_json(path):
        with LOCAL.open("http://127.0.0.1:8188/" + path, timeout=1) as reply:
            return json.loads(reply.read(4 * 1024 * 1024))

    try:
        queue = local_json("queue")
        running = next((row[1] for row in queue["queue_running"]), None)
        pending = next((row[1] for row in queue["queue_pending"]), None)
        history = local_json("history?max_items=1")
        completed = next(
            (
                key
                for key, item in history.items()
                if item.get("status", {}).get("completed") is True
            ),
            None,
        )
        return running, pending, completed
    except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError):
        return None, None, None


class Guard:
    def __init__(self, policy, previous, now, uptime):
        self.policy = policy
        self.started = uptime
        self.last_active = uptime
        self.comfy_seen = False
        self.reason = None
        self.rate = policy["hourly_rate_usd"]
        self.job_ceiling = None
        self.job_id = None
        self.activity = "starting"
        self.prompt_ids = (None, None, None)
        self.idle_seconds = policy["idle_minutes"] * 60
        self.spent_before_start = max(
            policy["minimum_spent_usd"], previous["spent_usd"] if previous else 0
        )
        if previous and previous["starts_at_ms"] == policy["starts_at_ms"]:
            # Only a newly approved start excludes the gap after a stopped lease.
            # Keep the original floor when this paid start reboots unexpectedly.
            self.spent_before_start = previous["spent_before_start_usd"]
            self.reason = previous.get("reason")
            prior = previous.get("watchdog", {})
            self.job_ceiling = prior.get("run_stop_at_usd")
            self.job_id = prior.get("run_budget_id")
        age = max(0, now - policy["starts_at_ms"] / 1000)
        self.prior_spend = max(
            elapsed_spend(self.spent_before_start, age, self.rate),
            policy["minimum_spent_usd"],
            previous["spent_usd"] if previous else 0,
        )

    @property
    def limit(self):
        return effective_budget(self.policy["spending_limit_usd"], self.job_ceiling)

    @property
    def idle_limit(self):
        return self.idle_seconds if self.comfy_seen else max(self.idle_seconds, BOOT_GRACE_SECONDS)

    def spent(self, uptime):
        return elapsed_spend(self.prior_spend, uptime - self.started, self.rate)

    def observe(self, uptime, activity):
        if activity is not None and not self.comfy_seen:
            self.last_active = uptime
            self.comfy_seen = True
        if activity is True or (activity is None and self.comfy_seen):
            self.last_active = uptime
        if activity is None:
            self.activity = "unknown" if self.comfy_seen else "starting"
        else:
            self.activity = "running" if activity else "idle"
        if self.reason is None:
            reason = stop_reason(
                spent=self.spent(uptime),
                ceiling=self.limit,
                idle_seconds=max(0, uptime - self.last_active),
                idle_limit_seconds=self.idle_limit,
                hold_idle=self.policy.get("keep_running_when_idle", False) and self.comfy_seen,
            )
            self.reason = {"budget_cap_reached": "budget", "idle_timeout_reached": "idle"}.get(
                reason
            )
        return self.reason

    def snapshot(self, now, uptime, *, armed=True):
        spend = self.spent(uptime)
        state = "stopping" if self.reason else ("armed" if armed else "preparing")
        watchdog = budget_report(
            rental=self.policy["spending_limit_usd"],
            job_ceiling=self.job_ceiling,
            job_id=self.job_id,
            floor=self.prior_spend,
            rate=self.rate,
            spent=spend,
            idle_seconds=max(0, uptime - self.last_active),
            idle_minutes=self.policy["idle_minutes"],
        )
        watchdog.update(
            armed=armed,
            state=state if armed or self.reason else "disarmed",
            pod_id=self.policy["pod_id"],
            can_self_stop_pod=armed,
            stop_confirmed=False,
            keep_running_when_idle=self.policy.get("keep_running_when_idle", False),
            stop_credential_source="pod_env" if armed else "none",
            outputs_unsettled=False,
            triggered_reason={"budget": "budget_cap_reached", "idle": "idle_timeout_reached"}.get(
                self.reason
            ),
            triggered_at=None,
            stop_attempt_error=None,
        )
        return {
            "version": 1,
            "pod_id": self.policy["pod_id"],
            "starts_at_ms": self.policy["starts_at_ms"],
            "observed_at_ms": int(now * 1000),
            "spent_usd": spend,
            "spent_before_start_usd": self.spent_before_start,
            "hourly_rate_usd": self.rate,
            "spending_limit_usd": self.policy["spending_limit_usd"],
            "idle_minutes": self.policy["idle_minutes"],
            "state": state,
            "activity": self.activity,
            "running_prompt_id": self.prompt_ids[0],
            "pending_prompt_id": self.prompt_ids[1],
            "completed_prompt_id": self.prompt_ids[2],
            "watchdog": watchdog,
            "reason": self.reason,
            "stop_probe": STOP_PROBE["detail"],
            "accepts_refpack_probe": True,
        }

    def approve_job(self, body, uptime, *, armed, busy):
        """Compare the old lease and job before binding the job's absolute spend ceiling."""
        ceiling = body.get("run_stop_at_usd")
        job_id = body.get("run_budget_id")
        if (
            body.get("pod_id") != self.policy["pod_id"]
            or body.get("starts_at_ms") != self.policy["starts_at_ms"]
            or not isinstance(job_id, str)
            or not re.fullmatch(r"[a-zA-Z0-9-]{1,64}", job_id)
            or type(ceiling) not in (int, float)
            or not math.isfinite(ceiling)
            or not self.spent(uptime) < ceiling <= self.policy["spending_limit_usd"]
            or not armed
            or self.reason
            or self.spent(uptime) >= self.limit
        ):
            raise ValueError("Unverified pod or job ceiling")
        if self.job_id == job_id and self.job_ceiling == ceiling:
            return
        if (
            "expected_run_budget_id" not in body
            or body["expected_run_budget_id"] != self.job_id
            or busy is not False
            or self.job_id == job_id
        ):
            raise ValueError("Another job owns the guard")
        self.job_id, self.job_ceiling = job_id, ceiling


class JobPolicyServer(HTTPServer):
    """Bound each connection on the dedicated policy listener."""

    allow_reuse_address = True

    def get_request(self):
        sock, address = super().get_request()
        sock.settimeout(1)
        return sock, address


def admit_take_input(guard, headers, uptime):
    """Accept staging only for the guarded take under its cap, and count it as activity.

    ComfyUI's queue stays empty while a large model uploads; without this the idle
    timeout could stop the pod before the take is submitted. The spending deadline
    is unaffected.
    """
    if (
        not guard.job_id
        or headers.get("X-Take-ID") != guard.job_id
        or guard.reason
        or guard.spent(uptime) >= guard.limit
    ):
        raise ValueError("A different job owns the guard")
    guard.last_active = max(guard.last_active, uptime)


def install_take_chunk(headers, chunk, comfy):
    """Append an authenticated, bounded chunk; publish only after checking all the frozen bytes."""
    roles = {
        "adapter": ("models/loras", ".safetensors"),
        "refpack": ("models/refpacks/references", ".references.safetensors"),
    }
    role = headers.get("X-Input-Role")
    extension = headers.get("X-Input-Format")
    if role in ("source", "placement") and extension in ("mov", "mp4"):
        roles[role] = ("input", "." + extension)
    elif role == "dialogue" and extension == "wav":
        roles[role] = ("input", ".wav")
    digest = headers.get("X-Input-Digest", "")
    offset = int(headers.get("X-Input-Offset", "-1"))
    total = int(headers.get("X-Input-Bytes", "-1"))
    end = offset + len(chunk)
    if (
        role not in roles
        or not re.fullmatch(r"[a-f0-9]{64}", digest)
        or not (0 <= offset < end <= total or (role == "refpack" and offset == end == 0 < total))
    ):
        raise ValueError("Invalid frozen input chunk")
    group, suffix = roles[role]
    name = "conceptstudio/" + digest + suffix
    destination = comfy / group / name

    def matches(path):
        checksum = hashlib.sha256()
        with path.open("rb") as stream:
            while data := stream.read(1024 * 1024):
                checksum.update(data)
        return checksum.hexdigest() == digest

    # A body-free RefPack probe must prove the bytes, not just the content-addressed filename.
    if not chunk:
        if destination.is_file() and destination.stat().st_size == total and matches(destination):
            return {"received": total, "name": name, "digest": digest}
        return {"received": 0}
    destination.parent.mkdir(parents=True, exist_ok=True)
    stage = destination.with_name("." + digest + ".part")
    with stage.open("wb" if offset == 0 else "ab") as stream:
        if stream.tell() != offset:
            raise ValueError("Unexpected input chunk offset")
        stream.write(chunk)
    reply = {"received": end}
    if end == total:
        if not matches(stage):
            stage.unlink()
            raise ValueError("Frozen input digest mismatch")
        stage.replace(destination)
        reply.update(name=name, digest=digest)
    return reply


class JobPolicyHandler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_PUT(self):
        if self.path not in ("/watchdog", "/take-input"):
            return self.send_error(404)
        raw = self.headers.get("Authorization", "")
        digest = hashlib.sha256(raw.removeprefix("Bearer ").encode()).hexdigest()
        if not raw.startswith("Bearer ") or not hmac.compare_digest(
            self.server.token_digest, digest
        ):
            return self.send_error(403)
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if self.path == "/take-input":
                if not 0 <= size <= 8 * 1024 * 1024:
                    return self.send_error(400)
                self.connection.settimeout(15)
                chunk = self.rfile.read(size)
                if len(chunk) != size:
                    return self.send_error(400)
                status = self.server.install(self.headers, chunk)
            else:
                if size <= 0 or size > 2048:
                    return self.send_error(400)
                body = json.loads(self.rfile.read(size))
                if not isinstance(body, dict):
                    return self.send_error(400)
                status = self.server.apply(body)
        except ValueError:
            return self.send_error(409)
        except OSError:
            return self.send_error(503)
        data = json.dumps(status, allow_nan=False).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def write_status(path, status):
    temporary = path.with_suffix(".tmp")
    with temporary.open("w", encoding="utf-8") as file:
        json.dump(status, file, allow_nan=False, separators=(",", ":"))
        file.flush()
        os.fsync(file.fileno())
    temporary.replace(path)


def load_ledger(path, pod_id):
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    if (
        not isinstance(value, dict)
        or value.get("version") != 1
        or value.get("pod_id") != pod_id
        or type(value.get("starts_at_ms")) is not int
        or type(value.get("spent_usd")) not in (float, int)
        or not math.isfinite(value["spent_usd"])
        or type(value.get("spent_before_start_usd")) not in (float, int)
        or not 0 <= value["spent_before_start_usd"] <= value["spent_usd"]
        or value.get("reason") not in (None, "budget", "idle", "guard_error", "workload_ended")
    ):
        raise ValueError("invalid spending ledger")
    prior = value.get("watchdog", {})
    if not isinstance(prior, dict):
        raise ValueError("invalid spending ledger")
    ceiling, owner = prior.get("run_stop_at_usd"), prior.get("run_budget_id")
    if (ceiling is not None or owner is not None) and (
        type(ceiling) not in (float, int)
        or not math.isfinite(ceiling)
        or ceiling <= 0
        or not isinstance(owner, str)
        or not re.fullmatch(r"[a-zA-Z0-9-]{1,64}", owner)
    ):
        raise ValueError("invalid spending ledger")
    return value


# Why the last stop-command lookup failed (or what armed it), for the heartbeat. Short, no stdout.
STOP_PROBE = {"detail": None, "cli": None, "api": None}
CREDENTIAL = re.compile(rb"(rpa_|hf_|sk-)[A-Za-z0-9_\-]{6,}")


def probe(detail):
    STOP_PROBE["detail"] = detail[:240]
    return None


def cli_output(args, *, timeout=5, capture=False):
    try:
        response = subprocess.run(
            args,
            check=False,
            timeout=timeout,
            stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            stdin=subprocess.DEVNULL,
            env={**os.environ, "RUNPOD_NO_UPDATE_CHECK": "1"},
        )
        if response.returncode != 0:
            stderr = CREDENTIAL.sub(b"[redacted]", (response.stderr or b"")[-160:])
            STOP_PROBE["cli"] = (
                f"{' '.join(args[1:3])} exit {response.returncode}: "
                + stderr.decode("utf-8", "replace").strip()
            )
        return (response.stdout or b"") if response.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired) as error:
        STOP_PROBE["cli"] = f"{' '.join(args[1:3])}: {type(error).__name__}"
        return None


# RunPod injects RUNPOD_API_KEY, scoped to this pod. On 2026-12-11 it read and stopped its own pod
# through GraphQL, while the image's runpodctl (which predates `pod get`) got Unauthorized from it.
GRAPHQL_URL = "https://api.runpod.io/graphql"
API_STOP = ["<RunPod GraphQL podStop>"]


def graphql(query):
    key = os.environ.get("RUNPOD_API_KEY", "")
    if not key:
        STOP_PROBE["api"] = "no RUNPOD_API_KEY"
        return None
    request = urllib.request.Request(
        GRAPHQL_URL,
        data=json.dumps({"query": query}).encode(),
        headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=10) as reply:
            return json.loads(reply.read(65536))
    except (OSError, ValueError) as error:
        STOP_PROBE["api"] = f"GraphQL {getattr(error, 'code', type(error).__name__)}"
        return None


def api_stop_command(pod_id):
    reply = graphql(f'query {{ pod(input: {{podId: "{pod_id}"}}) {{ id desiredStatus }} }}')
    pod = ((reply or {}).get("data") or {}).get("pod") if isinstance(reply, dict) else None
    if isinstance(pod, dict) and pod.get("id") == pod_id and pod.get("desiredStatus") == "RUNNING":
        probe("armed through the pod's RunPod API key")
        return API_STOP
    if reply is not None:
        STOP_PROBE["api"] = "GraphQL returned no running pod with this id"
    return None


def stop_command(pod_id):
    if not re.fullmatch(r"[a-zA-Z0-9]+", pod_id):
        return probe(f"RUNPOD_POD_ID is {'missing' if not pod_id else 'not a pod id'}")
    STOP_PROBE["api"] = None
    command = api_stop_command(pod_id)
    if command is not None:
        return command
    command = runpodctl_stop_command(pod_id)
    if command is None and STOP_PROBE["api"]:
        probe(f"{STOP_PROBE['api']}; {STOP_PROBE['detail']}")
    return command


def runpodctl_stop_command(pod_id):
    cli = shutil.which("runpodctl")
    if not cli:
        return probe("no runpodctl on PATH")
    # The platform injects runpodctl plus its pod-scoped identity. Verify an
    # authenticated read of this pod before making a readiness claim.
    reply = cli_output([cli, "pod", "get", pod_id, "--output", "json"], capture=True)
    if reply is not None:
        try:
            pod = json.loads(reply)
        except ValueError:
            return probe(f"pod get returned {len(reply)} bytes that are not JSON")
        if not isinstance(pod, dict) or pod.get("id") != pod_id:
            return probe("pod get returned a different or no pod id")
        if isinstance(pod, dict) and pod.get("id") == pod_id:
            actions = pod.get("actions")
            if "actions" in pod:
                authorized = isinstance(actions, list) and "stop" in actions
            else:
                # Current runpodctl projects a Pod with desiredStatus but omits actions.
                authorized = pod.get("desiredStatus") == "RUNNING"
            command = [cli, "pod", "stop", pod_id]
            if not authorized:
                return probe(
                    f"pod get: not stoppable (desiredStatus={pod.get('desiredStatus')}, actions={actions})"
                )
            if cli_output([*command, "--help"]) is not None:
                probe("armed through runpodctl pod get")
                return command
            return probe(f"runpodctl pod stop --help failed ({STOP_PROBE['cli']})")
        return None

    # v1.14.5 uses an authenticated, tab-separated ID/Name/GPU/Image/Status
    # table, and StopPod accepts the same exact ID in the legacy verb order.
    failed_get = STOP_PROBE["cli"]
    table = cli_output([cli, "get", "pod", pod_id], capture=True)
    if table:
        for line in table.splitlines():
            columns = line.split(b"\t")
            if len(columns) == 5 and columns[0] == pod_id.encode() and columns[-1] == b"RUNNING":
                probe("armed through legacy runpodctl get pod")
                return [cli, "stop", "pod", pod_id]
        rows = [
            line.split(b"\t") for line in table.splitlines() if line.startswith(pod_id.encode())
        ]
        shape = (
            f"{len(rows[0])} columns, last {rows[0][-1][:20]!r}" if rows else "no row for this pod"
        )
        return probe(f"pod get failed ({failed_get}); get pod table has {shape}")
    return probe(f"pod get failed ({failed_get}); get pod failed ({STOP_PROBE['cli']})")


def request_stop(command, guard):
    print(f"H3 Lab protection requesting stop ({guard.reason}).", flush=True)
    delay = 2
    while command is API_STOP:
        pod_id = os.environ.get("RUNPOD_POD_ID", "")
        reply = graphql(
            f'mutation {{ podStop(input: {{podId: "{pod_id}"}}) {{ id desiredStatus }} }}'
        )
        accepted = isinstance(reply, dict) and (
            (reply.get("data") or {}).get("podStop") is not None
        )
        time.sleep(30 if accepted else delay)
        delay = 2 if accepted else min(delay * 2, 30)
    while True:
        legacy = command[1:3] == ["stop", "pod"]
        reply = cli_output(command, timeout=10, capture=legacy)
        accepted = reply is not None and (
            not legacy or reply.strip() == f'pod "{command[-1]}" stopped'.encode()
        )
        if accepted:
            time.sleep(30)
        else:
            time.sleep(delay)
            delay = min(delay * 2, 30)


def has_output_mount():
    # Container volumes can be bind mounts on the same device, which ismount()
    # does not detect. Use the same mountpoint criterion as the H3 Lab boot kit.
    try:
        with open("/proc/self/mounts", encoding="utf-8") as mounts:
            return any(entry.split()[1] == "/outputs" for entry in mounts)
    except OSError:
        return False


def boot_log_boundary(path):
    try:
        entry = path.stat()
        return entry.st_ino, entry.st_size
    except OSError:
        return None


def logged_boot_failure(path, boundary):
    try:
        with path.open("rb") as file:
            entry = os.fstat(file.fileno())
            previous_size = boundary[1] if boundary and boundary[0] == entry.st_ino else 0
            if entry.st_size < previous_size:
                previous_size = 0
            file.seek(max(previous_size, entry.st_size - 4096))
            added = file.read(4096)
            return any(marker in added for marker in WORKLOAD_FAILURES)
    except OSError:
        return False


def run(
    policy, boot, *, ledger=LEDGER, heartbeat=HEARTBEAT, boot_log=BOOT_LOG, supervise_signals=False
):
    pod_id = os.environ.get("RUNPOD_POD_ID", "")
    command = stop_command(pod_id)
    policy["pod_id"] = pod_id
    previous = None
    temporary = policy.get("temporary_outputs") is True
    if temporary and policy.get("kit_output") and heartbeat == HEARTBEAT:
        heartbeat = Path("/workspace/runpod-slim/ComfyUI/output") / HEARTBEAT.name
    ledger_failed = ledger == LEDGER and not temporary and not has_output_mount()
    if not ledger_failed:
        try:
            previous = load_ledger(ledger, pod_id)
        except (OSError, ValueError):
            ledger_failed = True
    guard = Guard(policy, previous, time.time(), time.monotonic())
    if ledger_failed:
        guard.reason = "guard_error"
    guard.observe(time.monotonic(), None)
    last_healthy_log = boot_log_boundary(boot_log)
    workload = None
    if not guard.reason or command is None:
        try:
            workload = subprocess.Popen(["/bin/bash", "-lc", boot], start_new_session=True)
        except OSError:
            guard.reason = guard.reason or "workload_ended"

    def shutdown(_signum, _frame):
        if workload is not None and workload.poll() is None:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(workload.pid, signal.SIGTERM)
        raise SystemExit(0)

    if supervise_signals:
        signal.signal(signal.SIGTERM, shutdown)
        signal.signal(signal.SIGINT, shutdown)

    control = None
    state_lock = threading.Lock()
    changed = threading.Event()

    def publish(uptime):
        status = guard.snapshot(time.time(), uptime, armed=command is not None)
        try:
            if not ledger_failed:
                ledger.parent.mkdir(parents=True, exist_ok=True)
                write_status(ledger, status)
            # Let the kit install its Comfy tree before touching its output directory.
            if not (temporary and policy.get("kit_output")) or heartbeat.parent.is_dir():
                heartbeat.parent.mkdir(parents=True, exist_ok=True)
                write_status(heartbeat, status)
        except (OSError, ValueError):
            guard.reason = guard.reason or "guard_error"
            raise
        return status

    if policy.get("control_digest"):

        def apply(body):
            busy = queue_busy()
            with state_lock:
                uptime = time.monotonic()
                guard.observe(uptime, busy)
                guard.approve_job(body, uptime, armed=command is not None, busy=busy)
                status = publish(uptime)
                changed.set()
                return status

        try:
            control = JobPolicyServer(("", policy["control_port"]), JobPolicyHandler)
            control.token_digest = policy["control_digest"]
            control.apply = apply

            def install(headers, chunk):
                with state_lock:
                    admit_take_input(guard, headers, time.monotonic())
                reply = install_take_chunk(headers, chunk, Path("/workspace/runpod-slim/ComfyUI"))
                with state_lock:
                    if headers.get("X-Take-ID") == guard.job_id:
                        guard.last_active = max(guard.last_active, time.monotonic())
                return reply

            control.install = install
            # Client socket reads and writes never hold up the hard spending deadline.
            threading.Thread(target=control.serve_forever, name="job-policy", daemon=True).start()
        except OSError:
            guard.reason = "guard_error"

    while True:
        if workload is not None and workload.poll() is not None:
            guard.reason = guard.reason or "workload_ended"
        uptime = time.monotonic()
        # Check the hard ceiling before the bounded Comfy HTTP probe.
        activity = None
        if not guard.reason and guard.spent(uptime) < guard.limit:
            before_probe = boot_log_boundary(boot_log)
            activity = queue_busy()
            # The stock boot shell stays alive for diagnosis after Comfy crashes.
            # Allow a recovered queue to clear the message before acting on it.
            if activity is None and logged_boot_failure(boot_log, last_healthy_log):
                before_probe = boot_log_boundary(boot_log)
                activity = queue_busy()
                if activity is None:
                    guard.reason = "workload_ended"
            if activity is not None:
                last_healthy_log = before_probe
                if control:
                    guard.prompt_ids = prompt_ids()
        with state_lock:
            uptime = time.monotonic()
            guard.observe(uptime, activity)
            with contextlib.suppress(OSError, ValueError):
                publish(uptime)
        if guard.reason and command is not None:
            request_stop(command, guard)
        remaining_seconds = (guard.limit - guard.spent(uptime)) * 3600 / guard.rate
        delay = CHECK_SECONDS if guard.reason else min(CHECK_SECONDS, max(0, remaining_seconds))
        if control and not guard.reason:
            changed.wait(delay)
            changed.clear()
        else:
            time.sleep(delay)
        if command is None:
            command = stop_command(pod_id)


if __name__ == "__main__":
    try:
        run(json.loads(sys.argv[1]), sys.argv[2], supervise_signals=True)
    except (ValueError, OSError) as error:
        raise SystemExit(f"H3 Lab protection failed to initialize: {error}") from None
