"""Text-only app take, miniature pinned cache, and the Comfy history/stream boundary."""

import base64
import hashlib
import importlib
import json
from contextlib import contextmanager
from pathlib import Path
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parents[3]
FIXTURE = Path(__file__).with_name("ltx-text-take.json")


@pytest.fixture
def ltx(monkeypatch, tmp_path):
    monkeypatch.syspath_prepend(str(ROOT / "pod/scripts"))
    module = importlib.import_module("ltx_serverless")
    monkeypatch.setattr(
        module, "TEMPLATE", ROOT / "app/Sources/ConceptStudio/Resources/Cockpit/ltx-clip.json"
    )
    monkeypatch.setattr(module.worker, "CACHE", tmp_path)
    monkeypatch.setenv("RENDER_TIMEOUT_SECONDS", "820")
    monkeypatch.delenv("RENDER_REVISION", raising=False)
    weights = ROOT / "pod/images/render/weights.txt"
    monkeypatch.setattr(module, "WEIGHTS", weights)
    snapshot, files = module.inventory()
    rows = weights.read_text()
    for file, digest in files.items():
        target = snapshot / file
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(file.encode())
        rows = rows.replace(digest, hashlib.sha256(file.encode()).hexdigest())
    small = tmp_path / "weights.txt"
    small.write_text(rows)
    monkeypatch.setattr(module, "WEIGHTS", small)
    return module


@pytest.fixture
def job():
    return {"input": json.loads(FIXTURE.read_text())}


def test_frozen_clip_twice_with_sound_and_one_verified_receipt(ltx, job, monkeypatch):
    graph = job["input"]["graph"]
    size = graph["video"]["inputs"]
    assert size["length"] == 121
    assert graph["movie"]["inputs"]["audio"] == ["decodeAudio", 0]
    assert graph["audio"]["inputs"]["frames_number"] == 121
    assert graph["conditioning"]["inputs"]["frame_rate"] == 24
    movie = b"synthetic movie" * 130
    roots = []

    @contextmanager
    def comfy(root, **options):
        assert not options.get("refinement")
        assert sorted(
            str(p.relative_to(root / "models")) for p in root.rglob("*.safetensors")
        ) == sorted(ltx.inventory()[1])
        roots.append(root)
        yield SimpleNamespace(poll=lambda: None)

    def api(route, body=None):
        if route == "/prompt":
            assert body == {"prompt": graph}
            return {"prompt_id": "take"}
        assert route == "/history/take"
        filename = graph["71"]["inputs"]["filename_prefix"] + "_00001_.mp4"
        path = roots[-1] / "output" / filename
        path.parent.mkdir(parents=True)
        path.write_bytes(movie)
        return {
            "take": {
                "status": {"status_str": "success"},
                "outputs": {
                    "71": {
                        "images": [
                            {"filename": path.name, "subfolder": "ConceptStudio", "type": "output"}
                        ]
                    }
                },
            }
        }

    streams = [
        {
            "codec_type": "video",
            "avg_frame_rate": "24/1",
            "nb_frames": "121",
            "width": size["width"] * 2,
            "height": size["height"] * 2,
        },
        {"codec_type": "audio", "duration": "5.01"},
    ]

    def probe(args, **kwargs):
        assert args[0] == "ffprobe"
        assert Path(args[-1]).read_bytes() == movie
        return SimpleNamespace(stdout=json.dumps({"streams": streams}))

    monkeypatch.setattr(ltx.worker, "comfy", comfy)
    monkeypatch.setattr(ltx.worker, "api", api)
    monkeypatch.setattr(ltx.worker, "CHUNK", 512)
    monkeypatch.setattr(ltx.subprocess, "run", probe)
    for _ in range(2):
        events = list(ltx.handler(job))
        assert [event["phase"] for event in events[:2]] == ["staging", "rendering"]
        assert b"".join(base64.b64decode(event["data"]) for event in events[2:-2]) == movie
        assert events[-2]["files"] == [
            {
                "path": Path(graph["71"]["inputs"]["filename_prefix"]).name + "_00001_.mp4",
                "size": len(movie),
                "sha256": hashlib.sha256(movie).hexdigest(),
            }
        ]
        assert "stats" in events[-1] and not roots[-1].exists()
    assert roots[0] != roots[1]

    receipt = events[-2]["files"]
    for frames in range(9, 258, 8):
        size["length"] = graph["audio"]["inputs"]["frames_number"] = frames
        streams[0]["nb_frames"] = str(frames)
        native = (round(frames / 24 * 25) * 4 - 3) / 100
        for seconds in (native, native + 1024 / 44100):
            streams[1]["duration"] = str(seconds)
            assert "warning" not in list(ltx.handler(job))[-2]

    def check_delivery():
        delivered = list(ltx.handler(job))
        assert b"".join(base64.b64decode(e["data"]) for e in delivered[2:-2]) == movie
        assert delivered[-2]["files"] == receipt
        assert delivered[-2]["warning"]
        assert not roots[-1].exists()

    streams[0]["nb_frames"] = "120"
    check_delivery()
    streams[0]["nb_frames"] = "257"
    streams[1]["duration"] = "0.1"
    check_delivery()
    streams.pop()
    check_delivery()

    def failed_probe(*args, **kwargs):
        raise OSError("ffprobe unavailable")

    monkeypatch.setattr(ltx.subprocess, "run", failed_probe)
    check_delivery()
    with pytest.raises(ValueError, match="filename"):
        ltx.check_movie(roots[-1].resolve() / "output" / "other.mp4", roots[-1], graph, 0)


@pytest.mark.parametrize(
    "node,key,value",
    [
        ("model", "unet_name", "../H3.safetensors"),
        ("video", "length", 120),
        ("video", "width", 511),
        ("noise", "noise_seed", True),
        ("audio", "frames_number", 120),
        ("movie", "fps", 48),
        ("71", "filename_prefix", "../../take"),
        ("prompt", "text", " "),
        ("guider", "model", ["other", 0]),
    ],
)
def test_rejects_altered_clip_before_staging(ltx, job, node, key, value):
    job["input"]["graph"][node]["inputs"][key] = value
    with pytest.raises(ValueError):
        next(ltx.handler(job))


@pytest.mark.parametrize("change", ["h3", "extra", "asset", "latent", "rewired"])
def test_no_other_recipes_or_inputs(ltx, job, change):
    payload = job["input"]
    if change == "h3":
        payload["graph"] = json.loads(ltx.TEMPLATE.with_name("fixed-graph.json").read_text())[
            "base"
        ]
    elif change == "extra":
        payload["graph"]["extra"] = {"class_type": "SaveImage", "inputs": {}}
    elif change == "asset":
        payload["assets"] = {"a.png": {}}
    elif change == "latent":
        payload["retain_latent"] = True
    else:
        payload["graph"]["71"]["class_type"] = "MMH3GenerateTakes"
    with pytest.raises(ValueError):
        next(ltx.handler(job))


def test_wrong_revision_and_corrupt_weight_do_not_start_comfy(ltx, job, monkeypatch):
    snapshot, files = ltx.inventory()
    monkeypatch.setenv("RENDER_REVISION", "0" * 40)
    with pytest.raises(ValueError, match="revision"):
        list(ltx.handler(job))
    monkeypatch.delenv("RENDER_REVISION")
    (snapshot / next(iter(files))).write_bytes(b"wrong bytes")
    with pytest.raises(ValueError, match="digest"):
        list(ltx.handler(job))


def test_startup_timeout_releases_staged_weights(ltx, job, monkeypatch):
    roots = []
    clock = SimpleNamespace(now=0, monotonic=lambda: clock.now)

    @contextmanager
    def slow(root, **kwargs):
        roots.append(root)
        clock.now += 900
        yield None

    monkeypatch.setattr(ltx, "time", clock)
    monkeypatch.setattr(ltx.worker, "time", clock)
    monkeypatch.setattr(ltx.worker, "comfy", slow)
    with pytest.raises(RuntimeError, match="Worker start"):
        list(ltx.handler(job))
    assert not roots[0].exists()


def test_preflight_rejects_weight_drift(ltx):
    table = ltx.WEIGHTS
    table.write_text(table.read_text().replace("ltx-2.5-audio-vae", "other-audio-vae"))
    with pytest.raises(ValueError, match="recipe weights"):
        ltx.inventory()


def test_late_cache_read_releases_the_directory_before_launch(ltx, job, monkeypatch):
    monkeypatch.setenv("RENDER_TIMEOUT_SECONDS", "0")
    monkeypatch.setattr(ltx.worker, "render", lambda *a, **k: pytest.fail("expired job started"))
    with pytest.raises(TimeoutError, match="staging"):
        list(ltx.handler(job))
