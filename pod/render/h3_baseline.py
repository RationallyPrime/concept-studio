"""Run private archive controls on a fresh or resident local Comfy process."""

import argparse
import hashlib
import json
import os
import socket
import subprocess
import sys
import time
from contextlib import contextmanager
from pathlib import Path
from runpy import run_path
from unittest.mock import patch
from urllib.error import URLError

from pod.scripts import render_serverless as worker

ROOT = Path(__file__).resolve().parents[2]


def install(flashinfer_enabled):
    """Called in the child after node registration, before any prompt."""
    import nodes

    cockpit = sys.modules[nodes.NODE_CLASS_MAPPINGS["MMH3SpeedPreset"].__module__]
    cockpit.GRAPH_PATH = ROOT / "app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json"
    import comfy.ops
    import comfy_kitchen as ck
    import torch

    if flashinfer_enabled:
        from .h3_attention import flashinfer

    stock, sol = comfy.ops.scaled_dot_product_attention, ck.sol_attn_chunked
    clip = sys.modules[nodes.NODE_CLASS_MAPPINGS["MMH3GenerateTakes"].__module__]
    sample = clip.sample
    dense_name = "flashinfer" if flashinfer_enabled else "stock"
    dense_calls = sparse_calls = 0

    def dense(q, k, v, *args, **kwargs):
        nonlocal dense_calls
        # Qwen, refiner and NAG-lite side calls are outside the dense DiT comparison.
        if q.ndim != 4 or q.shape[2] < 12288 or q.shape[1] != 56:
            return stock(q, k, v, *args, **kwargs)
        if (
            q.shape != (1, 56, 51405, 128)
            or k.shape != q.shape
            or v.shape != q.shape
            or not q.is_cuda
            or any(x.dtype != torch.bfloat16 or x.device != q.device for x in (q, k, v))
            or args
            or kwargs.get("attn_mask") is not None
            or kwargs.get("is_causal")
            or kwargs.get("enable_gqa")
            or kwargs.get("dropout_p")
        ):
            raise ValueError("Unsupported dense H3 call")
        dense_calls += 1
        if flashinfer_enabled:
            return flashinfer(q, k, v, kwargs.get("scale"))
        return stock(q, k, v, *args, **kwargs)

    def sparse(chunks, n, heads, *args, **kwargs):
        nonlocal sparse_calls
        if (n, heads) != (51405, 56):
            raise ValueError("Unexpected Sol workload")
        sparse_calls += 1
        return sol(chunks, n, heads, *args, **kwargs)

    def checked(*args, **kwargs):
        nonlocal dense_calls, sparse_calls
        dense_calls = sparse_calls = 0
        result = sample(*args, **kwargs)
        # One joint attention per step and block. Reject a different dense backend.
        Path("dispatch.json").write_text(json.dumps({dense_name: dense_calls, "sol": sparse_calls}))
        return result

    comfy.ops.scaled_dot_product_attention = dense
    ck.sol_attn_chunked = sparse
    clip.sample = checked


def comparison_nodes(comfy, trace, flashinfer):
    # MMH3VRAMProfile looks up this node only when the model is live.
    # Load just the inspected KJ implementation, without unrelated extensions.
    kj = Path(comfy) / "custom_nodes/ComfyUI-KJNodes/nodes/minimax_nodes.py"
    if (
        hashlib.sha256(kj.read_bytes()).hexdigest()
        != "c67d638cd1f060ff4dd53dc3843aab77b980ea783b24ca4271300cbe040cb91b"
    ):
        raise ValueError("Use the pinned MiniMax nodes from KJNodes ab72eda7")
    chunk = run_path(str(kj))["MiniMaxChunkFeedForward"]
    install(flashinfer)
    if trace:
        from .h3_comfy_trace import install as install_trace

        install_trace(Path(trace), verify_kernels=True)
    return {"MiniMaxChunkFeedForward": chunk}


@contextmanager
def server(root, comfy, paths, trace, flashinfer):
    if (comfy / "extra_model_paths.yaml").exists():
        raise ValueError("Use a clean Comfy checkout without extra_model_paths.yaml")
    for source in paths.values():
        target = root / "models" / source.parent.name / source.name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.symlink_to(source)
    nodes = root / "custom_nodes"
    nodes.mkdir()
    for pack in ("ComfyUI-H3Forge", "ComfyUI-MMH3-ClipLoops"):
        (nodes / pack).symlink_to(ROOT / "pod/render/custom_nodes" / pack, target_is_directory=True)
    overlay = root / "overlay"
    overlay.mkdir()
    (overlay / "baseline.py").write_text(
        "from pod.render.h3_baseline import comparison_nodes\n"
        "try:\n"
        f"    NODE_CLASS_MAPPINGS = comparison_nodes({str(comfy)!r}, {str(trace) if trace else None!r}, {flashinfer!r})\n"
        "except Exception as error:\n"
        "    raise SystemExit('Cannot install baseline') from error\n"
    )
    (root / "paths.yaml").write_text("baseline:\n  custom_nodes: overlay\n")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    command = [
        sys.executable,
        str(comfy / "main.py"),
        "--offline",
        "--listen",
        "127.0.0.1",
        "--port",
        str(port),
        "--disable-auto-launch",
        "--base-directory",
        str(root),
        "--extra-model-paths-config",
        str(root / "paths.yaml"),
    ]
    env = {k: v for k, v in os.environ.items() if k not in {"HF_TOKEN", "RUNPOD_API_KEY"}}
    env.update(
        PYTHONPATH=str(ROOT),
        HF_HUB_OFFLINE="1",
        PYTHONDONTWRITEBYTECODE="1",
        FLASHINFER_DISABLE_JIT="1",
    )
    with (
        (root / "comfy.log").open("xb") as log,
        patch.object(worker, "SERVER", f"http://127.0.0.1:{port}"),
        subprocess.Popen(command, cwd=root, env=env, stdout=log, stderr=subprocess.STDOUT) as child,
    ):
        try:
            deadline = time.monotonic() + 180
            while child.poll() is None and time.monotonic() < deadline:
                try:
                    stats = worker.api("/system_stats")
                except URLError:
                    time.sleep(0.25)
                    continue
                if str(root) not in stats["system"]["argv"]:
                    raise RuntimeError("Connected to a different Comfy process")
                yield child, stats
                return
            raise RuntimeError("Local Comfy startup failed. Inspect private comfy.log")
        finally:
            child.terminate()
            try:
                child.wait(timeout=10)
            except subprocess.TimeoutExpired:
                child.kill()


def submit(graph, child, deadline):
    submitted = worker.api("/prompt", {"prompt": graph})
    if submitted.get("node_errors"):
        raise RuntimeError("Comfy rejected a take node")
    prompt_id = submitted["prompt_id"]
    while child.poll() is None and time.monotonic() < deadline:
        result = worker.api(f"/history/{prompt_id}").get(prompt_id)
        if result:
            if result["status"]["status_str"] != "success":
                raise RuntimeError("Comfy failed to render the take. Inspect private comfy.log")
            return result
        time.sleep(0.25)
    raise RuntimeError("Comfy stopped or timed out before delivering the take")


def verify_movie(path, clip):
    stream_info = subprocess.check_output(
        [
            "ffprobe",
            "-v",
            "error",
            "-count_frames",
            "-show_entries",
            "stream=codec_type,codec_name,nb_read_frames,width,height,avg_frame_rate,channels,sample_rate,duration",
            "-of",
            "json",
            str(path),
        ],
        timeout=60,
    )
    streams = json.loads(stream_info)["streams"]
    by_kind = {s["codec_type"]: s for s in streams}
    if len(streams) != 2 or by_kind.keys() != {"video", "audio"}:
        raise ValueError("Expected picture and sound")
    video, audio = by_kind["video"], by_kind["audio"]
    if (
        video["codec_name"] != "h264"
        or video["avg_frame_rate"] != "24/1"
        or (video["width"], video["height"], int(video["nb_read_frames"]))
        != (clip["width"], clip["height"], clip["frames"])
        or (audio["channels"], int(audio["sample_rate"])) != (2, 32000)
        or int(audio["nb_read_frames"]) < 1
        or abs(float(audio["duration"]) - clip["frames"] / 24) > 1 / 24
    ):
        raise ValueError("Unexpected H3 video or audio stream")
    return streams


def delivered(result, graph, clip, root):
    key = next(k for k, n in graph.items() if n["class_type"] == "MMH3GenerateTakes")
    (movie,) = result["outputs"][key]["images"]
    output = root / "output"
    path = (output / movie["subfolder"] / movie["filename"]).resolve()
    if (
        movie["type"] != "output"
        or not path.is_relative_to(output)
        or path.suffix != ".mp4"
        or not path.is_file()
    ):
        raise ValueError("Invalid take output")
    record = json.loads((path.parent / "manifest.json").read_text())["clips"]["1"]
    if path.name != record["video"] or any(
        record[k] != clip[k] for k in ("seed", "prompt", "width", "height", "fps", "frames")
    ):
        raise ValueError("Comfy rendered a different take")
    for key in ("latent", "last_frame"):
        if not (path.parent / record[key]).stat().st_size:
            raise ValueError(f"Missing {key}")
    return dict(
        video=str(path.relative_to(root)), stages=record["timing"], streams=verify_movie(path, clip)
    )


def main():
    from .h3_attention import uses_sol
    from .h3_components import load_tokenizer
    from .h3_quant import check_mount
    from .h3_sampler import sgm_uniform, simple
    from .h3_workloads import archive_take, write_json

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jobs", nargs="+", type=Path)
    parser.add_argument("--comfy", required=True, type=Path)
    parser.add_argument("--snapshot", required=True, type=Path)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--trace", type=Path, help="Capture one untimed private parity trace")
    parser.add_argument(
        "--resident", action="store_true", help="Reuse the process across distinct controls"
    )
    parser.add_argument(
        "--flashinfer", action="store_true", help="Require prebuilt FlashInfer on dense H3 steps"
    )
    parser.add_argument("--timeout", type=int, default=900, help="Per render in seconds")
    args = parser.parse_args()
    root, comfy = args.output.resolve(), args.comfy.resolve()
    trace = args.trace.resolve() if args.trace else None
    if len(args.jobs) > 1 and (not args.resident or trace):
        parser.error("Use one fresh process per take or --resident without --trace")
    for target in (root, trace):
        if target and (
            target.exists() or target.is_relative_to(ROOT) or target.is_relative_to(comfy)
        ):
            parser.error("Use fresh private output and trace directories outside both checkouts")
    tokenizer = load_tokenizer(comfy / "comfy/text_encoders/qwen25_tokenizer")
    jobs = []
    for job in args.jobs:
        raw = job.read_bytes()
        graph = json.loads(raw)
        _, clip = archive_take(graph, tokenizer)
        jobs.append((graph, clip, hashlib.sha256(raw).hexdigest()))
    if len({c["seed"] for _, c, _ in jobs}) != len(jobs):
        parser.error("Use distinct seeds to avoid a cached output")
    root.mkdir(mode=0o700)
    stage_start = time.monotonic()
    paths = check_mount(args.snapshot.absolute(), args.revision)
    dense = "flashinfer" if args.flashinfer else "stock"
    started = time.monotonic()
    with server(root, comfy, paths, trace, args.flashinfer) as (child, stats):
        if stats["devices"][0]["type"] != "cuda":
            raise RuntimeError("Expected CUDA on the local reference process")
        ready = time.monotonic()
        write_json(
            root / "worker.json",
            dict(
                pid=child.pid,
                devices=stats["devices"],
                revision=args.revision,
                trace=bool(trace),
                resident=args.resident,
                flashinfer=args.flashinfer,
                overlapped_save=False,
                inventory_s=None if trace else started - stage_start,
                startup_s=None if trace else ready - started,
            ),
        )
        for i, (graph, clip, digest) in enumerate(jobs, 1):
            dispatch = root / "dispatch.json"
            dispatch.unlink(missing_ok=True)
            submitted = time.monotonic()
            result = submit(graph, child, submitted + args.timeout)
            elapsed = time.monotonic() - submitted
            schedule = sgm_uniform if clip["sampler"] == "er_sde" else simple
            sparse = sum(
                uses_sol(clip["source_guidance"], s, clip["tokens"]["total"])
                for s in schedule(clip["steps"], 12)
            )
            expected = {dense: (clip["steps"] - sparse) * 50, "sol": sparse * 50}
            if not dispatch.exists() or json.loads(dispatch.read_text()) != expected:
                raise RuntimeError(
                    "Attention dispatch does not match the requested dense/Sol schedule"
                )
            if trace and not (trace / "trace.json").is_file():
                raise RuntimeError("Missing parity trace")
            row = delivered(result, graph, clip, root)
            if trace:
                write_json(
                    trace / "source.json",
                    dict(runner="comfy", job_sha256=digest, dense=dense, revision=args.revision),
                )
                del row["stages"]
            row.update(
                graph_sha256=digest,
                submit_to_history_s=None if trace else elapsed,
                submit_to_verified_s=None if trace else time.monotonic() - submitted,
                dispatch=expected,
            )
            write_json(root / f"take-{i:02}.json", row)
            print(f"Verified take {i}", flush=True)


if __name__ == "__main__":
    main()
