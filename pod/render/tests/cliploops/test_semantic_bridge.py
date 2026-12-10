"""The semantic bridge moves only the text tokens of every encoded beat, by the released formula."""

import importlib.util
import tempfile
import unittest
from pathlib import Path

torch = __import__("pytest").importorskip("torch")
safetensors_torch = __import__("pytest").importorskip("safetensors.torch")

PACK = Path(__file__).resolve().parents[2] / "custom_nodes" / "ComfyUI-MMH3-ClipLoops"


def load_bridge():
    spec = importlib.util.spec_from_file_location("cliploops_bridge", PACK / "bridge.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def released(h, weights, alpha):
    """The BUNNY H3 Conditioning Bridge's own steps (nodes.py, _apply_bridge) with per_token matching, in fp32."""
    x = h / torch.sqrt(h.pow(2).mean(-1, keepdim=True) + 1e-6)
    for index, name in enumerate(("fc1", "fc2", "fc3")):
        x = torch.nn.functional.linear(x, weights[f"{name}.weight"], weights[f"{name}.bias"])
        if index < 2:
            x = torch.nn.functional.silu(x)
    x = x * (
        torch.sqrt(h.pow(2).mean(-1, keepdim=True) + 1e-8)
        / torch.sqrt(x.pow(2).mean(-1, keepdim=True) + 1e-8)
    )
    return h + alpha * (x - h)


class SemanticBridge(unittest.TestCase):
    def setUp(self):
        torch.manual_seed(0)
        self.weights = {
            "fc1.weight": torch.randn(8, 5120) * 0.02,
            "fc1.bias": torch.randn(8) * 0.02,
            "fc2.weight": torch.randn(8, 8) * 0.2,
            "fc2.bias": torch.randn(8) * 0.02,
            "fc3.weight": torch.randn(5120, 8) * 0.2,
            "fc3.bias": torch.randn(5120) * 0.02,
        }
        self.folder = tempfile.TemporaryDirectory()
        self.path = Path(self.folder.name) / "bridge.safetensors"
        safetensors_torch.save_file(self.weights, str(self.path))
        self.bridge = load_bridge()
        self.settings = self.bridge.spec(self.path, 0.15, "per_token")

    def tearDown(self):
        self.folder.cleanup()

    def test_text_tokens_follow_the_released_formula_and_picture_tokens_stay(self):
        context = torch.randn(1, 6, 5120)
        tags = torch.tensor([1, 1, 0, 0, 1, 1])
        cpu = torch.device("cpu")
        [[out, meta]] = self.bridge.apply(
            [[context, {"minimax_token_tags": tags}]], self.settings, cpu
        )
        text = tags == 1
        expected = released(context[:, text], self.weights, 0.15)
        torch.testing.assert_close(out[:, text], expected, rtol=1e-4, atol=1e-4)
        torch.testing.assert_close(out[:, ~text], context[:, ~text])
        self.assertEqual(meta["mmh3_semantic_bridge"]["alpha"], 0.15)

    def test_every_beat_segment_is_bridged(self):
        beats = (torch.randn(1, 4, 5120), torch.randn(1, 5, 5120))
        meta = {
            "h3forge_prompt_segments": beats,
            "h3forge_prompt_segment_tags": (
                torch.ones(4, dtype=torch.long),
                torch.ones(5, dtype=torch.long),
            ),
        }
        [[_, out]] = self.bridge.apply([[beats[0], meta]], self.settings, torch.device("cpu"))
        for beat, bridged in zip(beats, out["h3forge_prompt_segments"], strict=True):
            torch.testing.assert_close(
                bridged, released(beat, self.weights, 0.15), rtol=1e-4, atol=1e-4
            )

    def test_no_bridge_or_zero_strength_leaves_the_conditioning_alone(self):
        conditioning = [[torch.randn(1, 3, 5120), {}]]
        self.assertIs(self.bridge.apply(conditioning, None), conditioning)
        self.assertIsNone(self.bridge.spec(self.path, 0.0, "per_token"))
