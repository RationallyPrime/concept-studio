"""Synthetic graphs only. The private jobs are checked by h3_workloads itself."""

import base64
import hashlib
import json
from copy import deepcopy
from pathlib import Path

import pytest

from pod.render.h3_quant import MODEL_INPUTS
from pod.render.h3_workloads import archive_take, changes, production_sequence, variants
from pod.render.tests.test_native_h3 import job as job


@pytest.fixture
def archive():
    template = (
        Path(__file__).parents[3] / "app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json"
    )
    base = json.loads(template.read_text())["base"]
    graph = {
        k: base[k] for k in ["15", "18", "27", "35", "41", "49", "50", "71", "140", "192", "300"]
    }
    graph["15"]["inputs"].update(seed=15, crf=14)
    graph["18"]["inputs"].update(
        {"aspect_ratio": "9:16", "aspect_ratio.megapixels": 0.7, "seconds": 10}
    )
    graph["27"]["inputs"].update(continuity="relay", shot_count=1, frozen_steps=-1)
    graph["35"]["inputs"].pop("trigger_words")
    graph["35"]["inputs"].update(
        style="Film.",
        soundscape="Breeze.",
        music="Quiet.",
        negative="rain",
        shots_json=json.dumps(
            [dict(text="The bell swings.\noverall_soundscape: Ring.", seed_offset=-3)]
        ),
    )
    graph["41"]["inputs"].update(MODEL_INPUTS)
    graph["50"]["inputs"]["profile.tiled_vae"] = True
    graph["71"]["inputs"].update(model=["300", 0], shots=["35", 0], frames_per_shot=124)
    graph["192"]["inputs"]["model"] = ["41", 0]
    graph["300"]["inputs"].update(feta=False, nag=False)
    return graph


def tokenizer(text, add_special_tokens):
    # No private vocabulary fixture. The real tokenizer is exercised by the preparation command.
    assert not add_special_tokens
    return {"input_ids": list(range(195))}


def test_text_relay(archive):
    state, clip = archive_take(archive, tokenizer)
    assert state.prompt == (
        "integrated_multimodal_description: Film. The bell swings.\n\n"
        "overall_soundscape: Ring.\n\nnon_diegetic_music: Quiet."
    )
    assert (
        state.normalized_references
        == state.condition_latents
        == state.audio_condition_latents
        == []
    )
    assert (state.width, state.height, state.num_frames) == (640, 1120, 243)
    assert (clip["seed"], clip["crf"], clip["source_negative"], clip["negative"]) == (
        12,
        14,
        "rain",
        "",
    )
    assert clip["tokens"] == dict(video=50400, audio=810, text=195, total=51405)
    assert (
        clip["source_profile"]["profile.tiled_vae"]
        and clip["source_timeline"]["frozen_steps"] == -1
    )
    with pytest.raises(ValueError, match="Archive mismatch"):
        archive_take(archive, lambda *a, **kw: {"input_ids": [0]})


@pytest.mark.parametrize(
    "key,name,value",
    [
        ("41", "unet_name", "fl2va.safetensors"),
        ("41", "clip_name", "other.safetensors"),
        ("192", "item_4", "refpack: x"),
        ("192", "start_frame", ["15", 0]),
        ("71", "first_frame", ["15", 0]),
        ("71", "shots", ["35", 1]),
        ("18", "options", ["27", 0]),
        ("27", "shot_count", 2),
        ("27", "frozen_steps", 4),
        ("49", "preset.scheduler", "sgm_uniform"),
        ("49", "preset.lora", "turbo"),
        ("35", "draft", ["88", 0]),
    ],
)
def test_unsupported_archive(archive, key, name, value):
    archive[key]["inputs"][name] = value
    with pytest.raises(ValueError):
        archive_take(archive, tokenizer)


def test_control_diffs(archive):
    original = deepcopy(archive)
    v4 = deepcopy(archive)
    v4["50"]["inputs"]["profile.tiled_vae"] = False
    v4["300"]["inputs"].update(nag=True, feta=True, model=["different", 0])
    v4["15"]["inputs"]["seed"] = 77
    v4["192"]["inputs"]["start_frame"] = ["88", 0]
    cases = variants(archive, v4)
    assert archive == original == cases["original"]
    assert [e["field"] for e in changes(archive, cases["euler"])] == ["profile.tiled_vae"]
    assert {e["field"] for e in changes(cases["euler"], cases["er_sde_only"])} == {
        "preset.sampler",
        "preset.scheduler",
    }
    assert {e["field"] for e in changes(cases["er_sde_only"], cases["er_sde"])} == {"nag", "feta"}
    _, clip = archive_take(cases["er_sde"], tokenizer)
    assert (clip["sampler"], clip["scheduler"], clip["negative"], clip["seed"]) == (
        "er_sde",
        "sgm_uniform",
        "rain",
        12,
    )


def test_pinned_cut_in_story_order(job, tmp_path):
    # Identity tensor layout keeps the source set at full resolution through assemble and take().
    source = tmp_path / "packs" / "first" / "pack.safetensors"
    source.parent.mkdir(parents=True)
    raw = (tmp_path / "bell.references.safetensors").read_bytes()
    source.write_bytes(raw)
    start = int.from_bytes(raw[:8], "little") + 8
    header = raw[:start]
    digest = hashlib.sha256(raw).hexdigest()
    name = f"conceptstudio/{digest}.references.safetensors"
    parts = {k: dict(key=k, digest=digest) for k in json.loads(header[8:]) if k != "__metadata__"}
    layout = dict(header=base64.b64encode(header).decode(), parts=parts)
    pin = {"sha256": digest, "bytes": len(raw)}
    assets = {name: {**pin, "layout": layout, "sources": {digest: pin}}}
    graph = {
        k: v
        for k, v in job.items()
        if k
        in {
            "15",
            "18",
            "27",
            "35",
            "41",
            "49",
            "50",
            "71",
            "140",
            "155",
            "162",
            "190",
            "192",
            "300",
        }
    }
    graph["192"]["inputs"].pop("picture_1")
    graph["192"]["inputs"]["item_1"] = "refpack: " + name
    shots = [dict(id=str(i)) for i in range(11)]
    (tmp_path / "cut.json").write_text(json.dumps(shots))
    (tmp_path / "select.json").write_text('["4"]')
    for i in range(1, 11):
        folder = tmp_path / "takes" / ("4b" if i == 4 else str(i))
        folder.mkdir(parents=True)
        graph["15"]["inputs"]["seed"] = i
        (folder / "shot.json").write_text(json.dumps(dict(seed=i + 3, frames=124)))
        (folder / "request.json").write_text(
            json.dumps(dict(input=dict(graph=graph, assets=assets)))
        )
    output = tmp_path / "sequence"
    models = {**graph["41"]["inputs"], "unet_name": "comparison.safetensors"}
    production_sequence(tmp_path, 2, models, output)
    rows = json.loads((output / "manifest.json").read_text())["shots"]
    assert [r["seed"] for r in rows] == list(range(4, 14))
    assert rows[3]["take"] == "4b"
    for row in rows:
        folder = output / f"{row['order']:02}"
        assert (folder / "original.json").read_bytes() == (
            tmp_path / "takes" / row["take"] / "request.json"
        ).read_bytes()
        assert json.loads((folder / "request.json").read_text())["input"]["assets"] == assets
        assert [c["field"] for c in row["changes"]] == ["unet_name"]
    source.write_bytes(raw[:-1] + bytes([raw[-1] ^ 1]))
    with pytest.raises(ValueError, match="source RefPack"):
        production_sequence(tmp_path, 2, models, tmp_path / "broken")
