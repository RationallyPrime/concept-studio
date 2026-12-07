"""Records of the shot prompt writer's runs: which model served each one, and every refusal or failure of the hosted model.

Every record is one JSON line in writer_events.jsonl (next to ComfyUI's output folder, or the file named by
MMH3_WRITER_EVENTS), so there is always a local copy. When a Logfire write token is in the environment (LOGFIRE_TOKEN) the
record is also sent as a span over OTLP/HTTP, from a background thread, with no extra Python package. Nothing here raises:
a record that cannot be written or sent is dropped and logged."""

import json
import logging
import os
import threading
import time
import urllib.request
import uuid
from pathlib import Path

SERVICE = "comfyui-mmh3-writer"
LEVELS = {"info": 9, "warn": 13, "error": 17}
MAX_TEXT = 4000


def events_file():
    named = os.environ.get("MMH3_WRITER_EVENTS")
    if named:
        return Path(named)
    import folder_paths

    return Path(folder_paths.get_output_directory()).parent / "writer_events.jsonl"


def endpoint(token):
    base = os.environ.get("LOGFIRE_BASE_URL")
    if base:
        return base.rstrip("/") + "/v1/traces"
    region = token.split("_")[2] if token.startswith("pylf_v1_") and token.count("_") >= 3 else "us"
    return f"https://logfire-{region}.pydantic.dev/v1/traces"


def attribute(key, value):
    if isinstance(value, bool):
        return {"key": key, "value": {"boolValue": value}}
    if isinstance(value, int):
        return {"key": key, "value": {"intValue": str(value)}}
    if isinstance(value, float):
        return {"key": key, "value": {"doubleValue": value}}
    return {"key": key, "value": {"stringValue": str(value)[:MAX_TEXT]}}


def span_body(name, message, level, attrs, started, ended):
    attrs = {**attrs, "logfire.msg": message, "logfire.level_num": LEVELS[level]}
    span = {
        "traceId": uuid.uuid4().hex,
        "spanId": uuid.uuid4().hex[:16],
        "name": name,
        "kind": 1,
        "startTimeUnixNano": str(int(started * 1e9)),
        "endTimeUnixNano": str(int(ended * 1e9)),
        "attributes": [attribute(k, v) for k, v in attrs.items() if v is not None],
    }
    return {
        "resourceSpans": [
            {
                "resource": {"attributes": [attribute("service.name", SERVICE)]},
                "scopeSpans": [{"scope": {"name": "clip_loops.writer"}, "spans": [span]}],
            }
        ]
    }


def send(token, body):
    try:
        request = urllib.request.Request(
            endpoint(token),
            data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json", "Authorization": token},
        )
        urllib.request.urlopen(request, timeout=10).read()
    except Exception as error:
        logging.warning(f"MMH3 writer: Logfire record not sent ({error})")


def record(name, message, level="info", started=None, **attrs):
    ended = time.time()
    started = started or ended
    attrs = {k: v for k, v in attrs.items() if v is not None}
    try:
        line = {
            "time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ended)),
            "name": name,
            "level": level,
            "message": message,
            **{k: (v[:MAX_TEXT] if isinstance(v, str) else v) for k, v in attrs.items()},
        }
        path = events_file()
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a") as handle:
            handle.write(json.dumps(line, ensure_ascii=False) + "\n")
    except Exception as error:
        logging.warning(f"MMH3 writer: event not written locally ({error})")
    token = os.environ.get("LOGFIRE_TOKEN", "").strip()
    if token:
        threading.Thread(
            target=send,
            args=(token, span_body(name, message, level, attrs, started, ended)),
            daemon=True,
        ).start()
