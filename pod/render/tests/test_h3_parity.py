"""Untimed CPU checks. The end-to-end sampler oracle needs Comfy on PYTHONPATH."""

import importlib.util
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest
import torch
from diffusers import MiniMaxH3Scheduler
from diffusers.modular_pipelines.minimax_h3.modular_pipeline import MiniMaxH3ModularPipeline
from diffusers.modular_pipelines.minimax_h3.references import MiniMaxH3ImageReference
from diffusers.modular_pipelines.modular_pipeline import PipelineState
from safetensors.torch import load_file

from pod.render.h3_comfy_trace import install
from pod.render.h3_noise_oracle import check_trace
from pod.render.h3_parity import PROBES, Parity, metrics
from pod.render.h3_sampler import initial_noise, sample, sde_noise


def test_noise_replay_is_distinct_from_rng_verification(tmp_path):
    trace = tmp_path / "trace"
    capture = Parity(trace)
    seed = 123
    video, audio = initial_noise((1, 24, 2, 4, 4), (1, 32, 2, 8), seed, capture)
    draw = sde_noise(video.numel() + audio.numel(), video.device, seed, capture)
    noise = [draw(), draw()]
    capture.finish()
    assert noise[0].shape == (1, 1, 1280)
    assert not torch.equal(noise[0], noise[1])

    compare = Parity(trace, "compare")
    initial_noise(video.shape, audio.shape, seed, compare)
    compare.noise("er_sde_1", noise[0], seed + 1)
    with pytest.raises(ValueError, match=r"Missing noise draw.*er_sde_2"):
        compare.finish()
    with pytest.raises(ValueError, match="er_sde_2 video"):
        compare.noise("er_sde_2", noise[1] + 1, seed + 1)
    bad = noise[1].clone()
    bad[..., -1] += 1
    with pytest.raises(ValueError, match="er_sde_2 audio"):
        compare.noise("er_sde_2", bad, seed + 1)
    with pytest.raises(ValueError, match="initial_video"):
        Parity(trace, "compare").noise("initial_audio", audio, seed)
    with pytest.raises(ValueError, match="dtype mismatch at initial_video"):
        Parity(trace, "compare").noise("initial_video", video.half(), seed)

    forced = Parity(trace, "replay")
    assert torch.equal(forced.noise("initial_video", video + 1, seed), video)
    assert torch.equal(forced.noise("initial_audio", audio - 2, seed), audio)
    for i, saved in enumerate(noise, 1):
        assert torch.equal(forced.noise(f"er_sde_{i}", saved * 0, seed + 1), saved)
    assert not forced.finish()["verified_draws"]


def test_each_raw_head_must_pass_after_all_draws_match(tmp_path):
    trace = tmp_path / "trace"
    x = torch.ones(4)
    for mode in ("capture", "denoiser"):
        probe = Parity(trace, mode)
        probe.noise("initial_video", x, 2)
        for step in range(1, 31):
            video, audio = x * step, -x * step
            if mode == "denoiser":
                video.zero_()
                audio.zero_()
            probe.inputs(step, torch.tensor(1.0), video, audio)
            assert torch.equal(video, x * step) and torch.equal(audio, -x * step)
            probe.outputs(step, video, audio * (1.006 if mode == "denoiser" and step == 7 else 1))
        assert not probe.measured
        probe.noise("er_sde_1", x, 3)
        result = probe.finish()
    assert not result["within_0.5_percent"]
    assert result["metrics"]["raw_audio_7"]["relative_l2"] == pytest.approx(0.006, abs=1e-6)
    assert len(result["metrics"]) == 2 * len(PROBES)
    assert metrics(x, -x)["cosine"] == -1
    with pytest.raises(ValueError, match="Non-finite"):
        metrics(x, x * float("nan"))


@pytest.mark.parametrize(
    ("sampler", "scheduler", "picture"),
    [("er_sde", "sgm_uniform", False), ("euler", "simple", True)],
)
@torch.no_grad()
def test_cliploops_packed_oracle(tmp_path, monkeypatch, sampler, scheduler, picture):
    """Actual ClipLoops, pinned Comfy AV solver and packed tiny DiT. Only decoders are stubs."""
    pytest.importorskip("comfy")
    import comfy.options

    monkeypatch.setattr(
        sys,
        "argv",
        [
            "pytest",
            "--cpu",
            "--offline",
            "--use-pytorch-cross-attention",
            "--base-directory",
            str(tmp_path),
        ],
    )
    comfy.options.enable_args_parsing()
    import comfy.model_patcher
    import comfy.sample
    import comfy.supported_models
    import nodes
    import server
    from aiohttp import web

    from pod.render.tests.test_h3_int8 import CPU, DIMS, guidance, load_tiny, small_checkpoint

    # Import the real node without starting a listening server.
    monkeypatch.setattr(
        server.PromptServer, "instance", SimpleNamespace(routes=web.RouteTableDef()), raising=False
    )
    path = Path(__file__).parents[1] / "custom_nodes/ComfyUI-MMH3-ClipLoops/__init__.py"
    spec = importlib.util.spec_from_file_location("cliploops_oracle", path)
    clip = importlib.util.module_from_spec(spec)
    monkeypatch.setitem(sys.modules, spec.name, clip)
    spec.loader.exec_module(clip)
    monkeypatch.setitem(nodes.NODE_CLASS_MAPPINGS, "MMH3GenerateTakes", clip.MMH3GenerateTakes)
    monkeypatch.setattr(comfy.utils, "PROGRESS_BAR_ENABLED", False)

    # Force Kitchen's eager INT8 dispatch for this CPU comparison. The default
    # CPU Comfy fallback dequantizes the weights instead of exercising INT8.
    checkpoint = tmp_path / "tiny"
    small_checkpoint(checkpoint)
    config = comfy.supported_models.MiniMaxH3(
        dict(
            hidden_size=DIMS["hidden"],
            num_layers=DIMS["layers"],
            num_attention_heads=DIMS["heads"],
            attention_head_dim=DIMS["dim"],
            ffn_hidden_size=DIMS["ffn"],
            text_dim=DIMS["text_dim"],
            rope_inv_freq_len=DIMS["frequencies"],
            adaln_curve_grid=1025,
            time_embed_dim=8,
            dtype=torch.bfloat16,
        )
    )
    config.custom_operations = comfy.ops.mixed_precision_ops({}, torch.bfloat16)
    model = config.get_model({}, device=CPU)
    model.load_model_weights(load_file(checkpoint), "model.diffusion_model.", assign=True)
    patcher = comfy.model_patcher.ModelPatcher(model, CPU, CPU)
    projection = model.diffusion_model.blocks[0].attn.qkv_proj
    assert projection.quant_format == "int8_tensorwise" and not projection._full_precision_mm
    generator = torch.Generator().manual_seed(43)
    embed = torch.randn(1, 3, DIMS["text_dim"], generator=generator)
    image = torch.randn(1, 24, 1, 4, 4, generator=generator)
    tags = torch.ones(3, dtype=torch.long)
    settings = dict(guidance(), feta=not picture, nag=not picture, sparse_attention="off")
    settings.pop("model")
    negative = None
    if settings["nag"]:
        from h3forge.nodes import STATE_GETTER, H3ForgeGuidance, nag_with_negatives

        negative = torch.randn(1, 5, DIMS["text_dim"], generator=generator)
        guided = H3ForgeGuidance().patch(patcher, **settings)["result"][0]
        patcher = nag_with_negatives(guided, [negative])
    refs = [dict(kind="image", latent_h=4, latent_w=4, latent=image)] if picture else []
    positive = [[embed, dict(minimax_token_tags=tags, minimax_refs=refs)]]
    latents = dict(
        samples=clip.NestedTensor([torch.zeros(1, 24, 37, 4, 4), torch.zeros(1, 32, 2, 207)])
    )
    trace = tmp_path / "trace"
    install(trace)
    result = clip.sample(
        patcher,
        positive,
        latents,
        202,
        dict(generation_sampler=sampler, generation_scheduler=scheduler),
    )
    if settings["nag"]:
        stats = patcher.model_options["transformer_options"][STATE_GETTER]()
        assert stats.feta_calls == 30 and 0 < stats.nag_calls < 30
    frames = torch.zeros(1, 124, 64, 64, 3)
    sound = torch.zeros(1, 32000, 2)
    clip.decode(
        result,
        SimpleNamespace(decode=lambda _: frames),
        SimpleNamespace(decode=lambda _: sound),
        {},
    )

    checks = check_trace(trace, 202, CPU)
    assert checks["verified_draws"] and checks["draws"] == (3 if picture else 31)
    with pytest.raises(ValueError, match="initial_video"):
        check_trace(trace, 303, CPU)

    pipe = MiniMaxH3ModularPipeline()
    pipe.scheduler = MiniMaxH3Scheduler(shift=12)
    pipe.audio_scheduler = MiniMaxH3Scheduler(shift=3)
    pipe.transformer_ref = load_tiny(checkpoint)
    settings.update(dense_kernel="flash", dispatch=[], feedforward_chunks=1)
    for mode in ("compare", "replay", "denoiser"):
        state = PipelineState(
            dict(
                prompt_embeds=embed,
                negative_embeds=negative,
                text_token_tags=tags,
                width=64,
                height=64,
                num_frames=124,
                normalized_references=[MiniMaxH3ImageReference(None)] if picture else [],
                condition_latents=[image] if picture else [],
                audio_condition_latents=[],
            )
        )
        probe = Parity(trace, mode)
        sample(
            pipe,
            state,
            202,
            30,
            settings,
            sampler=sampler,
            scheduler=scheduler,
            inference_dtype=torch.bfloat16,
            parity=probe,
        )
        probe.tensor("latent_video", state.latents)
        probe.tensor("latent_audio", state.audio_latents.transpose(0, 1)[None])
        probe.tensor("decoded_video", frames[0])
        probe.tensor("decoded_audio", sound.movedim(-1, 1))
        report = probe.finish()
        assert report["verified_draws"] == (mode != "replay")
        assert report["draws"] == checks["draws"]
        if mode != "denoiser":
            assert report["metrics"]["latent_video"]["relative_l2"] < 0.005
            assert report["metrics"]["latent_audio"]["relative_l2"] < 0.005
        else:
            assert report["within_0.5_percent"]
            assert len([key for key in report["metrics"] if key.startswith("raw_")]) == 2 * len(
                PROBES
            )
