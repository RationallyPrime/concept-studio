"""Cockpit asset text, native numbering, and the raw reference prompt path."""

import importlib.util
import json
import sys
import types
from unittest import mock

import pytest
import torch
from safetensors.torch import save_file
from test_cockpit_lazy_model import load_cockpit
from test_writer_skill import PACK, load_writer

SECTIONS = (
    "subject_definitions:\n<Picture 1> shows the flight leathers.\n\n"
    "summary:\nXaden crosses the riverbank in <Picture 1>.\n\n"
    "retention_analysis:\n<Picture 1>: retain the stitched panels as Xaden moves."
)


@pytest.fixture
def refs(monkeypatch, tmp_path):
    nodes = types.SimpleNamespace(NODE_CLASS_MAPPINGS={})
    monkeypatch.setitem(sys.modules, "nodes", nodes)
    monkeypatch.setitem(sys.modules, "folder_paths", types.SimpleNamespace(models_dir=tmp_path))
    (tmp_path / "refpacks/references").mkdir(parents=True)

    def load_module(name, path):
        spec = importlib.util.spec_from_file_location(name, path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    module = load_module("reference_station", PACK / "references.py")
    forge = PACK.parent / "ComfyUI-H3Forge" / "h3forge"
    native = load_module("refpack_set", forge / "refpack_set.py")
    refpacks = types.ModuleType("forge.refpacks")
    refpacks.refpack_set = native
    nodes.NODE_CLASS_MAPPINGS["H3ForgeRefPackPipePrompt"] = type(
        "Pipe", (), {"__module__": "forge.nodes"}
    )
    monkeypatch.setitem(sys.modules, "forge.refpacks", refpacks)
    group = {
        "role": "outfit",
        "role_id": 1,
        "name": "Xaden flight leathers",
        "entries": [{"kind": "image", "latent_key": "latent", "vision_key": "vision"}] * 2,
    }
    manifest = {"format": "bexplains.references", "version": 1, "references": {"groups": [group]}}
    save_file(
        {"latent": torch.ones(1, 24, 1, 2, 2), "vision": torch.zeros(1, 8, 8, 3)},
        tmp_path / "refpacks/references/leathers.references.safetensors",
        metadata={"bexplains_references": json.dumps(manifest)},
    )
    return module


def test_lists_picks_in_display_order(refs, monkeypatch):
    def files(*args, **kwargs):
        return [
            "b.references.safetensors",
            "a.references.text.json",
            "a.references.safetensors",
        ], {}

    monkeypatch.setattr(sys.modules["folder_paths"], "recursive_search", files, raising=False)
    assert refs.list_choices() == [
        "(none)",
        "refpack: a.references.safetensors",
        "refpack: b.references.safetensors",
    ]
    with pytest.raises(ValueError, match="Unknown reference"):
        refs.parse_choice("hall")


def test_seed_sidecar_once_and_read_it_back(refs, tmp_path):
    asset = tmp_path / "refpacks/references/leathers.references.safetensors"
    original = asset.read_bytes()
    node = refs.MMH3References()
    pick = {"item_1": "refpack: leathers.references.safetensors"}
    before = node.IS_CHANGED(**pick)
    _, bundle, report = node.collect(
        "model", labels="Outfit 1: Black leather. | Keep the stitched panels.", **pick
    )["result"]
    assert "Saved text for Xaden flight leathers" in report
    assert bundle["table"][0]["description"] == "Black leather."
    assert json.loads((asset.parent / "leathers.references.text.json").read_text()) == {
        "groups": {
            "0": {"description": "Black leather.", "default_retention": "Keep the stitched panels."}
        }
    }
    assert node.IS_CHANGED(**pick) != before
    _, later, _ = node.collect(
        "model", labels="Outfit 1: This must not overwrite the sidecar.", **pick
    )["result"]
    assert later["table"] == bundle["table"]
    assert asset.read_bytes() == original


def test_pictures_follow_saved_sets_without_reencoding_them(refs, monkeypatch):
    latent = torch.zeros(1, 24, 1, 2, 2)
    picture = torch.zeros(1, 32, 32, 3)
    monkeypatch.setattr(refs, "picture_revision", lambda pictures: ["plain"])
    model, bundle, _ = refs.MMH3References().collect(
        "model",
        item_1="refpack: leathers.references.safetensors",
        item_2="refpack: leathers.references.safetensors",
        picture_1=picture,
        labels="Picture 3: Lantern.",
        start_frame="start",
    )["result"]
    assert model == "model"
    assert bundle["start_frame"] == "start"
    assert [row["labels"] for row in bundle["table"]] == [
        ["<Picture 1>", "<Picture 2>"],
        ["<Picture 3>"],
    ]
    assert [row["role"] for row in bundle["table"]] == ["outfit", "reference"]
    assert bundle["table"][1]["description"] == "Lantern."
    writer = load_writer()
    monkeypatch.setattr(writer, "to_picture", lambda image, _: image)
    pictures, text = writer.attach_pictures(1, None, None, [picture], ["Lantern"], bundle)
    assert pictures == [("<Picture 3>:", picture)]
    assert '<Picture 3> shows "Lantern"' in text
    assert "<Picture 1>" not in text
    vae = mock.Mock()
    vae.first_stage_model = type("MiniMaxH3VideoVAE", (), {})()
    vae.not_video = False
    vae.encode.return_value = latent
    monkeypatch.setitem(
        sys.modules,
        "comfy_extras.nodes_minimax_h3",
        types.SimpleNamespace(_resize=lambda value, *_: value),
    )
    chain = refs.prepare_set(bundle, vae)
    assert [row["labels"] for row in refs.reference_table(chain["groups"])] == [
        row["labels"] for row in bundle["table"]
    ]
    vae.decode.assert_not_called()
    vae.encode.assert_called_once()
    assert chain["groups"][-1]["shared_in_take"] is True


def test_references_without_picks_and_picture_gaps(refs):
    model, bundle, preview = refs.MMH3References().collect("model")["result"]
    assert (model, bundle["table"], preview) == ("model", [], "No references picked.")
    with pytest.raises(ValueError, match="without gaps"):
        refs.MMH3References().collect("model", picture_2=object())
    with pytest.raises(FileNotFoundError, match=r"missing\.references\.safetensors"):
        refs.MMH3References().collect("model", item_1="refpack: missing.references.safetensors")


TABLE = [
    {
        "alias": "Leathers",
        "role": "outfit",
        "name": "Xaden flight leathers",
        "labels": ["<Picture 1>"],
        "description": "Dark flight leathers.",
        "default_retention": "Keep the stitched panels.",
    }
]


def test_the_model_sees_no_alias_or_placeholder_name():
    picture = {
        "alias": "",
        "role": "reference",
        "name": "Picture input 1",
        "labels": ["<Picture 2>"],
    }
    rows = json.loads(load_writer().reference_message([*TABLE, picture]).split("\n", 1)[1])
    assert rows[0]["known_as"] == "Xaden flight leathers"
    assert "alias" not in rows[0] and "Leathers" not in json.dumps(rows)
    assert "known_as" not in rows[1] and "Picture input" not in json.dumps(rows)


@pytest.mark.parametrize(
    ("reply", "error"),
    [
        (SECTIONS.replace("<Picture 1>", "<Picture 7>"), "unknown reference label <Picture 7>"),
        (SECTIONS.split("retention_analysis:")[0], "needs nonempty"),
    ],
)
def test_bad_model_reply_is_refused(reply, error):
    with pytest.raises(ValueError, match=error):
        load_writer().check_reference_sections(reply, TABLE)


def test_manual_shot_keeps_dialogue_soundscape_music_and_only_substitutes_aliases(
    monkeypatch, refs
):
    writer = load_writer()
    cockpit = load_cockpit()
    draft = None
    text = (
        "Xaden wears <Leathers>.  He says: <d>[English] Take <Leathers> west | now.</d>\nHe turns."
    )
    sound, score = "River hiss and a boot scrape.", r"Low cello \ bowed close."
    boxes = cockpit.MMH3ShotPrompts().compose(
        1, "", sound, score, json.dumps([{"text": text}]), draft=draft
    )
    shots = boxes["result"][0]
    stitch = mock.Mock(return_value=SECTIONS)
    monkeypatch.setattr(writer, "stitch_references", stitch)
    bodies, sections = writer.reference_prompts_for(
        shots, shots["shots"], {"table": TABLE, "revision": ["asset"]}, "relay"
    )
    assert stitch.call_count == 1
    assert shots["shots"][0]["text"] == text
    expected = (
        "detailed_description: "
        + text.replace("<Leathers>", "<Picture 1>", 1)
        + f"\n\noverall_soundscape: {sound}\n\nnon_diegetic_music: {score}"
    )
    assert bodies == [expected]
    assert sections == [SECTIONS]
    assert stitch.call_args.args == ([expected], TABLE, ["asset"])

    # Sections written elsewhere (the app sends its own) are used as written, and no model is called.
    supplied = cockpit.MMH3ShotPrompts().compose(
        1,
        "",
        sound,
        score,
        json.dumps([{"text": text}]),
        reference_sections="  <Picture 1> is the outfit.  ",
    )["result"][0]
    stitch.reset_mock()
    assert writer.reference_prompts_for(
        supplied, supplied["shots"], {"table": TABLE, "revision": ["asset"]}, "relay"
    ) == ([expected], ["<Picture 1> is the outfit."])
    stitch.assert_not_called()

    # The caller's own <Subject N> labels pass: supplied sections are not checked against the asset table.
    subject = cockpit.MMH3ShotPrompts().compose(
        1,
        "",
        sound,
        score,
        json.dumps([{"text": "<Subject 1> wears the outfit in <Leathers>."}]),
        reference_sections="<Subject 1> is a tall man.",
    )["result"][0]
    subject_bodies, subject_sections = writer.reference_prompts_for(
        subject, subject["shots"], {"table": TABLE, "revision": ["asset"]}, "one take"
    )
    assert "<Subject 1> wears the outfit in <Picture 1>." in subject_bodies[0]
    assert subject_sections == ["<Subject 1> is a tall man."]

    encode = mock.Mock(return_value=("positive", "latent", "report"))
    monkeypatch.setattr(
        refs,
        "refpacks_module",
        lambda: types.SimpleNamespace(encode_refpack_pipe_prompt=encode),
    )
    refs.refpack_condition(
        "clip",
        "chain",
        [*bodies, "detailed_description: He leaves."],
        [5, 6],
        640,
        1120,
        260,
        sections[0],
    )
    assert encode.call_args.kwargs == {
        "segment_durations": "5,6",
        "delimiter": "|",
        "global_prompt": SECTIONS,
        "auto_outfit": False,
        "compress_motion": False,
        "allow_raw_prompt": True,
        "window_selection": None,
    }
    argument = encode.call_args.args[2]
    assert argument.split("\n|\n")[0].replace(r"\|", "|").replace(r"\\", "\\") == expected


def test_scene_writer_draft_is_reused_only_until_text_or_cast_changes(monkeypatch):
    writer = load_writer()
    cockpit = load_cockpit()
    monkeypatch.setattr(writer, "compose_prompt", cockpit.compose_prompt)
    monkeypatch.setattr(writer.telemetry, "record", mock.Mock())
    monkeypatch.setattr(writer, "WRITTEN", {})
    reply = (
        f"=== reference_sections ===\n{SECTIONS}\n=== opening ===\nNight exterior."
        "\n=== soundscape ===\nWind.\n=== music ===\nN/A"
        "\n=== shot 1 ===\nXaden wears <Picture 1>."
        "\n=== shot 2 ===\nHe steps forward."
    )
    run = mock.Mock(return_value=reply)
    monkeypatch.setattr(writer, "writer_backend", lambda *args: (run, mock.Mock()))
    cast = {"table": TABLE, "revision": ["asset"]}
    result = writer.MMH3ShotPromptWriter().write(
        "Xaden heads west.",
        2,
        6,
        "one take",
        False,
        "local",
        "none",
        1024,
        0.7,
        1,
        False,
        references=cast,
        prompt={
            "192": {
                "class_type": "MMH3References",
                "inputs": {"item_1": "refpack: leathers.references.safetensors"},
            }
        },
    )
    draft = result[-1]
    assert result[0].startswith("Night exterior.") and result[1].startswith("Night exterior.")
    assert "Dark flight leathers." in run.call_args.args[1]
    assert writer.REFERENCE_RULES in run.call_args.args[0]
    assert result[11] == ""
    assert draft["reference_blocks"]["sections"] == [SECTIONS]
    shots = cockpit.MMH3ShotPrompts().compose(1, "", "", "", "[]", draft=draft)["result"][0]
    stitch = mock.Mock(return_value=SECTIONS)
    monkeypatch.setattr(writer, "stitch_references", stitch)
    assert writer.reference_prompts_for(shots, shots["shots"], cast, "one take")[1] == [SECTIONS]
    stitch.assert_not_called()
    writer.reference_prompts_for(
        shots, shots["shots"], {**cast, "revision": ["new asset"]}, "one take"
    )
    assert stitch.call_count == 1
    shots["shots"][1]["inline_prompt"] = shots["shots"][1]["inline_prompt"].replace(
        "forward", "back"
    )
    writer.reference_prompts_for(shots, shots["shots"], cast, "one take")
    assert stitch.call_count == 2


@pytest.mark.parametrize(
    "settings",
    [
        {"backend": "OpenRouter", "openrouter_model": "example/chosen-writer"},
        # A local writer means the scene stays on this machine.
        {"backend": "local (Lilith on vLLM)", "openrouter_model": "example/unused"},
    ],
)
def test_reference_stitching_uses_the_writer_the_graph_is_set_to(monkeypatch, settings):
    writer = load_writer()
    monkeypatch.setattr(writer, "WRITTEN", {})
    backend = mock.Mock(return_value=(mock.Mock(return_value=SECTIONS), mock.Mock()))
    monkeypatch.setattr(writer, "writer_backend", backend)
    body = (
        "detailed_description: <Picture 1> walks.\n\n"
        "overall_soundscape: Wind.\n\nnon_diegetic_music: N/A"
    )
    shots = {"first_shot": 1, "shots": [{"index": 1, "inline_prompt": body}]}
    graph = {"127": {"class_type": "MMH3ShotPromptWriter", "inputs": settings}}
    cast = {"table": TABLE, "revision": ["asset"]}
    writer.reference_prompts_for(shots, shots["shots"], cast, "relay", graph)
    assert backend.call_args.args[:2] == (settings["backend"], settings["openrouter_model"])

    # Another writer is another request, not the earlier writer's reply again.
    changed = {**settings, "openrouter_model": "example/another"}
    graph["127"]["inputs"] = changed
    writer.reference_prompts_for(shots, shots["shots"], cast, "relay", graph)
    assert backend.call_count == 2
