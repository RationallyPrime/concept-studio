"""Spending and idle guard launched before the H3 Lab boot command."""

from __future__ import annotations

import contextlib
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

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


class Guard:
    def __init__(self, policy, previous, now, uptime):
        self.policy = policy
        self.started = uptime
        self.last_active = uptime
        self.comfy_seen = False
        self.reason = None
        self.rate = policy["hourly_rate_usd"]
        self.limit = policy["spending_limit_usd"]
        self.idle_seconds = policy["idle_minutes"] * 60
        self.spent_before_start = max(
            policy["minimum_spent_usd"], previous["spent_usd"] if previous else 0
        )
        if previous and previous["starts_at_ms"] == policy["starts_at_ms"]:
            # Only a newly approved start excludes the gap after a stopped lease.
            # Keep the original floor when this paid start reboots unexpectedly.
            self.spent_before_start = previous["spent_before_start_usd"]
            self.reason = previous.get("reason")
        age = max(0, now - policy["starts_at_ms"] / 1000)
        self.prior_spend = max(
            self.spent_before_start + age * self.rate / 3600,
            policy["minimum_spent_usd"],
            previous["spent_usd"] if previous else 0,
        )

    @property
    def idle_limit(self):
        return self.idle_seconds if self.comfy_seen else max(self.idle_seconds, BOOT_GRACE_SECONDS)

    def spent(self, uptime):
        return self.prior_spend + (uptime - self.started) * self.rate / 3600

    def observe(self, uptime, activity):
        if activity is not None and not self.comfy_seen:
            self.last_active = uptime
            self.comfy_seen = True
        if activity is True or (activity is None and self.comfy_seen):
            self.last_active = uptime
        if self.reason is None:
            if self.spent(uptime) >= self.limit:
                self.reason = "budget"
            elif uptime - self.last_active >= self.idle_limit:
                self.reason = "idle"
        return self.reason

    def snapshot(self, now, uptime, *, armed=True):
        return {
            "version": 1,
            "pod_id": self.policy["pod_id"],
            "starts_at_ms": self.policy["starts_at_ms"],
            "observed_at_ms": int(now * 1000),
            "spent_usd": self.spent(uptime),
            "spent_before_start_usd": self.spent_before_start,
            "hourly_rate_usd": self.rate,
            "spending_limit_usd": self.limit,
            "idle_minutes": self.policy["idle_minutes"],
            "state": "stopping" if self.reason else ("armed" if armed else "preparing"),
            "reason": self.reason,
        }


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
    return value


def cli_output(args, *, timeout=5, capture=False):
    try:
        response = subprocess.run(
            args,
            check=False,
            timeout=timeout,
            stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            stdin=subprocess.DEVNULL,
            env={**os.environ, "RUNPOD_NO_UPDATE_CHECK": "1"},
        )
        return (response.stdout or b"") if response.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def stop_command(pod_id):
    cli = shutil.which("runpodctl")
    if not cli or not re.fullmatch(r"[a-zA-Z0-9]+", pod_id):
        return None
    # The platform injects runpodctl plus its pod-scoped identity. Verify an
    # authenticated read of this pod before making a readiness claim.
    reply = cli_output([cli, "pod", "get", pod_id, "--output", "json"], capture=True)
    if reply is not None:
        try:
            pod = json.loads(reply)
        except ValueError:
            return None
        if isinstance(pod, dict) and pod.get("id") == pod_id:
            actions = pod.get("actions")
            if "actions" in pod:
                authorized = isinstance(actions, list) and "stop" in actions
            else:
                # Current runpodctl projects a Pod with desiredStatus but omits actions.
                authorized = pod.get("desiredStatus") == "RUNNING"
            command = [cli, "pod", "stop", pod_id]
            if authorized and cli_output([*command, "--help"]) is not None:
                return command
        return None

    # v1.14.5 uses an authenticated, tab-separated ID/Name/GPU/Image/Status
    # table, and StopPod accepts the same exact ID in the legacy verb order.
    table = cli_output([cli, "get", "pod", pod_id], capture=True)
    if table:
        for line in table.splitlines():
            columns = line.split(b"\t")
            if len(columns) == 5 and columns[0] == pod_id.encode() and columns[-1] == b"RUNNING":
                return [cli, "stop", "pod", pod_id]
    return None


def request_stop(command, guard):
    print(f"H3 Lab protection requesting stop ({guard.reason}).", flush=True)
    delay = 2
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
    ledger_failed = ledger == LEDGER and not has_output_mount()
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
        uptime = time.monotonic()
        guard.observe(uptime, activity)
        try:
            heartbeat.parent.mkdir(parents=True, exist_ok=True)
            status = guard.snapshot(time.time(), uptime, armed=command is not None)
            if not ledger_failed:
                write_status(ledger, status)
            write_status(heartbeat, status)
        except (OSError, ValueError):
            guard.reason = guard.reason or "guard_error"
        if guard.reason and command is not None:
            request_stop(command, guard)
        remaining_seconds = (guard.limit - guard.spent(uptime)) * 3600 / guard.rate
        time.sleep(CHECK_SECONDS if guard.reason else min(CHECK_SECONDS, max(0, remaining_seconds)))
        if command is None:
            command = stop_command(pod_id)


if __name__ == "__main__":
    try:
        run(json.loads(sys.argv[1]), sys.argv[2], supervise_signals=True)
    except (ValueError, OSError) as error:
        raise SystemExit(f"H3 Lab protection failed to initialize: {error}") from None
