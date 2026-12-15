"""Unit and upstream round-trip tests for pod/scripts/build_reference_asset.py."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import math
import os
import struct
import subprocess
import sys
import threading
import wave
from pathlib import Path
from types import SimpleNamespace
from typing import Any

import pytest

SCRIPT_PATH = Path(__file__).parents[1] / "build_reference_asset.py"


def _load_script(name: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPT_PATH.with_name(name + ".py"))
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


builder = _load_script("build_reference_asset")
media = _load_script("reference_media")
manifest_rules = _load_script("reference_manifest")


def _has_torch_and_safetensors() -> bool:
    return (
        importlib.util.find_spec("torch") is not None
        and importlib.util.find_spec("safetensors") is not None
        and importlib.util.find_spec("PIL") is not None
    )


requires_torch = pytest.mark.skipif(
    not _has_torch_and_safetensors(), reason="torch, safetensors, and Pillow required"
)


def _make_png(
    path: Path, width: int, height: int, rgb: tuple[int, int, int] = (120, 180, 220)
) -> None:
    from PIL import Image

    img = Image.new("RGB", (width, height), rgb)
    # Add high-frequency gradient so Lanczos and latent spatial stats are non-constant.
    px = img.load()
    for y in range(min(height, 64)):
        for x in range(min(width, 64)):
            px[x, y] = ((rgb[0] + x * 3) % 256, (rgb[1] + y * 5) % 256, (rgb[2] + x + y) % 256)
    img.save(path, format="PNG")


def _make_wav(
    path: Path, *, sample_rate: int = 44100, channels: int = 1, duration_s: float = 1.5
) -> None:
    n_frames = round(sample_rate * duration_s)
    samples = [
        int(12000 * math.sin(2.0 * math.pi * 440.0 * i / sample_rate))
        for i in range(n_frames)
        for _ in range(channels)
    ]
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(channels)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(struct.pack(f"<{len(samples)}h", *samples))


class FakeVideoVAE:
    """Deterministic H3 Video VAE stub matching ai-toolkit's MiniMaxH3VideoVAE.encode signature."""

    def __init__(self) -> None:
        self.calls: list[dict[str, Any]] = []

    def encode(
        self, pixels: Any, sample: bool = True, generator: Any = None, fp16_round: bool = False
    ) -> Any:
        import torch
        import torch.nn.functional as F

        self.calls.append(
            {
                "shape": tuple(pixels.shape),
                "min": float(pixels.min()),
                "max": float(pixels.max()),
                "sample": sample,
                "fp16_round": fp16_round,
            }
        )
        assert sample is False, "RefPack must use deterministic sample=False"
        assert fp16_round is False
        assert float(pixels.min()) >= -1.001 and float(pixels.max()) <= 1.001
        b, c, t, h, w = pixels.shape
        assert b == 1 and c == 3
        assert h % 16 == 0 and w % 16 == 0
        t_lat = 1 if t == 1 else 2 + ((t - 5) // 17) * 5
        h_lat, w_lat = h // 16, w // 16
        # Spatially varying deterministic projection of the input pixels.
        pooled = F.adaptive_avg_pool3d(pixels.float(), (t_lat, h_lat, w_lat))
        channels = [pooled[:, ch % 3 : ch % 3 + 1] * (1.0 + 0.05 * ch) for ch in range(24)]
        z = torch.cat(channels, dim=1)
        # Inject strong high-frequency checkerboard so _blur_latent(z, factor=8) differs sharply from z.
        yy = torch.arange(h_lat, dtype=torch.float32).view(1, 1, 1, h_lat, 1)
        xx = torch.arange(w_lat, dtype=torch.float32).view(1, 1, 1, 1, w_lat)
        checker = ((yy + xx) % 2) * 2.0 - 1.0
        return (z + 0.75 * checker).contiguous()


class FakeAudioVAE:
    """Deterministic H3 Audio VAE stub matching ai-toolkit's MiniMaxH3AudioVAE.encode signature."""

    HOP_LENGTH = 800

    def __init__(self) -> None:
        self.calls: list[tuple[int, ...]] = []

    def encode(self, waveform: Any) -> Any:
        import torch

        assert waveform.ndim == 3 and waveform.shape[1] == 1
        self.calls.append(tuple(waveform.shape))
        b, _, samples = waveform.shape
        t = math.ceil(samples / self.HOP_LENGTH)
        base = torch.linspace(-0.5, 0.5, t, dtype=torch.float32).view(1, 1, t)
        return base.expand(b, 32, t).clone()


def _base_manifest(**overrides: Any) -> dict[str, Any]:
    data: dict[str, Any] = {
        "schema_version": 1,
        "slug": "nora-identity",
        "name": "Nora Identity",
        "trigger": "NORA7",
        "role": "character",
        "concept_type": "identity",
        "description": "Portrait identity of NORA7.",
        "reference_megapixels": 0.3,
        "video_frame_policy": "pad final frame",
        "sources": [{"filename": "img01.png", "kind": "image"}],
    }
    data.update(overrides)
    return data


# --- stdlib-only tests (always run, even without torch) ---


def test_isolated_help_succeeds_without_heavy_imports() -> None:
    proc = subprocess.run(
        [sys.executable, "-I", str(SCRIPT_PATH), "--help"],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0, proc.stderr
    assert "--run" in proc.stdout


def test_geometry_ensure_min_size_and_resize_rules() -> None:
    # Standard 1024x1024 at 0.3 MP -> 544x544 (even latent 34x34, >= 320).
    assert builder.resize_area_dims(1024, 1024, 0.3, short_edge=2048) == (544, 544)
    # Ultra-wide 1920x400 at 0.3 MP -> 1216x256, lifted by ensure_min_size(320) -> 1536x320.
    tw, th = builder.resize_area_dims(1920, 400, 0.3, short_edge=2048)
    assert th < 320
    assert builder.ensure_min_size_dims(tw, th, 320) == (1536, 320)
    # Tiny 200x200 lifted cleanly to 320x320.
    assert builder.ensure_min_size_dims(200, 200, 320) == (320, 320)


@pytest.mark.parametrize(
    ("override", "match"),
    [
        ({"slug": "bad.references"}, "references"),
        ({"slug": "../escape"}, "slug"),
        ({"role": "unknown"}, "role"),
        ({"concept_type": "bogus"}, "concept_type"),
        ({"description": "e\u0301" * 2000 + "x"}, "description"),
        ({"description": "embedded\x00null"}, "description"),
        ({"name": "x" * 201}, "name"),
        ({"trigger": "x" * 129}, "trigger"),
        ({"reference_megapixels": 0.001}, "reference_megapixels"),
        ({"video_frame_policy": "stretch"}, "video_frame_policy"),
        (
            {"role": "character", "sources": [{"filename": "clip.mp4", "kind": "video"}]},
            "not video",
        ),
        ({"role": "motion", "sources": [{"filename": "img.png", "kind": "image"}]}, "not image"),
        (
            {"role": "audio", "sources": [{"filename": "img.png", "kind": "image"}]},
            "audio sources only",
        ),
        (
            {
                "role": "audio",
                "sources": [{"filename": "v.wav", "kind": "audio", "mask_filename": "m.png"}],
            },
            "unsupported fields",
        ),
    ],
)
def test_validate_manifest_rejects_invalid_inputs(override: dict[str, Any], match: str) -> None:
    with pytest.raises(ValueError, match=match):
        manifest_rules.validate_manifest(_base_manifest(**override))


def test_reference_text_at_the_limits_keeps_every_code_point() -> None:
    description = "e\u0301" * 2000
    manifest = _base_manifest(name="x" * 200, trigger=" " + "y" * 128, description=description)
    validated = manifest_rules.validate_manifest(manifest)
    assert validated["description"] == description
    assert validated["trigger"] == "y" * 128


def test_cli_returns_exit_2_on_bad_manifest(tmp_path: Path) -> None:
    run_dir = tmp_path / "workspace/runs/bad-run"
    (run_dir / "inputs").mkdir(parents=True)
    (run_dir / "inputs/manifest.json").write_text('{"slug": "../bad"}', encoding="utf-8")
    assert builder.main(["--run", str(run_dir)]) == builder.EXIT_BAD_INPUT


# --- PyTorch + safetensors tests ---


@requires_torch
def test_image_refpack_and_vision_clamp(tmp_path: Path) -> None:
    import torch
    from safetensors import safe_open

    run_dir = tmp_path / "workspace/runs/run-img"
    inputs = run_dir / "inputs"
    inputs.mkdir(parents=True)
    _make_png(inputs / "portrait.png", 1024, 768)
    _make_png(inputs / "tiny.png", 200, 180)

    manifest = _base_manifest(
        slug="nora",
        reference_megapixels=0.3,
        video_frame_policy="trim tail",
        sources=[
            {"filename": "portrait.png", "kind": "image"},
            {"filename": "tiny.png", "kind": "image"},
        ],
    )
    (inputs / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

    video_vae = FakeVideoVAE()
    receipt = builder.build_reference_asset(
        run_dir,
        workspace=tmp_path / "workspace",
        vae_factory=lambda *_, **__: (video_vae, None),
        device="cpu",
    )

    assert receipt["schema_version"] == 1
    assert len(video_vae.calls) == 2
    assert receipt["visual_tokens_refpack"] == sum(s["tokens_refpack"] for s in receipt["sources"])
    assert receipt["video_frame_policy"] == "trim tail"
    assert receipt["video_vae_file"] == "vae/minimax_h3_video_vae_fp16.safetensors"
    assert receipt["audio_vae_file"] is None
    assert (run_dir / "output/preview.png").is_file()
    assert not list((run_dir / "output").rglob("*.tmp"))

    # Tiny 200x180 lifted >= 320 before VAE encode; all encodes deterministic sample=False.
    assert all(call["sample"] is False and call["fp16_round"] is False for call in video_vae.calls)
    assert all(call["shape"][-2] >= 320 and call["shape"][-1] >= 320 for call in video_vae.calls)

    # Verify RefPack container: latents, float32 vision strictly in [0, 1], target="h3".
    rp_path = run_dir / "output/refpack/nora.safetensors"
    with safe_open(str(rp_path), framework="pt", device="cpu") as f:
        rp_meta = json.loads(f.metadata()["bexplains_refpack"])
        assert rp_meta["format"] == "bexplains.refpack"
        assert rp_meta["version"] == 1
        assert rp_meta["target"] == "h3"
        assert rp_meta["source_target"] == "h3_video"
        assert len(rp_meta["entries"]) == 2
        for i, entry in enumerate(rp_meta["entries"]):
            assert entry["kind"] == "image"
            z = f.get_tensor(f"references.{i}.latent")
            v = f.get_tensor(f"references.{i}.vision")
            assert z.ndim == 5 and z.shape[:3] == (1, 24, 1)
            assert v.dtype == torch.float32 and v.ndim == 4 and v.shape[0] == 1 and v.shape[-1] == 3
            assert float(v.min()) >= 0.0 and float(v.max()) <= 1.0
            assert v.shape[1] >= 320 and v.shape[2] >= 320


@requires_torch
@pytest.mark.parametrize(
    "policy,expected_frames,expected_t", [("pad final frame", 22, 7), ("trim tail", 5, 2)]
)
def test_video_refpack_alignment(
    tmp_path: Path, policy: str, expected_frames: int, expected_t: int
) -> None:
    import torch
    from safetensors import safe_open

    run_dir = tmp_path / f"workspace/runs/run-vid-{expected_frames}"
    inputs = run_dir / "inputs"
    inputs.mkdir(parents=True)
    (inputs / "clip.mp4").write_bytes(b"synthetic-mp4-placeholder")
    manifest = _base_manifest(
        slug="nora-motion",
        role="motion",
        concept_type="pose_motion",
        video_frame_policy=policy,
        sources=[{"filename": "clip.mp4", "kind": "video"}],
    )
    (inputs / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

    # 15 frames at 30 fps -> resampled to 24 fps = round(15 * 24 / 30) = 12 frames.
    # pad final frame -> 22 frames (T_lat=7); trim tail -> 5 frames (T_lat=2).
    synthetic_frames = torch.rand(15, 480, 640, 3, dtype=torch.float32)
    receipt = builder.build_reference_asset(
        run_dir,
        workspace=tmp_path / "workspace",
        vae_factory=lambda *_, **__: (FakeVideoVAE(), None),
        video_loader=lambda _p, **_: (synthetic_frames, 30.0),
        device="cpu",
    )

    rp_path = run_dir / "output/refpack/nora-motion.safetensors"
    with safe_open(str(rp_path), framework="pt", device="cpu") as f:
        meta = json.loads(f.metadata()["bexplains_refpack"])
        assert meta["target"] == "h3_video"
        entry = meta["entries"][0]
        assert entry["kind"] == "video"
        assert entry["frame_count"] == expected_frames
        assert entry["fps"] == 24.0
        assert entry["frame_policy"] == policy
        z = f.get_tensor("references.0.latent")
        v = f.get_tensor("references.0.vision")
        assert z.shape[2] == expected_t
        expected_vis_idx = list(range(0, expected_frames, 12))
        assert v.shape[0] == len(expected_vis_idx)
        assert entry["timestamps"] == [i / 24.0 for i in expected_vis_idx]
        assert float(v.min()) >= 0.0 and float(v.max()) <= 1.0

    assert receipt["sources"][0]["refpack_frames"] == expected_frames


@requires_torch
def test_audio_mono_upmix_resample_chunking_and_separate_refpack(tmp_path: Path) -> None:
    from safetensors import safe_open

    run_dir = tmp_path / "workspace/runs/run-aud"
    inputs = run_dir / "inputs"
    inputs.mkdir(parents=True)
    _make_png(inputs / "face.png", 512, 512)
    _make_wav(inputs / "voice.wav", sample_rate=44100, channels=1, duration_s=12.0)

    manifest = _base_manifest(
        slug="nora-voice",
        role="character",
        concept_type="identity",
        sources=[
            {"filename": "face.png", "kind": "image"},
            {"filename": "voice.wav", "kind": "audio"},
        ],
    )
    (inputs / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

    audio_vae = FakeAudioVAE()
    receipt = builder.build_reference_asset(
        run_dir,
        workspace=tmp_path / "workspace",
        vae_factory=lambda *_, **__: (FakeVideoVAE(), audio_vae),
        audio_loader=media._load_wav_stdlib,
        device="cpu",
    )

    # 12 s at 32 kHz = 384,000 samples -> 2 chunks (320,000 + 64,000), each batch=2 mono.
    assert len(audio_vae.calls) == 2
    assert audio_vae.calls[0] == (2, 1, 320_000)
    assert audio_vae.calls[1] == (2, 1, 64_000)

    aud_rp = run_dir / "output/refpack/nora-voice-audio.safetensors"
    with safe_open(str(aud_rp), framework="pt", device="cpu") as f:
        meta = json.loads(f.metadata()["bexplains_refpack"])
        assert meta["target"] == "h3_video"
        entry = meta["entries"][0]
        z = f.get_tensor("references.0.audio_latent")
        assert tuple(z.shape) == (1, 32, 2, 480)
        assert entry["ref_audio_t"] == 480
        assert entry["source_sample_rate"] == 44100
        assert entry["vae_sample_rate"] == 32000

    assert receipt["audio_tokens"] == 960
    assert {a["kind"] for a in receipt["artifacts"]} == {
        "refpack_visual",
        "refpack_audio",
    }
    for artifact in receipt["artifacts"]:
        artifact_file = run_dir / "output" / artifact["path"]
        assert hashlib.sha256(artifact_file.read_bytes()).hexdigest() == artifact["sha256"]


@requires_torch
def test_audio_only_build_skips_video_vae_and_writes_waveform_preview(tmp_path: Path) -> None:
    run_dir = tmp_path / "workspace/runs/run-audio-only"
    inputs = run_dir / "inputs"
    inputs.mkdir(parents=True)
    _make_wav(inputs / "voice.wav", sample_rate=32000, channels=1, duration_s=1.0)
    manifest = _base_manifest(
        slug="nora-voice-only",
        role="audio",
        concept_type="voice",
        sources=[{"filename": "voice.wav", "kind": "audio"}],
    )
    (inputs / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

    requested: dict[str, bool] = {}

    def fake_factory(_ws, *, need_video, need_audio, device, hf_token):
        requested["video"] = need_video
        requested["audio"] = need_audio
        return (None, FakeAudioVAE())

    receipt = builder.build_reference_asset(
        run_dir,
        workspace=tmp_path / "workspace",
        vae_factory=fake_factory,
        audio_loader=media._load_wav_stdlib,
        device="cpu",
    )
    assert requested == {"video": False, "audio": True}
    assert receipt["video_vae_file"] is None
    assert receipt["audio_vae_file"] == "vae/minimax_h3_audio_vae_fp32.safetensors"
    assert {a["kind"] for a in receipt["artifacts"]} == {"refpack_audio"}
    preview = run_dir / "output/preview.png"
    assert preview.is_file() and preview.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")


@requires_torch
@pytest.mark.skipif(
    not os.environ.get("REFPACK_PARITY_SOURCE"), reason="cloned upstream repos unavailable"
)
def test_real_upstream_round_trip_refpacks(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Load our emitted .safetensors directly through real upstream ComfyUI loaders."""
    import types

    import torch

    # Install ComfyUI-RefPacks under canonical alias bexplains_refpacks (matching __init__.py).
    root = Path(os.environ["REFPACK_PARITY_SOURCE"])
    refpacks_dir, h3_refpacks_dir = root / "base", root / "h3"

    def load_pkg(pkg_name: str, pkg_dir: Path, submodules: tuple[str, ...]) -> dict[str, Any]:
        pkg = types.ModuleType(pkg_name)
        pkg.__path__ = [str(pkg_dir)]
        monkeypatch.setitem(sys.modules, pkg_name, pkg)
        loaded = {}
        for sub in submodules:
            full = f"{pkg_name}.{sub}"
            spec = importlib.util.spec_from_file_location(full, pkg_dir / f"{sub}.py")
            assert spec is not None and spec.loader is not None
            mod = importlib.util.module_from_spec(spec)
            monkeypatch.setitem(sys.modules, full, mod)
            spec.loader.exec_module(mod)
            setattr(pkg, sub, mod)
            loaded[sub] = mod
        return loaded

    rp_pkg = load_pkg("bexplains_refpacks", refpacks_dir, ("core", "storage"))
    h3_pkg = load_pkg("_upstream_h3_refpacks", h3_refpacks_dir, ("core",))

    # Build character (2 images + audio) and motion (video) assets through our real builder.
    char_run = tmp_path / "workspace/runs/rt-char"
    (char_run / "inputs").mkdir(parents=True)
    _make_png(char_run / "inputs/s1.png", 960, 720)
    _make_png(char_run / "inputs/s2.png", 640, 800)
    _make_wav(char_run / "inputs/voice.wav", sample_rate=32000, channels=2, duration_s=1.0)
    (char_run / "inputs/manifest.json").write_text(
        json.dumps(
            _base_manifest(
                slug="nora-rt",
                role="character",
                concept_type="identity",
                sources=[
                    {"filename": "s1.png", "kind": "image"},
                    {"filename": "s2.png", "kind": "image"},
                    {"filename": "voice.wav", "kind": "audio"},
                ],
            )
        ),
        encoding="utf-8",
    )
    builder.build_reference_asset(
        char_run,
        workspace=tmp_path / "workspace",
        vae_factory=lambda *_, **__: (FakeVideoVAE(), FakeAudioVAE()),
        audio_loader=media._load_wav_stdlib,
        device="cpu",
    )

    vid_run = tmp_path / "workspace/runs/rt-vid"
    (vid_run / "inputs").mkdir(parents=True)
    (vid_run / "inputs/move.mp4").write_bytes(b"mp4")
    (vid_run / "inputs/manifest.json").write_text(
        json.dumps(
            _base_manifest(
                slug="nora-dance",
                role="motion",
                concept_type="pose_motion",
                sources=[{"filename": "move.mp4", "kind": "video"}],
            )
        ),
        encoding="utf-8",
    )
    builder.build_reference_asset(
        vid_run,
        workspace=tmp_path / "workspace",
        vae_factory=lambda *_, **__: (FakeVideoVAE(), None),
        video_loader=lambda _p, **_: (torch.rand(22, 480, 640, 3, dtype=torch.float32), 24.0),
        device="cpu",
    )

    # 1. Real ComfyUI-RefPacks storage.load_pack + H3 core.validate_pack
    img_pack = rp_pkg["storage"].load_pack(char_run / "output/refpack/nora-rt.safetensors")
    aud_pack = rp_pkg["storage"].load_pack(char_run / "output/refpack/nora-rt-audio.safetensors")
    vid_pack = rp_pkg["storage"].load_pack(vid_run / "output/refpack/nora-dance.safetensors")
    h3_pkg["core"].validate_pack(img_pack, require_vision=True)
    h3_pkg["core"].validate_pack(aud_pack, require_vision=True)
    h3_pkg["core"].validate_pack(vid_pack, require_vision=True)

    # 2. Real assemble with allow_raw_prompt=False and allow_raw_prompt=True
    refs = rp_pkg["core"].add_pack(img_pack, role="character")
    refs = rp_pkg["core"].add_pack(vid_pack, refs, role="motion")
    refs = rp_pkg["core"].add_pack(aud_pack, refs, role="audio")
    compiled, blocks, items, report = h3_pkg["core"].assemble(
        refs,
        "<Character 1> performs <Motion 1> with <Audio 1>.",
        "h3_video",
        allow_raw_prompt=False,
    )
    assert "<Subject 1>" in compiled
    assert [b["kind"] for b in blocks] == ["image", "image", "video", "audio"]
    assert [i["type"] for i in items] == ["image", "image", "video", "audio"]
    assert "<Character 1>" in report

    raw_prompt = (
        "subject_definitions:\n<Subject 1> is shown in <Picture 1> and <Picture 2>.\n\n"
        "overall_soundscape:\nSpoken line from <Audio 1>.\n\n"
        "non_diegetic_music:\nSoft strings."
    )
    with pytest.raises(ValueError, match="Allow Raw Prompt"):
        h3_pkg["core"].assemble(refs, raw_prompt, "h3_video", allow_raw_prompt=False)
    passthrough, raw_blocks, raw_items, _ = h3_pkg["core"].assemble(
        refs, raw_prompt, "h3_video", allow_raw_prompt=True
    )
    assert passthrough == raw_prompt
    assert len(raw_blocks) == 4 and len(raw_items) == 4


def test_parse_rate_and_stream_rotation_helpers() -> None:
    assert media._parse_rate("0/0") == 0.0
    assert media._parse_rate("24/0") == 0.0
    assert media._parse_rate(None) == 0.0
    assert media._parse_rate("") == 0.0
    assert media._parse_rate("24/1") == 24.0
    assert media._parse_rate("30000/1001") == pytest.approx(30000 / 1001)

    assert media._stream_rotation_degrees({"side_data_list": [{"rotation": -90}]}) == -90
    assert media._stream_rotation_degrees({"tags": {"rotate": "270"}}) == 270
    assert (
        media._stream_rotation_degrees(
            {"side_data_list": [{"rotation": 90}], "tags": {"rotate": "180"}}
        )
        == 90
    )
    assert media._stream_rotation_degrees({}) == 0


def test_stalled_ffmpeg_is_killed_while_reading_stdout(monkeypatch: pytest.MonkeyPatch) -> None:
    killed = threading.Event()

    class StalledDecoder:
        def __enter__(self) -> StalledDecoder:
            return self

        def __exit__(self, *_: object) -> None:
            pass

        @property
        def stdout(self) -> StalledDecoder:
            return self

        def read(self, _: int) -> bytes:
            assert killed.wait(timeout=1), "ffmpeg remained blocked before wait()"
            return b""

        def kill(self) -> None:
            killed.set()

        def wait(self) -> int:
            return -9

    # No tensor can arrive from the stalled process. Exercise the deadline even on the agent's CPU-only CI.
    monkeypatch.setitem(sys.modules, "torch", SimpleNamespace())
    probe = {"streams": [{"width": 32, "height": 32, "avg_frame_rate": "24/1"}]}
    monkeypatch.setattr(
        subprocess, "run", lambda *a, **kw: SimpleNamespace(stdout=json.dumps(probe))
    )
    monkeypatch.setattr(subprocess, "Popen", lambda *a, **kw: StalledDecoder())
    monkeypatch.setattr(media, "VIDEO_DECODE_TIMEOUT_S", 0.01, raising=False)
    with pytest.raises(subprocess.TimeoutExpired):
        media.load_video_tensor(Path("stalled.mp4"))


def _fake_ffmpeg(raw: bytes, commands: list[list[str]] | None = None) -> Any:
    """A stand-in for `subprocess.Popen` running ffmpeg that writes `raw` to stdout."""
    import io

    class FakePopen:
        def __init__(self, argv: list[str], **_kwargs: Any) -> None:
            if commands is not None:
                commands.append(argv)
            self.stdout = io.BytesIO(raw)
            self.stderr = io.BytesIO(b"")
            self.returncode = 0

        def __enter__(self) -> FakePopen:
            return self

        def __exit__(self, *_exc: object) -> None:
            return None

        def wait(self, timeout: float | None = None) -> int:
            return 0

        def kill(self) -> None:
            return None

    return FakePopen


@requires_torch
def test_video_decodes_at_the_reference_size_and_keeps_exact_targets(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A 4K clip decodes near the reference size, not at full resolution."""

    clip = tmp_path / "uhd.mp4"
    clip.write_bytes(b"mp4")
    probe_json = json.dumps(
        {"streams": [{"width": 3840, "height": 2160, "avg_frame_rate": "24/1"}]}
    )
    target = builder.refpack_dims(3840, 2160, 0.3, short_edge=None)
    out_w, out_h = builder.video_decode_size(3840, 2160, target)
    assert target[0] <= out_w < 800 and target[1] <= out_h < 450
    commands: list[list[str]] = []
    monkeypatch.setattr(
        media.subprocess, "run", lambda argv, **_: SimpleNamespace(stdout=probe_json)
    )
    monkeypatch.setattr(
        media.subprocess, "Popen", _fake_ffmpeg(bytes(2 * out_w * out_h * 3), commands)
    )
    frames, _ = media.load_video_tensor(
        clip, decode_size=lambda w, h: builder.video_decode_size(w, h, target)
    )
    assert tuple(frames.shape) == (2, out_h, out_w, 3)
    assert f"scale={out_w}:{out_h}:flags=lanczos" in commands[0]
    # The final sizes come from the source dimensions, not the reduced working frames.
    pixels = builder._lanczos_resize_bhwc(frames, *target)
    assert (int(pixels.shape[2]), int(pixels.shape[1])) == target


@requires_torch
def test_load_video_tensor_falls_back_when_avg_frame_rate_is_zero(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:

    clip = tmp_path / "vfr.mp4"
    clip.write_bytes(b"mp4")
    probe_json = json.dumps(
        {
            "streams": [
                {
                    "width": 32,
                    "height": 16,
                    "avg_frame_rate": "0/0",
                    "r_frame_rate": "24/1",
                    "side_data_list": [{"side_data_type": "Display Matrix", "rotation": -90}],
                }
            ]
        }
    )
    raw_rgb = bytes([128] * (2 * 16 * 32 * 3))

    monkeypatch.setattr(
        media.subprocess, "run", lambda argv, **_: SimpleNamespace(stdout=probe_json)
    )
    monkeypatch.setattr(media.subprocess, "Popen", _fake_ffmpeg(raw_rgb))
    frames, fps = media.load_video_tensor(clip)
    assert fps == 24.0
    assert tuple(frames.shape) == (2, 32, 16, 3)

    bad_probe = json.dumps(
        {"streams": [{"width": 32, "height": 16, "avg_frame_rate": "0/0", "r_frame_rate": "0/0"}]}
    )
    monkeypatch.setattr(
        media.subprocess,
        "run",
        lambda argv, **_: SimpleNamespace(stdout=bad_probe),
    )
    with pytest.raises(ValueError, match="no valid frame rate"):
        media.load_video_tensor(clip)


@requires_torch
@pytest.mark.parametrize("angle", [90, -90, 270, 180])
def test_load_video_tensor_matches_ffmpeg_autorotate_on_rotated_clips(
    tmp_path: Path, angle: int
) -> None:
    import shutil

    import torch
    from PIL import Image

    if shutil.which("ffmpeg") is None or shutil.which("ffprobe") is None:
        pytest.skip("ffmpeg and ffprobe required")

    src_png = tmp_path / f"src_{angle}.png"
    img = Image.new("RGB", (160, 90), (0, 0, 255))
    px = img.load()
    assert px is not None
    for y in range(90):
        for x in range(80):
            px[x, y] = (255, 0, 0)
    img.save(src_png, format="PNG")

    raw_clip = tmp_path / f"raw_{angle}.mp4"
    subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-y",
            "-v",
            "error",
            "-loop",
            "1",
            "-i",
            str(src_png),
            "-t",
            "0.25",
            "-r",
            "24",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            str(raw_clip),
        ],
        check=True,
        timeout=60,
    )
    clip = tmp_path / f"rot_{angle}.mp4"
    subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-y",
            "-v",
            "error",
            "-display_rotation",
            str(angle),
            "-i",
            str(raw_clip),
            "-c",
            "copy",
            str(clip),
        ],
        check=True,
        timeout=60,
    )

    ref_png = tmp_path / f"ref_{angle}.png"
    subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-y",
            "-v",
            "error",
            "-i",
            str(clip),
            "-frames:v",
            "1",
            str(ref_png),
        ],
        check=True,
        timeout=60,
    )

    frames, fps = media.load_video_tensor(clip)
    ref = media.load_image_tensor(ref_png)[0]
    expected_hw = (160, 90) if abs(angle) % 180 == 90 else (90, 160)
    assert tuple(frames.shape[1:3]) == expected_hw
    assert tuple(ref.shape[:2]) == expected_hw
    assert fps == pytest.approx(24.0, abs=0.5)
    assert torch.allclose(frames[0], ref, atol=2e-2)


@requires_torch
def test_serverless_shrunk_media_matches_pod_originals_refpack(tmp_path: Path) -> None:
    """A RefPack built from Mac-prepared serverless media matches one built from raw pod originals."""
    import shutil

    import torch
    import torch.nn.functional as F
    from PIL import Image
    from safetensors.torch import load_file

    if shutil.which("ffmpeg") is None or shutil.which("ffprobe") is None:
        pytest.skip("ffmpeg and ffprobe required")

    class WaveformAudioVAE:
        HOP_LENGTH = 800

        def encode(self, waveform: Any) -> Any:
            # Deterministic energy-preserving projection per 800-sample hop so audio equivalence is measured.
            b, _, samples = waveform.shape
            t = math.ceil(samples / self.HOP_LENGTH)
            pad = t * self.HOP_LENGTH - samples
            padded = F.pad(waveform.float(), (0, pad)) if pad else waveform.float()
            framed = padded.reshape(b, 1, t, self.HOP_LENGTH)
            mean_val = framed.mean(dim=-1)
            rms_val = (framed.pow(2).mean(dim=-1) + 1e-8).sqrt()
            return torch.cat(
                [mean_val.expand(b, 16, t), rms_val.expand(b, 16, t)], dim=1
            ).contiguous()

    # 1. Raw pod-like phone originals: 4032x3024 white-cut PNG, 1920x1080 30fps clip, 96kHz stereo WAV.
    orig_dir = tmp_path / "pod_run" / "inputs"
    prep_dir = tmp_path / "serverless_run" / "inputs"
    orig_dir.mkdir(parents=True)
    prep_dir.mkdir(parents=True)

    # Rich white-cut still (4032x3024 -> RefPack target 960x736 at 0.7 MP; Mac prepares 1.5x = 1440x1104 JPEG).
    w_orig, h_orig = 4032, 3024
    raw_img = Image.new("RGB", (w_orig, h_orig), (255, 255, 255))
    inner = Image.new("RGB", (2400, 1800))
    inner_bytes = bytearray(2400 * 1800 * 3)
    for y in range(1800):
        gy = (y * 200) // 1800 + 25
        row_off = y * 2400 * 3
        for x in range(0, 2400, 8):
            gx = (x * 200) // 2400 + 25
            b_val = ((gx + gy) // 2) & 255
            for k in range(8):
                off = row_off + (x + k) * 3
                inner_bytes[off] = gx
                inner_bytes[off + 1] = gy
                inner_bytes[off + 2] = b_val
    inner.frombytes(bytes(inner_bytes))
    raw_img.paste(inner, (816, 612))
    orig_png = orig_dir / "s0001.png"
    raw_img.save(orig_png, format="PNG")

    rp_w, rp_h = builder.refpack_dims(w_orig, h_orig, 0.7)
    prep_w, prep_h = round(rp_w * 1.5), round(rp_h * 1.5)
    assert builder.refpack_dims(prep_w, prep_h, 0.7) == (rp_w, rp_h)
    prep_jpg = prep_dir / "s0001.jpg"
    raw_img.resize((prep_w, prep_h), Image.Resampling.LANCZOS).save(
        prep_jpg, format="JPEG", quality=92
    )

    # 1920x1080 30fps 1.5s clip -> at 24fps trim_tail snaps to 22 frames (17*1+5) at 1120x640.
    vid_w, vid_h = builder.refpack_dims(1920, 1080, 0.7, short_edge=None)
    orig_clip = orig_dir / "s0002.mp4"
    prep_clip = prep_dir / "s0002.mp4"
    subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-y",
            "-v",
            "error",
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=1920x1080:rate=30:duration=1.5",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            str(orig_clip),
        ],
        check=True,
        timeout=60,
    )
    subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-y",
            "-v",
            "error",
            "-i",
            str(orig_clip),
            "-vf",
            f"fps=24,scale={vid_w}:{vid_h}:flags=lanczos",
            "-frames:v",
            "22",
            "-an",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            "-b:v",
            "2500k",
            str(prep_clip),
        ],
        check=True,
        timeout=60,
    )

    # 96 kHz stereo WAV -> 32 kHz 16-bit stereo WAV.
    orig_wav = orig_dir / "a0001.wav"
    prep_wav = prep_dir / "a0001.wav"
    _make_wav(orig_wav, sample_rate=96000, channels=2, duration_s=2.0)
    subprocess.run(
        [
            "ffmpeg",
            "-nostdin",
            "-y",
            "-v",
            "error",
            "-i",
            str(orig_wav),
            "-ar",
            "32000",
            "-ac",
            "2",
            "-c:a",
            "pcm_s16le",
            str(prep_wav),
        ],
        check=True,
        timeout=60,
    )

    def _write_manifest(folder: Path, img_name: str) -> None:
        manifest = {
            "schema_version": 1,
            "slug": "violet",
            "name": "Violet",
            "trigger": None,
            "role": "reference",
            "concept_type": "generic",
            "description": "Equivalence check",
            "reference_megapixels": 0.7,
            "video_frame_policy": "trim tail",
            "sources": [
                {
                    "filename": img_name,
                    "kind": "image",
                    "original_name": "still.png",
                },
                {
                    "filename": "s0002.mp4",
                    "kind": "video",
                    "original_name": "clip.mp4",
                },
                {
                    "filename": "a0001.wav",
                    "kind": "audio",
                    "original_name": "voice.wav",
                },
            ],
        }
        (folder / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

    _write_manifest(orig_dir, "s0001.png")
    _write_manifest(prep_dir, "s0001.jpg")

    def _factory(*_args: Any, **_kwargs: Any) -> tuple[Any, Any]:
        return FakeVideoVAE(), WaveformAudioVAE()

    pod_receipt = builder.build_reference_asset(
        tmp_path / "pod_run", workspace=tmp_path, vae_factory=_factory, device="cpu"
    )
    srv_receipt = builder.build_reference_asset(
        tmp_path / "serverless_run", workspace=tmp_path, vae_factory=_factory, device="cpu"
    )

    assert srv_receipt["visual_tokens_refpack"] == pod_receipt["visual_tokens_refpack"]
    assert srv_receipt["audio_tokens"] == pod_receipt["audio_tokens"]
    for pod_src, srv_src in zip(pod_receipt["sources"], srv_receipt["sources"], strict=True):
        assert srv_src.get("refpack_width") == pod_src.get("refpack_width")
        assert srv_src.get("refpack_height") == pod_src.get("refpack_height")
        assert srv_src.get("refpack_frames") == pod_src.get("refpack_frames")
        assert srv_src["refpack_latent_shape"] == pod_src["refpack_latent_shape"]
        assert srv_src["tokens_refpack"] == pod_src["tokens_refpack"]

    pod_visual = load_file(str(tmp_path / "pod_run" / "output" / "refpack" / "violet.safetensors"))
    srv_visual = load_file(
        str(tmp_path / "serverless_run" / "output" / "refpack" / "violet.safetensors")
    )
    assert set(srv_visual) == set(pod_visual)
    for key in pod_visual:
        a = pod_visual[key].float().reshape(-1)
        b = srv_visual[key].float().reshape(-1)
        assert a.shape == b.shape
        cos = float(F.cosine_similarity(a.unsqueeze(0), b.unsqueeze(0)).item())
        mae = float((a - b).abs().mean().item())
        assert cos > 0.995, f"{key}: cosine similarity {cos:.5f} too low"
        assert mae < 0.03, f"{key}: MAE {mae:.5f} too high"

    pod_audio = load_file(
        str(tmp_path / "pod_run" / "output" / "refpack" / "violet-audio.safetensors")
    )
    srv_audio = load_file(
        str(tmp_path / "serverless_run" / "output" / "refpack" / "violet-audio.safetensors")
    )
    assert set(srv_audio) == set(pod_audio)
    for key in pod_audio:
        a = pod_audio[key].float().reshape(-1)
        b = srv_audio[key].float().reshape(-1)
        assert a.shape == b.shape
        cos = float(F.cosine_similarity(a.unsqueeze(0), b.unsqueeze(0)).item())
        assert cos > 0.999, f"{key}: audio cosine similarity {cos:.5f} too low"
