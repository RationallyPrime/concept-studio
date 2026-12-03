"""Spending and idle guard launched before the H3 Lab boot command."""

from __future__ import annotations

import json
import math
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

CHECK_SECONDS = 5
BOOT_GRACE_SECONDS = 15 * 60
LEDGER = Path("/outputs/.conceptstudio-h3-ledger.json")
HEARTBEAT = Path("/outputs/output/.conceptstudio-h3-guard.json")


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
        if activity is True:
            self.last_active = uptime
        if self.reason is None:
            if self.spent(uptime) >= self.limit:
                self.reason = "budget"
            elif uptime - self.last_active >= self.idle_limit:
                self.reason = "idle"
        return self.reason

    def snapshot(self, now, uptime):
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
            "state": "stopping" if self.reason else "armed",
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
        or value.get("reason") not in (None, "budget", "idle", "guard_error")
    ):
        raise ValueError("invalid spending ledger")
    return value


def run_cli(args, timeout=10):
    try:
        return (
            subprocess.run(
                args,
                check=False,
                timeout=timeout,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            ).returncode
            == 0
        )
    except (OSError, subprocess.TimeoutExpired):
        return False


def stop_command(pod_id):
    cli = shutil.which("runpodctl")
    if cli:
        # The bundled CLI can be an older release with the legacy verb order.
        for verbs in (("pod", "stop"), ("stop", "pod")):
            if run_cli([cli, *verbs, "--help"], timeout=3):
                return [cli, *verbs, pod_id]
    raise ValueError("RunPod's pod-scoped stop command is unavailable")


def request_stop(command, guard):
    print(f"H3 Lab protection requesting stop ({guard.reason}).", flush=True)
    delay = 2
    while True:
        if run_cli(command):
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


def run(policy, startup, *, ledger=LEDGER, heartbeat=HEARTBEAT):
    pod_id = os.environ.get("RUNPOD_POD_ID", "")
    if not re.fullmatch(r"[a-zA-Z0-9]+", pod_id):
        raise ValueError("RunPod pod identity is unavailable")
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
    first = True
    while True:
        uptime = time.monotonic()
        # Check the hard ceiling before the bounded Comfy HTTP probe.
        activity = queue_busy() if not guard.reason and guard.spent(uptime) < guard.limit else None
        uptime = time.monotonic()
        guard.observe(uptime, activity)
        try:
            heartbeat.parent.mkdir(parents=True, exist_ok=True)
            status = guard.snapshot(time.time(), uptime)
            if not ledger_failed:
                write_status(ledger, status)
            write_status(heartbeat, status)
        except (OSError, ValueError):
            guard.reason = guard.reason or "guard_error"
        if first:
            startup.write_text("stopping" if guard.reason else "armed", encoding="utf-8")
            first = False
        if guard.reason:
            request_stop(command, guard)
        remaining_seconds = (guard.limit - guard.spent(uptime)) * 3600 / guard.rate
        time.sleep(min(CHECK_SECONDS, max(0, remaining_seconds)))


if __name__ == "__main__":
    try:
        run(json.loads(sys.argv[1]), Path(sys.argv[2]))
    except (ValueError, OSError) as error:
        raise SystemExit(f"H3 Lab protection failed to initialize: {error}") from None
