import importlib
import json
import sys
from itertools import pairwise
from types import ModuleType, SimpleNamespace

import pytest
from test_long_take_handoff import TAKES, WithHandoff, load_takes
from test_writer_skill import load_writer


@pytest.fixture
def takes(monkeypatch):
    forge = TAKES.parents[1] / "ComfyUI-H3Forge"
    monkeypatch.syspath_prepend(str(forge))
    monkeypatch.syspath_prepend(str(forge / "tests"))
    fake_minimax = importlib.import_module("fake_minimax")
    fake_minimax.install(monkeypatch)
    timeline = importlib.import_module("h3forge.timeline")
    pack = load_takes(WithHandoff)
    pack.align_frame_count = timeline.align_frame_count
    pack.video_latent_t = timeline.video_latent_t
    pack.forge_module = lambda name: importlib.import_module(f"h3forge.{name}")
    return pack


def settings(overlap, *, stagger=True, enabled=True):
    return {
        "overlap_seconds": overlap,
        "max_window_seconds": 33.0,
        "refine_window_seconds": 15.5,
        "stagger": stagger,
        "freenoise": True,
        "window_per_beat": enabled,
    }


@pytest.mark.parametrize(
    "seconds,overlap,stagger,expected,line",
    [
        (
            [10, 10],
            2,
            False,
            (80, [0, 62], 18),
            "2 windows of 11.3 s overlapping 2.6 s, FreeNoise.",
        ),
        (
            [8, 8, 8],
            3,
            True,
            (75, [0, 48, 97], 26),
            "3 windows of 10.6 s overlapping 3.7 s, staggered, FreeNoise.",
        ),
        (
            [6, 11.2],
            2,
            True,
            (70, [0, 52], 18),
            "2 windows of 9.9 s overlapping 2.6 s, staggered, FreeNoise.",
        ),
    ],
)
def test_off_keeps_the_original_plan_and_validation(
    takes, seconds, overlap, stagger, expected, line
):
    frames, seconds = takes.take_timing(seconds, 0)
    options = settings(overlap, stagger=stagger, enabled=False)
    plan = takes.plan_take(frames, seconds, options)
    del options["window_per_beat"]
    assert plan == takes.plan_take(frames, seconds, options)
    assert (plan["window"], plan["starts"], plan["shared"]) == expected
    assert takes.describe(plan, 1344, 768)[0].endswith(line)


@pytest.mark.parametrize(
    "seconds,overlap", [([6, 11.2], 2), ([6, 11.2], 3), ([6, 11.2], 4), ([6, 10.5, 8], 4)]
)
@pytest.mark.parametrize("stagger", [False, True])
def test_uneven_beats_keep_their_own_window_through_stagger(takes, seconds, overlap, stagger):
    frames, seconds = takes.take_timing(seconds, 0)
    plan = takes.plan_take(frames, seconds, settings(overlap, stagger=stagger))
    layouts = takes.window_layouts(plan)
    assert len(layouts) == (3 if stagger else 1)
    assert (
        layouts[0]
        == takes.window_layouts(takes.plan_take(frames, seconds, settings(overlap, stagger=False)))[
            0
        ]
    )
    for layout in layouts:
        assert len(layout) == len(seconds)
        assert len({w["length_frames"] for w in layout}) == len(seconds)
        assert {w["overlap_frames"] >= 24 * overlap for w in layout[1:]} == {True}
        for window, (lo, hi) in zip(layout, pairwise(plan["frame_cuts"]), strict=True):
            assert (
                window["start_frame"] <= lo <= hi <= window["start_frame"] + window["length_frames"]
            )
            assert window["length_frames"] <= 362
        assert layout[0]["start_frame"] == 0
        assert layout[-1]["start_frame"] + layout[-1]["length_frames"] == frames
    frozen = takes.frozen_hand_overs(plan, {"frozen_steps": 4}, 8)
    assert frozen == (4, [hi for _, hi in plan["beat_layouts"][0][:-1]])
    for layout in plan["beat_layouts"]:
        assert all(
            next_start < bound <= previous_end
            for (_, previous_end), (next_start, _), bound in zip(
                layout, layout[1:], frozen[1], strict=False
            )
        )


def test_cap_applies_with_the_existing_33_second_default(takes):
    frames, seconds = takes.take_timing([6, 16], 0)
    with pytest.raises(ValueError, match=r"Beat 2.*362-frame maximum.*Shorten.*split"):
        takes.plan_take(frames, seconds, settings(2))
    with pytest.raises(ValueError, match="too uneven"):
        takes.plan_take(frames, seconds, settings(2, enabled=False))


def test_refinement_uses_saved_beat_cuts_and_its_own_cap(takes):
    frames, seconds = takes.take_timing([6, 10.5, 8], 0)
    options = {**settings(3), "refine_window_seconds": 8.0}
    plan = takes.plan_take(frames, seconds, options)
    # Enhance reads the recorded layout for reporting, and uses its existing
    # equal-window pass to add more windows when the upscale needs them.
    saved = {
        k: plan[k] for k in ("frames", "latent_t", "count", "window", "overlap", "frame_cuts")
    } | {"window_layouts": takes.window_layouts(plan)}
    refine = takes.refine_plan(saved, options)
    assert "beat_layouts" not in refine
    assert refine["count"] > plan["count"]
    assert refine["window"] <= takes.cap_latents(8.0)
    assert takes.seam_frames(refine) == takes.seam_frames(plan)


@pytest.mark.parametrize("seconds,overlap", [([8, 2, 2], 4), ([8, 6, 4], 10)])
def test_overlap_can_reach_across_an_extra_beat_cut(takes, seconds, overlap):
    frames, seconds = takes.take_timing(seconds, 0)
    plan = takes.plan_take(frames, seconds, settings(overlap))
    for layout in takes.window_layouts(plan):
        assert all(window["overlap_frames"] >= 24 * overlap for window in layout[1:])
        ends = [w["start_frame"] + w["length_frames"] for w in layout]
        assert all(end < later for end, later in pairwise(ends))
        for window, end, (lo, hi) in zip(layout, ends, pairwise(plan["frame_cuts"]), strict=True):
            assert window["start_frame"] <= lo < hi <= end
            assert window["length_frames"] <= 362


@pytest.fixture
def writer(takes, monkeypatch, tmp_path):
    writer = load_writer()
    package = ModuleType("clip_loops")
    package.__path__ = [str(TAKES.parent)]
    monkeypatch.setitem(sys.modules, "clip_loops", package)
    monkeypatch.setitem(sys.modules, "clip_loops.takes", takes)
    monkeypatch.delitem(sys.modules, "clip_loops.runs", raising=False)
    monkeypatch.setitem(sys.modules, "comfy.model_management", ModuleType("comfy.model_management"))
    monkeypatch.setitem(
        sys.modules, "folder_paths", SimpleNamespace(get_output_directory=lambda: str(tmp_path))
    )
    monkeypatch.setitem(
        sys.modules,
        "clip_loops.cockpit",
        SimpleNamespace(
            MMH3ShotPrompts=SimpleNamespace(entries=json.loads), seconds_to_frames=lambda _: 192
        ),
    )
    return writer


def test_writer_reads_the_per_beat_layout_and_shot_settings_fallback(writer):
    # The writer gets the already resolved shot setting, including its native frame rounding.
    view = writer.graph_view(
        '{"continuity":"one take","overlap":4,"beat_timing":{"seconds":[6,10.5,0]}}', None
    )
    zones, lengths, first = writer.writer_timing(
        3, 8, "one take", {"take": settings(4), "frames_per_shot": 192}, view, None
    )
    assert first == 1
    assert lengths == [6, 10.5, 192 / 24]  # 192 is an H3 frame-grid point.
    assert zones == [2.9, 2.9]
    message = writer.run_message(
        "Two people talk.",
        3,
        8,
        "one take",
        next(iter(writer.DIALOGUE)),
        False,
        "",
        overlap=zones,
        beat_seconds=lengths,
    )
    assert (
        "no spoken line starts before these local times in each beat: 2: 2.9 s, 3: 2.9 s."
        in message
    )


@pytest.mark.parametrize(
    "action,first,lengths,zones",
    [
        ("generate", 3, [12.0, 6.0], [2.7]),
        ("reroll last", 1, [6.0, 11.2], [2.9]),
    ],
)
def test_writer_uses_the_selected_beats_of_the_current_run(
    writer, tmp_path, action, first, lengths, zones
):
    run = tmp_path / "MMH3_sequences" / "uneven"
    run.mkdir(parents=True)
    (run / "manifest.json").write_text(json.dumps({"clips": {"1": {"take": {"covers": [1, 2]}}}}))
    graph = {
        "1": {"class_type": "MMH3Run", "inputs": {"run_name": "uneven"}},
        "2": {
            "class_type": "MMH3ShotPrompts",
            "inputs": {
                "first_shot": 0,
                "shots_json": json.dumps([{"seconds": s} for s in [6, 11.2, 12, 6]]),
            },
        },
        "3": {"class_type": "MMH3GenerateTakes", "inputs": {"action": action}},
    }
    options = {"take": settings(4), "frames_per_shot": 192}
    assert writer.writer_timing(2, 8, "one take", options, {}, graph) == (zones, lengths, first)
    assert writer.make_draft(["A", "B"], "", "", "", first_shot=first)["first_shot"] == first


@pytest.mark.parametrize("action", ["generate", "reroll last"])
def test_writer_refuses_a_take_longer_than_its_eight_outputs(writer, tmp_path, action):
    run = tmp_path / "MMH3_sequences" / "uneven"
    run.mkdir(parents=True)
    (run / "manifest.json").write_text(json.dumps({"clips": {"1": {"take": {"covers": [1, 9]}}}}))
    count = 9 if action == "generate" else 2
    options = {
        "take": settings(4),
        "frames_per_shot": 192,
        "shot_count": count,
        "run_base": "MMH3_sequences/uneven",
    }
    view = {"beat_timing": {"action": action}}
    with pytest.raises(ValueError, match=r"writer supports 1 to 8 beats.*9-beat take"):
        writer.writer_timing(8, 8, "one take", options, view, None)
