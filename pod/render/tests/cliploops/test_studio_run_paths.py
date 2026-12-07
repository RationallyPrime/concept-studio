"""The Run folder node's paths: studio runs mirror the production tree, scratch runs stay in MMH3_sequences."""

import importlib
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

PACK = Path(__file__).resolve().parents[2] / "custom_nodes" / "ComfyUI-MMH3-ClipLoops"
SHOT = "SH07-Arrival"
STUDIO = f"production/projects/Example Film/scenes/Morning arrival/shots/{SHOT}/runs/SH07-RUN"


class StudioRunPathTests(unittest.TestCase):
    def setUp(self):
        self.output = tempfile.TemporaryDirectory()
        folder_paths = types.SimpleNamespace(get_output_directory=lambda: self.output.name)
        stubs = {
            name: mock.MagicMock()
            for name in ("numpy", "torch", "PIL", "PIL.Image", "comfy", "comfy.model_management")
        }
        package = types.ModuleType("clip_loops")
        package.__path__ = [str(PACK)]
        with mock.patch.dict(
            sys.modules, {**stubs, "folder_paths": folder_paths, "clip_loops": package}
        ):
            sys.modules.pop("clip_loops.runs", None)
            self.runs = importlib.import_module("clip_loops.runs")
        self.addCleanup(self.output.cleanup)

    def test_studio_fields_mirror_the_tree(self):
        self.assertEqual(
            self.runs.run_base("SH07-RUN", " Example Film ", "Morning arrival", SHOT), STUDIO
        )
        expected = Path(self.output.name).resolve() / STUDIO
        self.assertEqual(self.runs.run_path(STUDIO), expected)

    def test_studio_shot_accepts_an_app_folder_identifier(self):
        self.assertEqual(
            self.runs.run_base("run", "project", "scene", "shot-42"),
            "production/projects/project/scenes/scene/shots/shot-42/runs/run",
        )

    def test_empty_fields_are_a_scratch_run(self):
        self.assertEqual(self.runs.run_base("SH-07"), "MMH3_sequences/SH-07")
        self.assertEqual(self.runs.run_path("MMH3_sequences/SH-07").name, "SH-07")

    def test_refuses_partial_or_unsafe_fields(self):
        for fields in (
            ("Example Film", "", ""),
            ("Example Film", "Morning arrival", "../shot"),
            ("Example Film", "Morning arrival", ".."),
            ("..", "Morning arrival", SHOT),
            ("Example Film", "a/b", SHOT),
        ):
            with self.assertRaises(ValueError, msg=fields):
                self.runs.run_base("run", *fields)
        with self.assertRaises(ValueError):
            self.runs.run_base("../run", "Example Film", "Morning arrival", SHOT)

    def test_refuses_paths_outside_the_run_roots(self):
        for run in (
            "",
            "..",
            "elsewhere",
            "MMH3_sequences",
            "production/projects",
            "MMH3_sequences/../../x",
        ):
            with self.assertRaises(ValueError, msg=run):
                self.runs.run_path(run)

    def test_files_take_the_shot_id_in_a_studio_run(self):
        directory = self.runs.run_directory(STUDIO + "_010")
        self.assertEqual(self.runs.shot_stem(directory, 1), "SH07-Take001")
        for name in (
            "SH07-Take001.mp4",
            "SH07-Take001_last.png",
            "SH07-Take002.mp4",
            "SH07-Take0010.mp4",
        ):
            (directory / name).touch()
        self.assertEqual(
            [path.name for path in self.runs.clip_files(directory, 1)],
            ["SH07-Take001.mp4", "SH07-Take001_last.png"],
        )
        self.assertTrue(self.runs.has_clips(directory))

    def test_scratch_runs_keep_their_file_names(self):
        directory = self.runs.run_directory("MMH3_sequences/SH-07_010")
        self.assertEqual(self.runs.shot_stem(directory, 1), "shot_0001")
        (directory / "clip_0001.mp4").touch()
        self.assertEqual(
            [path.name for path in self.runs.clip_files(directory, 1)], ["clip_0001.mp4"]
        )

    def test_numbered_folders_stay_under_the_shot(self):
        self.runs.run_directory(STUDIO + "_001")
        (Path(self.output.name) / (STUDIO + "_001") / "SH07-Take001.mp4").touch()
        self.assertEqual(self.runs.next_free_run(STUDIO, 0, False), (STUDIO + "_002", 2))


if __name__ == "__main__":
    unittest.main()
