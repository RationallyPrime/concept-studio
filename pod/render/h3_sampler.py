"""ER-SDE-Solver-3 (Cui et al., arXiv:2309.06169) on H3's joint flow."""

import math

import torch
from diffusers.modular_pipelines.minimax_h3.before_denoise import (
    MiniMaxH3Ref2VAPrepareLatentsStep,
    MiniMaxH3Ref2VAPrepareLayoutStep,
    patchify_video_latents,
)
from diffusers.modular_pipelines.minimax_h3.decoders import MiniMaxH3AfterDenoiseStep


def sgm_uniform(steps, shift):
    def shifted(t):
        return shift * t / (1 + (shift - 1) * t)

    # The discrete flow's timestep is sigma * 1000, including at its lower bound.
    sigmas = shifted(torch.linspace(1000, shifted(0.001) * 1000, steps + 1)[:-1] / 1000)
    sigmas[0] = shifted(1 - 1e-4)  # finite half-log-SNR at the first evaluation
    return sigmas.tolist()


def er_sde(sigmas, x, predict_clean, draw_noise):
    """Integrate generated rows only. Scalar quadrature stays off the GPU."""

    def phi(t):
        return t * (math.exp(t**0.3) + 10)

    lambdas = [s / (1 - s) for s in sigmas]
    previous = slope = None
    for i, sigma in enumerate(sigmas):
        clean = predict_clean(i, x)
        if i == len(sigmas) - 1:
            return clean
        start, end = lambdas[i : i + 2]
        alpha = 1 - sigmas[i + 1]
        ratio = phi(end) / phi(start)
        x = x.mul(alpha * ratio / (1 - sigma)).add_(clean, alpha=alpha * (1 - ratio))
        if previous is not None:
            dt = end - start
            step = -dt / 200
            points = [end + k * step for k in range(200)]
            weights = [step * phi(end) / phi(t) for t in points]
            derivative = (clean - previous) / (start - lambdas[i - 1])
            x.add_(derivative, alpha=alpha * (dt + sum(weights)))
            if slope is not None:
                moment = sum((t - start) * w for t, w in zip(points, weights, strict=True))
                curvature = (derivative - slope) * (2 / (start - lambdas[i - 2]))
                x.add_(curvature, alpha=alpha * (dt**2 / 2 + moment))
            slope = derivative
        previous = clean
        x.add_(draw_noise(), alpha=alpha * math.sqrt(max(0, end**2 - (start * ratio) ** 2)))


def picture_rows(pipe, latents, seed):
    """Compiled pictures and VAE outputs share one CPU noise and packing convention."""
    cpu = torch.Generator(device="cpu")
    anchors = []
    for latent in latents:
        anchor = patchify_video_latents(
            latent.to(device="cpu", dtype=torch.float32), pipe.patch_size
        )
        noise = torch.randn(anchor.shape, device="cpu", generator=cpu.manual_seed(seed))
        anchors.append(pipe.scheduler.scale_noise(anchor, pipe.keyframe_noise_aug, noise))
    return torch.cat(anchors)


@torch.inference_mode()
def sample(pipe, state, seed, steps, guidance=None):
    """One packed transformer call per step, with fixed image and voice rows."""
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

    # Cockpit draws initial noise in VAE order on CPU. Every picture restarts
    # its own seeded stream in packed row order. Keep the anchors out of the SDE.
    cpu = torch.Generator().manual_seed(seed)
    state.set(
        "latents",
        patchify_video_latents(torch.randn(shape, generator=cpu), pipe.patch_size).to(device),
    )
    state.set("audio_latents", pack_audio(torch.randn(audio_shape, generator=cpu)).to(device))
    state.set("condition_rows", picture_rows(pipe, state.condition_latents, seed).to(device))
    MiniMaxH3Ref2VAPrepareLatentsStep()(pipe, state)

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
    sigmas = sgm_uniform(steps, pipe.scheduler.shift)
    scale = pipe.scheduler.shift / pipe.audio_scheduler.shift
    audio_sigmas = [s / (scale * (1 - s) + s) for s in sigmas]
    times = torch.tensor(
        [
            [1 - s, 1 - a, max(1 - s, pipe.keyframe_noise_aug), 1.0]
            for s, a in zip(sigmas, audio_sigmas, strict=True)
        ],
        device=device,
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

    def predict(i, x):
        # Solve both streams on the video clock. The carried audio is sigma_v /
        # sigma_a times the network input and its clean target is scaled by 12/3.
        v, a = x.split([video.numel(), audio.numel()])
        video.copy_(v.view_as(video))
        audio.copy_(a.view_as(audio)).mul_(audio_sigmas[i] / sigmas[i])
        dv, da = step(i)
        clean_video = video.add(dv, alpha=sigmas[i])
        clean_audio = audio.add(da, alpha=audio_sigmas[i])
        return torch.cat((clean_video.flatten(), clean_audio.mul_(scale).flatten()))

    initial = torch.cat((video.flatten(), audio.flatten()))
    rng = torch.Generator(device=device).manual_seed(seed + int(device.type == "cpu"))

    def draw_noise():
        # One joint draw, then the same two layout permutations as the initial noise.
        noise = torch.randn(initial.shape, generator=rng, device=device)
        v, a = noise.split([video.numel(), audio.numel()])
        return torch.cat(
            (
                patchify_video_latents(v.view(shape), pipe.patch_size).flatten(),
                pack_audio(a.view(audio_shape)).flatten(),
            )
        )

    result = er_sde(sigmas, initial, predict, draw_noise)
    video.copy_(result[: video.numel()].view_as(video))
    audio.copy_(result[video.numel() :].view_as(audio)).div_(scale)
    MiniMaxH3AfterDenoiseStep()(pipe, state)
