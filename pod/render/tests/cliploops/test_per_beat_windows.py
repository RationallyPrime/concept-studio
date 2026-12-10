"""Per-beat window lengths for one-take long takes in the cockpit."""

import importlib
import importlib.util
import json
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

CUSTOM_NODES = Path(__file__).resolve().parents[2] / "custom_nodes"
PACK = CUSTOM_NODES / "ComfyUI-MMH3-ClipLoops"
FORGE = CUSTOM_NODES / "ComfyUI-H3Forge"
FORGE_TESTS = FORGE / "tests"


def _align_frames(n: int) -> int:
    n = max(5, int(n))
    while n % 17 != 5:
        n += 1
    return n


def _video_latent_t(frame_count: int) -> int:
    return 2 if frame_count <= 5 else ((frame_count - 5) // 17) * 5 + 2


def _frames_for_beats(seconds: list[float]) -> int:
    return _align_frames(max(5, round(sum(seconds) * 24)))


def _load_forge():
    """Import real h3forge.context and h3forge.prompt backed by H3Forge's fake_minimax."""
    for path in (str(FORGE), str(FORGE_TESTS)):
        if path not in sys.path:
            sys.path.insert(0, path)
    import fake_minimax

    comfy = types.ModuleType("comfy")
    ldm = types.ModuleType("comfy.ldm")
    minimax = types.ModuleType("comfy.ldm.minimax")
    model = types.ModuleType("comfy.ldm.minimax.model")
    model.FRAME_PER_TOKEN = (1, 4, 4, 4, 4)
    model._video_t_spans = fake_minimax._video_t_spans
    model.PackedLayout = fake_minimax.PackedLayout
    minimax.model = model
    ldm.minimax = minimax
    comfy.ldm = ldm
    return {
        "comfy": comfy,
        "comfy.ldm": ldm,
        "comfy.ldm.minimax": minimax,
        "comfy.ldm.minimax.model": model,
    }


def _load_cliploops_with_forge():
    """Load real takes.py and writer.py wired to the real h3forge package."""
    minimax_stubs = _load_forge()
    h3 = types.ModuleType("comfy_extras.nodes_minimax_h3")
    h3.MiniMaxH3AddGuide = object()
    h3.MiniMaxH3ReferenceToVideo = object()
    h3._empty_av_latent = object()
    h3.video_latent_t = _video_latent_t
    h3.align_frame_count = _align_frames

    class FakeContextNode:
        def patch(
            self,
            model,
            window_frames,
            overlap_frames,
            stagger,
            blend,
            segment_seams="blend",
            freenoise=True,
            audio_context="auto",
            handoff="off",
            lead=0.5,
            window_spans=None,
        ):
            return (
                {
                    "model": model,
                    "window_frames": window_frames,
                    "overlap_frames": overlap_frames,
                    "stagger": stagger,
                    "blend": blend,
                    "segment_seams": segment_seams,
                    "freenoise": freenoise,
                    "audio_context": audio_context,
                    "handoff": handoff,
                    "lead": lead,
                    "window_spans": window_spans,
                },
            )

    # Register FakeContextNode under h3forge's package so forge_module() resolves real h3forge.*
    FakeContextNode.__module__ = "h3forge.nodes"
    nodes_mod = types.SimpleNamespace(
        NODE_CLASS_MAPPINGS={"H3ForgeContextWindows": FakeContextNode}
    )

    with mock.patch.dict(
        sys.modules,
        {
            **minimax_stubs,
            "comfy.model_management": types.ModuleType("comfy.model_management"),
            "comfy_extras": types.ModuleType("comfy_extras"),
            "comfy_extras.nodes_minimax_h3": h3,
            "nodes": nodes_mod,
            "folder_paths": mock.MagicMock(),
            "server": mock.MagicMock(),
        },
    ):
        import h3forge.context as forge_context
        import h3forge.layout as forge_layout
        import h3forge.prompt as forge_prompt

        sys.modules.setdefault("h3forge.nodes", types.ModuleType("h3forge.nodes"))
        sys.modules["h3forge.nodes"].__package__ = "h3forge"

        package = types.ModuleType("cliploops_per_beat_test")
        package.__path__ = [str(PACK)]
        sys.modules["cliploops_per_beat_test"] = package

        def load_sub(name):
            spec = importlib.util.spec_from_file_location(
                f"cliploops_per_beat_test.{name}", PACK / f"{name}.py"
            )
            mod = importlib.util.module_from_spec(spec)
            sys.modules[spec.name] = mod
            spec.loader.exec_module(mod)
            return mod

        takes = load_sub("takes")
        # Bind takes.nodes and forge_module permanently to our real h3forge modules for test calls.
        takes.nodes = nodes_mod
        takes.video_latent_t = _video_latent_t
        takes.forge_module = lambda name: {"context": forge_context, "prompt": forge_prompt}[name]

        # Stub cockpit for writer import.
        cockpit_stub = types.ModuleType("cliploops_per_beat_test.cockpit")
        cockpit_stub.compose_prompt = lambda *a, **kw: ""
        cockpit_stub.format_prompt_file = lambda *a, **kw: ""
        sys.modules["cliploops_per_beat_test.cockpit"] = cockpit_stub
        writer = load_sub("writer")
        return takes, writer, forge_context, forge_layout, forge_prompt, minimax_stubs


def _settings(**overrides):
    base = {
        "overlap_seconds": 3.0,
        "max_window_seconds": 33.0,
        "refine_window_seconds": 15.5,
        "stagger": True,
        "freenoise": True,
        "frozen_steps": -1,
    }
    return {**base, **overrides}


class OffModeParityTests(unittest.TestCase):
    """With window_per_beat off (or omitted), plans, starts, validate lines and calls match today."""

    @classmethod
    def setUpClass(cls):
        (
            cls.takes,
            cls.writer,
            cls.forge_context,
            cls.forge_layout,
            cls.forge_prompt,
            cls.minimax_stubs,
        ) = _load_cliploops_with_forge()

    def _run_with_minimax(self, fn, *args, **kwargs):
        with mock.patch.dict(sys.modules, self.minimax_stubs):
            return fn(*args, **kwargs)

    def test_off_mode_plans_and_validate_lines_match_existing_reference_cases(self):
        cases = [
            # (seconds, settings_overrides, expected_core)
            (
                [10.0],
                {"overlap_seconds": 2.0, "max_window_seconds": 15.5},
                {
                    "frames": 243,
                    "latent_t": 72,
                    "count": 1,
                    "window": 72,
                    "overlap": 0,
                    "stagger": False,
                    "starts": [0],
                    "summary": "One take: 243 frames (10.1 s) at 1344×768, one unwindowed pass.",
                },
            ),
            (
                [10.0, 10.0],
                {"overlap_seconds": 2.0, "max_window_seconds": 15.5},
                {
                    "frames": 481,
                    "latent_t": 142,
                    "count": 2,
                    "window": 80,
                    "overlap": 14,
                    "stagger": True,
                    "starts": [0, 62],
                    "shared": 18,
                    "summary": (
                        "One take: 481 frames (20.0 s) at 1344×768, "
                        "2 windows of 11.3 s overlapping 2.6 s, staggered, FreeNoise."
                    ),
                },
            ),
            (
                [10.0, 10.0, 10.0],
                {"overlap_seconds": 3.0, "max_window_seconds": 15.5},
                {
                    "frames": 736,
                    "latent_t": 217,
                    "count": 3,
                    "window": 90,
                    "overlap": 21,
                    "stagger": True,
                    "starts": [0, 64, 127],
                    "shared": 26,
                    "summary": (
                        "One take: 736 frames (30.7 s) at 1344×768, "
                        "3 windows of 12.8 s overlapping 3.7 s, staggered, FreeNoise."
                    ),
                },
            ),
            (
                [11.5, 11.5, 11.5, 11.5],
                {"overlap_seconds": 4.0, "max_window_seconds": 15.5, "stagger": False},
                {
                    "frames": 1110,
                    "latent_t": 327,
                    "count": 4,
                    "window": 105,
                    "overlap": 28,
                    "stagger": False,
                    "starts": [0, 75, 150, 222],
                    "shared": 30,
                    "summary": (
                        "One take: 1110 frames (46.2 s) at 1344×768, "
                        "4 windows of 14.9 s overlapping 4.2 s, FreeNoise."
                    ),
                },
            ),
        ]
        for seconds, overrides, expected in cases:
            with self.subTest(seconds=seconds, overrides=overrides):
                frames = _frames_for_beats(seconds)
                omitted = self._run_with_minimax(
                    self.takes.plan_take, frames, seconds, _settings(**overrides)
                )
                explicit_false = self._run_with_minimax(
                    self.takes.plan_take,
                    frames,
                    seconds,
                    _settings(window_per_beat=False, **overrides),
                )
                self.assertEqual(omitted, explicit_false)
                self.assertNotIn("window_per_beat", omitted)
                self.assertNotIn("windows", omitted)
                for key, value in expected.items():
                    if key == "summary":
                        continue
                    self.assertEqual(omitted[key], value)
                lines = self.takes.describe(omitted, 1344, 768)
                self.assertEqual(lines[0], expected["summary"])
                self.assertEqual(
                    set(self.takes.manifest_plan(omitted)),
                    {"count", "window", "overlap", "stagger", "freenoise", "frame_cuts"},
                )
                if omitted["count"] > 1:
                    patched = self.takes.windowed("m", omitted)
                    self.assertIsNone(patched["window_spans"])
                    self.assertEqual(patched["window_frames"], omitted["window"])
                    self.assertEqual(patched["handoff"], "lead")

    def test_off_mode_still_refuses_too_uneven_beats(self):
        seconds = [4.0, 12.0]
        frames = _frames_for_beats(seconds)
        with self.assertRaisesRegex(ValueError, "too uneven"):
            self._run_with_minimax(
                self.takes.plan_take,
                frames,
                seconds,
                _settings(overlap_seconds=3.0, window_per_beat=False),
            )


class PerBeatWindowsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        (
            cls.takes,
            cls.writer,
            cls.forge_context,
            cls.forge_layout,
            cls.forge_prompt,
            cls.minimax_stubs,
        ) = _load_cliploops_with_forge()

    def _run_with_minimax(self, fn, *args, **kwargs):
        with mock.patch.dict(sys.modules, self.minimax_stubs):
            return fn(*args, **kwargs)

    def test_two_beats_6s_and_11_2s_at_overlaps_2_3_4s(self):
        seconds = [6.0, 11.2]
        frames = _frames_for_beats(seconds)
        self.assertEqual(frames, 413)
        expected_by_overlap = {
            2.0: (14, [(0, 50), (32, 122)], [18], "7.1 s, 12.8 s", "2.6 s"),
            3.0: (21, [(0, 55), (32, 122)], [23], "7.8 s, 12.8 s", "3.3 s"),
            4.0: (28, [(0, 60), (27, 122)], [33], "8.5 s, 13.5 s", "4.7 s"),
        }
        for overlap_s, (
            ov_lat,
            spans,
            shared,
            lengths_text,
            shared_text,
        ) in expected_by_overlap.items():
            with self.subTest(overlap_seconds=overlap_s):
                plan = self._run_with_minimax(
                    self.takes.plan_take,
                    frames,
                    seconds,
                    _settings(overlap_seconds=overlap_s, window_per_beat=True),
                )
                self.assertTrue(plan["window_per_beat"])
                self.assertEqual(plan["count"], 2)
                self.assertEqual(plan["overlap"], ov_lat)
                self.assertEqual(plan["starts"], [s for s, _ in spans])
                self.assertEqual(
                    [(w["start"], w["start"] + w["length"]) for w in plan["windows"]], spans
                )
                self.assertEqual(plan["overlaps"], shared)
                self.assertEqual(plan["shared"], shared[0])
                self.assertGreaterEqual(plan["shared"], ov_lat)
                self.assertEqual(plan["window"], max(e - s for s, e in spans))
                self.assertEqual(plan["frame_cuts"], [0, 145, 413])

                # Validate line reports per-window layout: start, length and shared overlap.
                lines = self.takes.describe(plan, 1344, 768)
                self.assertIn(
                    f"2 per-beat windows ({lengths_text}) overlapping {shared_text}", lines[0]
                )
                self.assertIn("beat 1: 0.0–6.0 s, window 1: 0.0–", lines[1])
                self.assertIn(f"latents 0–{spans[0][1]}", lines[1])
                self.assertIn("beat 2: 6.0–17.2 s, window 2:", lines[2])
                self.assertIn(f"latents {spans[1][0]}–{spans[1][1]}", lines[2])
                self.assertIn(f"overlaps {shared_text} / {shared[0]} latents", lines[2])

                # Saved manifest carries real per-window layout.
                saved = self.takes.manifest_plan(plan)
                self.assertTrue(saved["window_per_beat"])
                self.assertEqual(saved["overlaps"], shared)
                self.assertEqual(
                    saved["windows"],
                    [
                        {
                            "start": spans[0][0],
                            "length": spans[0][1] - spans[0][0],
                            "overlap_before": 0,
                            "overlap_after": shared[0],
                        },
                        {
                            "start": spans[1][0],
                            "length": spans[1][1] - spans[1][0],
                            "overlap_before": shared[0],
                            "overlap_after": 0,
                        },
                    ],
                )

                # Frozen hand-over uses window 1's actual end, not max window length.
                self.assertEqual(self.takes.frozen_bounds(plan), [spans[0][1]])
                self.assertEqual(
                    self.takes.frozen_hand_overs(plan, {"frozen_steps": 16}, 30),
                    (16, [spans[0][1]]),
                )

                # windowed() passes window_spans and lead handoff to H3Forge.
                patched = self.takes.windowed("m", plan)
                self.assertEqual(patched["window_spans"], spans)
                self.assertEqual(patched["handoff"], "lead")
                self.assertEqual(patched["lead"], 0.5)

    def test_three_uneven_beats_stagger_on_and_off(self):
        seconds = [5.0, 10.0, 6.0]
        frames = _frames_for_beats(seconds)
        for stagger in (True, False):
            with self.subTest(stagger=stagger):
                plan = self._run_with_minimax(
                    self.takes.plan_take,
                    frames,
                    seconds,
                    _settings(overlap_seconds=3.0, stagger=stagger, window_per_beat=True),
                )
                self.assertEqual(plan["stagger"], stagger)
                self.assertEqual(plan["count"], 3)
                spans = [(w["start"], w["start"] + w["length"]) for w in plan["windows"]]
                self.assertEqual(
                    len({e - s for s, e in spans}), 3
                )  # all three windows distinct sizes
                for (s, e), (lo, hi) in zip(spans, plan["ranges"], strict=True):
                    self.assertLessEqual(s, lo)
                    self.assertGreaterEqual(e, hi)
                    self.assertLessEqual(e - s, 107)
                self.assertTrue(all(ov >= plan["overlap"] for ov in plan["overlaps"]))

                lines = self.takes.describe(plan, 1344, 768)
                self.assertEqual("staggered" in lines[0], stagger)
                self.assertEqual(len(lines), 4)

                # Frozen hand-over bounds equal first two windows' real ends.
                self.assertEqual(self.takes.frozen_bounds(plan), [spans[0][1], spans[1][1]])

        # Verify stagger moves the middle window while never shrinking any overlap below asked.
        plan_on = self._run_with_minimax(
            self.takes.plan_take,
            frames,
            seconds,
            _settings(overlap_seconds=3.0, stagger=True, window_per_beat=True),
        )
        spans = [(w["start"], w["start"] + w["length"]) for w in plan_on["windows"]]
        ranges = [tuple(r) for r in plan_on["ranges"]]
        visited = {
            tuple(
                self.forge_context.staggered_window_spans(
                    spans, plan_on["overlap"], step, ranges=ranges
                )[0]
            )
            for step in range(16)
        }
        self.assertGreater(len(visited), 1)
        for layout in visited:
            self.assertGreaterEqual(layout[0][1] - layout[1][0], plan_on["overlap"])
            self.assertGreaterEqual(layout[1][1] - layout[2][0], plan_on["overlap"])

    def test_beat_pushing_window_past_15s_is_refused_with_actionable_message(self):
        # Default max_window_seconds is 33.0, yet window_per_beat enforces the 15 s (362 f) hard cap.
        seconds = [6.0, 14.0]
        frames = _frames_for_beats(seconds)
        with self.assertRaises(ValueError) as ctx:
            self._run_with_minimax(
                self.takes.plan_take,
                frames,
                seconds,
                _settings(overlap_seconds=3.0, max_window_seconds=33.0, window_per_beat=True),
            )
        msg = str(ctx.exception)
        self.assertIn("Beat 2", msg)
        self.assertIn("15 s", msg)
        self.assertIn("Shorten beat 2", msg)
        self.assertIn("split it into two beats", msg)

        # Middle beat pushed past 15 s by neighbours' overlaps.
        three = [6.0, 12.5, 6.0]
        with self.assertRaises(ValueError) as ctx3:
            self._run_with_minimax(
                self.takes.plan_take,
                _frames_for_beats(three),
                three,
                _settings(overlap_seconds=4.0, max_window_seconds=33.0, window_per_beat=True),
            )
        self.assertIn("Beat 2", str(ctx3.exception))
        self.assertIn("split it into two beats", str(ctx3.exception))

        # Single beat past 15 s is refused too.
        with self.assertRaises(ValueError) as ctx1:
            self._run_with_minimax(
                self.takes.plan_take,
                _frames_for_beats([16.0]),
                [16.0],
                _settings(max_window_seconds=33.0, window_per_beat=True),
            )
        self.assertIn("Beat 1", str(ctx1.exception))
        self.assertIn("15 s", str(ctx1.exception))

        # User's tighter max_window_seconds (< 15.5) is respected too.
        with self.assertRaises(ValueError) as ctx_tight:
            self._run_with_minimax(
                self.takes.plan_take,
                _frames_for_beats([6.0, 10.0]),
                [6.0, 10.0],
                _settings(overlap_seconds=2.0, max_window_seconds=10.0, window_per_beat=True),
            )
        self.assertIn("Beat 2", str(ctx_tight.exception))
        self.assertIn("10 s", str(ctx_tight.exception))

    def test_single_beat_within_15s_runs_unwindowed(self):
        plan = self._run_with_minimax(
            self.takes.plan_take,
            _frames_for_beats([15.0]),
            [15.0],
            _settings(max_window_seconds=33.0, window_per_beat=True),
        )
        self.assertEqual(plan["count"], 1)
        self.assertEqual(plan["latent_t"], 107)
        self.assertEqual(self.takes.windowed("m", plan), "m")
        self.assertIn("one unwindowed pass", self.takes.describe(plan, 1344, 768)[0])

    def test_beats_without_sec_use_shot_settings_length(self):
        # Beat 1 sets 6.0 s, beat 2 leaves sec unset (0 -> Shot settings 11.2 s).
        shot_default = _align_frames(round(11.2 * 24)) / 24
        resolved = [s or shot_default for s in (6.0, 0)]
        frames = _frames_for_beats(resolved)
        plan = self._run_with_minimax(
            self.takes.plan_take,
            frames,
            resolved,
            _settings(overlap_seconds=3.0, window_per_beat=True),
        )
        self.assertEqual(plan["count"], 2)
        self.assertLess(plan["windows"][0]["length"], plan["windows"][1]["length"])

    def test_refine_plan_keeps_per_beat_under_15_5s_and_splits_under_tighter_cap(self):
        plan = self._run_with_minimax(
            self.takes.plan_take,
            _frames_for_beats([6.0, 11.2]),
            [6.0, 11.2],
            _settings(overlap_seconds=3.0, window_per_beat=True),
        )
        # Default 15.5 s refine cap keeps both per-beat windows (7.8 s and 12.8 s).
        kept = self.takes.refine_plan(
            plan, _settings(overlap_seconds=3.0, refine_window_seconds=15.5)
        )
        self.assertTrue(kept["window_per_beat"])
        self.assertEqual(kept["windows"], plan["windows"])
        lines = self.takes.describe(plan, 768, 1344, refine=kept, scale=1.5)
        self.assertIn("Refinement at 1152×2016: 2 per-beat windows (7.8 s, 12.8 s).", lines[-1])

        # Tighter 9.0 s refine cap (e.g. with set plates) falls back to equal windows <= 9.0 s.
        split = self.takes.refine_plan(
            plan, _settings(overlap_seconds=3.0, refine_window_seconds=9.0)
        )
        self.assertNotIn("window_per_beat", split)
        self.assertNotIn("windows", split)
        self.assertGreaterEqual(split["count"], 3)
        self.assertLessEqual(split["window"], self.takes.cap_latents(9.0))
        patched = self.takes.windowed("m", split)
        self.assertIsNone(patched["window_spans"])

    def test_writer_hand_over_uses_real_per_window_layout(self):
        # 6.0 s + 11.2 s at 3.0 s overlap: window 1 ends at latent 55 (frame 187), cut 1 is frame 145.
        # Real reach is (187 - 145) / 24 = 1.75 s (NOT (latent_frame(90) - 145) / 24 = 6.71 s).
        plan = self._run_with_minimax(
            self.takes.plan_take,
            _frames_for_beats([6.0, 11.2]),
            [6.0, 11.2],
            _settings(overlap_seconds=3.0, window_per_beat=True),
        )
        self.assertAlmostEqual(self.writer.hand_over_reach(plan), (187 - 145) / 24)
        self.assertEqual(
            self._run_with_minimax(
                self.writer.hand_over_seconds,
                2,
                10.0,
                {"overlap_seconds": 3.0, "window_per_beat": True},
                [6.0, 11.2],
            ),
            3.0,
        )

        # When a per-beat window + stagger reaches further than the requested overlap, hand_over_seconds rises to it.
        # Construct a plan whose real max_end reaches 2.6 s past the beat cut at 2.0 s overlap.
        fake_plan = {
            "window_per_beat": True,
            "windows": [
                {"start": 0, "length": 50, "overlap_before": 0, "overlap_after": 18},
                {"start": 32, "length": 90, "overlap_before": 18, "overlap_after": 20},
                {"start": 102, "length": 50, "overlap_before": 20, "overlap_after": 0},
            ],
            "max_ends": [50, 126, 152],
            "frame_cuts": [0, 145, 366, 515],
        }
        # latent_frame(126) = 25*17 + 1 = 426; (426 - 366) / 24 = 2.5 s
        self.assertAlmostEqual(self.writer.hand_over_reach(fake_plan), 60 / 24)

        # Graph context and hidden prompt resolution for window_per_beat and beat_seconds.
        ctx = json.dumps(
            {
                "continuity": "one take",
                "overlap": 3.0,
                "window_per_beat": True,
                "beat_seconds": [6.0, 0.0],
                "take_references": False,
                "refmods": [],
            }
        )
        view = self.writer.graph_view(ctx, None)
        self.assertTrue(view["window_per_beat"])
        self.assertEqual(view["beat_seconds"], [6.0, 0.0])
        self.assertTrue(self.writer.run_window_per_beat({}, view, None))
        self.assertFalse(
            self.writer.run_window_per_beat({"take": {"window_per_beat": False}}, view, None)
        )
        self.assertEqual(self.writer.run_beat_seconds(view, None, 2, 11.2), [6.0, 11.2])

        prompt = {
            "27": {
                "class_type": "MMH3LongTake",
                "inputs": {"continuity": "one take", "window_per_beat": True},
            },
            "35": {
                "class_type": "MMH3ShotPrompts",
                "inputs": {
                    "first_shot": 1,
                    "shots_json": json.dumps(
                        [{"text": "a", "seconds": 6.0}, {"text": "b", "seconds": 0}]
                    ),
                },
            },
        }
        self.assertTrue(self.writer.window_per_beat_in_graph(prompt))
        self.assertEqual(self.writer.beat_seconds_in_graph(prompt, 2, 11.2), [6.0, 11.2])

    def test_windowed_audio_ranges_per_window_for_6s_and_11_2s(self):
        # End-to-end check: takes.plan_take -> H3Forge per-window audio_window_length & ranges.
        frames = _frames_for_beats([6.0, 11.2])
        plan = self._run_with_minimax(
            self.takes.plan_take,
            frames,
            [6.0, 11.2],
            _settings(overlap_seconds=3.0, window_per_beat=True),
        )
        spans = [(w["start"], w["start"] + w["length"]) for w in plan["windows"]]
        audio_t = round(frames * 5 / 3)

        def check():
            import fake_minimax

            full = fake_minimax.PackedLayout(8, plan["latent_t"], 4, 4, audio_t)
            audio_wins = [self.forge_layout.audio_window_length(full, e - s) for s, e in spans]
            self.assertLess(audio_wins[0], audio_wins[1])
            self.assertLess(audio_wins[1], audio_t)
            covered = set()
            for (s, e), win_a in zip(spans, audio_wins, strict=True):
                a0, a1 = self.forge_layout.audio_range_for_video_window(full, s, e)
                in_a0 = min(a0, audio_t - win_a)
                in_a1 = in_a0 + win_a
                self.assertLessEqual(0, in_a0)
                self.assertLessEqual(in_a0, a0)
                self.assertLess(a0, a1)
                self.assertLessEqual(a1, in_a1)
                self.assertLessEqual(in_a1, audio_t)
                covered.update(range(a0, a1))
            self.assertEqual(covered, set(range(audio_t)))

        self._run_with_minimax(check)


class LongTakeNodeOptionTests(unittest.TestCase):
    def test_long_take_defaults_window_per_beat_off_and_passes_when_on(self):
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from test_cockpit_lazy_model import load_cockpit

        cockpit = load_cockpit()
        continuity = {
            "continuity": "one take",
            "overlap_seconds": 3.0,
            "max_window_seconds": 33.0,
            "refine_window_seconds": 15.5,
            "stagger": True,
            "freenoise": True,
        }
        # Omitted (as existing API graphs / fixed-graph.json do): window_per_beat is off.
        cockpit.io.NodeOutput.reset_mock()
        cockpit.MMH3LongTake.execute({"run_base": "x"}, continuity, shot_count=2, frozen_steps=0)
        opts_off = cockpit.io.NodeOutput.call_args.args[0]
        self.assertNotIn("window_per_beat", opts_off["take"])

        # Explicit True: recorded on options['take'].
        cockpit.io.NodeOutput.reset_mock()
        cockpit.MMH3LongTake.execute(
            {"run_base": "x"}, continuity, shot_count=2, frozen_steps=0, window_per_beat=True
        )
        opts_on = cockpit.io.NodeOutput.call_args.args[0]
        self.assertTrue(opts_on["take"]["window_per_beat"])

        # Relay ignores window_per_beat.
        cockpit.io.NodeOutput.reset_mock()
        cockpit.MMH3LongTake.execute(
            {"run_base": "x"}, {"continuity": "relay"}, shot_count=2, window_per_beat=True
        )
        opts_relay = cockpit.io.NodeOutput.call_args.args[0]
        self.assertNotIn("take", opts_relay)


if __name__ == "__main__":
    unittest.main()
