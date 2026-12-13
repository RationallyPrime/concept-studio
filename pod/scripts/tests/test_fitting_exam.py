"""The fitting-room exam on synthetic names: what it plans, what it hides and what it counts."""

import importlib.util
import json
from pathlib import Path

import pytest

spec = importlib.util.spec_from_file_location(
    "fitting_exam", Path(__file__).parents[1] / "fitting_exam.py"
)
exam_tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(exam_tool)

FITTING = {
    "kind": "outfit",
    "people": ["ANNA", "BIRTA", "DORA", "EVA"],
    "things": ["grey suit", "red coat"],
    "poses": ["standing", "walking"],
    "held_out": ["EVA", "red coat"],
    "seeds": [7, 42],
}


def test_three_wearers_give_six_ordered_transfers_for_each_outfit_and_pose():
    exam = exam_tool.plan({**FITTING, "people": ["ANNA", "BIRTA", "DORA"], "held_out": []})
    for outfit in FITTING["things"]:
        for pose in FITTING["poses"]:
            casts = {
                (t["customer"], t["wearer"])
                for t in exam["transfers"]
                if (t["thing"], t["pose"]) == (outfit, pose)
            }
            assert len(casts) == 6 and all(customer != wearer for customer, wearer in casts)
    assert exam["reference_order"] == ["customer", "outfit on the wearer"]
    for transfer in exam["transfers"]:
        # Adapter off and on are rendered on the same seeds and differ in nothing else.
        assert [(t["seed"], t["adapter"]) for t in transfer["takes"]] == [
            (7, "off"),
            (7, "on"),
            (42, "off"),
            (42, "on"),
        ]
    by_id = {t["id"]: t for t in exam["transfers"]}
    assert exam["swaps"]
    for swap in exam["swaps"]:
        a, b = (by_id[i] for i in swap["transfers"])
        differing = {k for k in ("customer", "wearer", "thing", "pose") if a[k] != b[k]}
        assert differing == {swap["changes"]}


def test_a_transfer_touching_anyone_or_anything_held_out_is_marked():
    exam = exam_tool.plan(FITTING)
    for transfer in exam["transfers"]:
        touches = {transfer["customer"], transfer["wearer"], transfer["thing"]} & {
            "EVA",
            "red coat",
        }
        assert transfer["held_out"] is bool(touches)
    assert any(t["held_out"] for t in exam["transfers"])
    assert any(not t["held_out"] for t in exam["transfers"])


@pytest.mark.parametrize("kind", ["room", "object"])
def test_a_room_or_an_object_has_no_catalogue_wearer(kind):
    exam = exam_tool.plan(
        {"kind": kind, "people": ["ANNA", "BIRTA"], "things": ["one"], "poses": ["p"], "seeds": [1]}
    )
    assert [(t["customer"], t["thing"]) for t in exam["transfers"]] == [
        ("ANNA", "one"),
        ("BIRTA", "one"),
    ]
    assert all("wearer" not in t for t in exam["transfers"])
    assert exam["reference_order"] == ["customer", kind] and exam["swaps"] == []


def test_the_sheet_does_not_say_which_take_had_the_adapter():
    exam = exam_tool.plan(FITTING)
    sheet, key = exam_tool.blind(exam, seed=3)
    text = json.dumps(sheet)
    for word in ('"off"', '"on"', "adapter", "ANNA", "grey suit", "t0", "seed"):
        assert word not in text
    codes = [code for pair in sheet["pairs"] for code in (pair["left"], pair["right"])]
    assert len(codes) == len(set(codes)) == len(key["codes"])
    sides = [key["codes"][pair["left"]].rsplit("-", 1)[1] for pair in sheet["pairs"]]
    # The adapter is not always on the same side.
    assert {"off", "on"} == set(sides)
    for pair in sheet["pairs"]:
        left, right = key["codes"][pair["left"]], key["codes"][pair["right"]]
        assert left.rsplit("-", 1)[0] == right.rsplit("-", 1)[0]  # same transfer, same seed
    assert exam_tool.blind(exam, seed=3) == (sheet, key)


def test_the_tally_counts_choices_rejections_and_checks_apart_for_held_out():
    exam = exam_tool.plan(FITTING)
    sheet, key = exam_tool.blind(exam, seed=3)
    arm = {code: take.rsplit("-", 1)[1] for code, take in key["codes"].items()}
    held = {
        take["id"]: transfer["held_out"]
        for transfer in exam["transfers"]
        for take in transfer["takes"]
    }
    pairs, takes, expected = [], [], {"trained": 0, "held_out": 0}
    for number, pair in enumerate(sheet["pairs"]):
        on = pair["left"] if arm[pair["left"]] == "on" else pair["right"]
        off = pair["right"] if on == pair["left"] else pair["left"]
        group = "held_out" if held[key["codes"][on]] else "trained"
        expected[group] += 1
        # The chooser prefers the adapter on trained people, and neither take on held-out ones.
        pairs.append({**pair, "chosen": on if group == "trained" else None})
        if number == 0:
            takes.append({"code": off, "rejected": "second person appears", "has_target": True})
        takes.append(
            {
                "code": on,
                "has_target": number % 2 == 0,
                "checks": {"identity": True, "limbs": False},
            }
        )
    report = exam_tool.tally(exam, key, {"pairs": pairs, "takes": takes})

    assert report["complete"] and report["pairs_chosen"] == len(sheet["pairs"])
    assert report["trained"]["preferred"] == {"off": 0, "on": expected["trained"]}
    assert report["held_out"]["neither"] == expected["held_out"]
    assert report["held_out"]["preferred"] == {"off": 0, "on": 0}
    assert [r["reason"] for r in report["rejected_takes"]] == ["second person appears"]
    assert report["rejected_takes"][0]["adapter"] == "off"
    # A take with no photograph of the real dressed person is not counted as passing or failing.
    counted = sum(report[g]["checks"]["on"]["identity"][1] for g in ("trained", "held_out"))
    assert counted == (len(sheet["pairs"]) + 1) // 2
    passed = sum(report[g]["checks"]["on"]["limbs"][0] for g in ("trained", "held_out"))
    assert passed == 0
    assert "fit" in report["limits"] and report["reference_order"] == exam["reference_order"]

    half = exam_tool.tally(exam, key, {"pairs": pairs[:3], "takes": []})
    assert half["complete"] is False and half["pairs_chosen"] == 3


@pytest.mark.parametrize(
    ("damage", "problem"),
    [
        (lambda pairs: pairs[0].update(chosen="9999x"), "not one of the two takes"),
        (lambda pairs: pairs[0].update(right=pairs[1]["right"]), "not shown together"),
        (lambda pairs: pairs.append(dict(pairs[0])), "chosen twice"),
        (lambda pairs: pairs[0].update(left="nope"), "not a code"),
        (lambda pairs: pairs[0].update(right=pairs[0]["left"]), "not shown together"),
    ],
)
def test_choices_that_do_not_match_the_sheet_are_refused(damage, problem):
    exam = exam_tool.plan(FITTING)
    sheet, key = exam_tool.blind(exam, seed=3)
    pairs = [{**pair, "chosen": pair["left"]} for pair in sheet["pairs"]]
    damage(pairs)
    with pytest.raises(ValueError, match=problem):
        exam_tool.tally(exam, key, {"pairs": pairs})


@pytest.mark.parametrize(
    ("change", "problem"),
    [
        ({"kind": "sizing"}, "kind"),
        ({"people": ["ANNA"], "held_out": []}, "at least two people"),
        ({"seeds": []}, "seeds"),
        ({"held_out": ["NOBODY"]}, "does not list"),
        ({"things": ["a", "a"]}, "repeats"),
        ({"seeds": [1, 1]}, "seeds repeats"),
    ],
)
def test_a_spec_the_exam_cannot_run_is_refused(change, problem):
    with pytest.raises(ValueError, match=problem):
        exam_tool.plan({**FITTING, **change})


def test_the_three_commands_run_end_to_end(tmp_path):
    (tmp_path / "spec.json").write_text(json.dumps(FITTING))
    paths = {
        n: str(tmp_path / f"{n}.json")
        for n in ("spec", "exam", "sheet", "key", "choices", "report")
    }
    assert exam_tool.main(["plan", paths["spec"], paths["exam"]]) == 0
    assert (
        exam_tool.main(["blind", paths["exam"], paths["sheet"], paths["key"], "--seed", "5"]) == 0
    )
    sheet = json.loads(Path(paths["sheet"]).read_text())
    choices = {"pairs": [{**pair, "chosen": pair["left"]} for pair in sheet["pairs"]]}
    Path(paths["choices"]).write_text(json.dumps(choices))
    assert (
        exam_tool.main(["tally", paths["exam"], paths["key"], paths["choices"], paths["report"]])
        == 0
    )
    assert json.loads(Path(paths["report"]).read_text())["complete"] is True


def test_an_untouched_sheet_is_not_a_finished_exam():
    exam = exam_tool.plan(FITTING)
    sheet, key = exam_tool.blind(exam, seed=3)
    # The sheet handed straight back: nobody has chosen anything.
    report = exam_tool.tally(exam, key, {"pairs": sheet["pairs"]})
    assert report["complete"] is False and report["pairs_chosen"] == 0
    assert report["trained"]["neither"] == report["held_out"]["neither"] == 0
    # An explicit null is an answer: neither take.
    answered = [{**sheet["pairs"][0], "chosen": None}, *sheet["pairs"][1:]]
    report = exam_tool.tally(exam, key, {"pairs": answered})
    assert report["pairs_chosen"] == 1
    assert report["trained"]["neither"] + report["held_out"]["neither"] == 1


def test_one_take_is_assessed_once():
    exam = exam_tool.plan(FITTING)
    sheet, key = exam_tool.blind(exam, seed=3)
    code = sheet["pairs"][0]["left"]
    takes = [{"code": code, "rejected": "blurred"}, {"code": code, "rejected": "blurred"}]
    with pytest.raises(ValueError, match="assessed twice"):
        exam_tool.tally(exam, key, {"pairs": [], "takes": takes})


def test_other_exam_cannot_reuse_codes_keys_or_answers():
    exam = exam_tool.plan(FITTING)
    another = exam_tool.plan({**FITTING, "people": ["ALDA", "BIRTA", "DORA", "EVA"]})
    sheet, key = exam_tool.blind(exam, seed=3)
    other_sheet, other_key = exam_tool.blind(another, seed=3)
    rows = {"pairs": [{**pair, "chosen": pair["left"]} for pair in sheet["pairs"]]}
    with pytest.raises(ValueError, match="exam"):
        exam_tool.tally(another, key, rows)
    with pytest.raises(ValueError, match="not a code"):
        exam_tool.tally(another, other_key, rows)
    assert set(other_key["codes"]).isdisjoint(key["codes"])
    assert sheet != other_sheet
    _, reshuffled = exam_tool.blind(exam, seed=4)
    with pytest.raises(ValueError, match="not a code"):
        exam_tool.tally(exam, reshuffled, rows)
    key["codes"].pop(sheet["pairs"][0]["left"])
    with pytest.raises(ValueError, match="exactly once"):
        exam_tool.tally(exam, key, rows)


@pytest.mark.parametrize("seed", [True, -1, 2**64, 0.5])
def test_seed_must_be_a_valid_renderer_seed(seed):
    with pytest.raises(ValueError, match="seeds"):
        exam_tool.plan({**FITTING, "seeds": [seed]})


def test_target_flag_must_be_boolean():
    exam = exam_tool.plan(FITTING)
    sheet, key = exam_tool.blind(exam, seed=3)
    row = {"code": sheet["pairs"][0]["left"], "has_target": "false", "checks": {"motion": True}}
    with pytest.raises(ValueError, match="has_target"):
        exam_tool.tally(exam, key, {"takes": [row]})


def test_every_take_gets_a_unique_code_when_there_are_more_than_ten_thousand():
    exam = exam_tool.plan(
        {
            "kind": "room",
            "people": [f"person-{i}" for i in range(101)],
            "things": [f"room-{i}" for i in range(50)],
            "poses": ["standing"],
            "seeds": [1],
        }
    )
    sheet, key = exam_tool.blind(exam, seed=5)
    codes = [pair[side] for pair in sheet["pairs"] for side in ("left", "right")]
    assert len(set(codes)) == len(codes) == len(key["codes"]) == 10100
