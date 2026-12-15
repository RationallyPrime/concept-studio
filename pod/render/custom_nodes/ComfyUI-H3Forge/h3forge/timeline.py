# Modified for the ConceptStudio import. See H3FORGE-IMPORT.md.
"""MiniMax H3 frame and latent cadence shared by repair and per-beat windows."""

from __future__ import annotations

import math

FPS = 24
FRAMES_PER_CYCLE = 17
LATENTS_PER_CYCLE = 5
# 362 frames / 107 latents is the top of H3's trained range; it is 15.08 s, so a
# 15.5 s cap floor-snaps to exactly that clip and a 15 s clip stays unwindowed.
TRAINED_MAX_SECONDS = 15.5


def align_frame_count(n: int) -> int:
    """Snap a frame count up to H3's ``17k + 5`` grid, as native core does."""
    n = max(5, int(n))
    while n % FRAMES_PER_CYCLE != LATENTS_PER_CYCLE:
        n += 1
    return n


def video_latent_t(frame_count: int) -> int:
    """Native core's frame-count to video-latent mapping."""
    return (
        2 if frame_count <= 5 else ((frame_count - 5) // FRAMES_PER_CYCLE) * LATENTS_PER_CYCLE + 2
    )


def frames_for_latents(latent_t: int) -> int:
    """Decoded frame count of a grid-aligned video latent: the inverse of ``video_latent_t``."""
    latent_t = int(latent_t)
    if latent_t < 2 or (latent_t - 2) % LATENTS_PER_CYCLE:
        raise ValueError(f"{latent_t} video latents is not on H3's 5k+2 grid")
    return LATENTS_PER_CYCLE + (latent_t - 2) // LATENTS_PER_CYCLE * FRAMES_PER_CYCLE


def cap_latents_for_seconds(seconds: float) -> int:
    """Largest grid-aligned clip that fits inside ``seconds``: a ceiling rounds down.

    The output clip snaps up so the user gets at least what they asked for; a
    window cap snaps down so no window is longer than they allowed. A W-latent
    window (W a cadence multiple) spans 17W/5 frames, so W <= this cap keeps it
    under the requested seconds.
    """
    if not math.isfinite(seconds) or seconds <= 0:
        raise ValueError(f"max_window_seconds must be a positive number, got {seconds!r}")
    # floor, not round: a cap of 15.07 s must not be promoted to the 362-frame clip above it
    frames = max(5, math.floor(seconds * FPS))
    while frames % FRAMES_PER_CYCLE != LATENTS_PER_CYCLE:
        frames -= 1
    return video_latent_t(max(5, frames))
