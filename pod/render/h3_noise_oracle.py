"""Compare native RNG, packing and both solvers with the local Comfy checkout, without weights."""

import argparse
import json
import sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import torch
from diffusers import MiniMaxH3Scheduler
from diffusers.modular_pipelines.minimax_h3.before_denoise import (
    MiniMaxH3Ref2VAPrepareLayoutStep,
    patchify_video_latents,
)
from diffusers.modular_pipelines.minimax_h3.modular_pipeline import MiniMaxH3ModularPipeline

from .h3_parity import Parity
from .h3_sampler import er_sde, euler, initial_noise, picture_rows, sde_noise, sgm_uniform, simple


def exact(name, expected, actual):
    if (
        expected.dtype != actual.dtype
        or expected.device != actual.device
        or not torch.equal(expected, actual)
    ):
        raise ValueError(f"First mismatch at {name}: {expected.shape} vs {actual.shape}")


def check(seed, device):
    import comfy.model_sampling
    import comfy.sample
    import comfy.samplers
    from comfy.k_diffusion import sampling
    from comfy.ldm.minimax import model
    from comfy.nested_tensor import NestedTensor

    # 640 x 1120, 243 frames, 195 Qwen rows. No private prompt or checkpoint.
    vshape, ashape = (1, 24, 72, 70, 40), (1, 32, 2, 405)
    layout = model.PackedLayout(195, 72, 70, 40, 405)
    positions, _, vrows, arows, *_ = MiniMaxH3Ref2VAPrepareLayoutStep.build_ref2va_packed_sequence(
        torch.ones(195), [], [], [], 72, 70, 40, 405, (1, 2, 2), 2, 2, 0
    )
    exact("rotary coordinates at model precision", layout.position_ids.float(), positions.float())
    exact("video indices", layout.img_pos, vrows)
    exact("audio indices", layout.audio_pos, arows)

    latent = NestedTensor((torch.empty(vshape), torch.empty(ashape)))
    video, audio = comfy.sample.prepare_noise(latent, seed).unbind()
    v, a = initial_noise(vshape, ashape, seed)
    exact("initial_video", video, v)
    exact("initial_audio", audio, a)
    exact("video packing", model.patchify_video(video), patchify_video_latents(v, (1, 2, 2)))
    exact("audio packing", model.pack_audio(audio), a[0].permute(1, 2, 0).reshape(-1, 32))

    # A separate synthetic reference case checks the per-picture RNG restarts.
    pipe = MiniMaxH3ModularPipeline()
    pipe.scheduler = MiniMaxH3Scheduler(shift=12)
    refs = [torch.ones(1, 24, 1, 4, width) for width in (4, 6, 4)]
    payload = dict(seed=seed, cond_video_latents=refs)

    def draws(function):
        saved = []
        randn = torch.randn

        def record(*args, **kwargs):
            saved.append(randn(*args, **kwargs))
            return saved[-1]

        with patch.object(torch, "randn", record):
            result = function()
        return result, saved

    rows, ref_draws = draws(
        lambda: model.MiniMaxH3Model._cond_video_rows(pipe, payload, torch.device("cpu"))
    )
    actual, native_draws = draws(lambda: picture_rows(pipe, refs, seed))
    for i, (left, right) in enumerate(zip(ref_draws, native_draws, strict=True), 1):
        exact(f"reference_{i}", left, right)
    exact("augmented rows", rows, actual)

    joint, _ = comfy.utils.pack_latents((video, audio))
    oracle = sampling.default_noise_sampler(joint.to(device), seed=seed)
    native = sde_noise(joint.numel(), device, seed)
    for step in range(1, 30):
        exact(f"er_sde_{step}", oracle(None, None), native())

    class AV(comfy.model_sampling.ModelSamplingAV, comfy.model_sampling.CONST):
        pass

    flow = AV(SimpleNamespace(sampling_settings={"shift": 12, "audio_shift": 3}))

    def predict(x, sigma, **kwargs):
        return x * 0.95 + 0.01 * sigma

    # Small common inputs isolate arithmetic from model error and keep the
    # 29 explicitly replayed fixture draws out of the full-size RNG check.
    predict.inner_model = SimpleNamespace(
        model_patcher=SimpleNamespace(get_model_object=lambda _: flow)
    )
    x = joint[..., :4096].to(device)
    sgm = comfy.samplers.normal_scheduler(flow, 30, sgm=True).to(device)
    sigmas = sgm_uniform(30, 12)
    exact("sgm_uniform", sampling.offset_first_sigma_for_snr(sgm, flow)[:-1], x.new_tensor(sigmas))
    source = sampling.default_noise_sampler(x, seed=seed)
    tape = [source(None, None) for _ in range(29)]
    saved = iter(tape)
    expected = sampling.sample_er_sde(
        predict, x, sgm, disable=True, noise_sampler=lambda *_: next(saved)
    )
    actual = er_sde(
        sigmas, x, lambda i, y: predict(y, y.new_tensor(sigmas[i])), iter(tape).__next__
    )
    exact("er_sde forced replay", expected, actual)

    schedule = comfy.samplers.simple_scheduler(flow, 30).to(device)
    sigmas = simple(30, 12)
    exact("simple", schedule[:-1], x.new_tensor(sigmas))
    outputs = []
    sampling.sample_euler(
        predict, x, schedule, disable=True, callback=lambda info: outputs.append(info["denoised"])
    )
    actual = euler(sigmas, x, lambda i, y: predict(y, y.new_tensor(sigmas[i])))
    exact("euler denoised output", outputs[-1], actual)
    return dict(
        seed=seed,
        device=str(device),
        tokens=layout.seq_len,
        initial_draws=2,
        reference_draws=len(ref_draws),
        joint_draws=29,
        forced_er_sde_exact=True,
        euler_exact=True,
    )


def check_trace(directory, seed, device):
    """Regenerate a single completed trace before committing to a full native take."""
    trace = Parity(directory, "noise")
    video, audio = initial_noise(
        trace.load("noise_initial_video").shape,
        trace.load("noise_initial_audio").shape,
        seed,
        trace,
    )
    count = sum(k.startswith("reference_video_") for k in trace.reference["tensors"])
    if count:
        pipe = MiniMaxH3ModularPipeline()
        pipe.scheduler = MiniMaxH3Scheduler(shift=12)
        pictures = [trace.load(f"reference_video_{i}") for i in range(1, count + 1)]
        picture_rows(pipe, pictures, seed, trace)
    # Distinguish the two supported recipes by the first actual model call.
    # A missing set of ER draws must not pass as a deterministic Euler run.
    start = trace.load("timestep_1")
    if torch.equal(start, torch.tensor(sgm_uniform(30, 12)[0]) * 1000):
        draw = sde_noise(video.numel() + audio.numel(), device, seed, trace)
        for _ in range(29):
            draw()
    elif start.item() != 1000:
        raise ValueError("Unknown trace schedule")
    return trace.finish()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--comfy", type=Path)
    source.add_argument("--trace", type=Path)
    parser.add_argument("--device", choices=("cpu", "cuda"), default="cpu")
    parser.add_argument("--seed", type=int, nargs="+", required=True)
    args = parser.parse_args()
    if args.trace:
        if len(args.seed) != 1:
            parser.error("Provide exactly the take's resolved seed for --trace")
        print(json.dumps(check_trace(args.trace, args.seed[0], torch.device(args.device))))
        return
    sys.path.insert(0, str(args.comfy.resolve()))
    sys.argv = [sys.argv[0], "--offline"]
    if args.device == "cpu":
        sys.argv.append("--cpu")
    import comfy.options

    comfy.options.enable_args_parsing()
    for seed in args.seed:
        print(json.dumps(check(seed, torch.device(args.device))), flush=True)


if __name__ == "__main__":
    main()
