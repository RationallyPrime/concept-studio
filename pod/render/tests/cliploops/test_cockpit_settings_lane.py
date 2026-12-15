"""The settings lane: Shot settings, Run and Enhance settings put what they own on the options wire, and MMH3 • Models
carries the text encoder and both VAEs on one wire."""

import importlib.util
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

from test_cockpit_lazy_model import load_cockpit

MODELS = (
    Path(__file__).resolve().parents[2] / "custom_nodes" / "ComfyUI-MMH3-ClipLoops" / "models.py"
)


class Loader:
    FUNCTION = "load"

    @classmethod
    def INPUT_TYPES(cls):
        return {"optional": {"device": (["default", "cpu"], {"advanced": True})}}

    def load(self, **values):
        return (values,)


def load_models(mappings):
    module_nodes = types.SimpleNamespace(NODE_CLASS_MAPPINGS=mappings)
    with mock.patch.dict(sys.modules, {"nodes": module_nodes}):
        spec = importlib.util.spec_from_file_location("models_under_test", MODELS)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    module.nodes = module_nodes
    return module


class ModelsNode(unittest.TestCase):
    def test_optional_device_and_separate_vaes_survive_loading(self):
        models = load_models(dict.fromkeys(("UNETLoader", "CLIPLoader", "VAELoader"), Loader))
        settings = models.MMH3Models.INPUT_TYPES()["required"]
        self.assertEqual(settings["clip_device"][0], ["default", "cpu"])
        model, bundle = models.MMH3Models().load(
            "u", "default", "c", "minimax_h3", "cpu", "video", "audio"
        )
        self.assertEqual(model, {"unet_name": "u", "weight_dtype": "default"})
        self.assertEqual(
            bundle["text_encoder"], {"clip_name": "c", "type": "minimax_h3", "device": "cpu"}
        )
        self.assertEqual(bundle["video_vae"]["vae_name"], "video")
        self.assertEqual(bundle["audio_vae"]["vae_name"], "audio")

    def test_missing_loaders_still_load_the_node_list(self):
        self.assertEqual(load_models({}).MMH3Models.INPUT_TYPES()["required"]["unet_name"][0], [])

    def test_separate_sockets_win_over_the_bundle(self):
        models = load_models({})
        bundle = {"text_encoder": "te", "video_vae": "vv", "audio_vae": "av"}
        self.assertEqual(models.models_of(bundle, None, "mine", None), ("te", "mine", "av"))
        self.assertEqual(models.models_of(None, "t", "v", "a"), ("t", "v", "a"))


class ShotSettingsOnTheWire(unittest.TestCase):
    def test_size_and_length_ride_on_the_options(self):
        cockpit = load_cockpit()
        with (
            mock.patch.object(cockpit, "grid_canvas", return_value=(512, 928)),
            mock.patch.object(cockpit, "seconds_to_frames", return_value=243),
        ):
            cockpit.MMH3ShotSettings.execute(
                {"aspect_ratio": "9:16", "megapixels": 0.5}, 10.0, {"run_base": "x"}
            )
        args = cockpit.io.NodeOutput.call_args.args
        self.assertEqual(args[:4], (512, 928, 243, 10.0))
        self.assertEqual(
            args[4],
            {"run_base": "x", "width": 512, "height": 928, "frames_per_shot": 243, "seconds": 10.0},
        )


if __name__ == "__main__":
    unittest.main()
