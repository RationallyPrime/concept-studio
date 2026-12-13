"""Paired reference training: which picture is the answer and which are shown, on CPU only."""

import importlib.util
import json
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest


def load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).parents[1] / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


recipe = load("h3_recipe")
wrapper = load("launch_aitoolkit")

# Two fittings whose source pictures share file names across folders, as real shoots do.
PAIRS = [
    {
        "target": "answers/day2/front.jpg",
        "character": "people/customer/front.jpg",
        "outfit": "catalogue/suit/front.png",
    },
    {
        "target": "answers/day1/front.jpg",
        "character": "people/customer/side.jpg",
        "outfit": "catalogue/suit/front.png",
    },
]


def fitting(tmp_path, monkeypatch, *, pairs=PAIRS, roles=("character", "outfit"), **overrides):
    """A synthetic paired dataset and its validated run settings."""
    monkeypatch.setenv("PODAGENT_WORKSPACE", str(tmp_path))
    root = tmp_path / "datasets/fitting"
    for pair in pairs:
        for key, name in pair.items():
            file = root / name
            file.parent.mkdir(parents=True, exist_ok=True)
            # Each picture's bytes are its own path, so identical content is always deliberate.
            file.write_bytes(name.encode())
            if key == "target":
                file.with_suffix(".txt").write_text(f"caption for {name}")
    root.mkdir(parents=True, exist_ok=True)
    (root / "pairs.json").write_text(
        json.dumps({"version": 1, "roles": list(roles), "pairs": pairs})
    )
    run = tmp_path / "runs/new"
    run.mkdir(parents=True, exist_ok=True)
    cfg = wrapper.validate_run_config(
        {
            "run_id": "new",
            "dataset": {"path": str(root)},
            "base_model": recipe.MODEL,
            "triggers": ["NORA7"],
            "steps": 5,
            "rank": 32,
            "resolution": [768, 1024],
            **overrides,
        },
        tmp_path,
    )
    return root, run, cfg


def test_each_answer_trains_against_its_own_person_and_outfit_in_picture_order(
    tmp_path, monkeypatch
):
    root, run, cfg = fitting(tmp_path, monkeypatch)
    process = wrapper.build_native_config(cfg, run)["config"]["process"][0]

    model = process["model"]
    assert model["arch"] == "minimax_h3_ref2va"
    assert model["model_kwargs"]["partition"] == "ref2va_pruned"
    assert (
        Path(model["model_kwargs"]["dit_ref2va_pruned_path"]).name
        == Path(recipe.REFERENCE_DIT).name
    )
    assert "dit_fl2va_pruned_path" not in model["model_kwargs"]
    assert "assistant_lora_path" not in model
    assert process["train"]["batch_size"] == 1

    [row] = process["datasets"]
    targets = Path(row["folder_path"])
    people, outfits = Path(row["control_path_1"]), Path(row["control_path_2"])
    assert "control_path_3" not in row
    # The pinned loader pairs by file name: follow each alias back to the pictures it stands for.
    seen = []
    for alias in sorted(targets.glob("*.jpg")):
        [person] = people.glob(alias.stem + ".*")
        [outfit] = outfits.glob(alias.stem + ".*")
        seen.append(
            {
                "target": alias.resolve().relative_to(root).as_posix(),
                "character": person.resolve().relative_to(root).as_posix(),
                "outfit": outfit.resolve().relative_to(root).as_posix(),
            }
        )
        assert alias.with_suffix(".txt").read_text() == f"caption for {seen[-1]['target']}"
    assert sorted(seen, key=str) == sorted(PAIRS, key=str)
    # Only answers are learnt: no reference picture sits among the targets.
    assert len(list(targets.glob("*.jpg"))) == len(PAIRS) and not list(targets.glob("*.png"))

    facts = json.loads((run / "h3-inputs.json").read_text())
    assert [
        (fact["file"], [(r["picture"], r["role"], r["file"]) for r in fact["references"]])
        for fact in facts
    ] == [
        (pair["target"], [(1, "character", pair["character"]), (2, "outfit", pair["outfit"])])
        for pair in sorted(PAIRS, key=lambda pair: pair["target"])
    ]

    # A restart rebuilds the same view, so cached latents keep meaning the same pictures.
    before = {p.name: p.resolve() for p in targets.iterdir()}
    wrapper.build_native_config(cfg, run)
    assert {p.name: p.resolve() for p in targets.iterdir()} == before


def broken(change):
    pairs = json.loads(json.dumps(PAIRS))
    change(pairs)
    return pairs


@pytest.mark.parametrize(
    ("pairs", "roles", "problem"),
    [
        # The suit photograph never arrived.
        (broken(lambda p: p[0].update(outfit="catalogue/suit/missing.png")), None, "missing"),
        # The outfit slot holds nothing, the person is given twice under another name.
        (broken(lambda p: p[0].pop("outfit")), None, "exactly a target"),
        (
            broken(lambda p: p[0].update(wearer="people/customer/side.jpg")),
            None,
            "exactly a target",
        ),
        (None, ("character", "wardrobe"), "roles"),
        # The answer shown as its own reference, and the same picture filling two roles.
        (broken(lambda p: p[0].update(outfit=p[0]["target"])), None, "same picture as the target"),
        (
            broken(lambda p: p[0].update(outfit=p[0]["character"])),
            None,
            "same picture as the character",
        ),
        # One fitting's answer used as another's reference.
        (broken(lambda p: p[1].update(character=p[0]["target"])), None, "target in one pair"),
        (broken(lambda p: p.append(dict(p[0]))), None, "same target twice"),
    ],
)
def test_a_wrong_pairing_is_refused_before_training(tmp_path, monkeypatch, pairs, roles, problem):
    _, run, cfg = fitting(
        tmp_path, monkeypatch, pairs=pairs or PAIRS, roles=roles or ("character", "outfit")
    )
    if problem == "missing":
        (tmp_path / "datasets/fitting/catalogue/suit/missing.png").unlink()
    with pytest.raises(ValueError, match=problem):
        wrapper.build_native_config(cfg, run)


def test_a_renamed_copy_of_the_answer_among_its_references_is_refused(tmp_path, monkeypatch):
    root, run, cfg = fitting(tmp_path, monkeypatch)
    (root / PAIRS[0]["outfit"]).write_bytes((root / PAIRS[0]["target"]).read_bytes())
    with pytest.raises(ValueError, match="same picture as the target"):
        wrapper.build_native_config(cfg, run)


def test_one_fittings_answer_copied_in_as_anothers_reference_is_refused(tmp_path, monkeypatch):
    root, run, cfg = fitting(tmp_path, monkeypatch)
    # Same picture, another file name: paths differ, the content does not.
    (root / PAIRS[1]["character"]).write_bytes((root / PAIRS[0]["target"]).read_bytes())
    with pytest.raises(ValueError, match="target in one pair and a reference in another"):
        wrapper.build_native_config(cfg, run)


@pytest.mark.parametrize(
    ("setting", "problem"),
    [
        # Each of these rebuilds the target list by source file name and would cut every answer
        # loose from its references, or hand one person's references to a class picture.
        ({"augmentation": "horizontal"}, "augmentation"),
        ({"regularization": {"source": "generated", "set": "people"}}, "regularization"),
    ],
)
def test_steps_that_would_detach_references_are_refused(tmp_path, monkeypatch, setting, problem):
    root, run, cfg = fitting(tmp_path, monkeypatch)
    cfg.update(setting)
    with pytest.raises(ValueError, match=problem):
        wrapper.build_native_config(cfg, run)
    (root / "training_masks").mkdir()
    cfg.update(augmentation="none", regularization=None)
    with pytest.raises(ValueError, match="training masks"):
        wrapper.build_native_config(cfg, run)


def test_nothing_in_the_manifest_reaches_outside_the_dataset(tmp_path, monkeypatch):
    root, run, cfg = fitting(tmp_path, monkeypatch)
    outside = tmp_path / "elsewhere"
    outside.mkdir()
    (outside / "private.jpg").write_bytes(b"not part of this dataset")
    (outside / "private.txt").write_text("not part of this dataset")
    manifest = json.loads((root / "pairs.json").read_text())
    manifest["pairs"][0]["outfit"] = "../../elsewhere/private.jpg"
    (root / "pairs.json").write_text(json.dumps(manifest))
    with pytest.raises(ValueError, match="inside the dataset"):
        wrapper.build_native_config(cfg, run)
    manifest["pairs"][0]["outfit"] = str(outside / "private.jpg")
    (root / "pairs.json").write_text(json.dumps(manifest))
    with pytest.raises(ValueError, match="inside the dataset"):
        wrapper.build_native_config(cfg, run)
    # A caption beside the target that is really a link to a file elsewhere.
    manifest["pairs"][0]["outfit"] = PAIRS[0]["outfit"]
    (root / "pairs.json").write_text(json.dumps(manifest))
    caption = (root / PAIRS[0]["target"]).with_suffix(".txt")
    caption.unlink()
    caption.symlink_to(outside / "private.txt")
    with pytest.raises(ValueError, match="needs its saved caption"):
        wrapper.build_native_config(cfg, run)


def test_a_picture_outside_the_manifest_never_becomes_a_target(tmp_path, monkeypatch):
    root, run, cfg = fitting(tmp_path, monkeypatch)
    (root / "people/customer/extra.jpg").write_bytes(b"unlisted")
    (root / "people/customer/extra.txt").write_text("a captioned picture nobody paired")
    with pytest.raises(ValueError, match=r"extra\.jpg is not in pairs\.json"):
        wrapper.build_native_config(cfg, run)


def test_wrong_model_or_batch_is_refused(tmp_path, monkeypatch):
    _, run, cfg = fitting(tmp_path, monkeypatch, batch_size=2)
    with pytest.raises(ValueError, match="batch size 1"):
        wrapper.build_native_config(cfg, run)
    # The Ref2VA model on an ordinary dataset has no references to learn from.
    root, run, cfg = fitting(
        tmp_path, monkeypatch, extra={"model": {"model_kwargs": {"partition": "ref2va_pruned"}}}
    )
    (root / "pairs.json").unlink()
    for name in (
        "people/customer/front.jpg",
        "people/customer/side.jpg",
        "catalogue/suit/front.png",
    ):
        (root / name).with_suffix(".txt").write_text("caption")
    with pytest.raises(ValueError, match="paired dataset"):
        wrapper.build_native_config(cfg, run)


def test_a_paired_run_downloads_the_reference_transformer_only(tmp_path, monkeypatch):
    fetched = []
    monkeypatch.setitem(
        sys.modules,
        "huggingface_hub",
        SimpleNamespace(hf_hub_download=lambda **call: fetched.append(call["filename"])),
    )
    recipe.download_assets(tmp_path, partition="ref2va_pruned")
    transformers = [name for name in fetched if name.startswith("diffusion_models/")]
    assert transformers == [recipe.REFERENCE_DIT]
    assert len(fetched) == len(recipe.ASSETS)


def test_ref2va_can_cache_the_untrained_sample_row(tmp_path, monkeypatch):
    _, run, cfg = fitting(tmp_path, monkeypatch, sample_prompts=["NORA7, portrait"], sample_every=1)
    native = wrapper.build_native_config(cfg, run)["config"]["process"][0]
    assert native["model"]["arch"] == "minimax_h3_ref2va"
    assert native["train"]["skip_first_sample"] is False
    assert native["sample"]["neg"] == ""
