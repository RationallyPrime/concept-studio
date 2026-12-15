"""The Shot Prompt Writer gives its model the parts of the h3-prompt-writing skill a run needs, verbatim, ahead of the task."""

import importlib
import json
import sys
import types
from pathlib import Path
from unittest import mock

import pytest

PACK = Path(__file__).resolve().parents[2] / "custom_nodes" / "ComfyUI-MMH3-ClipLoops"
SKILL = PACK / "skills" / "h3-prompt-writing"


def load_writer():
    stubs = {
        name: mock.MagicMock()
        for name in (
            "numpy",
            "torch",
            "PIL",
            "comfy",
            "comfy.model_management",
            "folder_paths",
            "server",
            "clip_loops.cockpit",
        )
    }
    graph = PACK.parents[3] / "app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json"
    stubs["clip_loops.cockpit"].fixed_graph.return_value = json.loads(graph.read_text())
    package = types.ModuleType("clip_loops")
    package.__path__ = [str(PACK)]
    with mock.patch.dict(sys.modules, {**stubs, "clip_loops": package}):
        return importlib.import_module("clip_loops.writer")


def block(name, text):
    return f'<skill_file path="{name}">\n{text}\n</skill_file>'


def read(name):
    return (SKILL / name).read_text(encoding="utf-8").strip()


@pytest.fixture
def writer():
    return load_writer()


@pytest.mark.parametrize("continuity", ["relay", "one take"])
@pytest.mark.parametrize("ref2va", [False, True])
def test_system_prompt_uses_only_the_guides_for_this_run(writer, continuity, ref2va):
    # The first two guides form a shared cacheable prefix. Only one take uses
    # the hand-off section, and no mode should send the entire timeline guide.
    guides = [block(name, read(name)) for name in ("SKILL.md", "references/base-en.txt")]
    if ref2va:
        guides.append(block("references/ref-en.txt", read("references/ref-en.txt")))
    if continuity == "one take":
        timeline = read("references/pipe-timeline-en.txt")
        handoff = timeline[timeline.index("## 6a. ") : timeline.index("## 7. ")].strip()
        guides.append(block("references/pipe-timeline-en.txt, section 6a", handoff))

    system = writer.system_prompt(continuity, ref2va)
    assert system.startswith(writer.skill_text("relay", False))
    assert "\n\n".join(guides) in system
    assert system.count("<skill_file ") == len(guides)
    assert ("=== reference_sections" in system) == ref2va
    assert "=== opening ===" in system and "=== shot 1 ===" in system


def test_user_message_includes_run_settings_scene_and_pictures(writer):
    relay = writer.run_message(
        "  A duel at dawn.  ", 3, 10, "relay", False, True, "PICTURE LINES", overlap=0
    )
    for field in (
        "A duel at dawn.",
        "PICTURE LINES",
        writer.DIALOGUE[False],
        writer.EXPLICIT,
        "120",
    ):
        assert field in relay
    assert "Hand-over:" not in relay
    take = writer.run_message("A duel.", 2, 30, "one take", True, False, "", overlap=2)
    assert "2 seconds" in take and "300" in take
    assert writer.EXPLICIT not in take and writer.DIALOGUE[True] in take


def test_video_shots_require_and_repeat_the_exact_opening(writer):
    opening = "Live-action, cinematic, a tall woman with short red hair in a grey wool coat."
    first = "She walks to the door. She is at frame right, reaching for the handle."
    second = "She is at frame right, reaching for the handle. She opens it."
    reply = f"""=== soundscape ===
Rain on a tin roof.
=== music ===
N/A
=== shot 1 ===
{first}
=== shot 2 ===
{second}
"""
    sections = writer.parse(f"=== opening ===\n{opening}\n{reply}", 2, opening=True)
    assert sections["shot 1"] == f"{opening} {first}"
    assert sections["shot 2"] == f"{opening} {second}"
    with pytest.raises(ValueError):
        writer.parse(reply, 2, opening=True)
    still = writer.parse("=== shot 1 ===\nA red door.\n=== aspect 1 ===\n3:4", 1)
    assert still["shot 1"] == "A red door."


def test_hand_over_reaches_the_window_end_plus_the_stagger(writer):
    # Two 220-latent windows over 1,433 frames. First window ends at frame 748.
    plan = {"starts": [0, 202], "window": 220, "frame_cuts": [0, 715, 1433]}
    assert writer.hand_over_reach(plan, 14) == (748 - 715) / 24
    # An inner window that starts up to 14 latents later also ends that much later.
    plan = {"starts": [0, 100, 205, 307], "window": 120, "frame_cuts": [0, 362, 723, 1088, 1450]}
    assert writer.hand_over_reach(plan, 14) == (795 - 723) / 24


def long_take(continuity, **inputs):
    return {"class_type": "MMH3LongTake", "inputs": {"continuity": continuity, **inputs}}


def test_overlap_precedence_options_context_graph_then_default(writer):
    nested = {"1": long_take({"continuity": "one take", "overlap_seconds": 3.0})}
    flat = {"1": long_take("one take", **{"continuity.overlap_seconds": 4.0})}
    linked = {"1": long_take({"overlap_seconds": ["9", 0]})}
    view = writer.graph_view(json.dumps({"continuity": "one take", "overlap": 4.5}), None)
    assert writer.run_overlap({"take": {"overlap_seconds": 5.0}}, view, nested) == 5.0
    assert writer.run_overlap({}, view, nested) == 4.5
    assert writer.run_overlap(None, None, nested) == 3.0
    assert writer.run_overlap(None, None, flat) == 4.0
    assert writer.run_overlap(None, None, linked) == writer.take_defaults()["overlap_seconds"]


@pytest.mark.parametrize(
    "context, graph, expected",
    [
        ('{"continuity": "one take"}', {"4": long_take("relay")}, "one take"),
        ('{"continuity": "relay"}', None, "relay"),
        ("", {"4": long_take("one take"), "5": {"class_type": "Other"}}, "one take"),
        (
            "not json",
            {"4": long_take({"continuity": "one take", "overlap_seconds": 4.0})},
            "one take",
        ),
        ('{"continuity": "sideways"}', {"4": long_take("one take")}, "one take"),
        ("", {"4": long_take("relay"), "6": long_take("relay")}, "relay"),
        ("", {"5": {"class_type": "Other"}}, "relay"),
        ("", None, "relay"),
    ],
)
def test_app_context_wins_then_long_take_then_relay(writer, context, graph, expected):
    assert writer.graph_view(context, graph) == {"continuity": expected}


@pytest.mark.parametrize(
    "graph, choice",
    [
        ({"4": long_take(["9", 0])}, "relay"),
        ({"4": long_take("one take"), "6": long_take("relay")}, "one take"),
    ],
)
def test_linked_or_split_continuity_requires_an_explicit_choice(writer, graph, choice):
    with pytest.raises(ValueError):
        writer.graph_view("", graph)
    assert writer.graph_view("", graph, choice) == {"continuity": choice}
