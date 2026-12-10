"""Cockpit asset text, native numbering, and the raw reference prompt path."""

import importlib.util
import json
import sys
import types
from unittest import mock

import pytest
from test_cockpit_lazy_model import load_cockpit
from test_writer_skill import PACK, load_writer

SECTIONS = (
    "subject_definitions:\n<Picture 1> shows the flight leathers.\n\n"
    "summary:\nXaden crosses the riverbank in <Picture 1>.\n\n"
    "retention_analysis:\n<Picture 1>: retain the stitched panels as Xaden moves."
)


def reference_layout(references):
    for kind, label in (("image", "Picture"), ("video", "Video"), ("audio", "Audio")):
        n = 0
        for gi, group in enumerate(references["groups"]):
            for ei, entry in enumerate(group["entries"]):
                if entry["kind"] == kind:
                    n += 1
                    yield gi, ei, entry, f"<{label} {n}>"


class SetLoader:
    def load(self, filename):
        return (
            {
                "groups": [
                    {
                        "role": "outfit",
                        "role_id": 1,
                        "name": "Xaden flight leathers",
                        "entries": [{"kind": "image"}, {"kind": "image"}],
                    }
                ]
            },
        )


class AddPack:
    def add(self, refpack, role, references=None, alias=""):
        groups = references["groups"] if references else []
        return ({"groups": [*groups, {**refpack, "role": role, "alias": alias}]},)


class PackLatent:
    def pack(self, latent, vision_images, kind, name):
        return (
            {"name": name, "entries": [{"kind": kind, "latent": latent, "vision": vision_images}]},
        )


class EncodeImages:
    def encode(self, vae, images, name, reference_megapixels):
        assert reference_megapixels == 0.7
        return ({"name": name, "entries": [{"kind": "image"}] * images.shape[0]},)


@pytest.fixture
def refs(monkeypatch, tmp_path):
    refmod_loader = types.ModuleType("refmod_loader")
    refmod_loader._find_mod_path = lambda name: str(tmp_path / "refmods" / name)
    refmod_loader.Loader = type("Loader", (), {"__module__": refmod_loader.__name__})
    monkeypatch.setitem(sys.modules, refmod_loader.__name__, refmod_loader)
    nodes = types.SimpleNamespace(
        NODE_CLASS_MAPPINGS={
            "BExplainsLoadRefPacksReferences": SetLoader,
            "MiniMaxH3RefModsLoader": refmod_loader.Loader,
            "BExplainsAddRefPack": AddPack,
            "BExplainsH3PackLatent": PackLatent,
            "BExplainsH3EncodeImages": EncodeImages,
        }
    )
    monkeypatch.setitem(sys.modules, "nodes", nodes)
    monkeypatch.setitem(sys.modules, "folder_paths", types.SimpleNamespace(models_dir=tmp_path))
    for subfolder in ("refpacks/references", "refmods"):
        (tmp_path / subfolder).mkdir(parents=True)
    spec = importlib.util.spec_from_file_location("reference_station", PACK / "references.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    monkeypatch.setattr(
        module,
        "refpacks_core",
        lambda: (None, types.SimpleNamespace(reference_layout=reference_layout)),
    )
    return module


def test_lists_picks_in_display_order(refs):
    assert refs.list_choices(
        ["b.references.safetensors", "a.references.safetensors"], ["hall"]
    ) == [
        "(none)",
        "refpack: a.references.safetensors",
        "refpack: b.references.safetensors",
        "refmod: hall",
    ]
    with pytest.raises(ValueError, match="Unknown reference"):
        refs.parse_choice("hall")


def test_seed_sidecar_once_and_read_it_back(refs, tmp_path):
    asset = tmp_path / "refpacks/references/leathers.references.safetensors"
    asset.write_bytes(b"unchanged")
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
    assert asset.read_bytes() == b"unchanged"


def test_mixed_table_matches_the_converted_chain(refs, monkeypatch, tmp_path):
    refmod_path = tmp_path / "refmods/oak-bank.safetensors"
    latent = mock.Mock()
    file = mock.MagicMock()
    file.__enter__.return_value = file
    file.metadata.return_value = {
        "refmod_meta": json.dumps(
            {
                "_format_version": 5,
                "kind": "bundle",
                "members": [{"kind": "image", "mode": "encode", "concept_type": "background"}] * 2,
            }
        )
    }
    file.get_tensor.return_value = latent
    monkeypatch.setitem(
        sys.modules, "safetensors", types.SimpleNamespace(safe_open=mock.Mock(return_value=file))
    )
    picture = types.SimpleNamespace(shape=(1,))
    monkeypatch.setattr(refs, "picture_revision", lambda pictures: ["plain"])
    model, bundle, report = refs.MMH3References().collect(
        "model",
        item_1="refmod: oak-bank",
        item_2="refpack: leathers.references.safetensors",
        picture_1=picture,
        labels="oak-bank: Roots over shale. | Retain the river edge.\nPicture 5: Lantern.",
        start_frame="start",
    )["result"]
    assert model == "model"
    assert bundle["start_frame"] == "start"
    assert [row["labels"] for row in bundle["table"]] == [
        ["<Picture 1>", "<Picture 2>"],
        ["<Picture 3>", "<Picture 4>"],
        ["<Picture 5>"],
    ]
    assert [row["role"] for row in bundle["table"]] == ["outfit", "location", "reference"]
    assert bundle["table"][2]["description"] == "Lantern."
    assert "Saved text for oak-bank" in report
    assert refs.read_text(refmod_path) == {
        "description": "Roots over shale.",
        "default_retention": "Retain the river edge.",
    }
    vae = mock.Mock()
    vae.decode.return_value = mock.MagicMock(ndim=4)
    chain = refs.prepare_set(bundle, vae)
    assert [row["labels"] for row in refs.reference_table(chain["groups"])] == [
        row["labels"] for row in bundle["table"]
    ]
    assert file.get_tensor.call_args_list == [mock.call("ref_0"), mock.call("ref_1")]
    assert vae.decode.call_count == 2


def test_references_without_picks_and_picture_gaps(refs):
    model, bundle, preview = refs.MMH3References().collect("model")["result"]
    assert (model, bundle["table"], preview) == ("model", [], "No references picked.")
    with pytest.raises(ValueError, match="without gaps"):
        refs.MMH3References().collect("model", picture_2=object())
    refs.nodes.NODE_CLASS_MAPPINGS.clear()
    with pytest.raises(RuntimeError, match="ComfyUI-RefPacks"):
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
        "refpacks_core",
        lambda: (types.SimpleNamespace(encode_refpack_pipe_prompt=encode), None),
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
        prompt={"192": {"class_type": "MMH3References", "inputs": {"item_1": "refmod: oak-bank"}}},
    )
    draft = result[-1]
    assert result[0].startswith("Night exterior.") and result[1].startswith("Night exterior.")
    assert "Dark flight leathers." in run.call_args.args[1]
    assert writer.REFMODS not in run.call_args.args[0]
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


def test_a_legacy_writer_draft_keeps_its_sections_and_a_modern_one_does_not():
    compose = load_cockpit().MMH3ShotPrompts().compose
    legacy = {
        "id": "d1",
        "shots": ["<Subject 1> walks."],
        "reference_sections": " <Subject 1> is a man. ",
    }
    shots = compose(1, "", "", "", "[]", draft=legacy)["result"][0]
    assert shots["reference_sections"] == "<Subject 1> is a man."
    modern = {**legacy, "reference_blocks": {"sections": ["x"]}}
    assert compose(1, "", "", "", "[]", draft=modern)["result"][0]["reference_sections"] == ""
    explicit = compose(1, "", "", "", "[]", draft=legacy, reference_sections="Mine.")["result"][0]
    assert explicit["reference_sections"] == "Mine."
