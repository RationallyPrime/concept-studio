"""Small matrices exercise source layout changes without downloading checkpoints."""

import pytest

torch = pytest.importorskip("torch")
pytest.importorskip("safetensors")

from pod.render.solar_fusion import TARGET, fuse, quantize  # noqa: E402


class Pair:
    def __init__(self, gain):
        self.gain = gain

    def get_tensor(self, key):
        if key.endswith("lora_A.weight"):
            return torch.eye(2)
        if ".ff.net." in key:
            return torch.arange(8).view(4, 2).float() * self.gain
        return torch.eye(2) * {"q": 1, "k": 2, "v": 3}[key.split(".")[-3][-1]] * self.gain

    def metadata(self):
        return {"alpha": "1"}


def test_solar_merge():
    used = set()
    qkv = fuse(
        torch.zeros(6, 2),
        TARGET.fullmatch("blocks.0.attn.qkv_proj.weight"),
        [Pair(1), Pair(3)],
        used,
    )
    torch.testing.assert_close(qkv, torch.cat([torch.eye(2) * x for x in [2, 4, 6]]))
    assert len(used) == 6
    ff = fuse(
        torch.zeros(4, 2),
        TARGET.fullmatch("token_refiner.blocks.1.mlp.fc1.weight"),
        [Pair(1), Pair(3)],
        used,
    )
    torch.testing.assert_close(ff, torch.tensor([[8, 10], [12, 14], [0, 2], [4, 6]]).float())
    assert "token_refiner.refiner_blocks.1.ff.net.0.proj.lora_A.weight" in used


@pytest.mark.parametrize("kind", ["int8", "nvfp4"])
def test_solar_format(kind):
    pytest.importorskip("comfy_kitchen")
    data = quantize(torch.randn(256, 256), kind)
    assert data["weight"].shape == (256, 256 if kind == "int8" else 128)
    assert data["comfy_quant"].dtype == torch.uint8
    assert torch.isfinite(data["weight_scale"].float()).all()
    assert ("weight_scale_2" in data) == (kind == "nvfp4")


def test_mask_encloses_only_intersecting_h3_groups():
    from pod.render.custom_nodes.StudioCellMask import StudioCellMask

    source = {"samples": torch.zeros(1, 24, 12, 32, 56)}
    mask = StudioCellMask().mask(source, 320, 320, 288, 192, 13, 39)[0]["noise_mask"]
    assert mask.shape == (12, 1, 32, 56)
    assert not mask[:4].any()
    assert mask[4:, 0, 20:32, 20:38].all()
    assert mask.sum() == 8 * 12 * 18
    assert "noise_mask" not in source
    result = StudioCellMask().mask(source, 0, 0, 32, 32, 16, 18)[0]["noise_mask"]
    assert result.sum() == 8 and result[4:6].sum() == 8
    with pytest.raises(ValueError):
        StudioCellMask().mask(source, 1, 0, 32, 32, 0, 1)


def test_speech_context_uses_audio_clock_not_fps_rounded_per_frame(monkeypatch):
    from pathlib import Path

    monkeypatch.syspath_prepend(str(Path(__file__).parents[2] / "scripts"))
    from perform_line import voice_windows

    hidden = torch.arange(1, 1501).view(1, 1500, 1, 1).expand(1, -1, 5, 384)
    windows = voice_windows(hidden, 158)
    assert windows.shape == (158, 50, 384)
    assert windows[0, :25].eq(0).all()
    assert windows[0, 25, 0] == 1
    assert windows[24, 25, 0] == 51
    assert windows[144, 25, 0] == 301
    assert windows[-1, -1, 0] == 0
