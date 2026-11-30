"""``podctl`` command line (POD-SPEC §8): one subcommand per agent endpoint plus sugars.

Exit codes: 0 success, 1 agent error (the envelope is printed to stderr; also a ``--wait`` that
ends in state ``failed``, and a pulled file whose size or SHA-256 does not match the listing),
2 usage, 3 connection failure (transport error or a gateway answering for a pod that is not up
yet), 130 interrupted.

Output: a compact table or key/value listing by default; ``--json`` prints the raw response,
one JSON document per line. ``--follow`` and ``--wait`` poll every ``POLL_INTERVAL_S`` seconds
through the module-level ``sleep``; ``make_client`` builds the HTTP client. Both are
module-level names so tests can replace them.
"""

from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import math
import os
import re
import sys
import time
from collections.abc import Callable, Iterable, Sequence
from datetime import UTC, datetime
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

import httpx

from . import __version__
from .client import AgentAPIError, AgentClient, AgentUnreachable, TransferMismatch

EXIT_OK, EXIT_AGENT_ERROR, EXIT_USAGE, EXIT_CONNECTION = 0, 1, 2, 3
EXIT_INTERRUPTED = 130
POLL_INTERVAL_S = 2.0
TRAINERS: tuple[str, ...] = ("aitoolkit", "ltx", "musubi")
TAIL_RANGE = (1, 5000)
STOP_TIMEOUT_RANGE = (1.0, 90.0)
IDLE_MINUTES_RANGE = (1, 10080)
RUNPOD_API_BASE_URL = "https://api.runpod.io/v2"
_POD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]{0,63}$")
_RUNPOD_PROXY_HOST_RE = re.compile(
    r"^(?P<pod_id>[A-Za-z0-9][A-Za-z0-9-]{0,63})-8800\.proxy\.runpod\.net$"
)


def _default_runpod_client(api_key: str) -> httpx.Client:
    return httpx.Client(
        base_url=RUNPOD_API_BASE_URL,
        headers={"Authorization": f"Bearer {api_key}"},
        timeout=httpx.Timeout(15.0, connect=10.0),
        follow_redirects=False,
        trust_env=False,
    )


make_client: Callable[[str, str], AgentClient] = AgentClient
make_runpod_client: Callable[[str], httpx.Client] = _default_runpod_client
sleep: Callable[[float], None] = time.sleep


class UsageError(Exception):
    """A client-side input problem; exit 2 without talking to the agent."""


# --- argument parsing -------------------------------------------------------------------


def parse_gpus(text: str) -> list[int]:
    """``"0,1"`` -> ``[0, 1]``; empty -> ``[]``. Rejects negatives, junk and duplicates."""
    text = text.strip()
    if not text:
        return []
    gpus: list[int] = []
    for item in text.split(","):
        item = item.strip()
        if not item.isdigit():
            raise argparse.ArgumentTypeError(f"GPU index {item!r} is not a non-negative integer")
        index = int(item)
        if index in gpus:
            raise argparse.ArgumentTypeError(f"GPU index {index} given twice")
        gpus.append(index)
    return gpus


def _add_params_args(parser: argparse.ArgumentParser, *, what: str = "params") -> None:
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--params", metavar="JSON", help=f"{what} as a JSON object")
    group.add_argument(
        "--params-file", metavar="FILE", type=Path, help=f"{what} from a JSON file ('-' = stdin)"
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="podctl",
        description="concept-captioner pod agent client (POD-SPEC §8)",
        epilog=(
            "exit codes: 0 ok, 1 agent error, 2 usage, 3 cannot reach the agent. "
            "--wait and --follow poll every 2 s."
        ),
    )
    parser.add_argument(
        "--url", default=os.environ.get("PODCTL_URL"), help="agent base URL (env PODCTL_URL)"
    )
    parser.add_argument(
        "--token",
        default=os.environ.get("PODAGENT_TOKEN"),
        help="bearer token (env PODAGENT_TOKEN)",
    )
    parser.add_argument(
        "--json", action="store_true", help="print raw JSON responses, one document per line"
    )
    parser.add_argument("--version", action="version", version=f"podctl {__version__}")
    sub = parser.add_subparsers(dest="command", required=True, metavar="COMMAND")

    sub.add_parser("health", help="GET /health")
    sub.add_parser("gpus", help="GET /gpus")

    plan = sub.add_parser("plan", help="POST /plan: the GPU assignment for caption and/or train")
    plan.add_argument("--caption", action="store_true", help="plan a captioning (vLLM) service")
    plan.add_argument("--train", action="store_true", help="plan a trainer service")
    plan.add_argument(
        "--gpu-count", type=int, default=None, help="plan for N GPUs instead of the inventory"
    )

    sub.add_parser("services", help="GET /services")

    status = sub.add_parser("status", help="GET /services/NAME")
    status.add_argument("name")

    start = sub.add_parser("start", help="POST /services/NAME/start")
    start.add_argument("name")
    start.add_argument(
        "--gpus", type=parse_gpus, default=[], help="comma-separated GPU indices, e.g. 0,1"
    )
    _add_params_args(start)
    start.add_argument(
        "--wait",
        action="store_true",
        help="poll status every 2 s until the service is no longer running",
    )

    stop = sub.add_parser("stop", help="POST /services/NAME/stop")
    stop.add_argument("name")
    stop.add_argument(
        "--timeout",
        type=float,
        default=30.0,
        help="seconds between SIGTERM and SIGKILL (1-90, default 30; the agent caps it under the proxy's 100 s)",
    )

    logs = sub.add_parser("logs", help="GET /services/NAME/logs")
    logs.add_argument("name")
    logs.add_argument("--tail", type=int, default=200, help="lines to fetch (1-5000, default 200)")
    logs.add_argument(
        "--follow",
        "-f",
        action="store_true",
        help="re-poll every 2 s and print new lines until the service stops",
    )

    events = sub.add_parser("events", help="GET /runs/RUN_ID/events")
    events.add_argument("run_id")

    files = sub.add_parser("files", help="GET /runs/RUN_ID/files: the run's output files")
    files.add_argument("run_id")

    pull = sub.add_parser(
        "pull",
        help="download a run's output files (GET /runs/RUN_ID/files/PATH), verified by SHA-256",
    )
    pull.add_argument("run_id")
    pull.add_argument(
        "--to", type=Path, default=None, help="destination directory (default ./RUN_ID)"
    )
    selection = pull.add_mutually_exclusive_group()
    selection.add_argument(
        "--include",
        action="append",
        metavar="GLOB",
        help="only paths matching GLOB (repeatable), e.g. '*.safetensors'",
    )
    selection.add_argument(
        "--latest",
        action="store_true",
        help="only the newest *.safetensors (push-lora's rule for the final LoRA)",
    )

    tensorboard = sub.add_parser(
        "tensorboard", help="GET /tensorboard/PATH through the agent's TensorBoard proxy"
    )
    tensorboard.add_argument(
        "path", nargs="?", default="data/runs", help="path under /tensorboard/ (default data/runs)"
    )
    tensorboard.add_argument(
        "--session",
        action="store_true",
        help="POST /tensorboard-session first, then fetch with only its cookie, as a browser does",
    )

    train = sub.add_parser("train", help="start trainer-<TRAINER> with a run config file as params")
    train.add_argument("trainer", choices=TRAINERS)
    train.add_argument(
        "--config", required=True, type=Path, help="run.json (POD-SPEC §4.1); '-' = stdin"
    )
    train.add_argument(
        "--gpus", type=parse_gpus, required=True, help="comma-separated GPU indices, e.g. 1,2"
    )
    train.add_argument(
        "--wait", action="store_true", help="poll status every 2 s until the run ends"
    )

    caption_up = sub.add_parser("caption-up", help="start vllm serving MODEL")
    caption_up.add_argument("model", help="Hub id or a path under /workspace/models/")
    caption_up.add_argument(
        "--gpus", type=parse_gpus, default=[0], help="GPU index for vLLM (default 0)"
    )
    _add_params_args(caption_up, what="extra vLLM params (merged under 'model')")

    watchdog = sub.add_parser("watchdog", help="GET/PUT/DELETE /watchdog: budget and idle guard")
    watchdog_sub = watchdog.add_subparsers(dest="watchdog_command", required=True, metavar="ACTION")
    watchdog_sub.add_parser("status", help="GET /watchdog")
    watchdog_arm = watchdog_sub.add_parser("arm", help="PUT /watchdog")
    watchdog_arm.add_argument("--budget", type=float, required=True, help="spending cap in USD")
    watchdog_arm.add_argument(
        "--rate", type=float, required=True, help="hourly GPU rate in USD/hour"
    )
    watchdog_arm.add_argument(
        "--spent", type=float, default=None, help="accrued USD already spent before arming"
    )
    watchdog_arm.add_argument(
        "--idle-minutes", type=int, default=15, help="idle timeout in minutes (1-10080, default 15)"
    )
    watchdog_arm.add_argument(
        "--keep-running-when-idle",
        action="store_true",
        help="disable idle stop while keeping the spending cap armed",
    )
    watchdog_arm.add_argument(
        "--outputs-unsettled",
        action="store_true",
        help="hold off idle stop until outputs are collected",
    )
    watchdog_arm.add_argument("--pod-id", default=None, help="RunPod pod ID")
    key_group = watchdog_arm.add_mutually_exclusive_group()
    key_group.add_argument(
        "--runpod-api-key-env",
        metavar="ENV_VAR",
        default=None,
        help="read RunPod API key from ENV_VAR for pod self-stop",
    )
    key_group.add_argument(
        "--clear-runpod-api-key",
        action="store_true",
        help="clear any in-memory RunPod API key on the agent",
    )
    watchdog_arm.add_argument(
        "--runpod-stop-url", default=None, help="override RunPod stop URL (fake mode or pinned URL)"
    )
    watchdog_arm.add_argument(
        "--reset-idle", action="store_true", help="reset accrued idle time on live update"
    )
    watchdog_sub.add_parser("disarm", help="DELETE /watchdog")
    return parser


# --- input helpers ----------------------------------------------------------------------


def _read_text(path: Path, *, source: str) -> str:
    if str(path) == "-":
        return sys.stdin.read()
    try:
        return path.read_text(encoding="utf-8")
    except OSError as error:
        raise UsageError(f"{source}: cannot read {path}: {error.strerror or error}") from error


def load_json_object(text: str, *, source: str) -> dict[str, Any]:
    try:
        value = json.loads(text)
    except ValueError as error:
        raise UsageError(f"{source}: invalid JSON: {error}") from error
    if not isinstance(value, dict):
        raise UsageError(f"{source}: expected a JSON object, got {type(value).__name__}")
    return value


def load_params(args: argparse.Namespace) -> dict[str, Any]:
    """``--params`` / ``--params-file`` -> dict; ``{}`` when neither is given."""
    if args.params is not None:
        return load_json_object(args.params, source="--params")
    if args.params_file is not None:
        text = _read_text(args.params_file, source="--params-file")
        return load_json_object(text, source=f"--params-file {args.params_file}")
    return {}


def _check_range(name: str, value: float, low: float, high: float) -> None:
    if not low <= value <= high:
        raise UsageError(f"{name} must be between {low:g} and {high:g}, got {value:g}")


# --- formatting -------------------------------------------------------------------------


def fmt_scalar(value: Any) -> str:
    """One cell: ``None``/empty -> ``-``, bools lowercase, int lists comma-joined, rest JSON."""
    if value is None:
        return "-"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, str):
        return value or "-"
    if isinstance(value, float):
        return f"{value:g}"
    if isinstance(value, list):
        if not value:
            return "-"
        if all(isinstance(v, int) and not isinstance(v, bool) for v in value):
            return ",".join(str(v) for v in value)
        return json.dumps(value, ensure_ascii=False)
    if isinstance(value, dict):
        return json.dumps(value, ensure_ascii=False) if value else "-"
    return str(value)


def flatten(mapping: dict[str, Any], prefix: str = "") -> Iterable[tuple[str, Any]]:
    """Nested dicts as ``a.b`` keys, in the agent's order."""
    for key, value in mapping.items():
        name = f"{prefix}{key}"
        if isinstance(value, dict) and value:
            yield from flatten(value, f"{name}.")
        else:
            yield name, value


def fmt_pairs(pairs: Iterable[tuple[str, Any]]) -> str:
    rows = [(key, fmt_scalar(value)) for key, value in pairs]
    if not rows:
        return ""
    width = max(len(key) for key, _ in rows)
    return "\n".join(f"{key.ljust(width)}  {value}" for key, value in rows)


def fmt_kv(mapping: dict[str, Any]) -> str:
    return fmt_pairs(flatten(mapping))


def fmt_table(header: Sequence[str], rows: Iterable[Sequence[Any]]) -> str:
    cells = [[fmt_scalar(cell) for cell in row] for row in rows]
    widths = [max([len(name), *(len(row[i]) for row in cells)]) for i, name in enumerate(header)]
    lines = [_table_line(header, widths), *(_table_line(row, widths) for row in cells)]
    return "\n".join(lines)


def _table_line(cells: Sequence[str], widths: Sequence[int]) -> str:
    return "  ".join(cell.ljust(width) for cell, width in zip(cells, widths, strict=True)).rstrip()


def fmt_time(epoch: Any) -> str:
    try:
        return datetime.fromtimestamp(float(epoch), tz=UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    except (TypeError, ValueError, OverflowError, OSError):
        return fmt_scalar(epoch)


def fmt_gpus(payload: dict[str, Any]) -> str:
    gpus = payload.get("gpus") or []
    if not gpus:
        return "no GPUs"
    rows = [
        [
            gpu.get("index"),
            gpu.get("name"),
            f"{fmt_scalar(gpu.get('memory_used_mib'))}/{fmt_scalar(gpu.get('memory_total_mib'))}",
            gpu.get("in_use_by"),
        ]
        for gpu in gpus
    ]
    return fmt_table(("IDX", "NAME", "MEM_MIB", "IN_USE_BY"), rows)


def fmt_plan(payload: dict[str, Any]) -> str:
    pairs: list[tuple[str, Any]] = [
        ("gpu_count", payload.get("gpu_count")),
        ("mode", payload.get("mode")),
    ]
    for key in ("caption", "train"):
        assignment = payload.get(key)
        pairs.append(
            (
                key,
                f"{assignment.get('service')} on {fmt_scalar(assignment.get('gpus'))}"
                if isinstance(assignment, dict)
                else None,
            )
        )
    order = " -> ".join(
        f"{step.get('action')} {step.get('service')}" for step in payload.get("order") or []
    )
    pairs.append(("order", order or None))
    return fmt_pairs(pairs)


SERVICE_COLUMNS = ("NAME", "STATE", "PID", "GPUS", "PORT", "RUN_ID", "STARTED", "EXIT")


def _service_row(state: dict[str, Any]) -> list[Any]:
    return [
        state.get("name"),
        state.get("state"),
        state.get("pid"),
        state.get("gpus"),
        state.get("port"),
        state.get("run_id"),
        state.get("started_at"),
        state.get("exit_code"),
    ]


def fmt_services(payload: dict[str, Any]) -> str:
    services = payload.get("services") or []
    if not services:
        return "no services"
    return fmt_table(SERVICE_COLUMNS, (_service_row(state) for state in services))


def fmt_events(payload: dict[str, Any]) -> str:
    header = fmt_pairs(
        (key, payload.get(key)) for key in ("run_id", "logdir", "files", "last_step", "reader")
    )
    scalars = payload.get("scalars") or {}
    if not scalars:
        return f"{header}\n\nno scalars yet"
    rows = [
        [
            tag,
            point.get("step"),
            point.get("value"),
            point.get("count"),
            fmt_time(point.get("wall_time")),
        ]
        for tag, point in sorted(scalars.items())
    ]
    return f"{header}\n\n{fmt_table(('TAG', 'STEP', 'VALUE', 'COUNT', 'WALL_TIME'), rows)}"


def fmt_logs(payload: dict[str, Any]) -> str:
    return "\n".join(payload.get("lines") or [])


def fmt_files(payload: dict[str, Any]) -> str:
    files = payload.get("files") or []
    if not files:
        return f"no output files in {fmt_scalar(payload.get('root'))}"
    rows = [
        [item.get("path"), item.get("size"), item.get("sha256"), item.get("modified_at")]
        for item in files
    ]
    return fmt_table(("PATH", "SIZE", "SHA256", "MODIFIED"), rows)


# --- output -----------------------------------------------------------------------------


def emit(value: Any, *, raw: bool, render: Callable[[Any], str] = fmt_kv) -> None:
    text = json.dumps(value, ensure_ascii=False) if raw else render(value)
    if text:
        print(text)


def note(message: str) -> None:
    print(f"podctl: {message}", file=sys.stderr)


def print_error(error: AgentAPIError, *, raw: bool) -> None:
    if raw:
        print(json.dumps(error.envelope, ensure_ascii=False), file=sys.stderr)
        return
    print(f"podctl: error {error.code} ({error.status}): {error.message}", file=sys.stderr)
    detail = error.detail
    if isinstance(detail, list) and detail and all(_is_pydantic_error(item) for item in detail):
        for item in detail:
            loc = ".".join(str(part) for part in item.get("loc") or ()) or "params"
            print(f"  - {loc}: {item.get('msg')}", file=sys.stderr)
    elif detail is not None:
        print(f"  detail: {json.dumps(detail, ensure_ascii=False)}", file=sys.stderr)


def _is_pydantic_error(item: Any) -> bool:
    return isinstance(item, dict) and "msg" in item


# --- polling loops ----------------------------------------------------------------------


def wait_until_not_running(client: AgentClient, name: str) -> dict[str, Any]:
    """Poll ``GET /services/NAME`` until ``state != running``; return the final state."""
    while True:
        state = client.service(name)
        if state.get("state") != "running":
            return state
        sleep(POLL_INTERVAL_S)


def overlap(previous: Sequence[str], current: Sequence[str]) -> int:
    """How many leading lines of ``current`` were already at the end of ``previous``."""
    for size in range(min(len(previous), len(current)), 0, -1):
        if list(previous[-size:]) == list(current[:size]):
            return size
    return 0


def follow_logs(client: AgentClient, name: str, tail: int, *, raw: bool) -> None:
    """Tail-and-poll until the service is not running; the state is read before each fetch so
    the final lines are never missed."""
    previous: list[str] = []
    first = True
    while True:
        running = client.service(name).get("state") == "running"
        payload = client.logs(name, tail)
        lines: list[str] = list(payload.get("lines") or [])
        if first:
            new = lines
        else:
            skip = overlap(previous, lines)
            new = lines[skip:]
            if skip == 0 and previous and lines and payload.get("truncated"):
                note(f"log window moved by more than {tail} lines; some lines were not shown")
        if new:
            emit({**payload, "lines": new}, raw=raw, render=fmt_logs)
        previous, first = lines, False
        if not running:
            return
        sleep(POLL_INTERVAL_S)


# --- commands ---------------------------------------------------------------------------


def _start(
    client: AgentClient,
    name: str,
    gpus: list[int],
    params: dict[str, Any],
    *,
    wait: bool,
    raw: bool,
) -> int:
    state = client.start(name, gpus, params)
    emit(state, raw=raw)
    if not wait:
        return EXIT_OK
    note(f"waiting for {name} to finish (polling every {POLL_INTERVAL_S:g} s)")
    final = wait_until_not_running(client, name)
    emit(final, raw=raw)
    if final.get("state") == "failed":
        note(f"{name} failed with exit code {fmt_scalar(final.get('exit_code'))}")
        return EXIT_AGENT_ERROR
    return EXIT_OK


def cmd_health(client: AgentClient, args: argparse.Namespace) -> int:
    emit(client.health(), raw=args.json)
    return EXIT_OK


def cmd_gpus(client: AgentClient, args: argparse.Namespace) -> int:
    emit(client.gpus(), raw=args.json, render=fmt_gpus)
    return EXIT_OK


def cmd_plan(client: AgentClient, args: argparse.Namespace) -> int:
    if not (args.caption or args.train):
        raise UsageError("plan needs --caption and/or --train")
    payload = client.plan(caption=args.caption, train=args.train, gpu_count=args.gpu_count)
    emit(payload, raw=args.json, render=fmt_plan)
    return EXIT_OK


def cmd_services(client: AgentClient, args: argparse.Namespace) -> int:
    emit(client.services(), raw=args.json, render=fmt_services)
    return EXIT_OK


def cmd_status(client: AgentClient, args: argparse.Namespace) -> int:
    emit(client.service(args.name), raw=args.json)
    return EXIT_OK


def cmd_start(client: AgentClient, args: argparse.Namespace) -> int:
    params = load_params(args)
    return _start(client, args.name, args.gpus, params, wait=args.wait, raw=args.json)


def cmd_stop(client: AgentClient, args: argparse.Namespace) -> int:
    _check_range("--timeout", args.timeout, *STOP_TIMEOUT_RANGE)
    emit(client.stop(args.name, args.timeout), raw=args.json)
    return EXIT_OK


def cmd_logs(client: AgentClient, args: argparse.Namespace) -> int:
    _check_range("--tail", args.tail, *TAIL_RANGE)
    if args.follow:
        follow_logs(client, args.name, args.tail, raw=args.json)
    else:
        emit(client.logs(args.name, args.tail), raw=args.json, render=fmt_logs)
    return EXIT_OK


def cmd_events(client: AgentClient, args: argparse.Namespace) -> int:
    emit(client.events(args.run_id), raw=args.json, render=fmt_events)
    return EXIT_OK


def cmd_files(client: AgentClient, args: argparse.Namespace) -> int:
    emit(client.run_files(args.run_id), raw=args.json, render=fmt_files)
    return EXIT_OK


def local_target(root: Path, relative: str) -> Path:
    """Where listed file ``relative`` lands under ``root``; never outside it."""
    parts = relative.split("/")
    if "\x00" in relative or any(part in {"", ".", ".."} for part in parts):
        raise UsageError(f"the agent listed an unsafe path {relative!r}; refusing to write it")
    return root.joinpath(*parts)


def _already_there(path: Path, size: int, sha256: str) -> bool:
    if not path.is_file() or path.stat().st_size != size:
        return False
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(1 << 20):
            digest.update(chunk)
    return digest.hexdigest() == sha256


def select_files(files: list[dict[str, Any]], args: argparse.Namespace) -> list[dict[str, Any]]:
    if args.latest:
        weights = [item for item in files if str(item.get("path", "")).endswith(".safetensors")]
        return (
            [max(weights, key=lambda item: (item.get("modified_at") or "", item["path"]))]
            if weights
            else []
        )
    if args.include:
        return [
            item
            for item in files
            if any(fnmatch.fnmatchcase(item["path"], pattern) for pattern in args.include)
        ]
    return files


def cmd_pull(client: AgentClient, args: argparse.Namespace) -> int:
    listing = client.run_files(args.run_id)
    root: Path = args.to if args.to is not None else Path(args.run_id)
    chosen = select_files(list(listing.get("files") or []), args)
    if not chosen:
        note(f"nothing to pull from run {args.run_id} ({fmt_scalar(listing.get('root'))})")
        return EXIT_AGENT_ERROR if args.latest or args.include else EXIT_OK
    pulled: list[dict[str, Any]] = []
    for item in chosen:
        target = local_target(root, item["path"])
        size, sha256 = int(item["size"]), str(item["sha256"])
        if _already_there(target, size, sha256):
            note(f"{item['path']}: already here, verified")
        else:
            note(f"{item['path']}: {size} bytes")
            client.download_run_file(args.run_id, item["path"], target, sha256=sha256, size=size)
        pulled.append({**item, "local_path": str(target)})
    if args.json:
        emit({"run_id": args.run_id, "to": str(root), "files": pulled}, raw=True)
    else:
        for item in pulled:
            print(item["local_path"])
    return EXIT_OK


def cmd_tensorboard(client: AgentClient, args: argparse.Namespace) -> int:
    session = None
    if args.session:
        session = client.tensorboard_session()
        note(
            f"TensorBoard session until {session.get('expires_at')}; fetching with its cookie only"
        )
    response = client.tensorboard(args.path, session=session)
    sys.stdout.write(response.text)
    if response.text and not response.text.endswith("\n"):
        sys.stdout.write("\n")
    return EXIT_OK


def cmd_train(client: AgentClient, args: argparse.Namespace) -> int:
    text = _read_text(args.config, source="--config")
    config = load_json_object(text, source=f"--config {args.config}")
    return _start(
        client, f"trainer-{args.trainer}", args.gpus, config, wait=args.wait, raw=args.json
    )


def cmd_caption_up(client: AgentClient, args: argparse.Namespace) -> int:
    params = {**load_params(args), "model": args.model}
    return _start(client, "vllm", args.gpus, params, wait=False, raw=args.json)


def _verify_secure_runpod_destination(
    url: str,
    *,
    pod_id: str | None,
    stop_url: str | None,
    api_key: str,
) -> str:
    parsed = urlsplit(url)
    try:
        port = parsed.port
    except ValueError as error:
        raise UsageError("invalid destination --url") from error
    match = (
        _RUNPOD_PROXY_HOST_RE.fullmatch(parsed.hostname)
        if parsed.scheme == "https"
        and parsed.username is None
        and parsed.password is None
        and port is None
        and parsed.path in ("", "/")
        and parsed.query == ""
        and parsed.fragment == ""
        and parsed.hostname is not None
        else None
    )
    if match is None:
        raise UsageError(
            "refusing to send RunPod API key to a non-RunPod proxy URL or a port other than podagent (8800); "
            "omit --runpod-api-key-env to arm without a key"
        )
    url_pod_id = match.group("pod_id")
    if pod_id is not None and (not _POD_ID_RE.fullmatch(pod_id) or pod_id != url_pod_id):
        raise UsageError(f"--pod-id {pod_id!r} does not match destination pod URL ({url_pod_id!r})")
    expected_stop_url = f"{RUNPOD_API_BASE_URL}/pods/{url_pod_id}/action"
    if stop_url is not None and stop_url != expected_stop_url:
        raise UsageError(
            "refusing to send RunPod API key with a non-official or mismatched --runpod-stop-url"
        )
    with make_runpod_client(api_key) as runpod:
        response = runpod.get(f"/pods/{url_pod_id}")
    if response.status_code != 200:
        raise UsageError(
            f"RunPod could not verify pod {url_pod_id!r} under that API key "
            f"(HTTP {response.status_code}); refusing to send the key"
        )
    try:
        record = response.json()
    except ValueError as error:
        raise UsageError(
            "RunPod returned an unreadable pod record; refusing to send the key"
        ) from error
    if not isinstance(record, dict) or record.get("id") != url_pod_id:
        raise UsageError(
            "RunPod pod record ID does not match destination pod; refusing to send the key"
        )
    cloud = record.get("cloud")
    normalized_cloud = cloud.strip().upper() if isinstance(cloud, str) else ""
    if normalized_cloud != "SECURE":
        if normalized_cloud == "COMMUNITY":
            raise UsageError(
                "refusing to send RunPod API key to a Community Cloud pod; "
                "omit --runpod-api-key-env to arm local-only protection"
            )
        raise UsageError(
            "RunPod did not confirm this pod is on Secure Cloud; refusing to send RunPod API key"
        )
    image = record.get("image")
    vetted = (
        Path(__file__).with_name("vetted-pod-image.pattern").read_text(encoding="utf-8").strip()
    )
    if not vetted or not isinstance(image, str) or re.fullmatch(vetted, image.strip()) is None:
        raise UsageError(
            "RunPod did not report a vetted ConceptStudio image; refusing to send the key"
        )
    return url_pod_id


def cmd_watchdog(client: AgentClient, args: argparse.Namespace) -> int:
    if args.watchdog_command == "status":
        emit(client.watchdog(), raw=args.json)
        return EXIT_OK
    if args.watchdog_command == "disarm":
        emit(client.disarm_watchdog(), raw=args.json)
        return EXIT_OK
    if not math.isfinite(args.budget) or args.budget <= 0:
        raise UsageError("--budget must be a finite number greater than 0")
    if not math.isfinite(args.rate) or args.rate < 0:
        raise UsageError("--rate must be a finite number >= 0")
    if args.spent is not None and (not math.isfinite(args.spent) or args.spent < 0):
        raise UsageError("--spent must be a finite number >= 0")
    _check_range("--idle-minutes", args.idle_minutes, *IDLE_MINUTES_RANGE)
    payload: dict[str, Any] = {
        "enabled": True,
        "budget_usd": args.budget,
        "hourly_rate_usd": args.rate,
        "idle_minutes": args.idle_minutes,
        "keep_running_when_idle": args.keep_running_when_idle,
        "outputs_unsettled": args.outputs_unsettled,
        "reset_idle": args.reset_idle,
    }
    if args.spent is not None:
        payload["spent_before_arm_usd"] = args.spent
    if args.pod_id is not None:
        payload["pod_id"] = args.pod_id
    if args.runpod_api_key_env is not None:
        key = os.environ.get(args.runpod_api_key_env, "").strip()
        if not key:
            raise UsageError(f"environment variable {args.runpod_api_key_env!r} is unset or blank")
        if any(ord(ch) < 33 or ord(ch) == 127 for ch in key):
            raise UsageError(
                f"environment variable {args.runpod_api_key_env!r} contains invalid characters"
            )
        verified_pod_id = _verify_secure_runpod_destination(
            args.url,
            pod_id=args.pod_id,
            stop_url=args.runpod_stop_url,
            api_key=key,
        )
        payload["pod_id"] = verified_pod_id
        payload["runpod_api_key"] = key
    elif args.clear_runpod_api_key:
        payload["runpod_api_key"] = None
    if args.runpod_stop_url is not None:
        payload["runpod_stop_url"] = args.runpod_stop_url
    emit(client.arm_watchdog(payload), raw=args.json)
    return EXIT_OK


COMMANDS: dict[str, Callable[[AgentClient, argparse.Namespace], int]] = {
    "health": cmd_health,
    "gpus": cmd_gpus,
    "plan": cmd_plan,
    "services": cmd_services,
    "status": cmd_status,
    "start": cmd_start,
    "stop": cmd_stop,
    "logs": cmd_logs,
    "events": cmd_events,
    "files": cmd_files,
    "pull": cmd_pull,
    "tensorboard": cmd_tensorboard,
    "train": cmd_train,
    "caption-up": cmd_caption_up,
    "watchdog": cmd_watchdog,
}


# --- entry point ------------------------------------------------------------------------


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit as exit_:  # argparse already printed usage (2) or --help/--version (0)
        return exit_.code if isinstance(exit_.code, int) else EXIT_USAGE
    if not args.url or not args.token:
        parser.print_usage(sys.stderr)
        note("--url/PODCTL_URL and --token/PODAGENT_TOKEN are required")
        return EXIT_USAGE
    try:
        with make_client(args.url, args.token) as client:
            return COMMANDS[args.command](client, args)
    except UsageError as error:
        note(f"error: {error}")
        return EXIT_USAGE
    except AgentAPIError as error:
        print_error(error, raw=args.json)
        return EXIT_AGENT_ERROR
    except TransferMismatch as error:
        note(f"error: {error}")
        return EXIT_AGENT_ERROR
    except AgentUnreachable as error:
        note(f"cannot reach the agent at {args.url}: {error}")
        return EXIT_CONNECTION
    except httpx.HTTPError as error:
        note(f"cannot reach {args.url}: {error.__class__.__name__}: {error}")
        return EXIT_CONNECTION
    except KeyboardInterrupt:
        print(file=sys.stderr)
        return EXIT_INTERRUPTED


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main())
