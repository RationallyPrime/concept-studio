"""CPU checks for reusing the middle blocks of a 30-step take."""

import json

import pytest
import torch
from safetensors.torch import load_file
from torch import nn

from pod.render import h3_int8, h3_quant, singularity
from pod.render.h3_reuse import STEPS, MiddleBlocks
from pod.render.tests.test_h3_int8 import (
    CPU,
    load_tiny,
    no_movie,
    silence,
    small_checkpoint,
    synthetic_take,
)


def test_worker_runs_every_step_and_reuses_only_the_middle(tmp_path, monkeypatch):
    """Run the actual joint sampler and packed tiny model with dense attention."""
    path = tmp_path / "tiny"
    small_checkpoint(path)
    model = load_tiny(path)
    worker = h3_int8.Worker(
        dict.fromkeys(h3_quant.WEIGHTS, path),
        None,
        CPU,
        resident=True,
        dense="flash",
        qwen="reference",
    )
    monkeypatch.setattr(
        h3_int8,
        "load",
        lambda role, source, device: model if role == "unet_name" else nn.Identity(),
    )

    def condition(state, *args):
        state.set("prompt_embeds", torch.ones(1, 3, 64))
        state.set("text_token_tags", torch.ones(3, dtype=torch.long))
        state.set("negative_embeds", -torch.ones(1, 4, 64))

    monkeypatch.setattr(h3_int8.components, "condition", condition)
    monkeypatch.setattr(h3_int8.components, "decode_video", lambda *args: None)
    monkeypatch.setattr(h3_int8.components, "decode_audio", silence)
    monkeypatch.setattr(h3_int8, "movie_writer", no_movie)
    monkeypatch.setattr(h3_int8, "verify_movie", lambda *args: {})
    monkeypatch.setattr(singularity, "uses_sol", lambda *args: False)
    monkeypatch.setattr(singularity, "MiddleBlocks", lambda: MiddleBlocks(live=0))
    runs = []
    model.blocks[0].mlp.fc1.register_forward_hook(lambda *args: runs.append(1))

    def run(reuse):
        runs.clear()
        state, clip = synthetic_take(27)
        clip["steps"] = 30
        clip["reuse"] = {"steps": [2]}  # A stale receipt never opts in a new take.
        clip["source_guidance"].update(feta=False)
        directory = tmp_path / str(reuse)
        result = worker.run(state, clip, directory, reuse=reuse)
        saved = json.loads((directory / "manifest.json").read_text())["clips"]["1"]
        assert saved.get("reuse") == result.get("reuse")
        return result, load_file(directory / result["latent"]), len(runs)

    full, expected, every = run(False)
    assert "reuse" not in full and full["attention"] == ["flash"] * 30
    result, actual, fewer = run(True)
    assert [i for i, kind in enumerate(result["attention"], 1) if kind == "reuse"] == list(STEPS)
    assert fewer * 30 == every * (30 - len(STEPS))
    assert all(torch.isfinite(actual[key]).all() for key in ("video", "audio"))
    assert not torch.equal(actual["video"], expected["video"])


def test_middle_is_exact_when_its_work_does_not_depend_on_the_step():
    work = torch.randn(5, 3, 8)
    reuse = MiddleBlocks(steps=[2, 3], live=1)
    ran = []
    for step in range(1, 5):
        x = torch.randn(3, 8)
        expected = x + work.sum(0)

        def run(blocks, x=x, step=step):
            for block in blocks:
                ran.append((step, block))
                x.add_(work[block])

        assert reuse(step, x, run, 5) is (step in (2, 3))
        torch.testing.assert_close(x, expected)
    assert [block for step, block in ran if step == 2] == [0, 4]


@pytest.mark.parametrize("change", [dict(steps=6), dict(sampler="lcm")])
def test_reject_reuse_outside_a_full_take(tmp_path, change):
    worker = h3_int8.Worker({}, None, CPU, resident=False, dense="flash")
    with pytest.raises(ValueError, match="30-step"):
        worker.run(None, dict(sampler="er_sde", steps=30) | change, tmp_path / "bad", reuse=True)
    assert not (tmp_path / "bad").exists()
