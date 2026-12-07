"""A cancelled GPT Image request keeps running; requeueing the same request must join it, not pay again."""

import importlib
import json
import sys
import threading
import types
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import mock

PACK = Path(__file__).resolve().parents[2] / "custom_nodes" / "ComfyUI-MMH3-ClipLoops"


def load_gpt_image():
    stubs = {
        name: mock.MagicMock()
        for name in (
            "numpy",
            "torch",
            "PIL",
            "requests",
            "comfy",
            "comfy.model_management",
            "comfy_api",
            "comfy_api.latest",
            "folder_paths",
            "server",
        )
    }
    package = types.ModuleType("clip_loops")
    package.__path__ = [str(PACK)]
    with mock.patch.dict(sys.modules, {**stubs, "clip_loops": package}):
        module = importlib.import_module("clip_loops.gpt_image")
    module.mm = mock.MagicMock()
    return module


class Interrupted(Exception):
    pass


class RequeueJoinsRunningRequest(unittest.TestCase):
    def setUp(self):
        self.gpt = load_gpt_image()
        self.folder = TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.release = threading.Event()
        self.calls = 0

    def work(self):
        self.calls += 1
        self.release.wait(10)
        path = Path(self.folder.name) / "image_key.json"
        (path.parent / "image_key_1.png").write_bytes(b"png")
        path.write_text(json.dumps({"files": ["image_key_1.png"]}))
        return path, {"files": ["image_key_1.png"]}

    def cancel_first_wait(self):
        self.gpt.mm.throw_exception_if_processing_interrupted.side_effect = Interrupted
        with self.assertRaises(Interrupted):
            self.gpt.wait_for(self.work, "model", lambda _: None, "key")
        self.gpt.mm.throw_exception_if_processing_interrupted.side_effect = None

    def test_requeue_while_the_request_runs_sends_one_request(self):
        self.cancel_first_wait()
        threading.Timer(0.2, self.release.set).start()
        path, record = self.gpt.wait_for(self.work, "model", lambda _: None, "key")
        self.assertEqual(self.calls, 1)
        self.assertEqual(record["files"], ["image_key_1.png"])
        self.assertTrue(path.exists())

    def test_a_failed_request_is_tried_again(self):
        def fail():
            self.calls += 1
            raise RuntimeError("OpenAI answered without an image.")

        with self.assertRaises(RuntimeError):
            self.gpt.wait_for(fail, "model", lambda _: None, "key")
        self.release.set()
        self.gpt.wait_for(self.work, "model", lambda _: None, "key")
        self.assertEqual(self.calls, 2)

    def test_a_finished_request_whose_files_were_removed_is_sent_again(self):
        self.release.set()
        path, record = self.gpt.wait_for(self.work, "model", lambda _: None, "key")
        (path.parent / record["files"][0]).unlink()
        self.gpt.wait_for(self.work, "model", lambda _: None, "key")
        self.assertEqual(self.calls, 2)


if __name__ == "__main__":
    unittest.main()
