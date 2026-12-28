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
    for file in files:
        target = snapshot / file
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(file.encode())
    for source, name, _ in module.ingredients_inventory("bf16") + module.pixel_upscale_inventory(
        "bf16"
    ):
        source.parent.mkdir(parents=True, exist_ok=True)
        if not source.exists():
            source.write_bytes(name.encode())
    small = tmp_path / "weights.txt"
    small.write_text(rows)
    monkeypatch.setattr(module, "WEIGHTS", small)
    monkeypatch.delenv("RENDER_INGREDIENTS_REVISION", raising=False)
    monkeypatch.delenv("RENDER_PIXEL_UPSCALE_REVISION", raising=False)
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


def test_wrong_revision_and_empty_weight_do_not_start_comfy(ltx, job, monkeypatch):
    snapshot, files = ltx.inventory()
    monkeypatch.setenv("RENDER_REVISION", "0" * 40)
    with pytest.raises(ValueError, match="revision"):
        list(ltx.handler(job))
    monkeypatch.delenv("RENDER_REVISION")
    (snapshot / next(iter(files))).write_bytes(b"")
    with pytest.raises(ValueError, match="incomplete"):
        list(ltx.handler(job))


@pytest.mark.parametrize(
    "options",
    [
        {},
        {"draft": True},
        {"ingredients": "bf16"},
        {"ingredients": "int8"},
        {"pixel_upscale": "int8"},
        {"pixel_upscale": "bf16"},
    ],
)
def test_pinned_models_are_linked_without_reading_weight_bytes(ltx, tmp_path, monkeypatch, options):
    original = Path.open

    def metadata_only(path, *args, **kwargs):
        if path.suffix == ".safetensors":
            pytest.fail(f"Staging opened {path.name} before the model loader")
        return original(path, *args, **kwargs)

    monkeypatch.setattr(Path, "open", metadata_only)
    for take in ("cold", "repeat"):
        root = tmp_path / take
        ltx.link_weights(root, **options)
        linked = list((root / "models").rglob("*.safetensors"))
        assert len(linked) == (4 if options.get("draft") else 5)
        assert all(path.is_symlink() and path.is_file() for path in linked)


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


def key_job(ltx, job, paired):
    payload = job["input"]
    source = payload["graph"]
    graph = ltx.recipe(2 if paired else 1)
    for node in ("prompt", "video", "audio", "noise", "71"):
        graph[node] = source[node]
    for key in ("88", "90") if paired else ("88",):
        data = b"\x89PNG\r\n\x1a\n" + key.encode()
        digest = hashlib.sha256(data).hexdigest()
        payload["assets"][key] = {"sha256": digest, "data": base64.b64encode(data).decode()}
        graph[key]["inputs"]["image"] = digest + ".png"
    if paired:
        for axis in ("width", "height"):
            graph["video"]["inputs"][axis] *= 2
            for node in ("resizeFirst", "resizeLast"):
                graph[node]["inputs"]["resize_type." + axis] = graph["video"]["inputs"][axis]
    payload["graph"] = graph
    return payload


@pytest.mark.parametrize("paired", [False, True])
def test_key_worker_stages_each_named_key_and_returns_one_full_size_movie(
    ltx, job, paired, monkeypatch
):
    payload = key_job(ltx, job, paired)
    encoded = b"synthetic LTX clip"
    roots = []

    def render(graph, root, **kwargs):
        roots.append(root)
        assert ("upscale" in graph) == (not paired)
        assert graph["av"]["inputs"]["video_latent"] == (
            ["lastGuide", 2] if paired else ["firstInPlace", 0]
        )
        for node, asset in payload["assets"].items():
            target = root / "input" / graph[node]["inputs"]["image"]
            assert target.read_bytes() == base64.b64decode(asset["data"])
        path = root / "output" / (graph["71"]["inputs"]["filename_prefix"] + "_001_.mp4")
        path.parent.mkdir(parents=True)
        path.write_bytes(encoded)
        return path.resolve()

    def probe(*args, **kwargs):
        return SimpleNamespace(
            stdout=json.dumps(
                {
                    "streams": [
                        {
                            "codec_type": "video",
                            "width": 512,
                            "height": 960,
                            "nb_frames": "121",
                            "avg_frame_rate": "24/1",
                        },
                        {"codec_type": "audio", "duration": "5.01"},
                    ]
                }
            )
        )

    monkeypatch.setattr(ltx.worker, "render", render)
    monkeypatch.setattr(ltx.subprocess, "run", probe)
    for _ in range(2):
        receipt = list(ltx.handler(job))[-2]
        assert "warning" not in receipt
        assert receipt["files"][0]["sha256"] == hashlib.sha256(encoded).hexdigest()
        assert not roots[-1].exists()


@pytest.mark.parametrize(
    "change", ["last_only", "swapped", "changed", "resize", "node", "url", "canvas"]
)
def test_key_validation_precedes_weight_loading(ltx, job, change, monkeypatch):
    payload = key_job(ltx, job, True)
    keys, graph = payload["assets"], payload["graph"]
    if change == "last_only":
        del keys["88"]
    elif change == "swapped":
        keys["88"], keys["90"] = keys["90"], keys["88"]
    elif change == "changed":
        keys["90"]["sha256"] = "a" * 64
    elif change == "resize":
        graph["resizeFirst"]["inputs"]["resize_type.width"] += 32
    elif change == "node":
        graph["extra"] = {"class_type": "LoadImage"}
    elif change == "url":
        keys["88"]["url"] = "https://example.invalid"
    else:
        graph["video"]["inputs"]["width"] = 513
    monkeypatch.setattr(ltx, "link_weights", lambda *args: pytest.fail("started staging"))
    with pytest.raises(ValueError):
        next(ltx.handler(job))


def with_identity(payload, data, strength):
    digest = hashlib.sha256(data).hexdigest()
    payload["adapter"] = {
        "url": f"https://huggingface.co/artist/ltx/resolve/{'c' * 40}/identity.safetensors",
        "sha256": digest,
        "bytes": len(data),
    }
    graph = payload["graph"]
    graph["adapter0"] = {
        "class_type": "LoraLoaderModelOnly",
        "inputs": {
            "model": ["model", 0],
            "lora_name": f"conceptstudio/{digest}.safetensors",
            "strength_model": strength,
        },
    }
    graph["guider"]["inputs"]["model"] = ["adapter0", 0]


@pytest.mark.parametrize("count", [0, 1, 2])
def test_pinned_identity_reaches_the_one_model_loader(ltx, job, monkeypatch, count):
    data = b"pinned identity bytes"
    payload = key_job(ltx, job, count == 2) if count else job["input"]
    with_identity(payload, data, 0.75)
    reads = []

    def fetch(asset, path):
        assert asset == payload["adapter"]
        path.write_bytes(data)
        reads.append(path)

    def render(graph, root, **kwargs):
        assert graph["guider"]["inputs"]["model"] == ["adapter0", 0]
        assert [k for k, v in graph.items() if v["class_type"] == "LoraLoaderModelOnly"] == [
            "adapter0"
        ]
        fields = graph["adapter0"]["inputs"]
        target = root / "models/loras" / fields["lora_name"]
        assert target == reads[-1] and target.read_bytes() == data
        assert fields["strength_model"] == 0.75
        path = root / "output" / (graph["71"]["inputs"]["filename_prefix"] + "_001_.mp4")
        path.parent.mkdir(parents=True)
        path.write_bytes(b"studio")
        return path.resolve()

    monkeypatch.setattr(ltx.worker, "fetch", fetch)
    monkeypatch.setattr(ltx.worker, "render", render)
    monkeypatch.setattr(ltx, "probe_movie", lambda *args: None)
    for _ in range(2):
        events = list(ltx.handler({"input": payload}))
        assert any(event.get("files") for event in events)
    assert len(reads) == 2 and reads[0] != reads[1]


@pytest.mark.parametrize(
    "fault", ["digest", "branch", "wrong_model", "twice", "negative", "inline"]
)
def test_adapter_refusals_before_comfy(ltx, job, monkeypatch, fault):
    payload = job["input"]
    with_identity(payload, b"expected", 1)
    graph = payload["graph"]
    if fault == "branch":
        payload["adapter"]["url"] = payload["adapter"]["url"].replace("c" * 40, "main")
    if fault == "wrong_model":
        graph["guider"]["inputs"]["model"] = ["model", 0]
    if fault == "twice":
        graph["adapter1"] = graph["adapter0"]
    if fault == "negative":
        graph["adapter0"]["inputs"]["strength_model"] = -0.5
    if fault == "inline":
        payload["adapter"]["data"] = ""
    monkeypatch.setattr(ltx.worker, "fetch", lambda asset, target: target.write_bytes(b"modified"))
    monkeypatch.setattr(ltx.worker, "render", lambda *args, **kwargs: pytest.fail("started Comfy"))
    with pytest.raises(ValueError):
        list(ltx.handler(job))


def ingredients_job(ltx, job, *, backbone="bf16", frames=121, width=1024, height=576, strength=1.0):
    sheet = b"\x89PNG\r\n\x1a\napproved-cast-world-sheet"
    digest = hashlib.sha256(sheet).hexdigest()
    graph = ltx.ingredients_recipe(backbone)
    graph["video"]["inputs"].update(width=width, height=height, length=frames)
    graph["audio"]["inputs"]["frames_number"] = frames
    graph["sheetRepeat"]["inputs"]["amount"] = frames
    graph["portrait"]["inputs"]["image"] = digest + ".png"
    graph["ic"]["inputs"]["strength_model"] = strength
    graph["baseReference"]["inputs"]["strength"] = strength
    graph["prompt"]["inputs"]["text"] = (
        "Reference sheet: Left panel shows Hero in charcoal coat; right panel shows stone courtyard.\n"
        "Generated video: Hero crosses the courtyard in steady rain as footsteps echo."
    )
    graph["noise"]["inputs"]["noise_seed"] = 42
    graph["71"]["inputs"]["filename_prefix"] = job["input"]["graph"]["71"]["inputs"][
        "filename_prefix"
    ]
    return {
        "input": {
            "graph": graph,
            "assets": {"portrait": {"sha256": digest, "data": base64.b64encode(sheet).decode()}},
        }
    }


@pytest.mark.parametrize("backbone", ["bf16", "int8"])
def test_f08_ingredients_links_requested_backbone_and_adapter_without_substitution(
    ltx, job, monkeypatch, backbone
):
    request = ingredients_job(ltx, job, backbone=backbone)
    graph = request["input"]["graph"]
    encoded = b"synthetic ingredients movie" * 30
    roots = []
    comfy_calls = []
    expected_transformer, expected_encoder = ltx.INGREDIENTS_BACKBONES[backbone]

    @contextmanager
    def comfy(root, **options):
        comfy_calls.append(options)
        assert options == {"refinement": False, "ltx_ic": True}
        linked = sorted(str(p.relative_to(root / "models")) for p in root.rglob("*.safetensors"))
        assert linked == sorted(
            [
                "diffusion_models/" + expected_transformer,
                "loras/ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors",
                "text_encoders/" + expected_encoder,
                "vae/ltx-2.5-audio-vae-bf16.safetensors",
                "vae/ltx-2.5-video-vae-bf16.safetensors",
            ]
        )
        sheet_file = root / "input" / graph["portrait"]["inputs"]["image"]
        assert sheet_file.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
        roots.append(root)
        yield SimpleNamespace(poll=lambda: None)

    def api(route, body=None):
        if route == "/prompt":
            assert body == {"prompt": graph}
            return {"prompt_id": "ing"}
        assert route == "/history/ing"
        path = roots[-1] / "output" / (graph["71"]["inputs"]["filename_prefix"] + "_00001_.mp4")
        path.parent.mkdir(parents=True)
        path.write_bytes(encoded)
        return {
            "ing": {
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

    def probe(args, **kwargs):
        return SimpleNamespace(
            stdout=json.dumps(
                {
                    "streams": [
                        {
                            "codec_type": "video",
                            "avg_frame_rate": "24/1",
                            "nb_frames": "121",
                            "width": 1024,
                            "height": 576,
                        },
                        {"codec_type": "audio", "duration": "5.01"},
                    ]
                }
            )
        )

    monkeypatch.setattr(ltx.worker, "comfy", comfy)
    monkeypatch.setattr(ltx.worker, "api", api)
    monkeypatch.setattr(ltx.subprocess, "run", probe)

    events = list(ltx.handler(request))
    assert comfy_calls == [{"refinement": False, "ltx_ic": True}]
    assert [event["phase"] for event in events[:2]] == ["staging", "rendering"]
    assert "warning" not in events[-2]
    assert events[-2]["files"][0]["sha256"] == hashlib.sha256(encoded).hexdigest()
    assert not roots[-1].exists()


@pytest.mark.parametrize(
    "fault",
    [
        "mixed_int8_unet",
        "mixed_int8_encoder",
        "unknown_unet",
        "adapter_23",
        "model_only_lora",
        "short_frames",
        "repeat_mismatch",
        "strength_mismatch",
        "downscale_2",
        "bad_prompt",
        "extra_adapter",
        "corrupt_sheet",
        "wrong_ingredients_rev",
        "missing_bf16_weight",
        "missing_int8_weight",
    ],
)
def test_f08_ingredients_refusals_fail_before_comfy(ltx, job, monkeypatch, fault):
    request = ingredients_job(
        ltx, job, backbone="int8" if fault == "missing_int8_weight" else "bf16"
    )
    payload = request["input"]
    graph = payload["graph"]
    if fault == "mixed_int8_unet":
        graph["model"]["inputs"]["unet_name"] = (
            "ltx-2.5-22b-distilled-transformer-comfy-int8-convrot.safetensors"
        )
    elif fault == "mixed_int8_encoder":
        graph["encoder"]["inputs"]["clip_name"] = (
            "gemma4-12b-with-proj-ltx-2.5-comfy-int8-convrot.safetensors"
        )
    elif fault == "unknown_unet":
        graph["model"]["inputs"]["unet_name"] = "ltx-2.5-22b-dev-transformer-bf16.safetensors"
    elif fault == "adapter_23":
        graph["ic"]["inputs"]["lora_name"] = "ltx-2.3-22b-ic-lora-ingredients.safetensors"
    elif fault == "model_only_lora":
        graph["ic"]["class_type"] = "LoraLoaderModelOnly"
    elif fault == "short_frames":
        graph["video"]["inputs"]["length"] = 97
        graph["audio"]["inputs"]["frames_number"] = 97
        graph["sheetRepeat"]["inputs"]["amount"] = 97
    elif fault == "repeat_mismatch":
        graph["sheetRepeat"]["inputs"]["amount"] = 129
    elif fault == "strength_mismatch":
        graph["baseReference"]["inputs"]["strength"] = 0.5
    elif fault == "downscale_2":
        graph["baseReference"]["inputs"]["latent_downscale_factor"] = 2.0
    elif fault == "bad_prompt":
        graph["prompt"]["inputs"]["text"] = "No reference sheet heading here."
    elif fault == "extra_adapter":
        payload["adapter"] = {
            "url": "https://huggingface.co/a/b/resolve/" + "a" * 40 + "/x.safetensors",
            "sha256": "a" * 64,
            "bytes": 10,
        }
    elif fault == "corrupt_sheet":
        payload["assets"]["portrait"]["sha256"] = "0" * 64
    elif fault == "wrong_ingredients_rev":
        monkeypatch.setenv("RENDER_INGREDIENTS_REVISION", "0" * 40)
    elif fault == "missing_bf16_weight":
        for source, name, _ in ltx.ingredients_inventory("bf16"):
            if name.endswith("ltx-2.5-22b-distilled-transformer-bf16.safetensors"):
                source.unlink()
    elif fault == "missing_int8_weight":
        for source, name, _ in ltx.ingredients_inventory("int8"):
            if name.endswith("ltx-2.5-22b-distilled-transformer-comfy-int8-convrot.safetensors"):
                source.unlink()
    monkeypatch.setattr(ltx.worker, "render", lambda *args, **kwargs: pytest.fail("started Comfy"))
    with pytest.raises(ValueError):
        list(ltx.handler(request))


def draft_job(ltx, job, *, keys=0, width=512, height=288, frames=121):
    payload = {"graph": ltx.draft_recipe(keys), "assets": {}}
    graph = payload["graph"]
    graph["video"]["inputs"].update(width=width, height=height, length=frames)
    graph["audio"]["inputs"]["frames_number"] = frames
    graph["prompt"]["inputs"]["text"] = "A blue mug slides gently across the wooden table."
    graph["noise"]["inputs"]["noise_seed"] = 42
    graph["71"]["inputs"]["filename_prefix"] = job["input"]["graph"]["71"]["inputs"][
        "filename_prefix"
    ]
    if keys == 1:
        data = b"\x89PNG\r\n\x1a\nfirst-draft-key"
        digest = hashlib.sha256(data).hexdigest()
        payload["assets"]["88"] = {"sha256": digest, "data": base64.b64encode(data).decode()}
        graph["88"]["inputs"]["image"] = digest + ".png"
    return {"input": payload}


def pixel_upscale_job(
    ltx,
    job,
    *,
    backbone="int8",
    reuses_original_audio=True,
    inline=True,
    ext="mp4",
    width=1024,
    height=576,
    frames=121,
):
    movie = b"\x00\x00\x00\x18ftypmp42decoded-draft-source-bytes"
    digest = hashlib.sha256(movie).hexdigest()
    filename = f"{digest}.{ext}"
    graph = ltx.pixel_upscale_recipe(backbone, reuses_original_audio=reuses_original_audio)
    graph["video"]["inputs"].update(width=width, height=height, length=frames)
    graph["audio"]["inputs"]["frames_number"] = frames
    graph["source"]["inputs"]["file"] = filename
    graph["prompt"]["inputs"]["text"] = "The patterned fabric moves gently under soft window light."
    graph["noise"]["inputs"]["noise_seed"] = 117
    graph["71"]["inputs"]["filename_prefix"] = job["input"]["graph"]["71"]["inputs"][
        "filename_prefix"
    ]
    if inline:
        asset = {"sha256": digest, "data": base64.b64encode(movie).decode(), "bytes": len(movie)}
    else:
        asset = {
            "sha256": digest,
            "bytes": len(movie),
            "url": f"https://huggingface.co/datasets/owner/conceptstudio-takes/resolve/{'b' * 40}/{filename}",
        }
    return {"input": {"graph": graph, "assets": {"source": asset}}}, movie


@pytest.mark.parametrize("keys", [0, 1])
@pytest.mark.parametrize("with_adapter", [False, True])
def test_f26_single_stage_draft_links_four_weights_without_ic_pack_or_upscaler(
    ltx, job, monkeypatch, keys, with_adapter
):
    request = draft_job(ltx, job, keys=keys)
    payload = request["input"]
    adapter_bytes = b"draft-identity-adapter"
    if with_adapter:
        with_identity(payload, adapter_bytes, 0.8)
    graph = payload["graph"]
    assert "upscale" not in graph and "refine" not in graph and "upscaler" not in graph
    encoded = b"synthetic single-stage draft" * 20
    roots = []
    comfy_calls = []

    @contextmanager
    def comfy(root, **options):
        comfy_calls.append(options)
        assert options == {"refinement": False}
        linked = sorted(str(p.relative_to(root / "models")) for p in root.rglob("*.safetensors"))
        expected_linked = [
            "diffusion_models/ltx-2.5-22b-distilled-transformer-comfy-int8-convrot.safetensors",
            "text_encoders/gemma4-12b-with-proj-ltx-2.5-comfy-int8-convrot.safetensors",
            "vae/ltx-2.5-audio-vae-bf16.safetensors",
            "vae/ltx-2.5-video-vae-bf16.safetensors",
        ]
        if with_adapter:
            expected_linked.append(f"loras/{graph['adapter0']['inputs']['lora_name']}")
        assert linked == sorted(expected_linked)
        if keys == 1:
            assert (root / "input" / graph["88"]["inputs"]["image"]).is_file()
        roots.append(root)
        yield SimpleNamespace(poll=lambda: None)

    def api(route, body=None):
        if route == "/prompt":
            assert body == {"prompt": graph}
            return {"prompt_id": "draft"}
        assert route == "/history/draft"
        path = roots[-1] / "output" / (graph["71"]["inputs"]["filename_prefix"] + "_00001_.mp4")
        path.parent.mkdir(parents=True)
        path.write_bytes(encoded)
        return {
            "draft": {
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

    def probe(args, **kwargs):
        return SimpleNamespace(
            stdout=json.dumps(
                {
                    "streams": [
                        {
                            "codec_type": "video",
                            "avg_frame_rate": "24/1",
                            "nb_frames": "121",
                            "width": 512,
                            "height": 288,
                        },
                        {"codec_type": "audio", "duration": "5.01"},
                    ]
                }
            )
        )

    monkeypatch.setattr(
        ltx.worker, "fetch", lambda asset, target: target.write_bytes(adapter_bytes)
    )
    monkeypatch.setattr(ltx.worker, "comfy", comfy)
    monkeypatch.setattr(ltx.worker, "api", api)
    monkeypatch.setattr(ltx.subprocess, "run", probe)
    events = list(ltx.handler(request))
    assert comfy_calls == [{"refinement": False}]
    assert "warning" not in events[-2]
    assert events[-2]["files"][0]["sha256"] == hashlib.sha256(encoded).hexdigest()
    assert not roots[-1].exists()


def test_f26_single_stage_draft_refuses_last_key_or_injected_upscaler(ltx, job, monkeypatch):
    request = draft_job(ltx, job, keys=1)
    payload = request["input"]
    last = b"\x89PNG\r\n\x1a\nlast-frame"
    payload["assets"]["90"] = {
        "sha256": hashlib.sha256(last).hexdigest(),
        "data": base64.b64encode(last).decode(),
    }
    monkeypatch.setattr(ltx.worker, "render", lambda *a, **k: pytest.fail("started Comfy"))
    with pytest.raises(ValueError, match="last keyframe"):
        list(ltx.handler(request))

    injected = draft_job(ltx, job, keys=0)
    injected["input"]["graph"]["upscale"] = {"class_type": "LTXVLatentUpsampler", "inputs": {}}
    with pytest.raises(ValueError):
        list(ltx.handler(injected))


@pytest.mark.parametrize("backbone", ["int8", "bf16"])
@pytest.mark.parametrize("reuses_audio", [True, False])
@pytest.mark.parametrize("inline", [True, False])
def test_f26_pixel_upscale_links_exact_backbone_adapter_and_verifies_source_and_audio(
    ltx, job, monkeypatch, backbone, reuses_audio, inline
):
    request, source_movie = pixel_upscale_job(
        ltx,
        job,
        backbone=backbone,
        reuses_original_audio=reuses_audio,
        inline=inline,
        ext="mp4" if inline else "mov",
    )
    graph = request["input"]["graph"]
    encoded = b"synthetic pixel 2x movie" * 25
    roots = []
    comfy_calls = []
    fetched = []
    expected_transformer, expected_encoder = ltx.INGREDIENTS_BACKBONES[backbone]

    def fetch(asset, target):
        fetched.append(asset["url"])
        target.write_bytes(source_movie)

    @contextmanager
    def comfy(root, **options):
        comfy_calls.append(options)
        assert options == {"refinement": False, "ltx_ic": True}
        linked = sorted(str(p.relative_to(root / "models")) for p in root.rglob("*.safetensors"))
        assert linked == sorted(
            [
                "diffusion_models/" + expected_transformer,
                "loras/ltx-2.5-22b-ic-lora-pixel-spatial-upscaler-x2-1.0.safetensors",
                "text_encoders/" + expected_encoder,
                "vae/ltx-2.5-audio-vae-bf16.safetensors",
                "vae/ltx-2.5-video-vae-bf16.safetensors",
            ]
        )
        staged_source = root / "input" / graph["source"]["inputs"]["file"]
        assert staged_source.read_bytes() == source_movie
        roots.append(root)
        yield SimpleNamespace(poll=lambda: None)

    def api(route, body=None):
        if route == "/prompt":
            assert body == {"prompt": graph}
            return {"prompt_id": "pixel2x"}
        assert route == "/history/pixel2x"
        path = roots[-1] / "output" / (graph["71"]["inputs"]["filename_prefix"] + "_00001_.mp4")
        path.parent.mkdir(parents=True)
        path.write_bytes(encoded)
        return {
            "pixel2x": {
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

    def probe(args, **kwargs):
        is_draft = Path(args[-1]).parent.name == "input"
        streams = [
            {
                "codec_type": "video",
                "avg_frame_rate": "24/1",
                "nb_frames": "121",
                "width": 512 if is_draft else 1024,
                "height": 288 if is_draft else 576,
            }
        ]
        if reuses_audio:
            streams.append({"codec_type": "audio", "duration": "5.01"})
        return SimpleNamespace(stdout=json.dumps({"streams": streams}))

    monkeypatch.setattr(ltx.worker, "fetch", fetch)
    monkeypatch.setattr(ltx.worker, "comfy", comfy)
    monkeypatch.setattr(ltx.worker, "api", api)
    monkeypatch.setattr(ltx.subprocess, "run", probe)
    events = list(ltx.handler(request))
    assert comfy_calls == [{"refinement": False, "ltx_ic": True}]
    assert bool(fetched) == (not inline)
    assert "warning" not in events[-2]
    assert events[-2]["files"][0]["sha256"] == hashlib.sha256(encoded).hexdigest()
    assert not roots[-1].exists()


@pytest.mark.parametrize(
    "fault",
    [
        "mixed_backbone",
        "wrong_adapter",
        "downscale_1",
        "non_mod64_target",
        "extra_adapter",
        "extra_key",
        "bad_source_ext",
        "tampered_inline_digest",
        "unpinned_hub_url",
        "hub_url_query",
        "fetched_digest_mismatch",
        "wrong_pixel_rev",
        "missing_pixel_weight",
        "missing_bf16_weight",
    ],
)
def test_f26_pixel_upscale_refusals_fail_before_comfy(ltx, job, monkeypatch, fault):
    use_url = fault in {"unpinned_hub_url", "hub_url_query", "fetched_digest_mismatch"}
    backbone = "bf16" if fault == "missing_bf16_weight" else "int8"
    request, source_movie = pixel_upscale_job(ltx, job, backbone=backbone, inline=not use_url)
    payload = request["input"]
    graph = payload["graph"]
    if fault == "mixed_backbone":
        graph["model"]["inputs"]["unet_name"] = "ltx-2.5-22b-distilled-transformer-bf16.safetensors"
    elif fault == "wrong_adapter":
        graph["ic"]["inputs"]["lora_name"] = ltx.INGREDIENTS_ADAPTER
    elif fault == "downscale_1":
        graph["baseReference"]["inputs"]["latent_downscale_factor"] = 1.0
    elif fault == "non_mod64_target":
        graph["video"]["inputs"]["width"] = 1056
    elif fault == "extra_adapter":
        payload["adapter"] = {
            "url": "https://huggingface.co/a/b/resolve/" + "a" * 40 + "/x.safetensors",
            "sha256": "a" * 64,
            "bytes": 10,
        }
    elif fault == "extra_key":
        payload["assets"]["88"] = {"sha256": "a" * 64, "data": ""}
    elif fault == "bad_source_ext":
        digest = payload["assets"]["source"]["sha256"]
        graph["source"]["inputs"]["file"] = digest + ".png"
    elif fault == "tampered_inline_digest":
        payload["assets"]["source"]["sha256"] = "0" * 64
        graph["source"]["inputs"]["file"] = "0" * 64 + ".mp4"
    elif fault == "unpinned_hub_url":
        payload["assets"]["source"]["url"] = payload["assets"]["source"]["url"].replace(
            "b" * 40, "main"
        )
    elif fault == "hub_url_query":
        payload["assets"]["source"]["url"] += "?download=true"
    elif fault == "fetched_digest_mismatch":
        monkeypatch.setattr(
            ltx.worker, "fetch", lambda asset, target: target.write_bytes(source_movie + b"!")
        )
    elif fault == "wrong_pixel_rev":
        monkeypatch.setenv("RENDER_PIXEL_UPSCALE_REVISION", "0" * 40)
    elif fault == "missing_pixel_weight":
        for source, name, _ in ltx.pixel_upscale_inventory("int8"):
            if name.endswith(ltx.PIXEL_UPSCALE_ADAPTER):
                source.unlink()
    elif fault == "missing_bf16_weight":
        for source, name, _ in ltx.pixel_upscale_inventory("bf16"):
            if name.endswith("ltx-2.5-22b-distilled-transformer-bf16.safetensors"):
                source.unlink()
    monkeypatch.setattr(ltx, "probe_movie", lambda *a, **k: None)
    monkeypatch.setattr(ltx.worker, "render", lambda *args, **kwargs: pytest.fail("started Comfy"))
    with pytest.raises(ValueError):
        list(ltx.handler(request))


@pytest.mark.parametrize("frames", [265, 481, 721, 993, 480, 1001])
def test_render_lengths_share_the_shot_clock(ltx, job, frames):
    pixel, _ = pixel_upscale_job(ltx, job, frames=frames, inline=True)
    for request in (
        draft_job(ltx, job, frames=frames),
        ingredients_job(ltx, job, frames=frames),
        pixel,
    ):
        payload = request["input"]
        if frames in (480, 1001):
            with pytest.raises(ValueError, match="frame count"):
                ltx.validate(payload)
        else:
            graph = ltx.validate(payload)
            assert graph["video"]["inputs"]["length"] == frames
            assert graph["audio"]["inputs"]["frames_number"] == frames


def _ic_request(ltx, job, kind):
    if kind == "ingredients":
        request = ingredients_job(ltx, job, backbone="bf16")
        asset = {
            "url": "https://huggingface.co/Lightricks/LTX-2.5-22b-IC-LoRA-Ingredients/"
            "resolve/e7ab724d46630b9f8b974c7ed807826ab040f4e6/"
            "ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors",
            "sha256": "ff873a5beada3c579a8137c7c53343916f78bcc9a529ba910143073fe8715e95",
            "bytes": 1308787472,
        }
    else:
        request, _ = pixel_upscale_job(ltx, job, backbone="int8")
        asset = {
            "url": "https://huggingface.co/Lightricks/LTX-2.5-22b-IC-LoRA-Pixel-Spatial-Upscaler/"
            "resolve/0d85601add8298d431507144d370c9aa00ac7863/"
            "ltx-2.5-22b-ic-lora-pixel-spatial-upscaler-x2-1.0.safetensors",
            "sha256": "984851b769ea2bcb4c9e0a239a7676239e42c6a6001ddc69943b41ff0b283c1d",
            "bytes": 327322640,
        }
    request["input"]["ic_adapter"] = asset
    return request


@pytest.mark.parametrize("kind", ["ingredients", "pixel"])
def test_one_real_ltx_snapshot_and_explicit_ic_pin_reused_across_jobs(
    ltx, job, monkeypatch, tmp_path, kind
):
    request = _ic_request(ltx, job, kind)
    graph = ltx.validate(request["input"])
    asset = request["input"]["ic_adapter"]
    # RunPod mounts only the backbone repo. The exact release pins must validate above.
    # Replace only the adapter body and its digest with a tiny stand-in for offline transfer.
    snapshot, _ = ltx.inventory()
    assert snapshot.relative_to(ltx.worker.CACHE).as_posix() == (
        "models--Lightricks--LTX-2.5/snapshots/49b093a39c19169a8a81721dcc541e07e945232f"
    )
    mount = tmp_path / "mount"
    mount.mkdir()
    (mount / "models--Lightricks--LTX-2.5").symlink_to(snapshot.parents[1])
    monkeypatch.setattr(ltx.worker, "CACHE", mount)
    body = b"pinned adapter bytes"
    digest = hashlib.sha256(body).hexdigest()
    ltx.WEIGHTS.write_text(ltx.WEIGHTS.read_text().replace(asset["sha256"], digest))
    asset.update(sha256=digest, bytes=len(body))
    cache = tmp_path / "ic"
    transfers = []
    roots = []

    def fetch(pin, target):
        assert pin == asset
        transfers.append(pin)
        target.write_bytes(body)

    def render(submitted, root, **kwargs):
        assert submitted == graph
        links = list((root / "models").rglob("*.safetensors"))
        assert len(links) == 5
        assert sum(link.resolve().is_relative_to(snapshot) for link in links) == 4
        adapter = root / "models/loras" / graph["ic"]["inputs"]["lora_name"]
        assert adapter.resolve() == cache / digest
        roots.append(root)
        movie = root / "output" / (graph["71"]["inputs"]["filename_prefix"] + "_00001_.mp4")
        movie.parent.mkdir(parents=True)
        movie.write_bytes(b"movie")
        return movie.resolve()

    monkeypatch.setattr(ltx.worker, "render", render)
    monkeypatch.setattr(ltx.worker, "fetch", fetch)
    monkeypatch.setattr(ltx, "probe_movie", lambda *a, **k: None)
    original_open = Path.open

    def no_reread(path, *args, **kwargs):
        if path.suffix == ".safetensors" or path == cache / digest:
            pytest.fail("Reopened a mounted or warm model during staging")
        return original_open(path, *args, **kwargs)

    monkeypatch.setattr(Path, "open", no_reread)
    for _ in range(2):
        receipt = list(ltx.handler(request, ic_cache=cache))[-2]
        assert "warning" not in receipt
        assert receipt["files"][0]["sha256"] == hashlib.sha256(b"movie").hexdigest()
        assert not roots[-1].exists()
    assert len(transfers) == 1
    assert [path.name for path in cache.iterdir()] == [digest]


@pytest.mark.parametrize("kind", ["ingredients", "pixel"])
@pytest.mark.parametrize("fault", ["sha", "revision", "path", "other_pin", "size", "corrupt"])
def test_ic_refuses_wrong_pins_or_changed_adapter_before_comfy(
    ltx, job, monkeypatch, tmp_path, kind, fault
):
    request = _ic_request(ltx, job, kind)
    pin = request["input"]["ic_adapter"]
    if fault == "sha":
        pin["sha256"] = "0" * 64
    elif fault == "revision":
        pin["url"] = pin["url"].replace(pin["url"].split("/")[-2], "b" * 40)
    elif fault == "path":
        pin["url"] = pin["url"].replace(".safetensors", "-other.safetensors")
    elif fault == "other_pin":
        other = "pixel" if kind == "ingredients" else "ingredients"
        request["input"]["ic_adapter"] = _ic_request(ltx, job, other)["input"]["ic_adapter"]
    elif fault == "size":
        pin["bytes"] = True
    else:
        for source, name, _ in ltx.ingredients_inventory() + ltx.pixel_upscale_inventory():
            if name.startswith("loras/"):
                source.unlink()

    def fetch(asset, target):
        assert fault == "corrupt"
        target.write_bytes(b"changed adapter")

    monkeypatch.setattr(ltx.worker, "fetch", fetch)
    monkeypatch.setattr(ltx, "probe_movie", lambda *a, **k: None)
    monkeypatch.setattr(ltx.worker, "render", lambda *a, **k: pytest.fail("started Comfy"))
    cache = tmp_path / "ic"
    with pytest.raises(ValueError):
        list(ltx.handler(request, ic_cache=cache))
    assert not cache.exists() or not list(cache.iterdir())


def _dataset_file(data, ext):
    digest = hashlib.sha256(data).hexdigest()
    return {
        "url": f"https://huggingface.co/datasets/artist/inputs/resolve/{'a' * 40}/{digest}.{ext}",
        "bytes": len(data),
        "sha256": digest,
    }


@pytest.mark.parametrize("kind", ["ingredients", "keys", "draft"])
def test_pinned_pictures_use_only_frozen_graph_names(ltx, job, monkeypatch, kind):
    if kind == "ingredients":
        payload = ingredients_job(ltx, job)["input"]
    elif kind == "keys":
        payload = key_job(ltx, job, True)
    else:
        payload = draft_job(ltx, job, keys=1)["input"]
    data = {}
    for node, item in payload["assets"].items():
        picture = base64.b64decode(item["data"])
        data[item["sha256"]] = picture
        payload["assets"][node] = _dataset_file(picture, "png")

    def render(graph, root, **kwargs):
        for node, item in payload["assets"].items():
            path = root / "input" / graph[node]["inputs"]["image"]
            assert path.read_bytes() == data[item["sha256"]]
        movie = root / "output" / (graph["71"]["inputs"]["filename_prefix"] + "_001_.mp4")
        movie.parent.mkdir(parents=True)
        movie.write_bytes(b"movie")
        return movie.resolve()

    monkeypatch.setattr(
        ltx.worker, "fetch", lambda pin, path: path.write_bytes(data[pin["sha256"]])
    )
    monkeypatch.setattr(ltx.worker, "render", render)
    monkeypatch.setattr(ltx, "probe_movie", lambda *a, **k: None)
    receipt = list(ltx.handler({"input": payload}))[-2]
    assert "warning" not in receipt
    assert receipt["files"][0]["size"] == 5


@pytest.mark.parametrize("fault", ["unbound", "uncommitted", "changed", "not_png", "strength"])
def test_missing_or_mismatched_ingredients_picture_refused_before_weights(
    ltx, job, monkeypatch, fault
):
    request = ingredients_job(ltx, job, strength=1.1 if fault == "strength" else 1)
    payload = request["input"]
    data = base64.b64decode(payload["assets"]["portrait"]["data"])
    if fault == "not_png":
        data = b"changed image"
        payload["graph"]["portrait"]["inputs"]["image"] = hashlib.sha256(data).hexdigest() + ".png"
    pin = _dataset_file(data, "png")
    if fault == "unbound":
        pin["sha256"] = "0" * 64
    if fault == "uncommitted":
        pin["url"] = pin["url"].replace("a" * 40, "main")
    if fault == "changed":
        data += b"!"
    payload["assets"]["portrait"] = pin

    def fetch(asset, path):
        assert fault in {"changed", "not_png"}
        path.write_bytes(data)

    monkeypatch.setattr(ltx.worker, "fetch", fetch)
    monkeypatch.setattr(ltx, "link_weights", lambda *a, **k: pytest.fail("started staging"))
    with pytest.raises(ValueError):
        list(ltx.handler(request))


def _stack_identities(payload, bodies):
    pins = [_dataset_file(data, "safetensors") for data in bodies]
    payload["adapters"] = pins
    graph = payload["graph"]
    prior = "model"
    for index, pin in enumerate(pins):
        node = f"adapter{index}"
        graph[node] = {
            "class_type": "LoraLoaderModelOnly",
            "inputs": {
                "model": [prior, 0],
                "lora_name": f"conceptstudio/{pin['sha256']}.safetensors",
                "strength_model": 0.5 + 0.25 * index,
            },
        }
        prior = node
    graph["guider"]["inputs"]["model"] = [prior, 0]


@pytest.mark.parametrize("mode", ["draft", "two_stage", "paired"])
def test_ordered_identities_preserve_strength_and_share_one_transfer_per_digest(
    ltx, job, monkeypatch, mode
):
    payload = (
        draft_job(ltx, job, keys=1)["input"]
        if mode == "draft"
        else key_job(ltx, job, mode == "paired")
    )
    bodies = [b"local", b"imported", b"local"]
    _stack_identities(payload, bodies)
    payload["adapters"][1]["url"] = payload["adapters"][1]["url"].replace("/datasets/", "/")
    downloads = []

    def fetch(asset, target):
        body = bodies[payload["adapters"].index(asset)]
        target.write_bytes(body)
        downloads.append(body)

    def render(graph, root, **kwargs):
        assert graph["guider"]["inputs"]["model"] == ["adapter2", 0]
        assert graph["sample"]["inputs"]["guider"] == ["guider", 0]
        if mode == "two_stage":
            assert graph["refine"]["inputs"]["guider"] == ["guider", 0]
        for index, body in enumerate(bodies):
            fields = graph[f"adapter{index}"]["inputs"]
            assert fields["strength_model"] == 0.5 + index * 0.25
            assert (root / "models/loras" / fields["lora_name"]).read_bytes() == body
        movie = root / "output" / (graph["71"]["inputs"]["filename_prefix"] + "_001_.mp4")
        movie.parent.mkdir(parents=True)
        movie.write_bytes(b"movie")
        return movie.resolve()

    monkeypatch.setattr(ltx.worker, "fetch", fetch)
    monkeypatch.setattr(ltx.worker, "render", render)
    monkeypatch.setattr(ltx, "probe_movie", lambda *a, **k: None)
    assert "warning" not in list(ltx.handler({"input": payload}))[-2]
    assert downloads == bodies[:2]


@pytest.mark.parametrize("fault", ["reordered", "disconnected", "both", "empty", "over", "file"])
def test_identity_chain_is_bound_to_graph_before_staging(ltx, job, fault):
    payload = job["input"]
    _stack_identities(payload, [b"first", b"last"])
    if fault == "reordered":
        payload["adapters"].reverse()
    elif fault == "disconnected":
        payload["graph"]["adapter1"]["inputs"]["model"] = ["model", 0]
    elif fault == "both":
        payload["adapter"] = payload["adapters"][0]
    elif fault == "empty":
        payload["adapters"] = []
    elif fault == "over":
        payload["graph"]["adapter1"]["inputs"]["strength_model"] = 101
    elif fault == "file":
        payload["adapters"][0]["url"] += ".png"
    with pytest.raises(ValueError):
        next(ltx.handler(job))


@pytest.mark.parametrize("fault", ["none", "size", "audio", "frames", "wrong_output"])
def test_pixel_source_and_delivery_against_studio_fixtures(ltx, job, monkeypatch, fault):
    import shutil

    if not shutil.which("ffprobe"):
        pytest.skip("ffprobe is required for the real Studio movie fixtures")
    folder = ROOT / "app/Tests/Fixtures/Production"
    source = (folder / "clip-121.mp4").read_bytes()
    promoted = (folder / "clip-121-2x.mp4").read_bytes()
    request, _ = pixel_upscale_job(
        ltx,
        job,
        reuses_original_audio=fault != "audio",
        width=960 if fault == "size" else 1024,
        height=1920,
        frames=129 if fault == "frames" else 121,
    )
    payload = request["input"]
    digest = hashlib.sha256(source).hexdigest()
    payload["assets"]["source"] = {"sha256": digest, "data": base64.b64encode(source).decode()}
    payload["graph"]["source"]["inputs"]["file"] = digest + ".mp4"

    def render(graph, root, **kwargs):
        assert fault in {"none", "wrong_output"}
        assert (root / "input" / (digest + ".mp4")).read_bytes() == source
        movie = root / "output" / (graph["71"]["inputs"]["filename_prefix"] + "_001_.mp4")
        movie.parent.mkdir(parents=True)
        movie.write_bytes(source if fault == "wrong_output" else promoted)
        return movie.resolve()

    monkeypatch.setattr(ltx.worker, "render", render)
    if fault in {"none", "wrong_output"}:
        events = list(ltx.handler(request))
        delivered = b"".join(base64.b64decode(item["data"]) for item in events if "chunk" in item)
        assert delivered == (source if fault == "wrong_output" else promoted)
        assert ("warning" in events[-2]) == (fault == "wrong_output")
        assert hashlib.sha256(delivered).hexdigest() == events[-2]["files"][0]["sha256"]
    else:
        with pytest.raises(ValueError, match="source does not match"):
            list(ltx.handler(request))
