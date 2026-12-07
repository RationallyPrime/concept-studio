"""Frozen hand-over for one takes: the first steps of sampling are shared, then each later window is redone
against the earlier window's finished picture.

Plain windowed sampling lets every window guess a shared stretch on its own, so a take that changes place cuts
hard where the later window takes over. Here the first `frozen_steps` steps run once over the whole take. At each
hand-over bound the latents before the bound are held at that step's picture (the x0 estimate), shown at half the
step's noise, and the steps are redone for everything after it, so the later windows draw on from what the earlier
one decided. The redone parts are stitched together at the step and the remaining steps run once.

A hand-over is redone only where the draft after the shared steps changes abruptly (`hand_over_reading` above
REDO_ABOVE). A redo of a hand-over that was already smooth costs its steps and can add a fault of its own, and a
hand-over that reads badly and is left alone stays a cut. Cost: steps + frozen_steps for each hand-over redone;
16 frozen of 30 with both hand-overs of three windows redone is about twice a plain take.

Torch only, so it can be tested without ComfyUI: `run` samples one stretch of sigmas, `nested` is ComfyUI's
NestedTensor class (a video and an audio tensor travelling together)."""

import torch

# How much of the step's noise the held video latents carry while the later part is redone (ComfyUI blends a
# fractional noise mask, and H3 labels the rows with the noise they then have). Shown finished (0), a long run of
# held latents beside new ones breaks takes that use a control network: the new frames come out as one small pattern
# repeated over the picture. At half the noise the held latents look like what a lead hand-over already shows a
# window of its neighbour, and takes render clean with and without a control network (parapet take, 544x960,
# 23 Nov 2026).
HELD_NOISE = 0.5

# A hand-over is redone when the draft reads above this at it. Parapet takes, 544x960, 23 and 24 Nov 2026: drafts
# of hand-overs that needed the redo read 1.58 to 3.3 (a hard cut in the finished take when left alone, 2.1), drafts
# of hand-overs that were fine read 1.09 to 1.15, and redoing those left a new step of 1.3 to 2.3 on the latent before
# the bound (a doorway that was not in the draft, in the 30 step take). One scene and one seed; None redoes every one.
REDO_ABOVE = 1.4


def hand_over_reading(video, bound):
    """How abruptly a draft changes at a hand-over: the largest change from one video latent to the next, from the
    latent before `bound` to one cadence past it (an inner window can end a cadence late on staggered steps), where
    1.0 is the draft's usual change. H3 packs 17 frames into 5 latents covering 1, 4, 4, 4, 4 frames, so each of the
    five positions is measured against its own usual level. A fast camera move reads high too, which is why only
    the hand-over is read."""
    change = (video[:, :, 1:] - video[:, :, :-1]).abs().mean(dim=(0, 1, 3, 4)).double()
    for phase in range(5):
        usual = change[phase::5].mean()
        if usual > 0:
            change[phase::5] /= usual
    near = change[max(bound - 1, 0) : bound + 5]
    return float(near.max()) if len(near) else 0.0


def frozen_sigmas(sigmas, frozen_steps):
    """The shared head (steps 0..k) and the tail (k..end) of a sigma schedule split after `frozen_steps` steps."""
    return sigmas[: frozen_steps + 1], sigmas[frozen_steps:]


def hand_over_masks(video, audio, bound, base=None):
    """Noise masks that hold everything before `bound` (a video latent index) and let the rest be redrawn. The
    held video is shown at HELD_NOISE of the step's noise, the held audio finished. The audio bound is the same
    moment of the take. `base` is any noise mask the latent already carries."""
    audio_bound = round(audio.shape[-1] * bound / video.shape[2])
    video_mask, audio_mask = torch.ones_like(video), torch.ones_like(audio)
    video_mask[:, :, :bound] = HELD_NOISE
    audio_mask[..., :audio_bound] = 0
    if base is not None:
        base_video, base_audio = base.unbind()
        video_mask, audio_mask = video_mask * base_video, audio_mask * base_audio
    return video_mask, audio_mask, audio_bound


def frozen_sample(
    run, noise, silence, sigmas, latent, frozen_steps, bounds, nested, redo_above=REDO_ABOVE
):
    """Sample `latent` with the frozen hand-over. `run(noise, sigmas, latent)` returns ComfyUI's (output,
    denoised output) pair of latents; `silence` is a noise source that adds none. Returns the sampled latent and,
    per bound, (reading of the draft at the bound, how far the later part moved when it was redone or None when
    the hand-over was left as drawn). Each bound is read after the redos before it, which redraw it too."""
    head, tail = frozen_sigmas(sigmas, frozen_steps)
    base = latent.get("noise_mask")
    first = run(noise, head, latent)
    noisy_video, noisy_audio = first[0]["samples"].unbind()
    guess_video, guess_audio = first[1]["samples"].unbind()
    moved = []
    for bound in bounds:
        reading = hand_over_reading(guess_video, bound)
        if redo_above is not None and reading <= redo_above:
            moved.append((reading, None))
            continue
        video_mask, audio_mask, audio_bound = hand_over_masks(guess_video, guess_audio, bound, base)
        redo = {
            **latent,
            "samples": nested((guess_video, guess_audio)),
            "noise_mask": nested((video_mask, audio_mask)),
        }
        again = run(noise, head, redo)
        noisy_video_2, noisy_audio_2 = again[0]["samples"].unbind()
        guess_video_2, guess_audio_2 = again[1]["samples"].unbind()
        moved.append(
            (reading, float((guess_video_2[:, :, bound:] - guess_video[:, :, bound:]).abs().mean()))
        )
        noisy_video = torch.cat([noisy_video[:, :, :bound], noisy_video_2[:, :, bound:]], dim=2)
        noisy_audio = torch.cat(
            [noisy_audio[..., :audio_bound], noisy_audio_2[..., audio_bound:]], dim=-1
        )
        guess_video = torch.cat([guess_video[:, :, :bound], guess_video_2[:, :, bound:]], dim=2)
        guess_audio = torch.cat(
            [guess_audio[..., :audio_bound], guess_audio_2[..., audio_bound:]], dim=-1
        )
    rest = {**latent, "samples": nested((noisy_video, noisy_audio))}
    if base is None:
        rest.pop("noise_mask", None)
    return run(silence, tail, rest)[1], moved
