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


def fake_loader(name, function, inputs):
    def INPUT_TYPES(cls):
        return {"required": inputs}

    def run(self, **values):
        return ((name, values),)

    return type(
        name, (), {"INPUT_TYPES": classmethod(INPUT_TYPES), "FUNCTION": function, function: run}
    )


LOADERS = {
    "UNETLoader": fake_loader(
        "UNETLoader",
        "load_unet",
        {
            "unet_name": (["other.safetensors", "MiniMax-H3-Ref2VA.safetensors"],),
            "weight_dtype": (["default", "fp8_e4m3fn"],),
        },
    ),
    "CLIPLoader": fake_loader(
        "CLIPLoader",
        "load_clip",
        {
            "clip_name": (["t5.safetensors", "gemma_h3.safetensors"],),
            "type": (["flux", "minimax_h3"],),
            "device": (["default", "cpu"], {"advanced": True}),
        },
    ),
    "VAELoader": fake_loader(
        "VAELoader",
        "load_vae",
        {"vae_name": (["h3_audio_vae.safetensors", "h3_video_vae.safetensors"],)},
    ),
}


def load_models(mappings):
    module_nodes = types.SimpleNamespace(NODE_CLASS_MAPPINGS=mappings)
    with mock.patch.dict(sys.modules, {"nodes": module_nodes}):
        spec = importlib.util.spec_from_file_location("models_under_test", MODELS)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    module.nodes = module_nodes
    return module


class ModelsNode(unittest.TestCase):
    def test_defaults_pick_the_h3_files(self):
        required = load_models(LOADERS).MMH3Models.INPUT_TYPES()["required"]
        self.assertEqual(required["unet_name"][1]["default"], "MiniMax-H3-Ref2VA.safetensors")
        self.assertEqual(required["clip_name"][1]["default"], "gemma_h3.safetensors")
        self.assertEqual(required["clip_type"][1]["default"], "minimax_h3")
        self.assertEqual(required["video_vae"][1]["default"], "h3_video_vae.safetensors")
        self.assertEqual(required["audio_vae"][1]["default"], "h3_audio_vae.safetensors")

    def test_loads_through_comfys_loaders(self):
        models = load_models(LOADERS)
        model, bundle = models.MMH3Models().load("u", "default", "c", "minimax_h3", "cpu", "v", "a")
        self.assertEqual(model, ("UNETLoader", {"unet_name": "u", "weight_dtype": "default"}))
        self.assertEqual(
            bundle["text_encoder"][1], {"clip_name": "c", "type": "minimax_h3", "device": "cpu"}
        )
        self.assertEqual(
            (bundle["video_vae"][1], bundle["audio_vae"][1]), ({"vae_name": "v"}, {"vae_name": "a"})
        )

    def test_device_is_read_from_the_optional_inputs(self):
        # ComfyUI 0.46 declares CLIPLoader's device as an optional (advanced) input, not a required one.
        def optional_device(cls):
            return {
                "required": {"clip_name": (["gemma_h3.safetensors"],), "type": (["minimax_h3"],)},
                "optional": {"device": (["default", "cpu"], {"advanced": True})},
            }

        clip = fake_loader("CLIPLoader", "load_clip", {})
        clip.INPUT_TYPES = classmethod(optional_device)
        models = load_models({**LOADERS, "CLIPLoader": clip})
        self.assertEqual(
            models.MMH3Models.INPUT_TYPES()["required"]["clip_device"][0], ["default", "cpu"]
        )
        _, bundle = models.MMH3Models().load(
            "u", "default", "gemma_h3.safetensors", "minimax_h3", "cpu", "v", "a"
        )
        self.assertEqual(bundle["text_encoder"][1]["device"], "cpu")

    def test_a_loader_without_device_still_validates_default(self):
        clip = fake_loader(
            "CLIPLoader", "load_clip", {"clip_name": (["c"],), "type": (["minimax_h3"],)}
        )
        models = load_models({**LOADERS, "CLIPLoader": clip})
        self.assertEqual(models.MMH3Models.INPUT_TYPES()["required"]["clip_device"][0], ["default"])
        _, bundle = models.MMH3Models().load("u", "default", "c", "minimax_h3", "default", "v", "a")
        self.assertNotIn("device", bundle["text_encoder"][1])

    def test_missing_loaders_still_load_the_node_list(self):
        self.assertEqual(load_models({}).MMH3Models.INPUT_TYPES()["required"]["unet_name"][0], [])

    def test_owned_settings_win_only_when_set(self):
        models = load_models(LOADERS)
        self.assertEqual(models.owned({"crf": 12}, "crf", 18), 12)
        self.assertEqual(models.owned({}, "crf", 18), 18)
        self.assertEqual(models.owned({"crf": None}, "crf", 18), 18)

    def test_separate_sockets_win_over_the_bundle(self):
        models = load_models(LOADERS)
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
