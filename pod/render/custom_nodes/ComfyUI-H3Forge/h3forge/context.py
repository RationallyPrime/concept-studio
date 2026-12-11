# Modified for the ConceptStudio import. See H3FORGE-IMPORT.md.
from __future__ import annotations

import math
from bisect import bisect_left, bisect_right
from dataclasses import dataclass
from itertools import groupby, pairwise

import torch

from .beat_refs import BEAT_REFS_KEY, beat_ref_keeps, filter_payload
from .control import control_window
from .layout import (
    audio_range_for_video_window,
    audio_window_length,
    clone_window_layout,
    padded_spatial_shape,
)
from .nag import PROMPT_WINDOW_KEY
from .prompt import segment_ranges, video_frame_boundaries
from .state import require_eager_allocations, resolve_step

LOG = "[H3Forge]"
_LATENT_CADENCE = 5
SEGMENT_SEAMS = ("blend", "exclusive")
HANDOFF_MODES = ("off", "earlier", "later", "lead")
AUDIO_CONTEXT_MODES = ("auto", "window", "full")

WindowBounds = tuple[tuple[int, int], ...]


@dataclass(frozen=True)
class ContextPolicy:
    window_frames: int = 25
    overlap_frames: int = 8
    stagger: bool = True
    blend: str = "pyramid"
    segment_seams: str = "blend"
    freenoise: bool = True
    audio_context: str = "auto"
    handoff: str = "off"
    lead: float = 0.5
    beat_layouts: tuple[WindowBounds, ...] = ()

    def __post_init__(self):
        if self.handoff not in HANDOFF_MODES:
            raise ValueError(f"handoff must be one of {HANDOFF_MODES}, got {self.handoff!r}")
        if not 0.0 <= self.lead <= 1.0:
            raise ValueError(f"lead must be in [0, 1], got {self.lead!r}")
        if self.segment_seams not in SEGMENT_SEAMS:
            raise ValueError(
                f"segment_seams must be one of {SEGMENT_SEAMS}, got {self.segment_seams!r}"
            )
        if self.audio_context not in AUDIO_CONTEXT_MODES:
            raise ValueError(
                f"audio_context must be one of {AUDIO_CONTEXT_MODES}, got {self.audio_context!r}"
            )


def ordered_halving(value: int) -> float:
    """Return the bit-reversed base-2 fraction used for context staggering."""
    binary = f"{value:064b}"
    return int(binary[::-1], 2) / (1 << 64)


def overlap_latents_for_frames(minimum_frames: int) -> int:
    """Native latents needed to cover these frames at every cadence offset."""
    frames = video_frame_boundaries(minimum_frames + _LATENT_CADENCE)
    return max(
        bisect_left(frames, frames[start] + minimum_frames) - start
        for start in range(_LATENT_CADENCE)
    )


def plan_beat_windows(
    cuts: list[int], minimum_frames: int, max_frames: int, stagger: bool
) -> tuple[WindowBounds, ...]:
    """Plan one window per beat on the native video grid.

    Each seam is a band shared by two windows, placed as close to the beat cut
    as the neighboring lengths and cap permit. Reserve at least one latent for
    every beat after the preceding window ends so lead hand-off cannot swallow
    a beat. Stagger translates the entire band without reducing its overlap.
    """
    total = cuts[-1]
    frames = video_frame_boundaries(total)
    # Use a band wide enough at every residue of the H3 cadence. Its decoded
    # length can vary by a few frames as it moves, but never undershoots.
    overlap = overlap_latents_for_frames(minimum_frames) if len(cuts) > 2 else 0
    lower, upper = [0], [0]
    for index, (cut, right) in enumerate(pairwise(cuts[1:]), 1):
        lower.append(max(index, cut - overlap))
        upper.append(min(cut, right - overlap - 1))
        if lower[-1] > upper[-1]:
            raise ValueError(
                f"Beats {index} and {index + 1} are too short to share the requested overlap. "
                "Lengthen a beat or lower the overlap."
            )
    lower.append(total - overlap)

    # Work backward to find the earliest feasible start of each band. A band
    # further left can only shorten the window that ends at that band.
    for index in reversed(range(len(cuts) - 1)):
        end = lower[index + 1] + overlap
        required = bisect_left(frames, frames[end] - max_frames)
        if required > upper[index]:
            raise ValueError(
                f"Beat {index + 1}'s window needs {frames[end] - frames[upper[index]]} frames, "
                f"past the {max_frames}-frame maximum. Shorten this beat or split it into two beats."
            )
        lower[index] = max(lower[index], required)

    layouts = []
    # As with the equal windows, later phases can only extend the earlier
    # window's reach. Keep the phase-0 frozen boundary inside the incoming
    # window even when the overlap is shorter than one cadence.
    max_shift = max(0, min(_LATENT_CADENCE, overlap - 1)) if stagger else 0
    for shift in dict.fromkeys((0, (max_shift + 1) // 2, max_shift)):
        starts = [0]
        for index, cut in enumerate(cuts[1:-1], 1):
            limit = bisect_right(frames, frames[starts[-1]] + max_frames) - 1 - overlap
            preferred = cut - overlap // 2 + shift
            if layouts:
                limit = min(limit, layouts[0][index][0] + max_shift)
            start = max(starts[-1] + 1, lower[index], min(preferred, upper[index], limit))
            if start > min(upper[index], limit):
                # A phase can run out of room in a tight layout. Keep the
                # earlier phase rather than crossing the cap or an anchor.
                if layouts:
                    break
                raise ValueError(
                    f"Beat {index}'s window would exceed the {max_frames}-frame maximum. "
                    "Shorten this beat or split it into two beats."
                )
            starts.append(start)
        if len(starts) != len(cuts) - 1:
            continue
        bounds = tuple(
            zip(starts, [start + overlap for start in starts[1:]] + [total], strict=True)
        )
        if bounds not in layouts:
            layouts.append(bounds)
    if len(layouts) > 1 and len(cuts) > 3:
        fixed = _fixed_width_layouts(layouts, cuts, frames, max_frames)
        if fixed:
            return fixed
    return tuple(layouts)


def _fixed_width_layouts(
    layouts: list[WindowBounds], cuts: list[int], frames: list[int], max_frames: int
) -> tuple[WindowBounds, ...]:
    """Reuse one tensor width per beat if every stagger phase still works.

    Each fixed window contains its original span, preserving coverage and the
    minimum overlap. Widen only as far as a window already ran in another phase.
    The first and last windows stay at the edges of the take.
    """
    widths = [max(hi - lo for lo, hi in spans) for spans in zip(*layouts, strict=True)]
    total = cuts[-1]
    fixed = []
    for layout in layouts:
        starts = [lo for lo, _ in layout]
        starts[-1] = total - widths[-1]
        bounds = tuple((lo, lo + width) for lo, width in zip(starts, widths, strict=True))
        if any(hi > total or frames[hi] - frames[lo] > max_frames for lo, hi in bounds):
            return ()
        for index, ((lo, hi), (next_lo, next_hi)) in enumerate(pairwise(bounds), 2):
            # The next beat must keep some of its own output under lead hand-off.
            if lo >= next_lo or hi >= min(next_hi, cuts[index]):
                return ()
        fixed.append(bounds)
    return tuple(fixed) if len(set(fixed)) == len(layouts) else ()


def max_stagger_phase(window: int, overlap: int) -> int:
    """Largest interior-boundary shift that still keeps every adjacent overlap.

    Staggering exists to move seams between steps, not to let a window jump
    across its neighbour: a shift larger than the requested overlap lets two
    windows abut with no blend and puts every latent under a different
    prompt/neighbour pair on alternate steps, which reads as constant morphing.
    """
    stride = window - overlap
    return max(0, min(overlap, stride - 1))


def stagger_phase(step: int, window: int, overlap: int) -> int:
    """Ordered-halving phase for ``step`` bounded to ``[0, max_stagger_phase]``."""
    return int(ordered_halving(step) * (max_stagger_phase(window, overlap) + 1))


def _shifted_starts(anchor: list[int], phase: int, stride: int, *, snap: bool) -> list[int]:
    """Greedy plan ``anchor`` shifted by ``phase``, keeping anchors, count and overlap.

    Every adjacent pair keeps at least ``overlap`` latents in common: the next
    start is never more than one stride away from the last one, and never so
    far back that the remaining windows could not reach the final anchor within
    a stride each. Because ``anchor`` itself satisfies those bounds, every
    interior start lands in ``[anchor[i], anchor[i] + phase]``: a phase never
    moves a seam further than itself, and a feasible ``anchor`` is a fixed point
    at phase 0. With ``snap`` each interior start moves to the nearest cadence
    point inside its feasible interval when one exists.
    """
    final_start = anchor[-1]
    count = len(anchor)
    starts = [0]
    for i in range(1, count - 1):
        remaining = count - 1 - i
        lower = max(starts[-1] + 1, final_start - remaining * stride)
        upper = min(starts[-1] + stride, final_start - remaining)
        candidate = min(max(anchor[i] + phase, lower), upper)
        if snap:
            first = ((lower + _LATENT_CADENCE - 1) // _LATENT_CADENCE) * _LATENT_CADENCE
            last = (upper // _LATENT_CADENCE) * _LATENT_CADENCE
            if first <= last:
                candidate = min(
                    max(round(candidate / _LATENT_CADENCE) * _LATENT_CADENCE, first), last
                )
        starts.append(candidate)
    starts.append(final_start)
    return starts


def _stagger_layouts(anchor: list[int], stride: int, max_phase: int) -> int:
    """Number of distinct plans the phases ``0..max_phase`` reach from ``anchor``."""
    return len(
        {
            tuple(_shifted_starts(anchor, phase, stride, snap=False))
            for phase in range(max_phase + 1)
        }
    )


def window_starts(
    total: int, window: int, overlap: int, phase: int = 0, max_phase: int = 0
) -> list[int]:
    """Window starts for ``phase`` of a run whose stagger visits phases ``0..max_phase``.

    The phase-0 plan snaps interior starts to the latent cadence unless that
    would leave the stagger fewer distinct layouts than the even spread does;
    a static run (``max_phase == 0``) therefore always snaps, and a staggering
    run keeps its off-cadence spread only where cadence and seam movement
    collide. Every active phase is then derived from that same phase-0 plan,
    so no seam ever moves further than the phase.
    """
    if window >= total:
        return [0]
    if window < 2:
        raise ValueError("window must be >=2")
    stride = window - overlap
    if stride <= 0:
        raise ValueError("overlap must be smaller than window")

    if not isinstance(phase, int) or not 0 <= phase < stride:
        raise ValueError(f"phase must be an integer in [0, {stride})")
    if not isinstance(max_phase, int) or not 0 <= max_phase < stride:
        raise ValueError(f"max_phase must be an integer in [0, {stride})")

    final_start = total - window
    count = 1 + (final_start + stride - 1) // stride
    base = [round(i * final_start / (count - 1)) for i in range(count)]
    if count <= 2:
        return base

    spread = _shifted_starts(base, 0, stride, snap=False)
    snapped = _shifted_starts(base, 0, stride, snap=True)
    anchor = snapped
    if _stagger_layouts(snapped, stride, max_phase) < _stagger_layouts(spread, stride, max_phase):
        anchor = spread
    return _shifted_starts(anchor, phase, stride, snap=False)


def blend_weights(
    length: int,
    overlap: int,
    *,
    device,
    dtype,
    mode="pyramid",
    ramp_start: bool = True,
    ramp_end: bool = True,
):
    """Return full-window pyramid, overlap-linear, or flat fusion weights."""
    if mode not in {"pyramid", "overlap-linear", "flat"}:
        raise ValueError(f"unknown blend mode: {mode}")
    if length <= 0:
        return torch.empty(0, device=device, dtype=dtype)
    if mode == "flat":
        return torch.ones(length, device=device, dtype=dtype)

    if mode == "pyramid":
        peak = (length + 1) // 2
        ascending = torch.arange(1, peak + 1, device=device, dtype=torch.float32)
        descending_start = peak if length % 2 == 0 else peak - 1
        descending = torch.arange(descending_start, 0, -1, device=device, dtype=torch.float32)
        return torch.cat((ascending, descending)).to(dtype)

    if overlap <= 0 or not (ramp_start or ramp_end):
        return torch.ones(length, device=device, dtype=dtype)
    ramp = min(overlap, length // 2)
    if ramp == 0:
        return torch.ones(length, device=device, dtype=dtype)
    w = torch.ones(length, device=device, dtype=torch.float32)
    edge = torch.linspace(1.0 / (ramp + 1), 1.0, ramp, device=device)
    if ramp_start:
        w[:ramp] = edge
    if ramp_end:
        w[-ramp:] = edge.flip(0)
    return w.to(dtype)


def audio_overlap_frames(overlap_frames: int, video_len: int, audio_len: int) -> int:
    """Audio-latent overlap induced by the physical-time mapping of a video overlap.

    No video overlap means no audio overlap: the audio ramp must not be forced
    to one sample when the video windows do not overlap at all.
    """
    if overlap_frames <= 0:
        return 0
    return max(1, round(overlap_frames * max(audio_len / max(video_len, 1), 1.0)))


def assert_full_coverage(video_den: torch.Tensor, audio_den: torch.Tensor) -> None:
    """Every target element must carry positive blend weight after the overlap-add."""
    if not bool((video_den > 0).all()):
        raise RuntimeError("context windows left video latents with zero accumulated blend weight")
    if not bool((audio_den > 0).all()):
        raise RuntimeError("context windows left audio latents with zero accumulated blend weight")


def context_plan_summary(
    total: int,
    starts: list[int],
    window: int,
    overlap: int,
    *,
    phase: int,
    blend: str = "pyramid",
    stagger: bool = False,
    assignments: list[int] | None = None,
    frame_cuts: list[int] | None = None,
    audio_t: int | None = None,
    audio_window: int | None = None,
    max_phase: int | None = None,
    seams: str | None = None,
) -> str:
    """Return one compact, truthful account of a context-window pass."""
    ranges = [(start, min(start + window, total)) for start in starts]
    latent_visits = sum(end - start for start, end in ranges) / max(total, 1)
    bits = [
        f"video_latents={total}",
        f"windows={len(ranges)}",
        f"window/overlap={window}/{overlap}",
        f"phase={phase}",
        f"video_latent_visits={latent_visits:.2f}x",
        f"stride={window - overlap}",
        f"min_overlap={min((window - (right - left) for left, right in pairwise(starts)), default=0)}",
        f"blend={blend}",
        f"stagger={'on' if stagger else 'off'}",
        f"cadence={_LATENT_CADENCE}",
        f"off_cadence_starts={sum(start % _LATENT_CADENCE != 0 for start in starts)}",
    ]
    if max_phase is not None:
        bits.append(f"max_phase={max_phase}")
    if assignments:
        runs = []
        for index in assignments:
            if runs and runs[-1][0] == index + 1:
                runs[-1][1] += 1
            else:
                runs.append([index + 1, 1])
        bits.append("prompt_windows=" + ",".join(f"{index}x{count}" for index, count in runs))
    if seams is not None:
        bits.append(f"seams={seams}")
    if frame_cuts is not None:
        bits.append("prompt_frame_cuts=" + ",".join(map(str, frame_cuts)))
    if audio_t is not None:
        if audio_window is not None and audio_window < audio_t:
            bits.append(f"audio_context=window:{audio_window}/{audio_t}")
        else:
            bits.append(f"audio_context=full:{audio_t}")
    return " ".join(bits)


def _slice_optional_video(mask, v0, v1):
    if mask is None:
        return None
    return mask[:, :, v0:v1]


def _slice_optional_audio(mask, a0, a1):
    if mask is None or (a0 == 0 and a1 == mask.shape[-1]):
        return mask
    return mask[..., a0:a1]


def _beat_for_window(v0, v1, ranges):
    """Index of the beat covering most of ``[v0, v1)``; ties go to the earlier beat."""
    best, best_shared = 0, -1
    for index, (lo, hi) in enumerate(ranges):
        shared = min(v1, hi) - max(v0, lo)
        if shared > best_shared:
            best, best_shared = index, shared
    return best


def _blended_segment_windows(total, window, overlap, ranges, phase=0, max_phase=0):
    """Uniform, staggerable windows that each write their whole extent under one beat's prompt.

    This is the WanVideoWrapper / ComfyUI-core arrangement: a window carries the
    prompt of the beat it mostly covers, and neighbouring windows blend across
    the beat boundary exactly like any other overlap, so a prompt change is a
    ramp about one overlap wide that staggering moves from step to step rather
    than a cut fixed at one latent. A beat that no window mostly covers (one
    shorter than the stride) still gets one window centred on it that owns the
    beat outright: it writes only inside the beat, and the regular windows do
    not write there, so the beat is that prompt's alone rather than a mixture
    with whichever prompt the covering window carries. Every prompt therefore
    reaches the model on every step. With a single regular window this reduces
    to exclusive ownership for every beat, since there is no overlap to blend.

    Returns ``(index, v0, v1, w0, w1, excluded)`` entries: ``excluded`` names
    the rescued beats carved out of a regular window's write range.
    """
    # Prompt assignment and rescue membership come from the phase-0 plan and are
    # reused by window ordinal: a phase moves a seam, it must not flip a window
    # to another prompt or make a rescue window appear on some steps only.
    anchors = window_starts(total, window, overlap, 0, max_phase)
    assignments = [_beat_for_window(v0, v0 + window, ranges) for v0 in anchors]
    rescued = tuple(index for index in range(len(ranges)) if index not in assignments)
    plan = [
        (index, v0, v0 + window, v0, v0 + window, rescued)
        for index, v0 in zip(
            assignments, window_starts(total, window, overlap, phase, max_phase), strict=False
        )
    ]
    for index in rescued:
        lo, hi = ranges[index]
        v0 = min(max((lo + hi - window) // 2, 0), total - window)
        plan.append((index, v0, v0 + window, max(v0, lo), min(v0 + window, hi), ()))
    plan.sort(key=lambda entry: (entry[1], entry[0]))
    return plan


def _subtract_intervals(start, stop, holes):
    """Half-open ``[start, stop)`` minus every ``(a, b)`` in ``holes``, in order."""
    pieces = []
    cursor = start
    for a, b in sorted(holes):
        if b <= cursor or a >= stop:
            continue
        if a > cursor:
            pieces.append((cursor, a))
        cursor = max(cursor, b)
    if cursor < stop:
        pieces.append((cursor, stop))
    return pieces


def _video_fusion_spans(plan, ranges, total, handoff):
    """Per window: global spans to write and spans already owned by an earlier window."""
    writes = [
        _subtract_intervals(w0, w1, [ranges[b] for b in excluded])
        for _, _, _, w0, w1, _, excluded in plan
    ]
    reads = [[] for _ in plan]
    if handoff == "off":
        return writes, reads

    # Only eligible writers compete. This preserves exclusive and rescued beats,
    # even when several windows have the same start or three overlaps coincide.
    owners = [-1] * total
    order = range(len(plan))
    for i in order if handoff == "later" else reversed(order):
        for lo, hi in writes[i]:
            owners[lo:hi] = [i] * (hi - lo)

    for i, (_, v0, v1, *_) in enumerate(plan):
        writes[i] = []
        lo = v0
        for owner, group in groupby(owners[v0:v1]):
            hi = lo + sum(1 for _ in group)
            if owner == i:
                writes[i].append((lo, hi))
            elif handoff == "lead" and 0 <= owner < i:
                reads[i].append((lo, hi))
            lo = hi
    return writes, reads


def _lead_context(video, mask, velocities, spans, start, timestep, lead):
    """Advance read-only rows along their owner's flow, relative to their incoming mask."""
    video = video.clone()
    mask = (
        torch.ones_like(video[:, :1], dtype=torch.float32) if mask is None else mask.float().clone()
    )
    # Native _forward receives sigma * 1000 and returns raw video velocity.
    # Interpolating x0 and noise at lead * row_sigma reduces to x + (lead - 1) * row_sigma * v.
    delta_sigma = (timestep.flatten()[0].float() / 1000.0).clamp(min=1e-6) * (lead - 1.0)
    for lo, hi in spans:
        local = slice(lo - start, hi - start)
        strength = mask[:, :, local]
        video[:, :, local] = (
            video[:, :, local].float() + delta_sigma * strength * velocities[:, :, lo:hi]
        )
        strength.mul_(lead)
    return video, mask


def _audio_lead_spans(audio_ranges, audio_t):
    """Per window: audio ticks it writes and ticks an earlier window already owns.

    The earliest window covering a tick owns it, as the video rows are owned
    under ``handoff=lead``.
    """
    owners = [-1] * audio_t
    for i in reversed(range(len(audio_ranges))):
        a0, a1 = audio_ranges[i]
        owners[a0:a1] = [i] * (a1 - a0)
    writes, reads = [], []
    for i, (a0, a1) in enumerate(audio_ranges):
        mine, seen = [], []
        lo = a0
        for owner, group in groupby(owners[a0:a1]):
            hi = lo + sum(1 for _ in group)
            if owner == i:
                mine.append((lo, hi))
            elif 0 <= owner < i:
                seen.append((lo, hi))
            lo = hi
        writes.append(mine)
        reads.append(seen)
    return writes, reads


def _audio_sigma(model, timestep, transformer_options):
    """The audio stream's own sigma for this step (H3 shifts audio and video apart)."""
    sigma_v = (timestep.flatten()[0].float() / 1000.0).clamp(min=1e-6)
    shift_v = transformer_options.get(
        "minimax_h3_sigma_shift_video", getattr(model, "sigma_shift_video", None)
    )
    shift_a = transformer_options.get(
        "minimax_h3_sigma_shift_audio", getattr(model, "sigma_shift_audio", None)
    )
    if shift_v is None or shift_a is None or float(shift_v) == float(shift_a):
        return sigma_v
    from comfy.ldm.minimax.model import time_shift_sigma

    return time_shift_sigma(sigma_v, float(shift_v), float(shift_a))


def _lead_audio_context(audio, mask, velocities, spans, start, sigma, lead):
    """Audio twin of ``_lead_context``: show read-only ticks at ``lead`` of their noise.

    ``audio`` is the window's input slice starting at global tick ``start``;
    ``velocities`` holds the owners' raw audio velocity on the full timeline.
    """
    audio = audio.clone()
    mask = (
        torch.ones_like(audio[:, :1], dtype=torch.float32) if mask is None else mask.float().clone()
    )
    delta_sigma = sigma * (lead - 1.0)
    for lo, hi in spans:
        local = slice(lo - start, hi - start)
        strength = mask[..., local]
        audio[..., local] = (
            audio[..., local].float() + delta_sigma * strength * velocities[..., lo:hi]
        ).to(audio.dtype)
        strength.mul_(lead)
    return audio, mask


def _segment_windows(total, window, overlap, ranges):
    """Give every beat forwards and exclusive output ownership on the native grid.

    Windows see neighboring video for continuity, but a beat only contributes
    predictions inside its own interval. There is no cross-prompt interpolation,
    which also means the prompt change is a hard cut at the same latent on every
    step; ``_blended_segment_windows`` is the soft alternative.
    """
    plan = []
    for index, (lo, hi) in enumerate(ranges):
        start, stop = max(0, lo - overlap), min(total, hi + overlap)
        if stop - start < window:
            start = max(0, min((lo + hi - window) // 2, total - window))
            stop = start + window
        for offset in window_starts(stop - start, window, overlap):
            v0, v1 = start + offset, start + offset + window
            if max(v0, lo) < min(v1, hi):
                plan.append((index, v0, v1, max(v0, lo), min(v1, hi), ()))
    return plan


def apply_freenoise(
    noise: torch.Tensor, dim: int, starts: list[int], window: int, seed: int
) -> torch.Tensor:
    """FreeNoise shuffle in place on the actual window plan.

    For each adjacent pair of windows, the frames the later window adds beyond
    the earlier one are a seeded permutation of the frames the earlier window
    holds ahead of the later one (FreeNoise, as carried by AnimateDiff-Evolved,
    WanVideoWrapper and ComfyUI core, which all walk a nominal stride). Walking
    the real starts instead keeps the shared noise pool on the seams the
    denoiser uses when the clip is not a multiple of the stride. Windows that
    start from correlated noise agree more in their overlaps, and a seam is
    exactly where two windows disagree.
    """
    length = int(noise.shape[dim])
    if (
        window < 1
        or any(b <= a for a, b in pairwise(starts))
        or starts[0] < 0
        or starts[-1] + window > length
    ):
        raise ValueError(
            f"freenoise needs increasing starts inside [0, {length - window}], got {starts}"
        )
    return _shuffle_window_noise(noise, dim, [(start, start + window) for start in starts], seed)


def _shuffle_window_noise(noise, dim, bounds, seed):
    generator = torch.Generator(device="cpu").manual_seed(int(seed))
    for (start, place), (following, stop) in pairwise(bounds):
        # Unequal windows can add more latents than leave the context.
        # Re-shuffle the retiring pool for each chunk of the added tail.
        count = stop - place
        pool = following - start
        order = torch.cat(
            [torch.randperm(pool, generator=generator) for _ in range(-(-count // pool))]
        )[:count]
        order = order + start
        source = noise.index_select(dim, order.to(noise.device))
        noise.narrow(dim, place, count).copy_(source)
    return noise


def _split_packed_latent(packed: torch.Tensor, shapes) -> list[torch.Tensor]:
    """Views of a ``[B, 1, N]`` sampler pack as the per-modality tensors it flattens."""
    parts, offset = [], 0
    for shape in shapes:
        count = math.prod(int(n) for n in shape[1:])
        parts.append(
            packed[:, :, offset : offset + count].reshape(
                int(packed.shape[0]), *(int(n) for n in shape[1:])
            )
        )
        offset += count
    return parts


def make_freenoise_wrapper(policy: ContextPolicy):
    """SAMPLER_SAMPLE wrapper: FreeNoise-shuffle the video noise on the window grid.

    Only the video stream is shuffled: periodic audio noise is an invitation to
    periodic audio, and full-audio runs already share one timeline across windows.
    """

    def wrapper(executor, guider, sigmas, extra_args, callback, noise, *args, **kwargs):
        shapes = getattr(getattr(guider, "inner_model", None), "latent_shapes", None)
        if policy.freenoise and shapes is not None and len(shapes) >= 2 and noise.ndim == 3:
            video_t = int(shapes[0][2])
            window = min(policy.window_frames, video_t)
            if policy.beat_layouts or video_t > window:
                overlap = min(policy.overlap_frames, window - 1)
                max_phase = max_stagger_phase(window, overlap) if policy.stagger else 0
                # The phase-0 anchor plan the context wrapper derives every phase from.
                seed = int(extra_args.get("seed", 0)) if isinstance(extra_args, dict) else 0
                parts = _split_packed_latent(noise, shapes)
                if policy.beat_layouts:
                    bounds = policy.beat_layouts[0]
                    if bounds[-1][1] != video_t:
                        raise ValueError(
                            "The per-beat window plan does not match the video latent."
                        )
                    parts[0] = _shuffle_window_noise(parts[0].clone(), 2, bounds, seed)
                    detail = f"beat_windows={bounds}"
                else:
                    starts = window_starts(video_t, window, overlap, 0, max_phase)
                    parts[0] = apply_freenoise(parts[0].clone(), 2, starts, window, seed)
                    detail = f"window={window} starts={starts}"
                noise = torch.cat([part.reshape(part.shape[0], 1, -1) for part in parts], dim=-1)
                print(
                    f"{LOG} freenoise video_latents={video_t} {detail} seed={seed}",
                    flush=True,
                )
        return executor(guider, sigmas, extra_args, callback, noise, *args, **kwargs)

    return wrapper


def make_context_wrapper(policy: ContextPolicy):
    """Window video with full-timeline or synchronized windowed audio context."""
    handoff_log = f"handoff={policy.handoff}" + (
        f" lead={policy.lead:g}" if policy.handoff == "lead" else ""
    )

    def wrapper(executor, x, timestep, context, transformer_options, **kwargs):
        require_eager_allocations(executor.class_obj)
        video_x, audio_x = x
        total_t, audio_t = int(video_x.shape[2]), int(audio_x.shape[-1])
        payload = kwargs.get("minimax_payload") or {}
        prompts = payload.get("h3forge_prompt_segments") or (context,)
        tags = payload.get("h3forge_prompt_segment_tags")
        segmented = len(prompts) > 1
        step, _ = resolve_step(transformer_options)
        beat_layouts = policy.beat_layouts
        window = min(total_t, policy.window_frames)
        overlap = min(policy.overlap_frames, window - 1) if total_t > window else 0
        beat_refs = transformer_options.get(BEAT_REFS_KEY)
        positive = not payload.get("h3forge_negative_prompt", False)
        ref_keeps = beat_ref_keeps(payload.get("refs"), beat_refs, len(prompts), positive=positive)
        if ref_keeps is not None and step == 0:
            print(f"{LOG} per-beat RefMods: {beat_refs.describe()}", flush=True)
        if positive and (refpack_selection := payload.get("h3forge_refpack_selection")) is not None:
            pack_count, pack_keeps = refpack_selection
            refs = payload.get("refs") or ()
            if pack_count > len(refs) or len(pack_keeps) != len(prompts):
                raise ValueError("RefPack window selection does not match the conditioning.")
            other = tuple(range(pack_count, len(refs)))
            ref_keeps = [
                (*pack_keep, *other)
                if mod_keep is None
                else tuple(i for i in (*pack_keep, *other) if i in mod_keep)
                for pack_keep, mod_keep in zip(
                    pack_keeps, ref_keeps or [None] * len(prompts), strict=True
                )
            ]
        if not beat_layouts and total_t <= window and not segmented:
            if step == 0:
                print(
                    f"{LOG} context plan "
                    + context_plan_summary(
                        total_t, [0], window, 0, phase=0, blend=policy.blend, audio_t=audio_t
                    ),
                    handoff_log,
                    flush=True,
                )
            if ref_keeps is not None:
                # The forward rebuilds the layout from the filtered references.
                kwargs = {**kwargs, "minimax_payload": filter_payload(payload, ref_keeps[0])}
            return executor(x, timestep, context, transformer_options, **kwargs)

        model = executor.class_obj
        padded_h, padded_w = padded_spatial_shape(
            video_x.shape[3], video_x.shape[4], model.patch_size
        )
        full_layout = payload.get("layout")
        if full_layout is None:
            from comfy.ldm.minimax.model import PackedLayout

            full_layout = PackedLayout(
                max(c.shape[1] for c in prompts),
                total_t,
                padded_h,
                padded_w,
                audio_t,
                keyframes=payload.get("keyframes"),
                refs=payload.get("refs"),
            )
        frame_cuts = None
        ranges = []
        audio_cuts = [0, audio_t]
        phase = max_phase = 0
        blended = policy.segment_seams == "blend"
        stagger = policy.stagger and (not segmented or blended)
        if stagger and not beat_layouts:
            max_phase = max_stagger_phase(window, overlap)
            phase = stagger_phase(step, window, overlap) if step is not None else 0
        if beat_layouts:
            phase = int(ordered_halving(step or 0) * len(beat_layouts))
            bounds = beat_layouts[phase]
            if bounds[-1][1] != total_t or (segmented and len(bounds) != len(prompts)):
                raise ValueError("The per-beat window plan does not match the latent and prompts.")
            plan = [
                (index if segmented else 0, lo, hi, lo, hi, ())
                for index, (lo, hi) in enumerate(bounds)
            ]
        elif segmented:
            ranges, frame_cuts = segment_ranges(
                total_t, len(prompts), payload.get("h3forge_prompt_segment_durations")
            )
            # H3 audio has 40 ticks per 24 decoded frames. Shared cuts give each
            # owned audio interval exactly one prompt, including a seam-crossing line.
            audio_cuts = [round(frame * 5 / 3) for frame in frame_cuts]
            audio_cuts[-1] = audio_t
            if blended:
                plan = _blended_segment_windows(total_t, window, overlap, ranges, phase, max_phase)
            else:
                plan = _segment_windows(total_t, window, overlap, ranges)
        else:
            starts = window_starts(total_t, window, overlap, phase, max_phase)
            plan = [(0, v0, v0 + window, v0, v0 + window, ()) for v0 in starts]
        # Windowing audio under ``auto`` requires every beat to fit in and run in
        # a single window: if two windows carry the same beat prompt, slicing
        # hides the beat's earlier audio and reopens F11 inside that beat.
        single_window_beats = bool(beat_layouts) or (
            segmented
            and len({p[0] for p in plan}) == len(plan)
            and all(hi - lo <= window for lo, hi in ranges)
        )
        window_audio = policy.audio_context == "window" or (
            policy.audio_context == "auto" and single_window_beats
        )
        audio_widths = {
            width: audio_window_length(full_layout, width) if window_audio else audio_t
            for width in {p[2] - p[1] for p in plan}
        }
        # A window whose write interval is narrower than its extent owns that
        # interval: its audio is clipped to the beat's ticks as well. Windows that
        # write their whole extent blend audio over the window's own ticks, minus
        # any rescued beat, which its own window owns in both streams.
        plan = [
            (index, v0, v1, w0, w1, (w0, w1) != (v0, v1) or not blended, excluded)
            for index, v0, v1, w0, w1, excluded in plan
        ]
        if step == 0:
            print(
                f"{LOG} context plan "
                + (
                    f"beat_windows={beat_layouts[0]} layouts={len(beat_layouts)} audio_widths={audio_widths}"
                    if beat_layouts
                    else context_plan_summary(
                        total_t,
                        [p[1] for p in plan],
                        window,
                        overlap,
                        phase=phase,
                        blend=policy.blend,
                        stagger=stagger,
                        max_phase=max_phase if stagger else None,
                        assignments=[p[0] for p in plan] if segmented else None,
                        frame_cuts=frame_cuts,
                        audio_t=audio_t,
                        audio_window=audio_widths[window],
                        seams=policy.segment_seams if segmented else None,
                    )
                ),
                handoff_log,
                flush=True,
            )

        # Audio lead: under handoff=lead the sound is handed over like the picture.
        # Averaging the overlap instead loses a line the later window starts there.
        audio_ranges = [audio_range_for_video_window(full_layout, p[1], p[2]) for p in plan]
        # Owned and rescued windows already clip audio to their beat; leave them alone.
        audio_lead = policy.handoff == "lead" and not any(p[5] or p[6] for p in plan)
        audio_writes, audio_reads = (
            _audio_lead_spans(audio_ranges, audio_t) if audio_lead else (None, None)
        )
        if step == 0 and policy.handoff == "lead":
            print(
                f"{LOG} audio hand-over: "
                + (
                    f"lead={policy.lead:g}, earlier window owns each overlap"
                    if audio_lead
                    else "this plan has exclusive beats, which already clip audio to the beat; no lead"
                ),
                flush=True,
            )

        video_acc = torch.zeros_like(video_x, dtype=torch.float32)
        audio_acc = torch.zeros_like(audio_x, dtype=torch.float32)
        video_den = torch.zeros((1, 1, total_t, 1, 1), device=video_x.device, dtype=torch.float32)
        audio_den = torch.zeros((1, 1, 1, audio_t), device=audio_x.device, dtype=torch.float32)
        writes, reads = _video_fusion_spans(plan, ranges, total_t, policy.handoff)
        for i, (index, v0, v1, _, _, owned, excluded) in enumerate(plan):
            a0, a1 = audio_ranges[i]
            audio_win = audio_widths[v1 - v0]
            if window_audio and audio_win < audio_t:
                in_a0 = min(a0, audio_t - audio_win)
                in_a1 = in_a0 + audio_win
            else:
                in_a0, in_a1 = 0, audio_t
            local_context = prompts[index]
            ref_keep = ref_keeps[index] if ref_keeps is not None else None
            local_layout = clone_window_layout(
                full_layout=full_layout,
                text_len=local_context.shape[1],
                video_shape=(v1 - v0, padded_h, padded_w),
                audio_t=audio_t,
                video_range=(v0, v1),
                audio_range=(in_a0, in_a1),
                keyframes=payload.get("keyframes"),
                refs=payload.get("refs"),
                ref_keep=ref_keep,
            )
            local_payload = {
                **(payload if ref_keep is None else filter_payload(payload, ref_keep)),
                "layout": local_layout,
            }
            if tags is not None:
                local_payload["text_token_tags"] = tags[index]
            local_kwargs = {
                **kwargs,
                "minimax_payload": local_payload,
                "denoise_mask": _slice_optional_video(kwargs.get("denoise_mask"), v0, v1),
            }
            if "audio_denoise_mask" in kwargs:
                local_kwargs["audio_denoise_mask"] = _slice_optional_audio(
                    kwargs["audio_denoise_mask"], in_a0, in_a1
                )
            # Keep the full audio timeline whenever one prompt or beat spans
            # multiple windows so later windows hear earlier lines; otherwise
            # slice to the window span to bound cross-beat audio visibility.
            local_audio = (
                audio_x if (in_a0 == 0 and in_a1 == audio_t) else audio_x[..., in_a0:in_a1]
            )
            local_x = [video_x[:, :, v0:v1], local_audio]
            if reads[i] and policy.lead < 1.0:
                local_x[0], local_kwargs["denoise_mask"] = _lead_context(
                    local_x[0],
                    local_kwargs.get("denoise_mask"),
                    video_acc,
                    reads[i],
                    v0,
                    timestep,
                    policy.lead,
                )
            if audio_reads is not None and policy.lead < 1.0:
                spans = [(max(lo, in_a0), min(hi, in_a1)) for lo, hi in audio_reads[i]]
                spans = [(lo, hi) for lo, hi in spans if lo < hi]
                if spans:
                    local_x[1], local_kwargs["audio_denoise_mask"] = _lead_audio_context(
                        local_x[1],
                        local_kwargs.get("audio_denoise_mask"),
                        audio_acc,
                        spans,
                        in_a0,
                        _audio_sigma(model, timestep, transformer_options),
                        policy.lead,
                    )
            sentinel = object()
            previous_layout = transformer_options.get("h3forge_active_layout", sentinel)
            transformer_options["h3forge_active_layout"] = local_layout
            transformer_options[PROMPT_WINDOW_KEY] = (index, len(prompts))
            try:
                with control_window(
                    executor, video_x.shape, (v0, v1), timestep, transformer_options
                ):
                    v_out, a_out = executor(
                        local_x, timestep, local_context, transformer_options, **local_kwargs
                    )
            except Exception as exc:
                raise RuntimeError(
                    f"{LOG} window [{v0},{v1}) prompt {index + 1} failed: {exc}"
                ) from exc
            finally:
                transformer_options.pop(PROMPT_WINDOW_KEY, None)
                if previous_layout is sentinel:
                    transformer_options.pop("h3forge_active_layout", None)
                else:
                    transformer_options["h3forge_active_layout"] = previous_layout

            if policy.handoff == "off":
                vw = blend_weights(
                    v1 - v0,
                    overlap,
                    device=v_out.device,
                    dtype=torch.float32,
                    mode=policy.blend,
                    ramp_start=v0 > 0,
                    ramp_end=v1 < total_t,
                ).view(1, 1, -1, 1, 1)
            for w0, w1 in writes[i]:
                keep = slice(w0 - v0, w1 - v0)
                if policy.handoff == "off":
                    video_acc[:, :, w0:w1].add_(v_out[:, :, keep].float() * vw[:, :, keep])
                    video_den[:, :, w0:w1].add_(vw[:, :, keep])
                else:
                    video_acc[:, :, w0:w1].copy_(v_out[:, :, keep])
                    video_den[:, :, w0:w1] = 1

            if audio_writes is not None:
                for w0, w1 in audio_writes[i]:
                    audio_acc[..., w0:w1].copy_(a_out[..., w0 - in_a0 : w1 - in_a0])
                    audio_den[..., w0:w1] = 1
                continue
            write_a0, write_a1 = a0, a1
            if owned:
                write_a0, write_a1 = max(a0, audio_cuts[index]), min(a1, audio_cuts[index + 1])
            aw = blend_weights(
                a1 - a0,
                audio_overlap_frames(overlap, v1 - v0, a1 - a0),
                device=a_out.device,
                dtype=torch.float32,
                mode=policy.blend,
                ramp_start=a0 > 0,
                ramp_end=a1 < audio_t,
            ).view(1, 1, 1, -1)
            holes = [(audio_cuts[b], audio_cuts[b + 1]) for b in excluded]
            for w0, w1 in _subtract_intervals(write_a0, write_a1, holes):
                audio_acc[..., w0:w1].add_(
                    a_out[..., w0 - in_a0 : w1 - in_a0].float() * aw[..., w0 - a0 : w1 - a0]
                )
                audio_den[..., w0:w1].add_(aw[..., w0 - a0 : w1 - a0])

        # Unconditional: a zero-weight latent would otherwise divide by the clamp
        # floor and decode as a silent black smear. The check is one comparison.
        assert_full_coverage(video_den, audio_den)
        return [
            (video_acc / video_den.clamp_min(1e-6)).to(video_x.dtype),
            (audio_acc / audio_den.clamp_min(1e-6)).to(audio_x.dtype),
        ]

    return wrapper
