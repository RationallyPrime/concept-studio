"""CPU tests for per-beat variable-length context windows in H3Forge."""

from itertools import pairwise
from types import SimpleNamespace

import fake_minimax
import pytest
import torch
from h3forge.beat_refs import BEAT_REFS_KEY, parse_beat_refs
from h3forge.context import (
    BeatWindowTooLongError,
    ContextPolicy,
    apply_freenoise,
    apply_freenoise_spans,
    make_context_wrapper,
    make_freenoise_wrapper,
    max_window_ends,
    plan_beat_windows,
    staggered_window_spans,
)
from h3forge.layout import audio_range_for_video_window, audio_window_length, target_segments
from h3forge.nag import PROMPT_WINDOW_KEY
from h3forge.prompt import segment_ranges
from h3forge.timeline import cap_latents_for_seconds, frames_for_seconds, video_latent_t
from test_nodes import _import_nodes


def _executor(fn):
    class Executor:
        class_obj = SimpleNamespace(patch_size=(1, 2, 2))

        def __call__(self, *args, **kwargs):
            return fn(*args, **kwargs)

    return Executor()


def _overlap_latents(seconds: float) -> int:
    return max(1, round(seconds * 24 * 5 / 17))


def _take_inputs(
    monkeypatch,
    seconds: list[float],
    *,
    text_lengths: tuple[int, ...] | None = None,
    keyframes=None,
    refs=None,
):
    fake_minimax.install(monkeypatch)
    frames = max(5, round(sum(seconds) * 24))
    while frames % 17 != 5:
        frames += 1
    total_t = video_latent_t(frames)
    audio_t = round(frames * 5 / 3)
    text_lengths = text_lengths or tuple(3 + i * 2 for i in range(len(seconds)))
    video = torch.arange(total_t * 4, dtype=torch.float32).view(1, 1, total_t, 2, 2) / 128
    audio = torch.arange(2 * audio_t, dtype=torch.float32).view(1, 1, 2, audio_t) / 128
    prompts = tuple(torch.full((1, n, 8), float(i + 1)) for i, n in enumerate(text_lengths))
    full_layout = fake_minimax.PackedLayout(
        max(text_lengths), total_t, 2, 2, audio_t, keyframes=keyframes, refs=refs
    )
    payload = {
        "layout": full_layout,
        "h3forge_prompt_segments": prompts,
        "h3forge_prompt_segment_tags": tuple(torch.ones(n, dtype=torch.long) for n in text_lengths),
        "h3forge_prompt_segment_durations": tuple(seconds),
    }
    if keyframes is not None:
        payload["keyframes"] = keyframes
    if refs is not None:
        payload["refs"] = refs
    return total_t, audio_t, [video, audio], prompts[0], payload


@pytest.mark.parametrize(
    "overlap_s,expected_spans,expected_overlaps",
    [
        (2.0, [(0, 50), (32, 122)], [18]),
        (3.0, [(0, 55), (32, 122)], [23]),
        (4.0, [(0, 60), (27, 122)], [33]),
    ],
)
def test_plan_beat_windows_for_6s_and_11_2s_at_each_overlap(
    monkeypatch, overlap_s, expected_spans, expected_overlaps
):
    fake_minimax.install(monkeypatch)
    total_t = video_latent_t(frames_for_seconds(17.2))
    assert total_t == 122
    ranges, cuts = segment_ranges(total_t, 2, ("6.0", "11.2"))
    assert ranges == [(0, 43), (43, 122)]
    assert cuts == [0, 145, 413]
    overlap = _overlap_latents(overlap_s)
    cap = cap_latents_for_seconds(15.5)
    assert cap == 107

    spans, overlaps, max_ends = plan_beat_windows(total_t, ranges, overlap, cap)
    assert spans == expected_spans
    assert overlaps == expected_overlaps
    assert max_ends == [e for _, e in expected_spans]
    for (s, e), (lo, hi) in zip(spans, ranges, strict=True):
        assert s <= lo < hi <= e
        assert e - s <= cap
    assert all(ov >= overlap for ov in overlaps)


@pytest.mark.parametrize(
    "beats,overlap_s",
    [
        ([6.0, 9.0, 7.0], 2.0),
        ([6.0, 9.0, 7.0], 3.0),
        ([6.0, 9.0, 7.0], 4.0),
        ([5.0, 10.0, 6.0], 2.0),
        ([5.0, 10.0, 6.0], 3.0),
        ([5.0, 10.0, 6.0], 4.0),
        ([4.0, 11.0, 5.0], 2.0),
        ([4.0, 11.0, 5.0], 3.0),
        ([7.0, 5.0, 10.0], 3.0),
        ([4.5, 9.5, 5.5, 8.5], 3.0),
    ],
)
def test_plan_beat_windows_for_three_and_four_uneven_beats(monkeypatch, beats, overlap_s):
    fake_minimax.install(monkeypatch)
    frames = max(5, round(sum(beats) * 24))
    while frames % 17 != 5:
        frames += 1
    total_t = video_latent_t(frames)
    ranges, _ = segment_ranges(total_t, len(beats), [str(s) for s in beats])
    overlap = _overlap_latents(overlap_s)
    cap = cap_latents_for_seconds(15.5)

    spans, overlaps, max_ends = plan_beat_windows(total_t, ranges, overlap, cap, stagger=True)
    assert len(spans) == len(beats)
    assert spans[0][0] == 0 and spans[-1][1] == total_t
    assert all(ov >= overlap for ov in overlaps)
    for (s, e), (lo, hi) in zip(spans, ranges, strict=True):
        assert s <= lo < hi <= e
        assert e - s <= cap

    # Every stagger step keeps window lengths constant, every overlap >= asked, and beat coverage intact.
    lengths = [e - s for s, e in spans]
    observed_ends = [0] * len(spans)
    for step in range(32):
        active, _delta, _max_phase = staggered_window_spans(spans, overlap, step, ranges=ranges)
        assert [e - s for s, e in active] == lengths
        assert active[0][0] == 0 and active[-1][1] == total_t
        for (a0, a1), (b0, b1) in pairwise(active):
            assert a0 < b0 and a1 < b1
            assert a1 - b0 >= overlap
        for i, ((s, e), (lo, hi)) in enumerate(zip(active, ranges, strict=True)):
            assert s <= lo < hi <= e
            observed_ends[i] = max(observed_ends[i], e)
    assert observed_ends == max_ends
    assert max_ends == max_window_ends(spans, overlap, ranges=ranges, stagger=True)


def test_plan_beat_windows_refuses_beats_past_cap_and_names_offenders(monkeypatch):
    fake_minimax.install(monkeypatch)
    cap = cap_latents_for_seconds(15.5)

    # Single beat past 15 s
    with pytest.raises(BeatWindowTooLongError) as exc_info:
        plan_beat_windows(117, [(0, 117)], 0, cap)
    assert exc_info.value.offenders == ((1, 117),)

    # Two beats where beat 2 pushes its window past 15 s
    ranges, _ = segment_ranges(142, 2, ("6.0", "14.0"))
    with pytest.raises(BeatWindowTooLongError) as exc_info:
        plan_beat_windows(142, ranges, _overlap_latents(3.0), cap)
    assert [beat for beat, _ in exc_info.value.offenders] == [2]

    # Two beats both past 15 s
    ranges, _ = segment_ranges(212, 2, ("14.5", "14.5"))
    with pytest.raises(BeatWindowTooLongError) as exc_info:
        plan_beat_windows(212, ranges, _overlap_latents(3.0), cap)
    assert [beat for beat, _ in exc_info.value.offenders] == [1, 2]


def test_stagger_moves_middle_window_without_shrinking_overlap_and_handles_zero_slack(monkeypatch):
    fake_minimax.install(monkeypatch)
    # 5s + 10s + 6s at 3s overlap has 6 latents of slack: middle window moves across steps.
    total_t = 152
    ranges, _ = segment_ranges(total_t, 3, ("5.0", "10.0", "6.0"))
    overlap = _overlap_latents(3.0)
    spans, _overlaps, _ = plan_beat_windows(total_t, ranges, overlap, 107, stagger=True)
    layouts = {
        tuple(staggered_window_spans(spans, overlap, step, ranges=ranges)[0]) for step in range(16)
    }
    assert len(layouts) > 1
    assert staggered_window_spans(spans, overlap, 0, ranges=ranges)[0] == spans
    for layout in layouts:
        assert all(a_end - b_start >= overlap for (_, a_end), (b_start, _) in pairwise(layout))

    # Zero-slack 3-window spans: stagger stays valid and never shrinks any overlap below requested.
    tight = [(0, 50), (30, 100), (80, 140)]  # overlaps are both exactly 20
    for step in range(16):
        active, delta, max_phase = staggered_window_spans(tight, 20, step)
        assert active == tight
        assert delta == 0 and max_phase == 0


def test_freenoise_spans_matches_equal_freenoise_and_handles_unequal_windows():
    # Equal windows: bit-for-bit identical to apply_freenoise.
    original = torch.randn(1, 4, 30, 2, 2)
    eq_spans = [(0, 12), (10, 22), (18, 30)]
    assert torch.equal(
        apply_freenoise_spans(original.clone(), 2, eq_spans, seed=7),
        apply_freenoise(original.clone(), 2, [0, 10, 18], 12, seed=7),
    )

    # Unequal windows where window 2 adds MORE frames (72) than window 1's lead (32):
    # [0, 50) then [32, 122) -> overlap [32, 50) stays untouched, added [50, 122) draws only from [0, 32).
    big = torch.arange(122 * 4, dtype=torch.float32).view(1, 1, 122, 2, 2)
    shuffled = apply_freenoise_spans(big.clone(), 2, [(0, 50), (32, 122)], seed=13)
    assert torch.equal(shuffled[:, :, :50], big[:, :, :50])
    lead_rows = {tuple(big[:, :, i].flatten().tolist()) for i in range(32)}
    overlap_rows = {tuple(big[:, :, i].flatten().tolist()) for i in range(32, 50)}
    added_rows = {tuple(shuffled[:, :, i].flatten().tolist()) for i in range(50, 122)}
    assert added_rows <= lead_rows
    assert added_rows.isdisjoint(overlap_rows)
    assert torch.equal(
        apply_freenoise_spans(big.clone(), 2, [(0, 50), (32, 122)], seed=13), shuffled
    )
    assert not torch.equal(
        apply_freenoise_spans(big.clone(), 2, [(0, 50), (32, 122)], seed=14), shuffled
    )

    # Unequal windows where window 2 adds FEWER frames (32) than window 1's lead (60):
    reverse = apply_freenoise_spans(big.clone(), 2, [(0, 90), (60, 122)], seed=5)
    assert torch.equal(reverse[:, :, :90], big[:, :, :90])
    rev_lead = {tuple(big[:, :, i].flatten().tolist()) for i in range(60)}
    rev_added = {tuple(reverse[:, :, i].flatten().tolist()) for i in range(90, 122)}
    assert rev_added <= rev_lead


def test_freenoise_wrapper_uses_window_spans_and_leaves_audio_untouched():
    shapes = [torch.Size([1, 2, 122, 2, 2]), torch.Size([1, 3, 2, 688])]
    video, audio = torch.randn(shapes[0]), torch.randn(shapes[1])
    packed = torch.cat([video.reshape(1, 1, -1), audio.reshape(1, 1, -1)], dim=-1)
    guider = SimpleNamespace(inner_model=SimpleNamespace(latent_shapes=shapes))
    seen = {}

    def executor(g, sigmas, extra_args, callback, noise, *args):
        seen["noise"] = noise
        return "ok"

    policy = ContextPolicy(
        window_frames=90, overlap_frames=21, window_spans=((0, 55), (32, 122)), freenoise=True
    )
    assert make_freenoise_wrapper(policy)(executor, guider, None, {"seed": 9}, None, packed) == "ok"
    out_video = seen["noise"][:, :, : video.numel()].reshape(shapes[0])
    out_audio = seen["noise"][:, :, video.numel() :].reshape(shapes[1])
    assert torch.equal(out_audio, audio)
    assert torch.equal(out_video[:, :, :55], video[:, :, :55])
    assert not torch.equal(out_video[:, :, 55:], video[:, :, 55:])


@pytest.mark.parametrize("audio_context", ["auto", "window", "full"])
def test_context_wrapper_per_beat_windowed_audio_and_lead_handoff(
    monkeypatch, capsys, audio_context
):
    total_t, audio_t, x, context, payload = _take_inputs(
        monkeypatch, [6.0, 11.2], text_lengths=(4, 9)
    )
    full_layout = payload["layout"]
    full_seg = target_segments(full_layout)
    overlap = _overlap_latents(3.0)
    ranges, _ = segment_ranges(total_t, 2, ("6.0", "11.2"))
    spans, _, _ = plan_beat_windows(total_t, ranges, overlap, 107)
    assert spans == [(0, 55), (32, 122)]

    audio_mask = (
        torch.linspace(0.0, 1.0, audio_t)
        .view(1, 1, 1, audio_t)
        .expand(1, 1, 2, audio_t)
        .contiguous()
    )
    sigma = 0.75
    lead = 0.5
    calls = []
    video_preds = []
    audio_preds = []

    def predict(local_x, timestep, text, options, **kwargs):
        i = len(calls)
        layout = kwargs["minimax_payload"]["layout"]
        prompt_window = options[PROMPT_WINDOW_KEY]
        calls.append(
            {
                "prompt_idx": int(text[0, 0, 0]),
                "prompt_window": prompt_window,
                "v_offset": layout._h3forge_video_offset,
                "v_len": local_x[0].shape[2],
                "a_offset": layout._h3forge_audio_offset,
                "a_len": local_x[1].shape[-1],
                "layout": layout,
                "video": local_x[0].clone(),
                "audio": local_x[1].clone(),
                "audio_mask": kwargs.get("audio_denoise_mask").clone(),
            }
        )
        v_out = local_x[0] + (i + 1)
        a_out = local_x[1] * 2 + (i + 1)
        video_preds.append(v_out.clone())
        audio_preds.append(a_out.clone())
        return [v_out, a_out]

    policy = ContextPolicy(
        window_frames=90,
        overlap_frames=overlap,
        stagger=True,
        blend="pyramid",
        segment_seams="blend",
        audio_context=audio_context,
        handoff="lead",
        lead=lead,
        window_spans=tuple(spans),
    )
    options = {"sigmas": torch.tensor([sigma]), "sample_sigmas": torch.tensor([sigma, 0.0])}
    out_v, out_a = make_context_wrapper(policy)(
        _executor(predict),
        x,
        torch.tensor([sigma * 1000]),
        context,
        options,
        minimax_payload=payload,
        audio_denoise_mask=audio_mask,
    )
    log = capsys.readouterr().out
    assert "spans=0..55,32..122" in log
    assert "min_overlap=23" in log
    assert "prompt_windows=1x1,2x1" in log
    assert "audio hand-over: lead=0.5" in log

    assert len(calls) == 2
    assert [(c["prompt_idx"], c["prompt_window"]) for c in calls] == [(1, (0, 2)), (2, (1, 2))]
    assert [(c["v_offset"], c["v_len"]) for c in calls] == [(0, 55), (32, 90)]

    expected_audio_wins = [
        audio_t if audio_context == "full" else audio_window_length(full_layout, e - s)
        for s, e in spans
    ]
    assert [c["a_len"] for c in calls] == expected_audio_wins
    if audio_context != "full":
        # Per-beat windows get distinct audio slice lengths matched to each window's own length.
        assert expected_audio_wins[0] < expected_audio_wins[1] < audio_t
        assert (
            f"audio_context=window:{expected_audio_wins[0]},{expected_audio_wins[1]}/{audio_t}"
            in log
        )
    else:
        assert f"audio_context=full:{audio_t}" in log

    # Verify global RoPE coordinates and audio coverage per window.
    audio_ranges = [audio_range_for_video_window(full_layout, s, e) for s, e in spans]
    for i, call in enumerate(calls):
        a0, a1 = audio_ranges[i]
        in_a0 = call["a_offset"]
        in_a1 = in_a0 + call["a_len"]
        assert 0 <= in_a0 <= a0 < a1 <= in_a1 <= audio_t
        local_seg = target_segments(call["layout"])
        assert torch.equal(
            call["layout"].position_ids[
                local_seg.audio_start : local_seg.audio_start + call["a_len"]
            ],
            full_layout.position_ids[full_seg.audio_start + in_a0 : full_seg.audio_start + in_a1],
        )

    # Lead handoff: window 0 owns [0, 55), window 1 sees [32, 55) advanced toward window 0's estimate and owns [55, 122).
    assert torch.equal(out_v[:, :, :55], video_preds[0])
    assert torch.equal(out_v[:, :, 55:], video_preds[1][:, :, 23:])
    expected_w1_overlap = x[0][:, :, 32:55] + (lead - 1.0) * sigma * video_preds[0][:, :, 32:55]
    assert torch.allclose(calls[1]["video"][:, :, :23], expected_w1_overlap, atol=1e-5)
    assert torch.equal(calls[1]["video"][:, :, 23:], x[0][:, :, 55:122])

    # Audio lead: window 0 owns [0, a1_0), window 1 owns [a1_0, audio_t).
    a0_end = audio_ranges[0][1]
    assert torch.equal(out_a[..., :a0_end], audio_preds[0][..., :a0_end])
    in_a0_1 = calls[1]["a_offset"]
    assert torch.equal(
        out_a[..., a0_end:], audio_preds[1][..., a0_end - in_a0_1 : audio_t - in_a0_1]
    )


@pytest.mark.parametrize("blend", ["pyramid", "overlap-linear", "flat"])
def test_context_wrapper_per_beat_blend_stagger_on_and_off(monkeypatch, blend):
    beats = [5.0, 10.0, 6.0]
    total_t, _audio_t, x, context, payload = _take_inputs(
        monkeypatch, beats, text_lengths=(3, 5, 4)
    )
    full_layout = payload["layout"]
    overlap = _overlap_latents(3.0)
    ranges, _ = segment_ranges(total_t, 3, [str(s) for s in beats])
    spans, _, _ = plan_beat_windows(total_t, ranges, overlap, 107, stagger=True)
    expected_audio_wins = [audio_window_length(full_layout, e - s) for s, e in spans]

    def run_steps(stagger: bool):
        policy = ContextPolicy(
            window_frames=max(e - s for s, e in spans),
            overlap_frames=overlap,
            stagger=stagger,
            blend=blend,
            segment_seams="blend",
            audio_context="auto",
            handoff="off",
            window_spans=tuple(spans),
        )
        wrapper = make_context_wrapper(policy)
        schedule = torch.tensor([1.0, 0.75, 0.5, 0.25, 0.0])
        step_spans = []
        outputs = []
        for step in range(4):
            seen = []

            def predict(local_x, timestep, text, opts, seen=seen, **kwargs):
                layout = kwargs["minimax_payload"]["layout"]
                v0 = layout._h3forge_video_offset
                v1 = v0 + local_x[0].shape[2]
                seen.append((int(text[0, 0, 0]), v0, v1, local_x[1].shape[-1]))
                return [torch.full_like(t, float(text[0, 0, 0])) for t in local_x]

            opts = {"sigmas": schedule[step : step + 1], "sample_sigmas": schedule}
            out = wrapper(
                _executor(predict),
                x,
                schedule[step : step + 1] * 1000,
                context,
                opts,
                minimax_payload=payload,
            )
            step_spans.append(seen)
            outputs.append(out)
        return step_spans, outputs

    staggered_steps, staggered_out = run_steps(stagger=True)
    static_steps, static_out = run_steps(stagger=False)

    # Step 0 matches between stagger on and off.
    assert staggered_steps[0] == static_steps[0]
    assert torch.equal(staggered_out[0][0], static_out[0][0])

    # Static keeps identical spans across every step; stagger moves the middle window.
    assert len({tuple(s) for s in static_steps}) == 1
    assert len({tuple(s) for s in staggered_steps}) > 1

    # Every step preserves per-window lengths, per-window audio lengths, prompt assignment, and >= overlap.
    for seen in staggered_steps:
        assert [p for p, *_ in seen] == [1, 2, 3]
        assert [a_len for *_, a_len in seen] == expected_audio_wins
        active = [(v0, v1) for _, v0, v1, _ in seen]
        assert [v1 - v0 for v0, v1 in active] == [e - s for s, e in spans]
        assert all(a_end - b_start >= overlap for (_, a_end), (b_start, _) in pairwise(active))

    # Window blend covers full clip with beat 1 at start, beat 2 in middle, beat 3 at end, ramps at seams.
    vid = static_out[0][0][0, 0, :, 0, 0]
    assert torch.all(vid[: spans[1][0]] == 1)
    assert torch.all(vid[spans[0][1] : spans[2][0]] == 2)
    assert torch.all(vid[spans[1][1] :] == 3)
    assert torch.all((vid[spans[1][0] : spans[0][1]] > 1) & (vid[spans[1][0] : spans[0][1]] < 2))
    assert torch.all((vid[spans[2][0] : spans[1][1]] > 2) & (vid[spans[2][0] : spans[1][1]] < 3))


def test_context_wrapper_per_beat_preserves_keyframes_refs_and_beat_refmods(monkeypatch):
    keyframes = [
        {"resolved_frame_index": 0, "latent": torch.zeros(1, 24, 1, 2, 2)},
        {"resolved_frame_index": 144, "latent": torch.zeros(1, 24, 1, 2, 2)},
        {"resolved_frame_index": 412, "latent": torch.zeros(1, 24, 1, 2, 2)},
    ]
    refs = [
        {"kind": "image", "latent_h": 2, "latent_w": 2},
        {"kind": "image", "latent_h": 2, "latent_w": 2, "refmod": True},
        {"kind": "image", "latent_h": 2, "latent_w": 2, "refmod": True},
    ]
    _total_t, _audio_t, x, context, payload = _take_inputs(
        monkeypatch, [6.0, 11.2], keyframes=keyframes, refs=refs
    )
    mods = [
        SimpleNamespace(name="hall", path="hall.safetensors", kind="image", latent_h=2, latent_w=2),
        SimpleNamespace(name="yard", path="yard.safetensors", kind="image", latent_h=2, latent_w=2),
    ]
    beat_refs = parse_beat_refs("hall | yard", mods)
    spans = ((0, 55), (32, 122))
    seen_refs = []

    def predict(local_x, timestep, text, opts, **kwargs):
        local_payload = kwargs["minimax_payload"]
        seen_refs.append((len(local_payload["refs"]), len(local_payload["keyframes"])))
        return [local_x[0].clone(), local_x[1].clone()]

    policy = ContextPolicy(window_frames=90, overlap_frames=21, handoff="lead", window_spans=spans)
    opts = {
        "sigmas": torch.tensor([1.0]),
        "sample_sigmas": torch.tensor([1.0, 0.0]),
        BEAT_REFS_KEY: beat_refs,
    }
    make_context_wrapper(policy)(
        _executor(predict), x, torch.tensor([1000.0]), context, opts, minimax_payload=payload
    )
    # Each beat keeps the shared Ref2VA ref + its own RefMod (2 refs total) and all 3 keyframes.
    assert seen_refs == [(2, 3), (2, 3)]


def test_context_node_accepts_window_spans_and_validates(monkeypatch):
    nodes = _import_nodes(monkeypatch)
    monkeypatch.setattr(nodes, "_require_h3", lambda model: object())

    class MinimalPatcher:
        model = object()

        def clone(self):
            return self

        def get_model_object(self, name):
            return lambda **kwargs: {}

        def add_object_patch(self, name, value):
            pass

        def add_wrapper_with_key(self, kind, key, wrapper):
            pass

    policies = []
    monkeypatch.setattr(nodes, "make_context_wrapper", lambda policy: policies.append(policy))
    monkeypatch.setattr(nodes, "make_freenoise_wrapper", lambda policy: None)

    nodes.H3ForgeContextWindows().patch(
        MinimalPatcher(),
        90,
        21,
        True,
        "pyramid",
        handoff="lead",
        window_spans=[(0, 55), (32, 122)],
    )
    assert policies[0].window_spans == ((0, 55), (32, 122))

    # Rejects overlap >= smallest window
    with pytest.raises(ValueError, match="smaller than every window"):
        nodes.H3ForgeContextWindows().patch(
            MinimalPatcher(),
            90,
            55,
            False,
            "pyramid",
            window_spans=[(0, 55), (32, 122)],
        )

    # Rejects spans whose seam overlap is smaller than requested overlap_frames
    with pytest.raises(ValueError, match="below the requested"):
        nodes.H3ForgeContextWindows().patch(
            MinimalPatcher(),
            90,
            25,
            False,
            "pyramid",
            window_spans=[(0, 55), (32, 122)],
        )
