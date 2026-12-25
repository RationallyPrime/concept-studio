"""Pinned speed adapters and native reduced-step sampling on CPU."""

import hashlib
import io
from types import SimpleNamespace

import pytest
import torch
import torch.nn.functional as F
from safetensors.torch import save_file

from pod.render import h3_sampler, h3_serverless, h3_speed
from pod.render.tests.test_h3_int8 import load_tiny, small_checkpoint, synthetic_take
from pod.render.tests.test_h3_serverless import payload as payload
from pod.render.tests.test_native_h3 import job as job


def _pika():
    recipe, _, _ = h3_speed.pika()
    return {"preset": h3_speed.PIKA, **{"preset." + k: v for k, v in recipe.items()}}


@pytest.mark.parametrize("name,steps", [("Custom", 16), (h3_speed.PIKA, 6)])
def test_speed_job(payload, tmp_path, name, steps):
    speed = payload["graph"]["49"]["inputs"]
    if name == "Custom":
        speed.update({"preset": "Custom", "preset.steps": steps})
    else:
        speed.update(_pika())
    _, clip = h3_serverless.prepare(payload, tmp_path, None)
    assert clip["steps"] == steps
    if name == "Custom":
        assert "speed_adapter" not in clip
    else:
        assert (clip["sampler"], clip["scheduler"]) == ("lcm", "simple")
        assert clip["speed_adapter"]["sha256"] == h3_speed.pika()[1]


@pytest.mark.parametrize(
    "field,value",
    [
        ("strength", True),
        ("steps", 5),
        ("sampler", "euler"),
        ("scheduler", "sgm_uniform"),
        ("shift_audio", 2),
        ("lora", "other"),
        ("sigmas", ""),
    ],
)
def test_only_pinned_speed_recipe(field, value):
    speed = _pika()
    speed["preset." + field] = value
    with pytest.raises(ValueError):
        h3_speed.speed_adapter(speed)
    speed["preset"] = "Custom"
    with pytest.raises(ValueError):
        h3_speed.speed_adapter(speed)


def test_pika_only_downloads_verified_content(tmp_path, monkeypatch):
    monkeypatch.setattr(h3_speed.tempfile, "tempdir", str(tmp_path))
    recipe, _, url = h3_speed.pika()
    expected = b"verified"
    monkeypatch.setattr(
        h3_speed, "pika", lambda: (recipe, hashlib.sha256(expected).hexdigest(), url)
    )
    replies = iter([b"truncated", expected])

    def get(target, timeout):
        assert target == url and timeout > 0
        return io.BytesIO(next(replies))

    monkeypatch.setattr(h3_speed, "urlopen", get)
    h3_speed.download_pika.cache_clear()
    try:
        with pytest.raises(ValueError, match="pinned SHA"):
            h3_speed.download_pika()
        assert not list(tmp_path.iterdir())
        path = h3_speed.download_pika()
        assert path.read_bytes() == expected and path == h3_speed.download_pika()
    finally:
        h3_speed.download_pika.cache_clear()


@torch.inference_mode()
def test_pika_installs_and_restores_without_changing_base(tmp_path):
    path = tmp_path / "base"
    small_checkpoint(path)
    model = load_tiny(path)
    original = {name: model.get_submodule(name) for name in h3_speed._targets(model)}
    rng = torch.Generator().manual_seed(9)
    tensors = {}
    for name, base in original.items():
        n, m = base.weight.shape
        tensors[f"diffusion_model.{name}.lora_A.weight"] = (
            torch.randn(4, m, dtype=torch.bfloat16, generator=rng) * 0.01
        )
        tensors[f"diffusion_model.{name}.lora_B.weight"] = (
            torch.randn(n, 4, dtype=torch.bfloat16, generator=rng) * 0.01
        )
    adapter = tmp_path / "pika"
    clip = dict(speed_adapter=h3_speed.speed_adapter(_pika()), cache_hits=[])
    files = {"pika": lambda: adapter}
    save_file(dict(list(tensors.items())[:-1]), adapter)
    with pytest.raises(ValueError, match="Missing Pika"):
        h3_speed.apply_speed(model, clip, files)
    assert all(model.get_submodule(name) is mod for name, mod in original.items())
    save_file(tensors, adapter)
    x = torch.randn(24, 256, dtype=torch.bfloat16, generator=rng)
    block = model.blocks[0]
    normal = block.feedforward(x)
    h3_speed.apply_speed(model, clip, files)
    h3_speed.apply_speed(model, clip, {})
    assert clip["cache_hits"] == ["pika"]

    def adapted(name, value):
        a = tensors[f"diffusion_model.{name}.lora_A.weight"]
        b = tensors[f"diffusion_model.{name}.lora_B.weight"]
        return torch.addmm(original[name](value), F.linear(value, a), b.t())

    gate, up = adapted("blocks.0.mlp.fc1", x).chunk(2, dim=-1)
    assert torch.equal(block.feedforward(x), adapted("blocks.0.mlp.fc2", F.silu(gate) * up))
    for name in original:
        actual = model.get_submodule(name)
        assert isinstance(actual, h3_speed.PikaProjection)
        if name.endswith("qkv_proj"):
            assert torch.equal(actual(x), adapted(name, x))

    state, clip = synthetic_take(123)
    state.set("prompt_embeds", torch.ones(1, 3, 64))
    state.set("text_token_tags", torch.ones(3, dtype=torch.long))
    from diffusers import MiniMaxH3Scheduler
    from diffusers.modular_pipelines.minimax_h3.modular_pipeline import MiniMaxH3ModularPipeline

    pipe = MiniMaxH3ModularPipeline()
    pipe.scheduler = MiniMaxH3Scheduler(shift=12)
    pipe.audio_scheduler = MiniMaxH3Scheduler(shift=3)
    pipe.transformer_ref = model
    steps = []
    h3_sampler.sample(
        pipe,
        state,
        123,
        6,
        clip["source_guidance"],
        sampler="lcm",
        scheduler="simple",
        progress=steps.append,
        inference_dtype=torch.bfloat16,
    )
    assert steps == list(range(1, 7))
    assert state.latents.isfinite().all() and state.audio_latents.isfinite().all()
    h3_speed.apply_speed(model, {}, files)
    assert all(model.get_submodule(name) is mod for name, mod in original.items())
    assert torch.equal(normal, block.feedforward(x))


def test_lcm_against_packed_comfy_flow(monkeypatch):
    pytest.importorskip("comfy")
    import sys

    import comfy.options

    monkeypatch.setattr(sys, "argv", ["pytest", "--cpu", "--offline"])
    comfy.options.enable_args_parsing()
    import comfy.model_sampling
    from comfy.k_diffusion import sampling

    class AV(comfy.model_sampling.ModelSamplingAV, comfy.model_sampling.CONST):
        pass

    flow = AV(SimpleNamespace(sampling_settings={"shift": 12, "audio_shift": 3}))
    schedule = torch.tensor([float(x) for x in h3_speed.pika()[0]["sigmas"].split(",")])
    initial = torch.linspace(-1, 1, 128).reshape(1, 1, -1)

    def predict(x, sigma, **kwargs):
        return x * 0.25 + 0.1 * sigma

    predict.inner_model = SimpleNamespace(
        model_patcher=SimpleNamespace(get_model_object=lambda _: flow)
    )
    expected = sampling.sample_lcm(
        predict, initial, schedule, extra_args={"seed": 43}, disable=True
    )
    draw = h3_sampler.sde_noise(initial.numel(), initial.device, 43, sampler="lcm")
    result = h3_sampler.lcm(
        schedule[:-1].tolist(), initial, lambda i, x: predict(x, schedule[i]), draw
    )
    assert torch.equal(expected, result)
