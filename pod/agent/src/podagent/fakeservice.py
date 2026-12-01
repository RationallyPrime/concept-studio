"""Stand-in child process for fake mode: ``python -m podagent.fakeservice <name> <params-json>``.

The supervisor runs this instead of the real argv whenever ``PODAGENT_FAKE_GPUS`` is set
(POD-SPEC §3). It is deliberately stdlib-only so it starts fast and never depends on what the
agent venv happens to hold. What it does:

- prints its argv, cwd, ``CUDA_VISIBLE_DEVICES``, ``CUDA_DEVICE_ORDER``, ``HF_HOME`` and the
  *presence* (never the value) of ``HF_TOKEN`` / ``VLLM_API_KEY`` / ``PODAGENT_TOKEN`` to
  stdout, which the supervisor has pointed at the service's log file;
- ``vllm`` and ``tensorboard``: binds ``params.port`` with a one-line HTTP responder
  (``/v1/models`` answers vLLM-shaped JSON so a readiness poll works) and sleeps until
  SIGTERM, then exits 0;
- ``pull-dataset``, ``push-lora`` and ``upscale-media``: exit 0 after ``PODAGENT_FAKE_TRANSFER_S`` seconds
  (default 2);
- trainers: sleep until SIGTERM, exit 0.

Failure switches, so the supervisor's exit-code handling can be tested through real params
(every catalog model has ``extra="forbid"``, so a bare ``"fail": true`` only passes when a
caller bypasses the catalog):

- ``"fail": true`` at the top level, ``extra: {"fail": true}`` (trainers) or ``"--fail"`` in
  ``extra_args`` (vllm) → exit 3 immediately;
- ``"ignore_sigterm": true`` / ``extra: {"ignore_sigterm": true}`` / ``"--ignore-sigterm"`` →
  SIGTERM is ignored, so only the supervisor's SIGKILL escalation ends the process;
- ``"orphan": true`` / ``extra: {"orphan": true}`` / ``"--orphan"`` → spawns a grandchild in
  the same process group (sleeping; it ignores SIGTERM too when ``ignore_sigterm`` is set),
  then exits 3 at once, leaving the grandchild behind the way a crashed launch wrapper leaves
  its trainer, or a dead vLLM API server its engine workers.

Bind address: ``PODAGENT_FAKE_HOST`` (default ``127.0.0.1``). Only something on the same host
ever talks to a fake service; in a container that loopback is the container's own, so
``compose.fake.yaml`` sets ``0.0.0.0`` to make the responders reachable through the ports it
publishes.
"""

from __future__ import annotations

import hashlib
import json
import os
import signal
import struct
import subprocess
import sys
import threading
import time
import zlib
from datetime import UTC, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

EXIT_USAGE = 2
EXIT_REQUESTED_FAILURE = 3
EXIT_BIND_FAILED = 4
DEFAULT_TRANSFER_S = 2.0
PORTED_SERVICES = frozenset({"vllm", "tensorboard"})
TRANSFER_SERVICES = frozenset(
    {"pull-dataset", "push-lora", "cleanup-datasets", "upscale-media", "build-reference-asset"}
)
PRESENCE_ONLY_ENV = ("HF_TOKEN", "VLLM_API_KEY", "PODAGENT_TOKEN")
ORPHAN_SLEEP_S = 600
# The grandchild ``--orphan`` leaves behind: stdlib only, prints its pid, sleeps.
# argv: [ignore_sigterm "0"|"1", ready-pipe fd]. It writes one byte to the pipe once its signal
# disposition is in place, so the parent cannot exit (and the supervisor cannot SIGTERM the group)
# before the orphan is really ignoring SIGTERM.
_ORPHAN_PROGRAM = """
import os, signal, sys, time
if sys.argv[1] == "1":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
print(f"fakeservice: orphan pid={os.getpid()} pgid={os.getpgid(0)}", flush=True)
ready = int(sys.argv[2])
os.write(ready, b"x")
os.close(ready)
time.sleep({sleep})
""".replace("{sleep}", str(ORPHAN_SLEEP_S))


def _say(message: str) -> None:
    print(f"fakeservice: {message}", flush=True)


def _flag(params: dict[str, Any], key: str) -> bool:
    """A boolean switch given as ``key``, ``extra.key`` or ``--key-with-dashes`` in extra_args."""
    if params.get(key) is True:
        return True
    extra = params.get("extra")
    if isinstance(extra, dict) and extra.get(key) is True:
        return True
    extra_args = params.get("extra_args")
    flag = "--" + key.replace("_", "-")
    return isinstance(extra_args, list) and flag in extra_args


class _Handler(BaseHTTPRequestHandler):
    service = "fake"
    model = "fake-model"

    def do_GET(self) -> None:
        if self.service == "vllm" and self.path.startswith("/v1/models"):
            body = json.dumps(
                {"object": "list", "data": [{"id": self.model, "object": "model"}]}
            ).encode()
            content_type = "application/json"
        else:
            body = f"fakeservice {self.service} ok\n".encode()
            content_type = "text/plain; charset=utf-8"
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: Any) -> None:
        _say(f"http {self.address_string()} {format % args}")


def _serve(name: str, params: dict[str, Any], stop: threading.Event) -> ThreadingHTTPServer | None:
    """Bind ``params.port`` and serve in a daemon thread; ``None`` and ``stop`` set on failure."""
    host = (
        "127.0.0.1" if name == "tensorboard" else os.environ.get("PODAGENT_FAKE_HOST", "127.0.0.1")
    )
    port = int(params.get("port") or 0)
    handler = type("Handler", (_Handler,), {"service": name, "model": params.get("model", "fake")})
    try:
        server = ThreadingHTTPServer((host, port), handler)
    except OSError as error:
        _say(f"could not bind {host}:{port}: {error}")
        stop.set()
        return None
    server.daemon_threads = True
    # A short poll interval so ``server.shutdown()`` returns promptly on SIGTERM.
    threading.Thread(
        target=server.serve_forever, kwargs={"poll_interval": 0.05}, name="http", daemon=True
    ).start()
    _say(f"listening on {host}:{server.server_address[1]}")
    return server


def _write_fake_safetensors(
    path: Path, tensors: list[tuple[str, str, list[int], bytes]], metadata: dict[str, str]
) -> tuple[int, str]:
    header: dict[str, Any] = {"__metadata__": metadata}
    offset = 0
    payloads: list[bytes] = []
    for key, dtype, shape, raw in tensors:
        end = offset + len(raw)
        header[key] = {"dtype": dtype, "shape": shape, "data_offsets": [offset, end]}
        payloads.append(raw)
        offset = end
    header_bytes = json.dumps(header, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    data = struct.pack("<Q", len(header_bytes)) + header_bytes + b"".join(payloads)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_bytes(data)
    os.replace(tmp, path)
    return len(data), hashlib.sha256(data).hexdigest()


def _write_fake_png(path: Path, width: int = 16, height: int = 16) -> None:
    def chunk(tag: bytes, body: bytes) -> bytes:
        crc = zlib.crc32(tag + body) & 0xFFFFFFFF
        return struct.pack(">I", len(body)) + tag + body + struct.pack(">I", crc)

    raw_rows = b"".join(b"\x00" + b"\xf8\x63\x19" * width for _ in range(height))
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw_rows))
        + chunk(b"IEND", b"")
    )
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_bytes(png)
    os.replace(tmp, path)


def _emit_fake_reference_asset(run_dir: Path) -> None:
    manifest_path = run_dir / "inputs" / "manifest.json"
    if not manifest_path.is_file():
        return
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    slug = str(manifest["slug"])
    formats = set(manifest.get("formats") or ["refpack", "refmod"])
    sources = list(manifest.get("sources") or [])
    output_dir = run_dir / "output"
    output_dir.mkdir(parents=True, exist_ok=True)

    print(f"[refasset] starting {slug} ({len(sources)} sources)", flush=True)
    vision_bytes = struct.pack("<f", 0.5) * (32 * 32 * 3)
    img_latent_f32 = b"\x00" * (24 * 1 * 2 * 2 * 4)
    vid_latent_f32 = b"\x00" * (24 * 2 * 2 * 2 * 4)
    img_latent_f16 = b"\x00" * (24 * 1 * 2 * 2 * 2)
    vid_latent_f16 = b"\x00" * (24 * 2 * 2 * 2 * 2)
    aud_latent_f32 = b"\x00" * (32 * 2 * 40 * 4)

    rp_visual_tensors: list[tuple[str, str, list[int], bytes]] = []
    rp_visual_entries: list[dict[str, Any]] = []
    rp_audio_tensors: list[tuple[str, str, list[int], bytes]] = []
    rp_audio_entries: list[dict[str, Any]] = []
    rm_tensors: list[tuple[str, str, list[int], bytes]] = []
    rm_members: list[dict[str, Any]] = []
    receipt_sources: list[dict[str, Any]] = []

    visual_idx = 0
    audio_idx = 0
    any_masked = False
    has_video = False
    has_audio = False
    audio_types = {"voice", "singing", "music_style", "sound_fx", "ambience"}
    bg_retention = float(manifest.get("refmod_background_retention", 0.0))
    frame_policy = str(manifest.get("video_frame_policy", "pad final frame"))

    for i, src in enumerate(sources, start=1):
        kind = src["kind"]
        filename = src["filename"]
        src_path = run_dir / "inputs" / filename
        digest = (
            hashlib.sha256(src_path.read_bytes()).hexdigest() if src_path.is_file() else "0" * 64
        )
        masked = bool("refmod" in formats and src.get("mask_filename") is not None)
        if masked:
            any_masked = True
        rec: dict[str, Any] = {
            "filename": filename,
            "original_name": src.get("original_name") or filename,
            "kind": kind,
            "masked": masked,
            "sha256": digest,
            "refpack_width": None,
            "refpack_height": None,
            "refpack_frames": None,
            "refpack_latent_shape": None,
            "refmod_latent_shape": None,
            "duration_seconds": None,
            "sample_rate": None,
            "tokens_refpack": 0,
            "tokens_refmod": 0,
        }
        if kind in ("image", "video"):
            has_video = True
            visual_idx += 1
            t_lat = 1 if kind == "image" else 2
            if "refpack" in formats:
                e_idx = len(rp_visual_entries)
                lat_key = f"references.{e_idx}.latent"
                vis_key = f"references.{e_idx}.vision"
                rp_visual_tensors.append(
                    (
                        lat_key,
                        "F32",
                        [1, 24, t_lat, 2, 2],
                        img_latent_f32 if kind == "image" else vid_latent_f32,
                    )
                )
                rp_visual_tensors.append((vis_key, "F32", [1, 32, 32, 3], vision_bytes))
                entry: dict[str, Any] = {"kind": kind, "latent_key": lat_key, "vision_key": vis_key}
                if kind == "video":
                    entry.update(
                        timestamps=[0.0],
                        frame_count=5,
                        fps=24.0,
                        original_resampled_frames=5,
                        frame_policy=frame_policy,
                    )
                rp_visual_entries.append(entry)
                rec["refpack_width"] = 32
                rec["refpack_height"] = 32
                rec["refpack_frames"] = 1 if kind == "image" else 5
                rec["refpack_latent_shape"] = [1, 24, t_lat, 2, 2]
                rec["tokens_refpack"] = t_lat
            if "refmod" in formats:
                m_idx = len(rm_members)
                rm_tensors.append(
                    (
                        f"ref_{m_idx}",
                        "F16",
                        [1, 24, t_lat, 2, 2],
                        img_latent_f16 if kind == "image" else vid_latent_f16,
                    )
                )
                rm_members.append(
                    {
                        "_format_version": 4,
                        "name": f"{slug}_{visual_idx:02d}",
                        "kind": kind,
                        "latent_h": 2,
                        "latent_w": 2,
                        "latent_t": t_lat,
                        "mode": "encode",
                        "source": kind,
                        "source_shape": f"{t_lat}x2x2",
                        "pool": "fake",
                        "optimize_steps": 0,
                        "tags": [f"masked (bg_retention={bg_retention})"] if masked else ["fake"],
                        "description": manifest.get("description", ""),
                        "concept_type": manifest["concept_type"],
                        "sample_rate": 32000,
                    }
                )
                rec["refmod_latent_shape"] = [1, 24, t_lat, 2, 2]
                rec["tokens_refmod"] = t_lat
        else:
            has_audio = True
            audio_idx += 1
            rec["duration_seconds"] = 1.0
            rec["sample_rate"] = 32000
            if "refpack" in formats:
                e_idx = len(rp_audio_entries)
                aud_key = f"references.{e_idx}.audio_latent"
                rp_audio_tensors.append((aud_key, "F32", [1, 32, 2, 40], aud_latent_f32))
                rp_audio_entries.append(
                    {
                        "kind": "audio",
                        "audio_latent_key": aud_key,
                        "ref_audio_t": 40,
                        "duration_seconds": 1.0,
                        "source_sample_rate": 32000,
                        "vae_sample_rate": 32000,
                    }
                )
                rec["refpack_latent_shape"] = [1, 32, 2, 40]
                rec["tokens_refpack"] = 80
            if "refmod" in formats:
                m_idx = len(rm_members)
                rm_tensors.append((f"ref_{m_idx}", "F32", [1, 32, 2, 40], aud_latent_f32))
                rm_members.append(
                    {
                        "_format_version": 4,
                        "name": f"{slug}_audio_{audio_idx:02d}",
                        "kind": "audio",
                        "latent_h": 0,
                        "latent_w": 0,
                        "latent_t": 40,
                        "mode": "encode",
                        "source": "audio",
                        "source_shape": "32x2x40",
                        "pool": "audio 32kHz",
                        "optimize_steps": 0,
                        "tags": ["fake"],
                        "description": manifest.get("description", ""),
                        "concept_type": manifest["concept_type"]
                        if manifest["concept_type"] in audio_types
                        else "voice",
                        "sample_rate": 32000,
                    }
                )
                rec["refmod_latent_shape"] = [1, 32, 2, 40]
                rec["tokens_refmod"] = 80
        receipt_sources.append(rec)
        print(f"[refasset] encoded {i}/{len(sources)} {filename} ({kind})", flush=True)

    artifacts: list[dict[str, Any]] = []
    visual_tokens_rp = 0
    visual_tokens_rm = 0
    audio_tokens_total = 0

    if "refpack" in formats and rp_visual_entries:
        rel = f"refpack/{slug}.safetensors"
        target = "h3" if all(e["kind"] == "image" for e in rp_visual_entries) else "h3_video"
        meta = {
            "format": "bexplains.refpack",
            "version": 1,
            "name": slug,
            "target": target,
            "source_target": "h3_video",
            "encoder_class": "podagent.fakeservice.FakeMiniMaxH3VideoVAE",
            "entries": rp_visual_entries,
        }
        size, digest = _write_fake_safetensors(
            output_dir / rel, rp_visual_tensors, {"bexplains_refpack": json.dumps(meta)}
        )
        visual_tokens_rp = sum(1 if e["kind"] == "image" else 2 for e in rp_visual_entries)
        artifacts.append(
            {
                "kind": "refpack_visual",
                "path": rel,
                "format": "bexplains.refpack",
                "format_version": 1,
                "target": target,
                "entry_count": len(rp_visual_entries),
                "entry_kinds": [e["kind"] for e in rp_visual_entries],
                "tokens": visual_tokens_rp,
                "size_bytes": size,
                "sha256": digest,
            }
        )
        print(f"[refasset] wrote {rel} ({visual_tokens_rp} tokens, {size} bytes)", flush=True)

    if "refpack" in formats and rp_audio_entries:
        rel = f"refpack/{slug}-audio.safetensors"
        meta = {
            "format": "bexplains.refpack",
            "version": 1,
            "name": f"{slug}-audio",
            "target": "h3_video",
            "source_target": "h3_video",
            "encoder_class": "podagent.fakeservice.FakeMiniMaxH3AudioVAE",
            "entries": rp_audio_entries,
        }
        size, digest = _write_fake_safetensors(
            output_dir / rel, rp_audio_tensors, {"bexplains_refpack": json.dumps(meta)}
        )
        toks = 80 * len(rp_audio_entries)
        audio_tokens_total = max(audio_tokens_total, toks)
        artifacts.append(
            {
                "kind": "refpack_audio",
                "path": rel,
                "format": "bexplains.refpack",
                "format_version": 1,
                "target": "h3_video",
                "entry_count": len(rp_audio_entries),
                "entry_kinds": ["audio"] * len(rp_audio_entries),
                "tokens": toks,
                "size_bytes": size,
                "sha256": digest,
            }
        )
        print(f"[refasset] wrote {rel} ({toks} tokens, {size} bytes)", flush=True)

    if "refmod" in formats and rm_members:
        rel = f"refmod/{slug}.safetensors"
        meta = {"_format_version": 5, "kind": "bundle", "name": slug, "members": rm_members}
        size, digest = _write_fake_safetensors(
            output_dir / rel, rm_tensors, {"refmod_meta": json.dumps(meta)}
        )
        visual_tokens_rm = sum(m["latent_t"] for m in rm_members if m["kind"] != "audio")
        aud_rm = sum(2 * m["latent_t"] for m in rm_members if m["kind"] == "audio")
        audio_tokens_total = max(audio_tokens_total, aud_rm)
        artifacts.append(
            {
                "kind": "refmod",
                "path": rel,
                "format": "minimax_h3_refmod",
                "format_version": 5,
                "target": "minimax-h3",
                "entry_count": len(rm_members),
                "entry_kinds": [m["kind"] for m in rm_members],
                "tokens": visual_tokens_rm + aud_rm,
                "size_bytes": size,
                "sha256": digest,
            }
        )
        print(
            f"[refasset] wrote {rel} ({visual_tokens_rm + aud_rm} tokens, {size} bytes)", flush=True
        )

    _write_fake_png(output_dir / "preview.png")
    receipt = {
        "schema_version": 1,
        "slug": slug,
        "name": manifest["name"],
        "trigger": manifest.get("trigger"),
        "role": manifest["role"],
        "concept_type": manifest["concept_type"],
        "description": manifest.get("description", ""),
        "model_family": "minimax-h3",
        "vae_source_repo": "Comfy-Org/MiniMax-H3",
        "vae_source_revision": "e5eb578a89295337b8ff433a035929ce0279e0b6",
        "video_vae_file": "vae/minimax_h3_video_vae_fp16.safetensors" if has_video else None,
        "audio_vae_file": "vae/minimax_h3_audio_vae_fp32.safetensors" if has_audio else None,
        "reference_megapixels": float(manifest.get("reference_megapixels", 0.3)),
        "refmod_resolution": int(manifest.get("refmod_resolution", 1024)),
        "refmod_masked": any_masked,
        "refmod_background_retention": bg_retention,
        "visual_tokens_refpack": visual_tokens_rp,
        "visual_tokens_refmod": visual_tokens_rm,
        "audio_tokens": audio_tokens_total,
        "preview_path": "preview.png",
        "sources": receipt_sources,
        "artifacts": artifacts,
        "warnings": [],
        "created_at": datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    receipt_tmp = output_dir / "receipt.json.tmp"
    receipt_tmp.write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
    os.replace(receipt_tmp, output_dir / "receipt.json")
    print(
        f"[refasset] complete {slug} (visual_refpack={visual_tokens_rp}, "
        f"visual_refmod={visual_tokens_rm}, audio={audio_tokens_total})",
        flush=True,
    )


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if len(args) != 2:
        print("usage: python -m podagent.fakeservice <name> <params-json>", file=sys.stderr)
        return EXIT_USAGE
    name, raw = args
    try:
        params = json.loads(raw)
    except json.JSONDecodeError as error:
        print(f"fakeservice: params are not JSON: {error}", file=sys.stderr)
        return EXIT_USAGE
    if not isinstance(params, dict):
        print("fakeservice: params must be a JSON object", file=sys.stderr)
        return EXIT_USAGE

    _say(f"name={name}")
    _say(f"pid={os.getpid()}")
    _say(f"argv={sys.argv!r}")
    _say(f"cwd={os.getcwd()}")
    _say(f"CUDA_VISIBLE_DEVICES={os.environ.get('CUDA_VISIBLE_DEVICES')!r}")
    _say(f"CUDA_DEVICE_ORDER={os.environ.get('CUDA_DEVICE_ORDER')!r}")
    _say(f"HF_HOME={os.environ.get('HF_HOME')!r}")
    for key in PRESENCE_ONLY_ENV:
        _say(f"{key}={'set' if os.environ.get(key) else 'unset'}")
    _say(f"params={json.dumps(params, sort_keys=True)}")

    if _flag(params, "fail"):
        _say(f"failing as requested, exit {EXIT_REQUESTED_FAILURE}")
        return EXIT_REQUESTED_FAILURE

    ignore_sigterm = _flag(params, "ignore_sigterm")

    if _flag(params, "orphan"):
        # Same session and process group (no start_new_session), stdout inherited: the log.
        read_fd, write_fd = os.pipe()
        subprocess.Popen(
            [sys.executable, "-c", _ORPHAN_PROGRAM, "1" if ignore_sigterm else "0", str(write_fd)],
            stdin=subprocess.DEVNULL,
            pass_fds=(write_fd,),
        )
        os.close(write_fd)
        os.read(read_fd, 1)  # the orphan is set up
        os.close(read_fd)
        _say(f"leaving an orphan behind and failing, exit {EXIT_REQUESTED_FAILURE}")
        return EXIT_REQUESTED_FAILURE

    stop = threading.Event()

    def on_signal(signum: int, _frame: Any) -> None:
        if ignore_sigterm and signum == signal.SIGTERM:
            _say("ignoring SIGTERM as requested")
            return
        _say(f"received signal {signum}; exiting 0")
        stop.set()

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    server: ThreadingHTTPServer | None = None
    if name in PORTED_SERVICES:
        server = _serve(name, params, stop)
        if server is None:
            return EXIT_BIND_FAILED

    if name in TRANSFER_SERVICES:
        duration = float(os.environ.get("PODAGENT_FAKE_TRANSFER_S", DEFAULT_TRANSFER_S))
        _say(f"pretending to transfer for {duration:g} s")
        deadline = time.monotonic() + duration
        while not stop.is_set() and time.monotonic() < deadline:
            stop.wait(min(0.1, max(0.0, deadline - time.monotonic())))
        if not stop.is_set():
            if name == "build-reference-asset":
                _emit_fake_reference_asset(Path.cwd())
            _say("transfer complete, exit 0")
        return 0

    _say("sleeping until SIGTERM")
    while not stop.wait(0.5):
        pass
    if server is not None:
        server.shutdown()
        server.server_close()
    return 0


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main())
