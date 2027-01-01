"""H3 joint-flow sampling in packed rows. ER-SDE-Solver-3 (Cui et al.), Euler or Pika Flex LCM."""

import torch
from diffusers.modular_pipelines.minimax_h3.before_denoise import (
    MiniMaxH3Ref2VAPrepareLatentsStep,
    MiniMaxH3Ref2VAPrepareLayoutStep,
    patchify_video_latents,
)
from diffusers.modular_pipelines.minimax_h3.decoders import MiniMaxH3AfterDenoiseStep


def _shift(t, shift):
    return shift * t / (1 + (shift - 1) * t)


def sgm_uniform(steps, shift):
    # Comfy's AV timestep is sigma * 1000, including at the lower bound.
    end = _shift(torch.tensor(0.001), shift) * 1000
    sigmas = _shift(torch.linspace(1000, end, steps + 1)[:-1] / 1000, shift)
    sigmas[0] = _shift(1 - 1e-4, shift)  # finite half-log-SNR for ER SDE only
    return sigmas.tolist()


def simple(steps, shift):
    # Sample the discrete flow table from the top. Keep the fp32 timestep round trip.
    grid = _shift((torch.arange(1, 1001) / 1000 * 1000) / 1000, shift)
    return [grid[-1 - int(i * (1000 / steps))].item() for i in range(steps)]


def er_sde(sigmas, x, predict_clean, draw_noise):
    """Match the reference's fp32 half-log-SNR and quadrature on the solver device."""

    def phi(t):
        return t * ((t**0.3).exp() + 10)

    sigma = x.new_tensor([*sigmas, 0])
    lambdas = sigma.logit().exp()
    alpha = sigma[:-1] / lambdas[:-1]
    points = torch.arange(200, device=x.device, dtype=torch.float32)
    previous = slope = None
    for i in range(len(sigmas)):
        clean = predict_clean(i, x)
        if i == len(sigmas) - 1:
            return clean
        start, end = lambdas[i : i + 2]
        target = alpha[i + 1]
        ratio = phi(end) / phi(start)
        x = (target / alpha[i] * ratio) * x + (target * (1 - ratio)) * clean
        if previous is not None:
            dt = end - start
            step = -dt / 200
            grid = end + points * step
            denominator = phi(grid)
            integral = (1 / denominator).sum() * step
            derivative = (clean - previous) / (start - lambdas[i - 1])
            x = x + target * (dt + integral * phi(end)) * derivative
            if slope is not None:
                moment = ((grid - start) / denominator).sum() * step
                curvature = (derivative - slope) / ((start - lambdas[i - 2]) / 2)
                x = x + target * (dt**2 / 2 + moment * phi(end)) * curvature
            slope = derivative
        previous = clean
        std = (end**2 - start**2 * ratio**2).sqrt().nan_to_num(nan=0.0)
        x = x + target * draw_noise() * std


class CleanEstimates:
    """Stand in for some model calls with a line through the last two clean estimates.

    The solver still takes every step and draws its noise. The estimate of the finished clip changes
    slowly and smoothly between steps. The transformer's own output does not, because each step adds
    fresh noise to its input, so carrying that output over disturbed the sound most of all.
    """

    def __init__(self, skipped, steps):
        self.skipped = frozenset(skipped)
        if any(type(i) is not int or not 3 <= i < steps for i in skipped):
            raise ValueError("The first two steps and the last one always run the model")
        self.computed = []

    def __call__(self, step, time, compute):
        if step not in self.skipped:
            clean = compute()
            self.computed = [*self.computed[-1:], (time, clean)]
            return clean
        (t0, before), (t1, latest) = self.computed
        return torch.lerp(before, latest, (time - t0) / (t1 - t0))


def euler(sigmas, x, predict_clean):
    # CUDA division by a Python scalar can round differently from Comfy's
    # device tensor division. Keep the subtraction on the same device too.
    sigmas = x.new_tensor(sigmas)
    for i, sigma in enumerate(sigmas):
        clean = predict_clean(i, x)
        if i == len(sigmas) - 1:
            # ClipLoops takes SamplerCustomAdvanced's denoised output.
            return clean
        x = x + ((x - clean) / sigma) * (sigmas[i + 1] - sigma)


def lcm(sigmas, x, predict_clean, draw_noise):
    """LCM with the H3 packed flow clock. The final clean prediction uses no noise."""
    sigma = x.new_tensor(sigmas)
    for i in range(len(sigmas)):
        clean = predict_clean(i, x)
        if i == len(sigmas) - 1:
            return clean
        target = sigma[i + 1]
        x = target * draw_noise() + (1 - target) * clean


def picture_rows(pipe, latents, seed, parity=None):
    """Each visual reference restarts the CPU stream in patch order."""
    cpu = torch.Generator(device="cpu")
    anchors = []
    for index, latent in enumerate(latents, 1):
        anchor = patchify_video_latents(
            latent.to(device="cpu", dtype=torch.float32), pipe.patch_size
        )
        noise = torch.randn(anchor.shape, device="cpu", generator=cpu.manual_seed(seed))
        if parity:
            noise = parity.noise(f"reference_{index}", noise, seed)
        anchors.append(pipe.scheduler.scale_noise(anchor, pipe.keyframe_noise_aug, noise))
    return torch.cat(anchors) if anchors else torch.empty(0, device="cpu")


def initial_noise(shape, audio_shape, seed, parity=None):
    generator = torch.Generator(device="cpu").manual_seed(seed)
    video = torch.randn(shape, device="cpu", generator=generator, dtype=torch.float32)
    audio = torch.randn(audio_shape, device="cpu", generator=generator, dtype=torch.float32)
    if parity:
        video = parity.noise("initial_video", video, seed)
        audio = parity.noise("initial_audio", audio, seed)
    return video, audio


def sde_noise(numel, device, seed, parity=None, *, sampler="er_sde"):
    # Comfy's default noise sampler offsets the seed on CPU only.
    seed += int(device.type == "cpu")
    rng = torch.Generator(device=device).manual_seed(seed)
    step = 0

    def draw():
        nonlocal step
        step += 1
        noise = torch.randn((1, 1, numel), generator=rng, dtype=torch.float32, device=device)
        return parity.noise(f"{sampler}_{step}", noise, seed) if parity else noise

    return draw


@torch.inference_mode()
def sample(
    pipe,
    state,
    seed,
    steps,
    guidance=None,
    *,
    sampler="er_sde",
    scheduler="sgm_uniform",
    parity=None,
    progress=None,
    inference_dtype=torch.float32,
    solar_silence=None,
    skipped=(),
):
    """One packed transformer call per step, with fixed image and voice rows."""
    if solar_silence is not None:
        if (sampler, scheduler, steps) != ("lcm", "solar", 4):
            raise ValueError("SolarRenderer requires the four-step schedule")
        sigmas = simple(steps, pipe.scheduler.shift)
    elif (sampler, scheduler) == ("er_sde", "sgm_uniform"):
        sigmas = sgm_uniform(steps, pipe.scheduler.shift)
    elif (sampler, scheduler) == ("euler", "simple"):
        sigmas = simple(steps, pipe.scheduler.shift)
    elif (sampler, scheduler) == ("lcm", "simple"):
        from .h3_speed import pika

        recipe, _, _ = pika()
        schedule = [float(s) for s in recipe["sigmas"].split(",")]
        if steps != len(schedule) - 1 or schedule[-1] != 0:
            raise ValueError("Expected the full Pika Flex sigma schedule")
        sigmas = torch.tensor(schedule[:-1], dtype=torch.float32).tolist()
    else:
        raise ValueError("Expected er_sde / sgm_uniform, euler / simple or Pika Flex LCM")

    MiniMaxH3Ref2VAPrepareLayoutStep()(pipe, state)
    device = state.position_ids.device
    shape = (
        1,
        pipe.vae_latent_channels,
        state.num_latent_frames,
        state.latent_height,
        state.latent_width,
    )
    audio_shape = (1, pipe.audio_latent_channels, pipe.audio_channels, state.num_audio_latents)

    def pack_audio(tensor):
        return tensor[0].permute(1, 2, 0).reshape(-1, pipe.audio_latent_channels)

    if parity:
        parity.conditioning(state)
    v0, a0 = initial_noise(shape, audio_shape, seed, parity)
    state.set("latents", patchify_video_latents(v0, pipe.patch_size).to(device))
    state.set("audio_latents", pack_audio(a0).to(device))
    del v0, a0
    state.set(
        "condition_rows", picture_rows(pipe, state.condition_latents, seed, parity).to(device)
    )
    MiniMaxH3Ref2VAPrepareLatentsStep()(pipe, state)

    if solar_silence is not None:
        # Solar's guide and optional first picture are both keyframes at zero.
        # References otherwise advance the rotary clock ahead of the target.
        positions = state.position_ids
        nv = state.num_condition_video_rows
        target = state.video_indices[nv:]
        origin = positions[target[0], 0].clone()
        positions[state.audio_indices, 0] -= origin - len(state.text_indices)
        positions[target, 0] -= origin - len(state.text_indices)
        positions[state.video_indices[: len(target)]] = positions[target]
        if nv > len(target):
            positions[state.video_indices[len(target) : nv]] = positions[target[: nv - len(target)]]
        clean = solar_silence[..., : state.num_audio_latents].float()
        if clean.shape != audio_shape:
            raise ValueError("Incomplete held audio")
        noise = torch.randn(clean.shape, generator=torch.Generator().manual_seed(seed))
        held, noise = pack_audio(clean).to(device), pack_audio(noise).to(device)

    video = state.latents[state.num_condition_video_rows :]
    audio = state.audio_latents[state.num_condition_audio_rows :]
    layout = state.get(
        ["token_tags", "position_ids", "video_indices", "audio_indices", "text_indices"]
    )
    # Row assignments never change. Only four distinct time labels are needed.
    rows = torch.zeros_like(state.token_tags)
    rows[state.audio_indices] = 1
    rows[state.video_indices[: state.num_condition_video_rows]] = 2
    rows[state.audio_indices[: state.num_condition_audio_rows]] = 3
    shift = pipe.scheduler.shift
    scale = shift / pipe.audio_scheduler.shift
    sigma = torch.tensor(sigmas, device=device)
    video_sigma = (sigma * 1000) / 1000
    base = video_sigma / (shift + video_sigma * (1 - shift))
    audio_sigma = _shift(base, pipe.audio_scheduler.shift)
    carry = (audio_sigma / video_sigma).to(inference_dtype)
    gain = (1 + (scale - 1) * audio_sigma).to(inference_dtype)
    times = torch.stack(
        (
            1 - video_sigma,
            1 - audio_sigma,
            (1 - video_sigma).clamp_min(pipe.keyframe_noise_aug),
            torch.ones_like(sigma),
        ),
        dim=1,
    )

    def base_step(i):
        dv, da = pipe.transformer_ref(
            hidden_states=state.latents[None],
            audio_hidden_states=state.audio_latents[None],
            encoder_hidden_states=state.prompt_embeds,
            timestep=times[i],
            timestep_indices=rows,
            return_dict=False,
            **layout,
        )
        return dv[0, state.num_condition_video_rows :], da[0, state.num_condition_audio_rows :]

    step = (
        base_step
        if guidance is None
        else pipe.transformer_ref.prepare(state, sigmas, times, guidance)
    )

    estimates = CleanEstimates(skipped, len(sigmas))

    def predict(i, x):
        if progress:
            progress(i + 1)
        if i + 1 in estimates.skipped:
            guidance["dispatch"].append("estimate")
        return estimates(i + 1, sigmas[i], lambda: run_model(i, x))

    def run_model(i, x):
        v, a = x.split([video.numel(), audio.numel()])
        # BaseModel casts before undoing the audio carry. The patch projections
        # consume fp32 rows after that rounding, not the solver's fp32 values.
        video.copy_(v.view_as(video).to(inference_dtype))
        audio_input = a.view_as(audio).to(inference_dtype) * carry[i]
        if solar_silence is not None:
            audio_input = torch.lerp(held, noise, audio_sigma[i]).to(inference_dtype)
        audio.copy_(audio_input)
        if parity:
            parity.inputs(i + 1, sigma[i] * 1000, video, audio)
        dv, da = step(i)
        if parity:
            parity.outputs(i + 1, dv, da)
        # H3 negates both velocity heads, then returns audio to the video clock.
        # Comfy makes the conversion at inference precision before fp32 x0.
        va = (1 - scale) * audio_input - gain[i] * da.to(inference_dtype)
        clean_video = v + sigma[i] * dv.to(inference_dtype).float().flatten()
        clean_audio = a - sigma[i] * va.float().flatten()
        return torch.cat((clean_video, clean_audio))

    initial = torch.cat((video.flatten(), audio.flatten()))
    if sampler in ("er_sde", "lcm"):
        draw = sde_noise(initial.numel(), device, seed, parity, sampler=sampler)

        def draw_noise():
            v, a = draw().flatten().split([video.numel(), audio.numel()])
            return torch.cat(
                (
                    patchify_video_latents(v.view(shape), pipe.patch_size).flatten(),
                    pack_audio(a.view(audio_shape)).flatten(),
                )
            )

        solve = er_sde if sampler == "er_sde" else lcm
        result = solve(sigmas, initial, predict, draw_noise)
    else:
        result = euler(sigmas, initial, predict)
    video.copy_(result[: video.numel()].view_as(video))
    audio.copy_(result[video.numel() :].view_as(audio)).div_(scale)
    MiniMaxH3AfterDenoiseStep()(pipe, state)
