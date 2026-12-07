"""MMH3 • References: picks built RefPack sets, RefMods and pictures, and compiles cockpit prompts for a set."""

import importlib.util
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

REFERENCES = (
    Path(__file__).resolve().parents[2]
    / "custom_nodes"
    / "ComfyUI-MMH3-ClipLoops"
    / "references.py"
)

SET = {
    "target": "h3",
    "groups": [
        {
            "role": "character",
            "role_id": 1,
            "alias": "Chestnut",
            "name": "chestnut",
            "entries": [{"kind": "image"}, {"kind": "image"}],
        },
        {"role": "motion", "role_id": 1, "name": "walk", "entries": [{"kind": "video"}]},
        {
            "role": "location",
            "role_id": 1,
            "alias": "Courtyard",
            "name": "courtyard",
            "entries": [{"kind": "image"}],
        },
    ],
}


class SetLoader:
    loaded = []

    def load(self, filename):
        SetLoader.loaded.append(filename)
        return ({"target": "h3", "groups": [dict(SET["groups"][0], name=filename)]},)


class Merge:
    def merge(self, bundle_1, bundle_2, **more):
        groups = bundle_1["groups"] + bundle_2["groups"]
        for key in sorted(more):
            groups += more[key]["groups"]
        return ({"target": "h3", "groups": groups},)


class ModsLoader:
    seen = None

    @classmethod
    def INPUT_TYPES(cls):
        return {"required": {"mod_1": (["(none)", "midnight_v2", "studio_hall_v2"],)}}

    def load(self, show_info=False, **kwargs):
        ModsLoader.seen = kwargs
        return ([("mod", kwargs["strength_1"])] * kwargs["copies_1"],)


class Bridge:
    seen = None

    def arm(self, model, mods, enable=True, retention=1.0):
        Bridge.seen = (model, len(mods), enable, retention)
        return (f"{model}+bridge", mods, "ok")


class PerBeat:
    seen = None

    def patch(self, model, mods, beats):
        PerBeat.seen = beats
        return (f"{model}+beats",)


def load(mappings):
    module_nodes = types.SimpleNamespace(NODE_CLASS_MAPPINGS=mappings)
    with mock.patch.dict(sys.modules, {"nodes": module_nodes}):
        spec = importlib.util.spec_from_file_location("references_under_test", REFERENCES)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    module.nodes = module_nodes
    return module


ALL = {
    "BExplainsLoadRefPacksReferences": SetLoader,
    "BExplainsMergeRefPackBundles": Merge,
    "MiniMaxH3RefModsLoader": ModsLoader,
    "MiniMaxH3RefModContinuumBridge": Bridge,
    "H3ForgeBeatRefMods": PerBeat,
}


class FakeCore:
    """Stand-in for ComfyUI-MiniMax-H3-RefPacks core.assemble: a six-section prompt with placeholder sound."""

    seen = None

    def assemble(self, references, prompt, task, auto_outfit=True, allow_raw_prompt=False):
        FakeCore.seen = (prompt, task, allow_raw_prompt)
        text = prompt.replace("<Chestnut>", "<Subject 1>")
        return (
            "subject_definitions:\n<Subject 1> is one person shown in <Picture 1> and <Picture 2>.\n\nsummary:\n"
            + text
            + "\n\nretention_analysis:\nkeep\n\ndetailed_description:\n"
            + text
            + "\n\noverall_soundscape:\nNo dialogue.\n\nnon_diegetic_music:\nNo music is requested.",
            [],
            [],
            "",
        )


class ChoiceTests(unittest.TestCase):
    def test_lists_sets_then_mods(self):
        refs = load(ALL)
        self.assertEqual(
            refs.list_choices(
                ["b.references.safetensors", "loose.safetensors", "a.references.safetensors"],
                ["(none)", "midnight_v2"],
            ),
            [
                "(none)",
                "refpack: a.references.safetensors",
                "refpack: b.references.safetensors",
                "refmod: midnight_v2",
            ],
        )

    def test_mod_names_come_from_the_loader(self):
        self.assertIn("refmod: studio_hall_v2", load(ALL).list_choices([], None))

    def test_parse(self):
        refs = load(ALL)
        self.assertEqual(refs.parse_choice("(none)"), (None, ""))
        self.assertEqual(refs.parse_choice("refmod: midnight_v2"), ("refmod", "midnight_v2"))
        with self.assertRaises(ValueError):
            refs.parse_choice("midnight_v2")

    def test_describe_numbers_pictures_before_videos(self):
        lines = load(ALL).describe_set(SET)
        self.assertEqual(lines[0], "  <Chestnut> character 'chestnut': Picture 1, Picture 2")
        self.assertEqual(lines[1], "  <Motion 1> motion 'walk': Video 1")
        self.assertEqual(lines[2], "  <Courtyard> location 'courtyard': Picture 3")


class CompileTests(unittest.TestCase):
    def test_description_goes_through_the_compiler_and_sound_is_the_shots_own(self):
        refs = load(ALL)
        composed = (
            "integrated_multimodal_description: Photorealistic. <Chestnut> crosses the yard.\n\n"
            "overall_soundscape: Wind and hoofbeats.\n\nnon_diegetic_music: Low drums."
        )
        out = refs.compile_refpack_prompt(FakeCore(), SET, composed)
        self.assertEqual(
            FakeCore.seen, ("Photorealistic. <Chestnut> crosses the yard.", "h3_video", False)
        )
        self.assertIn("detailed_description:\nPhotorealistic. <Subject 1> crosses the yard.", out)
        self.assertIn("overall_soundscape:\nWind and hoofbeats.", out)
        self.assertIn("non_diegetic_music:\nLow drums.", out)
        self.assertNotIn("No dialogue.", out)

    def test_compiler_defaults_stay_when_the_shot_has_no_sound(self):
        out = load(ALL).compile_refpack_prompt(
            FakeCore(), SET, "integrated_multimodal_description: <Chestnut> rests."
        )
        self.assertIn("overall_soundscape:\nNo dialogue.", out)


class NodeTests(unittest.TestCase):
    def setUp(self):
        SetLoader.loaded = []

    def collect(self, **kwargs):
        refs = load(ALL)
        with mock.patch.object(refs, "list_choices", lambda *a: ["(none)"]):
            return refs, refs.MMH3References().collect("model", **kwargs)["result"]

    def test_two_sets_are_merged_in_order(self):
        _, (model, bundle, preview) = self.collect(
            item_1="refpack: a.references.safetensors", item_2="refpack: b.references.safetensors"
        )
        self.assertEqual(model, "model")
        self.assertEqual(SetLoader.loaded, ["a.references.safetensors", "b.references.safetensors"])
        self.assertEqual(
            bundle["set_files"], ["a.references.safetensors", "b.references.safetensors"]
        )
        self.assertEqual(len(bundle["set"]["groups"]), 2)
        self.assertIn("<Chestnut>", preview)

    def test_refmods_go_on_the_model_line_with_their_settings(self):
        _, (model, bundle, _preview) = self.collect(
            item_1="refmod: midnight_v2",
            item_3="refmod: studio_hall_v2",
            refmod_strength=0.9,
            refmod_copies=2,
            refmod_retention=1.0,
            refmods_per_beat="midnight | studio",
        )
        self.assertEqual(model, "model+bridge+beats")
        self.assertEqual(ModsLoader.seen["mod_1"], "midnight_v2")
        self.assertEqual(ModsLoader.seen["mod_2"], "studio_hall_v2")
        self.assertEqual((ModsLoader.seen["strength_2"], ModsLoader.seen["copies_2"]), (0.9, 2))
        self.assertEqual(Bridge.seen[2:], (True, 1.0))
        self.assertEqual(PerBeat.seen, "midnight | studio")
        self.assertIsNone(bundle["set"])
        self.assertEqual(bundle["mods"], ["midnight_v2", "studio_hall_v2"])

    def test_no_per_beat_node_without_a_beat_spec(self):
        PerBeat.seen = None
        _, (model, _, _) = self.collect(item_1="refmod: midnight_v2")
        self.assertEqual(model, "model+bridge")
        self.assertIsNone(PerBeat.seen)

    def test_pictures_without_gaps(self):
        _, (_, bundle, preview) = self.collect(picture_1="p1", picture_2="p2")
        self.assertEqual(bundle["pictures"], ["p1", "p2"])
        self.assertIn("<Picture 1> to <Picture 2>", preview)
        with self.assertRaises(ValueError):
            self.collect(picture_2="p2")

    def test_sets_and_pictures_do_not_mix(self):
        with self.assertRaises(ValueError):
            self.collect(item_1="refpack: a.references.safetensors", picture_1="p1")

    def test_missing_pack_is_named(self):
        refs = load({})
        with self.assertRaisesRegex(RuntimeError, "ComfyUI-RefPacks"):
            refs.MMH3References().collect("model", item_1="refpack: a.references.safetensors")

    def test_nothing_picked(self):
        _, (model, bundle, preview) = self.collect()
        self.assertEqual((model, bundle["set"], bundle["pictures"]), ("model", None, []))
        self.assertEqual(preview, "No references picked.")

    def test_labels_and_scene_frames_travel_in_the_bundle(self):
        _, (_, bundle, preview) = self.collect(
            item_1="refmod: midnight_v2",
            item_2="refmod: studio_hall_v2",
            picture_1="p1",
            start_frame="s",
            end_frame="e",
            labels="midnight: Midnight, a large black horse\nhall: the hall, red brick\n"
            "Picture 1: Morgan, a slight young woman\nnobody: unknown",
        )
        self.assertEqual(
            bundle["labels"]["refmods"],
            {
                "midnight_v2": "Midnight, a large black horse",
                "studio_hall_v2": "the hall, red brick",
            },
        )
        self.assertEqual(bundle["labels"]["pictures"], ["Morgan, a slight young woman"])
        self.assertEqual(bundle["labels"]["unmatched"], ["nobody: unknown"])
        self.assertEqual((bundle["start_frame"], bundle["end_frame"]), ("s", "e"))
        self.assertIn("ignored", preview)
        self.assertIn("start frame and end frame", preview)

    def test_a_set_keeps_its_alias_lines(self):
        _, (_, bundle, _) = self.collect(item_1="refpack: a.references.safetensors")
        self.assertTrue(any("<Chestnut>" in line for line in bundle["set_lines"]))


class LabelTests(unittest.TestCase):
    def test_a_shared_part_of_two_names_matches_neither(self):
        refs = load(ALL)
        named = refs.parse_labels(
            "m: someone", ["morgan_v1.safetensors", "morgan_v2.safetensors"], 0
        )
        self.assertEqual((named["refmods"], named["unmatched"]), ({}, ["m: someone"]))

    def test_exact_name_beats_a_partial_one(self):
        refs = load(ALL)
        named = refs.parse_labels(
            "morgan_v2: her", ["morgan_v2.safetensors", "morgan_v2b.safetensors"], 0
        )
        self.assertEqual(named["refmods"], {"morgan_v2.safetensors": "her"})

    def test_picture_past_the_last_is_not_matched(self):
        refs = load(ALL)
        named = refs.parse_labels("<Picture 3>: x", [], 2)
        self.assertEqual((named["pictures"], named["unmatched"]), (["", ""], ["<Picture 3>: x"]))


class WriterCastTests(unittest.TestCase):
    def writer(self):
        from test_writer_skill import load_writer

        return load_writer()

    def test_cast_fills_the_writer_where_its_own_sockets_are_empty(self):
        writer = self.writer()
        cast = writer.cast_view(
            {
                "pictures": ["p1", "p2"],
                "mods": ["midnight_v2"],
                "set_lines": [],
                "labels": {
                    "pictures": ["Morgan"],
                    "refmods": {"midnight_v2": "Midnight, a black horse"},
                },
                "start_frame": "s",
                "end_frame": None,
            },
            [None] * 4,
            [],
            "",
            None,
            "own end",
        )
        self.assertEqual(cast["slots"], ["p1", "p2"])
        self.assertEqual(cast["labels"], ["Morgan", writer.UNLABELLED])
        self.assertEqual(cast["refmods"], "Midnight, a black horse")
        self.assertTrue(cast["pictures_from_cast"])
        self.assertEqual((cast["start_frame"], cast["end_frame"]), ("s", "own end"))

    def test_the_writers_own_sockets_and_refmod_text_win(self):
        writer = self.writer()
        cast = writer.cast_view(
            {
                "pictures": ["p1"],
                "mods": ["midnight_v2"],
                "labels": {"pictures": ["x"], "refmods": {"midnight_v2": "from cast"}},
            },
            ["own", None],
            ["mine"],
            "typed here",
            None,
            None,
        )
        self.assertEqual(
            (cast["slots"], cast["labels"], cast["refmods"]),
            (["own", None], ["mine"], "typed here"),
        )
        self.assertFalse(cast["pictures_from_cast"])

    def test_a_refpack_run_is_told_to_write_aliases(self):
        writer = self.writer()
        self.assertIn("alias", writer.system_prompt("relay", False, refpack=True))
        self.assertNotIn("RefPack set is loaded", writer.system_prompt("relay", False))
        self.assertIsNone(writer.cast_view(None, [], [], "", None, None))


if __name__ == "__main__":
    unittest.main()
