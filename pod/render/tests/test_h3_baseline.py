"""Private Comfy launcher and delivery checks without a server or weights."""

import hashlib
import json
import subprocess
import sys
from contextlib import contextmanager
from types import SimpleNamespace
from unittest.mock import MagicMock

import pytest
import torch

from pod.render import h3_attention, h3_baseline, h3_components, h3_quant
from pod.render.h3_baseline import delivered, install, server, worker
from pod.render.tests.test_h3_workloads import archive as archive
from pod.render.tests.test_h3_workloads import tokenizer


@pytest.mark.parametrize("traced", [True, False])
def test_cleanup_on_failure(tmp_path, monkeypatch, traced):
    output = tmp_path / "private"
    output.mkdir()
    comfy = tmp_path / "comfy"
    original = worker.SERVER
    fake = MagicMock()
    process = fake.return_value.__enter__.return_value
    process.poll.return_value = None
    process.wait.side_effect = subprocess.TimeoutExpired("comfy", 10)
    monkeypatch.setattr(subprocess, "Popen", fake)
    monkeypatch.setattr(worker, "api", lambda route: {"system": {"argv": [str(output)]}})
    trace = tmp_path / "capture" if traced else None
    with (
        pytest.raises(RuntimeError, match="render stopped"),
        server(output, comfy, {}, trace, False),
    ):
        cmd = fake.call_args.args[0]
        assert repr(str(trace) if trace else None) in (output / "overlay/baseline.py").read_text()
        assert "--disable-auto-launch" in cmd and str(output) in cmd
        env = fake.call_args.kwargs["env"]
        assert env["HF_HUB_OFFLINE"] == env["FLASHINFER_DISABLE_JIT"] == "1"
        assert worker.SERVER.startswith("http://127.0.0.1:")
        raise RuntimeError("render stopped")
    assert original == worker.SERVER and not comfy.exists()
    process.terminate.assert_called_once()
    process.kill.assert_called_once()


@pytest.mark.parametrize("flash", [True, False])
def test_strict_dense_dispatch(tmp_path, monkeypatch, flash):
    monkeypatch.chdir(tmp_path)
    ops = SimpleNamespace(scaled_dot_product_attention=lambda *args, **kw: "stock")
    ck = SimpleNamespace(sol_attn_chunked=lambda *args, **kw: "sol")
    cockpit = SimpleNamespace()
    clip = SimpleNamespace()
    nodes = SimpleNamespace(
        NODE_CLASS_MAPPINGS=dict(
            MMH3SpeedPreset=SimpleNamespace(__module__="cockpit"),
            MMH3GenerateTakes=SimpleNamespace(__module__="clip"),
        )
    )
    for name, value in {
        "comfy": SimpleNamespace(ops=ops),
        "comfy.ops": ops,
        "comfy_kitchen": ck,
        "nodes": nodes,
        "cockpit": cockpit,
        "clip": clip,
    }.items():
        monkeypatch.setitem(sys.modules, name, value)
    monkeypatch.setattr(h3_attention, "flashinfer", lambda *args: "flashinfer")
    q = SimpleNamespace(
        ndim=4, shape=(1, 56, 51405, 128), dtype=torch.bfloat16, is_cuda=True, device="cuda"
    )
    side = SimpleNamespace(ndim=4, shape=(1, 56, 195, 128))
    expected = "flashinfer" if flash else "stock"

    def sample():
        assert ops.scaled_dot_product_attention(q, q, q) == expected
        assert ops.scaled_dot_product_attention(side, side, side) == "stock"
        assert ck.sol_attn_chunked(None, 51405, 56) == "sol"

    clip.sample = sample
    install(flash)
    for _ in range(2):
        clip.sample()
        assert json.loads((tmp_path / "dispatch.json").read_text()) == {expected: 1, "sol": 1}
    with pytest.raises(ValueError, match="dense H3"):
        ops.scaled_dot_product_attention(q, q, q, is_causal=True)


def test_delivered_streams_and_identity(tmp_path):
    root = tmp_path / "output/run"
    root.mkdir(parents=True)
    movie = root / "sample.mp4"
    subprocess.run(
        [
            "ffmpeg",
            "-v",
            "error",
            "-f",
            "lavfi",
            "-i",
            "color=s=32x64:r=24:d=1",
            "-f",
            "lavfi",
            "-i",
            "anullsrc=r=32000:cl=stereo:d=1",
            "-c:v",
            "libx264",
            "-c:a",
            "aac",
            str(movie),
        ],
        check=True,
    )
    clip = dict(width=32, height=64, frames=24, fps=24, seed=9, prompt="A light.")
    for name in ("latent", "last_frame"):
        (root / name).write_bytes(b"test")
    record = dict(**clip, latent="latent", last_frame="last_frame", video=movie.name, timing={})
    (root / "manifest.json").write_text(json.dumps({"clips": {"1": record}}))
    graph = {"4": dict(class_type="MMH3GenerateTakes")}
    output = dict(type="output", subfolder="run", filename=movie.name)
    result = dict(outputs={"4": dict(images=[output])})
    assert len(delivered(result, graph, clip, tmp_path)["streams"]) == 2
    with pytest.raises(ValueError, match="different take"):
        delivered(result, graph, {**clip, "seed": 10}, tmp_path)
    with pytest.raises(ValueError, match="stream"):
        h3_baseline.verify_movie(movie, {**clip, "frames": 23})


def test_trace_must_match_dispatch_and_source(tmp_path, monkeypatch, archive):
    job = tmp_path / "graph.json"
    archive["300"]["inputs"]["sparse_attention"] = "off"
    job.write_text(json.dumps(archive))
    output = tmp_path / "out"
    trace = tmp_path / "trace"

    @contextmanager
    def local(*args):
        yield SimpleNamespace(pid=100), {"devices": [{"type": "cuda"}]}

    monkeypatch.setattr(h3_components, "load_tokenizer", lambda path: tokenizer)
    monkeypatch.setattr(h3_quant, "check_mount", lambda *a: {})
    monkeypatch.setattr(h3_baseline, "server", local)
    dispatch = dict(flashinfer=1499, sol=1)

    def submit(*args):
        (output / "dispatch.json").write_text(json.dumps(dispatch))
        trace.mkdir()
        (trace / "trace.json").write_text("{}")

    monkeypatch.setattr(h3_baseline, "submit", submit)
    monkeypatch.setattr(h3_baseline, "delivered", lambda *a: {"stages": {}})
    revision = "1" * 40

    def run():
        monkeypatch.setattr(
            sys,
            "argv",
            [
                "baseline",
                str(job),
                "--comfy",
                str(tmp_path / "comfy"),
                "--snapshot",
                str(tmp_path),
                "--revision",
                revision,
                "--output",
                str(output),
                "--trace",
                str(trace),
                "--flashinfer",
            ],
        )
        h3_baseline.main()

    with pytest.raises(RuntimeError, match="dispatch"):
        run()
    assert not (trace / "source.json").exists()
    output, trace = tmp_path / "second", tmp_path / "capture"
    dispatch.update(flashinfer=1500, sol=0)
    run()
    assert json.loads((trace / "source.json").read_text()) == dict(
        runner="comfy",
        dense="flashinfer",
        revision=revision,
        job_sha256=hashlib.sha256(job.read_bytes()).hexdigest(),
    )


def test_comfy_trace_rejects_wrong_kernel_and_precision(monkeypatch):
    from pod.render.h3_comfy_trace import watch_kernels

    def cuda():
        pass

    def other():
        pass

    def resolve(name, backend=None, kwargs=None):
        return other if backend == "eager" else cuda

    registry = SimpleNamespace(get_implementation=resolve)
    vae = SimpleNamespace(decode=lambda instance, z: z)
    for name, value in {
        "comfy_kitchen": SimpleNamespace(int8_attention=lambda q, k, v: q),
        "comfy_kitchen.registry": SimpleNamespace(registry=registry),
        "comfy.ldm.minimax.audio_vae": SimpleNamespace(MiniMaxH3AudioVAE=vae),
    }.items():
        monkeypatch.setitem(sys.modules, name, value)
    counts = watch_kernels()
    kwargs = dict(convrot=True, convrot_groupsize=256, x=torch.empty(1, dtype=torch.bfloat16))
    registry.get_implementation("int8_linear", kwargs=kwargs)
    with pytest.raises(RuntimeError, match="backend"):
        registry.get_implementation("int8_linear", backend="eager", kwargs=kwargs)
    with pytest.raises(RuntimeError, match="rotation"):
        registry.get_implementation("int8_linear", kwargs=dict(kwargs, convrot=False))
    with pytest.raises(RuntimeError, match="precision"):
        registry.get_implementation("dequantize_nvfp4", kwargs=dict(output_type=torch.float16))
    assert counts == {"dit": 1}
