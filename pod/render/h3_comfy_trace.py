"""Install untimed H3 probes in the one-job Comfy reference process."""

import json
import sys
from collections import Counter
from contextlib import ExitStack
from unittest.mock import patch


def watch_kernels():
    """Observe the actual implementation returned to Comfy in this one-use process."""
    import comfy_kitchen as ck
    import torch
    from comfy.ldm.minimax.audio_vae import MiniMaxH3AudioVAE
    from comfy_kitchen.registry import registry

    calls = Counter()
    resolve = registry.get_implementation
    attention = ck.int8_attention
    decode = MiniMaxH3AudioVAE.decode

    def selected(func_name, backend=None, kwargs=None):
        impl = resolve(func_name, backend=backend, kwargs=kwargs)
        if func_name in ("int8_linear", "dequantize_nvfp4"):
            if impl is not resolve(func_name, backend="cuda"):
                raise RuntimeError(f"Unexpected Kitchen backend for {func_name}: {impl.__module__}")
            if func_name == "int8_linear":
                if not kwargs["convrot"] or kwargs["convrot_groupsize"] != 256:
                    raise RuntimeError("Unexpected INT8 rotation")
                calls["dit" if kwargs["x"].dtype == torch.bfloat16 else "video"] += 1
            else:
                if kwargs["output_type"] != torch.float32:
                    raise RuntimeError("Unexpected Heretic expansion precision")
                calls["text"] += 1
        elif func_name == "dequantize_int8_embedding":
            calls["embedding"] += 1
        return impl

    def picture(*args, **kwargs):
        calls["video_attention"] += 1
        return attention(*args, **kwargs)

    def audio(self, z):
        if z.dtype != torch.float32 or self.dec_in_proj.weight.dtype != torch.float32:
            raise RuntimeError("Expected FP32 audio VAE")
        calls["audio"] += 1
        return decode(self, z)

    registry.get_implementation = selected
    ck.int8_attention = picture
    MiniMaxH3AudioVAE.decode = audio
    return calls


def install(directory, *, verify_kernels=False):
    # Import only after Comfy has configured its allocator and loaded ClipLoops.
    import comfy.sample
    import nodes
    import torch
    from comfy.k_diffusion import sampling
    from comfy.ldm.minimax import model

    from pod.render.h3_parity import Parity

    clip = sys.modules[nodes.NODE_CLASS_MAPPINGS["MMH3GenerateTakes"].__module__]
    trace = Parity(directory)
    kernels = watch_kernels() if verify_kernels else None
    prepare_noise = comfy.sample.prepare_noise
    sampler = sampling.default_noise_sampler
    h3 = model.MiniMaxH3Model
    preprocess = h3.preprocess_text_embeds
    cond_video = h3._cond_video_rows
    forward = h3._forward
    heads = model.FinalLayer.forward
    sample, decode = clip.sample, clip.decode
    step = 0

    def initial(latent_image, seed, noise_inds=None):
        result = prepare_noise(latent_image, seed, noise_inds)
        video, audio = result.unbind()
        trace.noise("initial_video", video, seed)
        trace.noise("initial_audio", audio, seed)
        return result

    def stochastic(x, seed=None):
        draw = sampler(x, seed=seed)

        def capture(*args):
            value = draw(*args)
            return trace.noise(f"er_sde_{step}", value, seed + int(x.device.type == "cpu"))

        return capture

    def text(self, text_states):
        trace.tensor("negative" if step else "text", text_states)
        return preprocess(self, text_states)

    def references(self, payload, device):
        # The cockpit restarts each visual reference stream every step. Save
        # the actual first draws and verify each subsequent restart directly.
        if not payload.get("cond_video_latents"):
            return cond_video(self, payload, device)
        randn = torch.randn
        slot = 0

        def capture(*args, **kwargs):
            nonlocal slot
            slot += 1
            value = randn(*args, **kwargs)
            name = f"reference_{slot}"
            if step == 1:
                trace.noise(name, value, kwargs["generator"].initial_seed())
            elif not torch.equal(trace.load(f"noise_{name}"), value):
                raise ValueError(f"Reference noise changed at {name}, step {step}")
            return value

        with patch.object(torch, "randn", capture):
            return cond_video(self, payload, device)

    def inputs(self, x, timestep, *args, **kwargs):
        nonlocal step
        step += 1
        if step == 1:
            payload = kwargs["minimax_payload"]
            if payload.get("audio_cond_noise_aug", model.AUDIO_COND_TIMESTEP) != 1.0:
                raise ValueError("Audio reference noise augmentation is unsupported")
            for i, latent in enumerate(payload.get("cond_video_latents", []), 1):
                trace.tensor(f"reference_video_{i}", latent)
            for i, latent in enumerate(payload.get("cond_audio_latents", []), 1):
                trace.tensor(f"reference_audio_{i}", model.pack_audio(latent))
        trace.inputs(
            step,
            timestep.flatten()[0],
            model.patchify_video(x[0].float()),
            model.pack_audio(x[1].float()),
        )
        return forward(self, x, timestep, *args, **kwargs)

    def outputs(self, *args, **kwargs):
        result = heads(self, *args, **kwargs)
        trace.outputs(step, *result)
        return result

    def traced_sample(*args, **kwargs):
        if step:
            raise ValueError("Start a fresh Comfy trace process per single-window take")
        with ExitStack() as stack:
            for owner, name, replacement in (
                (comfy.sample, "prepare_noise", initial),
                (sampling, "default_noise_sampler", stochastic),
                (h3, "preprocess_text_embeds", text),
                (h3, "_cond_video_rows", references),
                (h3, "_forward", inputs),
                (model.FinalLayer, "forward", outputs),
            ):
                stack.enter_context(patch.object(owner, name, replacement))
            return sample(*args, **kwargs)

    def traced_decode(latent, *args, **kwargs):
        if step != 30:
            raise ValueError(f"Expected 30 single-window H3 evaluations, saw {step}")
        video, audio = latent["samples"].unbind()
        trace.tensor("latent_video", video)
        trace.tensor("latent_audio", audio)
        images, sound = decode(latent, *args, **kwargs)
        trace.tensor("decoded_video", images)
        trace.tensor("decoded_audio", sound["waveform"])
        if kernels is not None:
            (directory / "kernels.json").write_text(json.dumps(kernels, indent=2))
            if (
                missing := {"text", "embedding", "dit", "video", "video_attention", "audio"}
                - kernels.keys()
            ):
                raise RuntimeError(f"Missing Comfy dispatch evidence: {sorted(missing)}")
        trace.finish()
        return images, sound

    clip.sample, clip.decode = traced_sample, traced_decode
