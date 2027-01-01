"""CPU checks for take-local H3 residual reuse and its full-trajectory control."""

import json

import pytest
import torch
from safetensors.torch import load_file
from torch import nn

from pod.render import h3_int8, h3_quant, h3_sampler, singularity
from pod.render.h3_reuse import ResidualReuse, reuse_report
from pod.render.tests.test_h3_int8 import (
    CPU,
    load_tiny,
    no_movie,
    silence,
    small_checkpoint,
    synthetic_take,
)


@pytest.mark.parametrize("threshold", [0, -1, float("inf"), float("nan"), "0.1", True])
def test_reject_bad_reuse(tmp_path, threshold):
    worker = h3_int8.Worker({}, None, CPU, resident=False, dense="flash")
    options = dict(mode="measure", threshold=threshold)
    with pytest.raises(ValueError, match="threshold"):
        worker.run(None, {}, tmp_path / "bad", reuse=options)
    assert not (tmp_path / "bad").exists()


def test_modes_and_parity(tmp_path):
    worker = h3_int8.Worker({}, None, CPU, resident=False, dense="flash", qwen="reference")
    options = dict(mode="measure", threshold=0.1)
    with pytest.raises(ValueError, match="Parity"):
        worker.run(None, {}, tmp_path / "bad", parity=object(), reuse=options)
    with pytest.raises(ValueError, match="mode"):
        reuse_report(dict(options, mode="on"))


@pytest.mark.parametrize("audio,video", [(2, 65), (6, 257)])
def test_drift_tracks_each_stream_and_only_sampled_rows(audio, video):
    report = reuse_report(dict(mode="reuse", threshold=0.25))
    cache = ResidualReuse(report, audio, 10)
    hidden = torch.ones(audio + video, 8)

    def heads(x):
        return x[audio:], x[:audio]

    for i in range(1, 11):
        targets = torch.full_like(hidden, i)
        if i == 6:
            hidden[audio - 1].mul_(1 + audio)  # last audio row alone vetoes reuse
        if i == 7:
            hidden[audio + 64].mul_(10)  # sampled video alone vetoes reuse
        if i == 8:
            hidden[audio + 1].mul_(10)  # off stride
            hidden[:audio].mul_(1.1)
        if i == 9:
            hidden[:audio].mul_(1.1)
        hit = cache.begin(i, hidden, targets, (False, False))
        if not hit:
            targets.add_(i * 2)
        cache.finish(targets, heads)
        if i == 1:
            delta = cache.delta
        assert cache.delta is delta
        if i == 8:
            assert targets.eq(8 + 7 * 2).all()
    rows = report["steps"]
    assert rows[5]["audio_l1"] == 1 and rows[5]["video_l1"] == 0
    assert rows[6]["audio_l1"] == 0 and rows[6]["video_l1"] > 0.25
    assert [r["step"] for r in rows if r["hit"]] == [8]
    assert rows[8]["accumulated_audio_l1"] == pytest.approx(0.2)
    assert rows[8]["reason"] == "consecutive"


def test_worker_reuse_and_measure(tmp_path, monkeypatch):
    """Run the actual joint sampler and packed tiny model. Simulate Sol history on CPU."""
    import comfy_kitchen as ck

    path = tmp_path / "tiny"
    small_checkpoint(path)
    model = load_tiny(path)
    worker = h3_int8.Worker(
        dict.fromkeys(h3_quant.WEIGHTS, path),
        None,
        CPU,
        resident=True,
        dense="flash",
        qwen="reference",
    )
    monkeypatch.setattr(
        h3_int8,
        "load",
        lambda role, source, device: model if role == "unet_name" else nn.Identity(),
    )

    def condition(state, *args):
        state.set("prompt_embeds", torch.ones(1, 3, 64))
        state.set("text_token_tags", torch.ones(3, dtype=torch.long))
        state.set("negative_embeds", -torch.ones(1, 4, 64))

    monkeypatch.setattr(h3_int8.components, "condition", condition)
    monkeypatch.setattr(h3_int8.components, "decode_video", lambda *args: None)
    monkeypatch.setattr(h3_int8.components, "decode_audio", silence)
    monkeypatch.setattr(h3_int8, "movie_writer", no_movie)
    monkeypatch.setattr(h3_int8, "verify_movie", lambda *args: {})
    sigmas = h3_sampler.sgm_uniform(13, 12)
    monkeypatch.setattr(singularity, "uses_sol", lambda settings, sigma, n: sigma <= sigmas[7])
    history = []

    def sol(chunks, n, heads, table, weights, **kw):
        history.append(kw["kmean"] is not None)
        q, k, v = torch.cat(list(chunks())).view(n, 3, heads, 128).unbind(1)
        return (q + k - v).unsqueeze(0), torch.tensor(1), torch.tensor(1)

    monkeypatch.setattr(ck, "sol_attn_is_available", lambda _: True)
    monkeypatch.setattr(ck, "sol_attn_chunked", sol)
    video, audio = [], []
    model.final_layer.video_out.register_forward_hook(lambda m, args, out: video.append(out))
    model.final_layer.audio_out.register_forward_hook(lambda m, args, out: audio.append(out))
    draws = []
    noise = h3_sampler.sde_noise

    def counted_noise(*args, **kwargs):
        draw = noise(*args, **kwargs)

        def record():
            draws.append(draw())
            return draws[-1]

        return record

    monkeypatch.setattr(h3_sampler, "sde_noise", counted_noise)

    def run(mode):
        video.clear()
        audio.clear()
        draws.clear()
        history.clear()
        state, clip = synthetic_take(27)
        clip["steps"] = len(sigmas)
        clip["reuse"] = {"mode": "reuse"}  # A stale receipt never opts in a new take.
        clip["source_guidance"].update(feta=False, nag_sigma_end=sigmas[8])
        directory = tmp_path / (mode or "full")
        opts = dict(mode=mode, threshold=100.0) if mode else None
        result = worker.run(state, clip, directory, reuse=opts)
        assert len(draws) == len(sigmas) - 1
        saved = json.loads((directory / "manifest.json").read_text())["clips"]["1"]
        assert saved.get("reuse") == result.get("reuse")
        return result, load_file(directory / result["latent"])

    full, expected = run(None)
    assert "reuse" not in full
    full_draws = list(draws)
    control, actual = run("measure")
    assert all(torch.equal(expected[key], actual[key]) for key in ("video", "audio"))
    assert history == [False, True, True, True, True, True]
    assert control["attention"] == full["attention"] == ["flash"] * 7 + ["sol"] * 6
    report = control["reuse"]
    assert report["projected_hits"] == 3 and report["actual_hits"] == 0
    assert [row["step"] for row in report["steps"] if row["projected"]] == [6, 9, 11]
    assert [row["step"] for row in report["steps"] if row["reason"] == "transition"] == [8, 10]
    for outputs, name in ((video, "video"), (audio, "audio")):
        assert len(outputs) == len(sigmas) + 3
        for i, step in enumerate((6, 9, 11)):
            real, shadow = outputs[step - 1 + i : step + 1 + i]
            ratio = torch.linalg.vector_norm(shadow - real) / torch.linalg.vector_norm(real)
            assert report["steps"][step - 1][name + "_relative_l2"] == pytest.approx(ratio.item())
    first_shadow = video[6], audio[6]

    result, _ = run("reuse")
    assert len(video) == len(audio) == len(sigmas)
    assert torch.equal(video[5], first_shadow[0]) and torch.equal(audio[5], first_shadow[1])
    assert all(torch.equal(a, b) for a, b in zip(full_draws, draws, strict=True))
    assert result["reuse"]["actual_hits"] == 3
    assert [i for i, kind in enumerate(result["attention"], 1) if kind == "reuse"] == [6, 9, 11]
    assert history == [False, False, False, True]
    assert result["packed_calls"]["unet_name"] < control["packed_calls"]["unet_name"]


def test_estimates_follow_a_line_and_never_run_the_model():
    estimates = h3_sampler.CleanEstimates([4, 5, 7], 9)
    times = [1, 0.95, 0.9, 0.8, 0.7, 0.6, 0.4, 0.2, 0.1]
    ran = []

    def compute(i):
        ran.append(i)
        return torch.tensor([3 * times[i - 1] + 1, -times[i - 1]])

    for i, time in enumerate(times, 1):
        clean = estimates(i, time, lambda i=i: compute(i))
        torch.testing.assert_close(clean, torch.tensor([3 * time + 1, -time]))
    assert ran == [1, 2, 3, 6, 8, 9]


@pytest.mark.parametrize("skip", [[2], [9], [3.0], [True]])
def test_estimates_keep_the_first_two_steps_and_the_last(skip):
    with pytest.raises(ValueError, match="always run"):
        h3_sampler.CleanEstimates(skip, 9)
