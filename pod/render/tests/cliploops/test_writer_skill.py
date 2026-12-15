"""The Shot Prompt Writer gives its model the parts of the h3-prompt-writing skill a run needs, verbatim, ahead of the task."""

import importlib
import json
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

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


class SkillInSystemPrompt(unittest.TestCase):
    def test_every_shipped_skill_file_is_one_the_writer_knows(self):
        writer = load_writer()
        # Kept drafts (SKILL.md.draft-<date>) are history, and .DS_Store is the Mac's.
        shipped = sorted(
            path.relative_to(SKILL).as_posix()
            for path in SKILL.rglob("*")
            if path.is_file() and ".draft-" not in path.name and path.name != ".DS_Store"
        )
        self.assertEqual(sorted(writer.SKILL_FILES), shipped)

    def test_every_run_gets_the_skill_and_the_base_guide_unchanged(self):
        writer = load_writer()
        for continuity in writer.CONTINUITY:
            for ref2va in (False, True):
                prompt = writer.skill_text(continuity, ref2va)
                for name in ("SKILL.md", "references/base-en.txt"):
                    self.assertGreater(len(read(name)), 1000)
                    self.assertIn(block(name, read(name)), prompt)

    def test_the_reference_guide_comes_only_with_ref2va(self):
        writer = load_writer()
        guide = block("references/ref-en.txt", read("references/ref-en.txt"))
        self.assertIn(guide, writer.skill_text("one take", True))
        self.assertNotIn('references/ref-en.txt">', writer.skill_text("one take", False))
        self.assertNotIn('references/ref-en.txt">', writer.skill_text("relay", False))

    def test_a_one_take_gets_only_the_hand_off_section_of_the_pipe_guide(self):
        writer = load_writer()
        section = writer.handoff_section()
        self.assertTrue(section.startswith("## 6a. Hand-offs in a long take"))
        self.assertIn("Nothing appears from nowhere", section)
        self.assertNotIn("## 7.", section)
        self.assertIn(section, read("references/pipe-timeline-en.txt"))
        self.assertIn(section, writer.skill_text("one take", False))
        self.assertNotIn("## 6a.", writer.skill_text("relay", False))
        for continuity in writer.CONTINUITY:
            self.assertNotIn("## 13. Delimiters", writer.skill_text(continuity, True))

    def test_runs_share_their_opening_so_a_kept_server_can_cache_it(self):
        writer = load_writer()
        shared = writer.skill_text("relay", False)[: -len("</skill_file>")]
        for continuity in writer.CONTINUITY:
            for ref2va in (False, True):
                self.assertTrue(writer.skill_text(continuity, ref2va).startswith(shared))

    def test_the_system_prompt_has_nothing_of_the_run_in_it(self):
        writer = load_writer()
        for continuity in writer.CONTINUITY:
            for ref2va in (False, True):
                system = writer.system_prompt(continuity, ref2va)
                self.assertTrue(system.startswith(writer.skill_text(continuity, ref2va)))
                self.assertIn("=== shot 1 ===", system)
                self.assertIn("=== opening ===", system)
                self.assertEqual("=== reference_sections" in system, ref2va)
                task = system[len(writer.skill_text(continuity, ref2va)) :]
                self.assertNotIn("{", task)
                self.assertNotIn("}", task)

    def test_the_run_goes_in_the_user_message(self):
        writer = load_writer()
        message = writer.run_message(
            "  A duel at dawn.  ", 3, 10, "relay", False, True, "PICTURE LINES", overlap=0
        )
        for part in (
            "Shots: 3, of about 10 seconds each (relay)",
            "about 120 in each shot",
            writer.DIALOGUE[False],
            "Explicit: Describe nudity",
            "PICTURE LINES",
            "Scene:\nA duel at dawn.\n",
            "Write 3 shots (relay)",
        ):
            self.assertIn(part, message)
        self.assertNotIn("Hand-over:", message)
        plain = writer.run_message("A duel.", 2, 30, "one take", True, False, "", overlap=2)
        self.assertIn("- Hand-over: the first 2 seconds", plain)
        self.assertNotIn("Explicit", plain)
        self.assertIn(writer.DIALOGUE[True], plain)
        self.assertIn("about 300 in each shot", plain)
        self.assertNotIn("{", plain)


class OpeningPastedOnEveryShot(unittest.TestCase):
    REPLY = """=== opening ===
Live-action, cinematic, a tall woman with short red hair in a grey wool coat.
=== soundscape ===
Rain on a tin roof.
=== music ===
N/A
=== shot 1 ===
She walks to the door. She is at frame right, reaching for the handle.
=== shot 2 ===
She is at frame right, reaching for the handle. She opens it.
"""

    def test_every_shot_opens_with_the_same_text(self):
        sections = load_writer().parse(self.REPLY, 2, opening=True)
        opening = "Live-action, cinematic, a tall woman with short red hair in a grey wool coat."
        self.assertEqual(
            sections["shot 1"],
            f"{opening} She walks to the door. She is at frame right, reaching for the handle.",
        )
        self.assertEqual(
            sections["shot 2"],
            f"{opening} She is at frame right, reaching for the handle. She opens it.",
        )

    def test_a_reply_without_an_opening_is_refused(self):
        reply = self.REPLY.split("=== soundscape ===", 1)[1]
        with self.assertRaisesRegex(ValueError, "no opening"):
            load_writer().parse("=== soundscape ===" + reply, 2, opening=True)

    def test_still_prompts_have_no_opening(self):
        sections = load_writer().parse("=== shot 1 ===\nA red door.\n=== aspect 1 ===\n3:4", 1)
        self.assertEqual(sections["shot 1"], "A red door.")


class OverlapFromTheGraph(unittest.TestCase):
    def test_reads_the_long_take_overlap_in_either_prompt_form(self):
        read = load_writer().overlap_in_graph
        nested = {
            "class_type": "MMH3LongTake",
            "inputs": {"continuity": {"continuity": "one take", "overlap_seconds": 3.0}},
        }
        flat = {
            "class_type": "MMH3LongTake",
            "inputs": {"continuity": "one take", "continuity.overlap_seconds": 4.0},
        }
        self.assertEqual(read({"1": nested}), 3.0)
        self.assertEqual(read({"1": flat}), 4.0)

    def test_the_hand_over_reaches_the_window_end_plus_the_stagger(self):
        reach = load_writer().hand_over_reach
        # Two 220-latent windows over a 1,433-frame take: the first ends at frame 748, the beat cut is at 715.
        self.assertAlmostEqual(
            reach({"starts": [0, 202], "window": 220, "frame_cuts": [0, 715, 1433]}, 14), 33 / 24
        )
        # An inner window that stagger starts up to 14 latents later ends that much later too.
        plan = {
            "starts": [0, 100, 205, 307],
            "window": 120,
            "frame_cuts": [0, 362, 723, 1088, 1450],
        }
        self.assertAlmostEqual(reach(plan, 14), (795 - 723) / 24)

    def test_the_resolved_options_overlap_wins_then_the_graph_context(self):
        writer = load_writer()
        linked = {
            "1": {
                "class_type": "MMH3LongTake",
                "inputs": {"continuity": {"overlap_seconds": ["9", 0]}},
            }
        }
        self.assertEqual(
            writer.run_overlap({"take": {"overlap_seconds": 5.0}}, {"overlap": 3.0}, linked), 5.0
        )
        self.assertEqual(writer.run_overlap({}, {"overlap": 3.0}, linked), 3.0)
        self.assertEqual(
            writer.run_overlap(None, None, linked), writer.take_defaults()["overlap_seconds"]
        )
        view = writer.graph_view(json.dumps({"continuity": "one take", "overlap": 4.5}), None)
        self.assertEqual(view["overlap"], 4.5)


def long_take(continuity):
    return {"class_type": "MMH3LongTake", "inputs": {"continuity": continuity, "shot_count": 3}}


class ContinuityFromTheGraph(unittest.TestCase):
    def setUp(self):
        self.read = load_writer().continuity_in_graph

    def test_reads_the_long_take_node(self):
        self.assertEqual(
            self.read({"4": long_take("one take"), "5": {"class_type": "Other", "inputs": {}}}),
            "one take",
        )
        self.assertEqual(self.read({"4": long_take("relay")}), "relay")
        self.assertEqual(
            self.read({"4": long_take({"continuity": "one take", "overlap_seconds": 4.0})}),
            "one take",
        )

    def test_no_long_take_is_a_relay(self):
        self.assertEqual(self.read({"5": {"class_type": "Other", "inputs": {}}}), "relay")
        self.assertEqual(self.read(None), "relay")

    def test_two_that_disagree_or_a_linked_one_ask_for_a_choice(self):
        with self.assertRaisesRegex(ValueError, "both"):
            self.read({"4": long_take("one take"), "6": long_take("relay")})
        with self.assertRaisesRegex(ValueError, "linked"):
            self.read({"4": long_take(["9", 0])})
        self.assertEqual(self.read({"4": long_take("relay"), "6": long_take("relay")}), "relay")

    def test_the_app_context_is_an_input_and_wins_over_the_hidden_prompt(self):
        view = load_writer().graph_view
        context = json.dumps({"continuity": "one take"})
        self.assertEqual(
            view(context, {"4": long_take("relay")}),
            {"continuity": "one take"},
        )
        self.assertEqual(
            view(json.dumps({"continuity": "relay"}), None),
            {"continuity": "relay"},
        )

    def test_without_it_the_hidden_prompt_is_read(self):
        view = load_writer().graph_view
        for empty in ("", "not json", '{"continuity": "sideways"}'):
            self.assertEqual(
                view(empty, {"4": long_take("one take")}),
                {"continuity": "one take"},
            )

    def test_an_explicit_continuity_is_not_inferred_from_a_graph_that_cannot_be_read(self):
        view = load_writer().graph_view
        linked = {"4": long_take(["9", 0])}
        with self.assertRaisesRegex(ValueError, "linked"):
            view("", linked)
        self.assertEqual(
            view("", linked, "relay"),
            {"continuity": "relay"},
        )
        split = {"4": long_take("one take"), "6": long_take("relay")}
        self.assertEqual(view("", split, "one take")["continuity"], "one take")

    def test_the_node_takes_the_context_as_a_plain_input(self):
        node = load_writer().MMH3ShotPromptWriter
        self.assertIn("graph_context", node.INPUT_TYPES()["optional"])
        self.assertFalse(hasattr(node, "IS_CHANGED"))


if __name__ == "__main__":
    unittest.main()
