# Modified for the ConceptStudio import. See H3FORGE-IMPORT.md.
"""CPU unit & cross-repo integration tests for H3ForgeRefPackPipePrompt."""

from __future__ import annotations

import importlib.util
import os
import sys
import types
from fractions import Fraction
from pathlib import Path
from types import SimpleNamespace

import fake_minimax
import pytest
import torch
from fake_minimax import PackedLayout
from h3forge import refpack_windows
from h3forge.context import ContextPolicy, make_context_wrapper
from h3forge.prompt import make_segmented_extra_conds
from h3forge.refpacks import (
    encode_refpack_pipe_prompt,
    validate_h3_references,
)
from test_nodes import _import_nodes


def _fake_empty_av_latent(width: int, height: int, length: int):
    frames = max(5, int(length))
    while frames % 17 != 5:
        frames += 1
    latent_t = 2 + ((frames - 5) // 17) * 5
    audio_t = round(frames * 5 / 3)
    video = torch.zeros(1, 24, latent_t, height // 16, width // 16)
    audio = torch.zeros(1, 32, 2, audio_t)
    return {"samples": SimpleNamespace(tensors=[video, audio], is_nested=True)}, frames


class _RecordingH3Clip:
    """Minimal Qwen3-VL stand-in producing deterministic non-text (0/2) + text (1) tags."""

    def __init__(
        self, channels: int = 8, *, emit_tags: bool = True, shift_media_each_call: bool = False
    ):
        self.channels = channels
        self.emit_tags = emit_tags
        self.shift_media_each_call = shift_media_each_call
        self.tokenize_calls: list[tuple[str, dict]] = []

    def tokenize(self, text: str, **kwargs):
        self.tokenize_calls.append((text, kwargs))
        items = kwargs.get("minimax_ref_items") or []
        media_tokens = sum(
            2
            if item["type"] == "image"
            else (len(item.get("timestamps", ())) if item["type"] == "video" else 1)
            for item in items
        )
        text_tokens = max(1, len(text.split()))
        return {
            "call_no": len(self.tokenize_calls) - 1,
            "media_tokens": media_tokens,
            "text_tokens": text_tokens,
        }

    def encode_from_tokens_scheduled(self, tokens: dict):
        call_no = tokens["call_no"]
        lead_sys = 1 + (call_no if self.shift_media_each_call else 0)
        media = tokens["media_tokens"]
        text_len = tokens["text_tokens"]
        total = lead_sys + media + text_len
        context = torch.full((1, total, self.channels), float(call_no + 1))
        meta = {}
        if self.emit_tags:
            tags = torch.cat(
                [
                    torch.zeros(lead_sys, dtype=torch.long),
                    torch.full((media,), 2, dtype=torch.long),
                    torch.ones(text_len, dtype=torch.long),
                ]
            )
            meta["minimax_token_tags"] = tags
        return [[context, meta]]


def _mixed_references(
    *, video_frames: int = 175, include_video: bool = True, include_audio: bool = True
) -> dict:
    img_a = torch.full((1, 24, 1, 4, 4), 1.0)
    img_b = torch.full((1, 24, 1, 4, 4), 2.0)
    vis_a = torch.full((1, 32, 32, 3), 0.25)
    vis_b = torch.full((1, 32, 32, 3), 0.50)
    groups = [
        {
            "role": "character",
            "role_id": 1,
            "subject_id": 1,
            "name": "performer",
            "target": "h3",
            "source_target": "h3_video",
            "encoder_class": "fake.MiniMaxH3VideoVAE",
            "source_file": "characters/performer.safetensors",
            "entries": [
                {"kind": "image", "latent": img_a, "vision": vis_a},
                {"kind": "image", "latent": img_b, "vision": vis_b},
            ],
        },
    ]
    if include_video:
        vid_t = 2 + ((video_frames - 5) // 17) * 5
        indices = list(range(0, video_frames, 12))
        groups.append(
            {
                "role": "motion",
                "role_id": 1,
                "name": "dancing",
                "target": "h3_video",
                "source_target": "h3_video",
                "encoder_class": "fake.MiniMaxH3VideoVAE",
                "source_file": "motion/dancing.safetensors",
                "entries": [
                    {
                        "kind": "video",
                        "latent": torch.full((1, 24, vid_t, 4, 4), 3.0),
                        "vision": torch.full((len(indices), 32, 32, 3), 0.75),
                        "timestamps": [i / 24.0 for i in indices],
                        "frame_count": video_frames,
                        "fps": 24.0,
                        "original_resampled_frames": video_frames,
                        "frame_policy": "pad final frame",
                    }
                ],
            }
        )
    if include_audio:
        groups.append(
            {
                "role": "audio",
                "role_id": 1,
                "name": "voice_performer",
                "target": "h3_video",
                "source_target": "h3_video",
                "encoder_class": "fake.MiniMaxH3AudioVAE",
                "source_file": "audio/voice_performer.safetensors",
                "entries": [
                    {
                        "kind": "audio",
                        "audio_latent": torch.full((1, 32, 2, 12), 4.0),
                        "ref_audio_t": 12,
                        "duration_seconds": 0.3,
                        "source_sample_rate": 32000,
                        "vae_sample_rate": 32000,
                    }
                ],
            }
        )
    return {"target": "h3_video" if (include_video or include_audio) else "h3", "groups": groups}


class _CondBox:
    def __init__(self, cond):
        self.cond = cond

    def _copy_with(self, cond):
        return _CondBox(cond)


def _run_windows(combined, latent, policy):
    """Exercise the same conditioning and wrappers for full and sparse RefPack beats."""
    primary, meta = combined[0]
    blocks = meta["minimax_refs"]
    video, audio = latent["samples"].tensors
    payload = {
        "layout": PackedLayout(primary.shape[1], *video.shape[2:], audio.shape[-1], refs=blocks),
        "refs": blocks,
        "cond_video_latents": [b["latent"] for b in blocks if "latent" in b],
        "cond_audio_latents": [
            b["audio_latent"] for b in blocks if b.get("audio_latent") is not None
        ],
    }
    extra = make_segmented_extra_conds(
        lambda **_: {"c_crossattn": _CondBox(primary), "minimax_payload": _CondBox(payload)},
        SimpleNamespace(get_dtype_inference=lambda: primary.dtype),
        SimpleNamespace(preprocess_text_embeds=lambda x: x),
    )
    conds = extra(device="cpu", prompt_type="positive", **meta)
    seen = []

    class Executor:
        class_obj = SimpleNamespace(patch_size=(1, 2, 2))

        def __call__(self, x, timestep, context, options, *, minimax_payload, **kwargs):
            assert minimax_payload["layout"].signature[0] == context.shape[1]
            assert minimax_payload["text_token_tags"].numel() == context.shape[1]
            seen.append((int(context[0, 0, 0]), minimax_payload))
            return [torch.zeros_like(item) for item in x]

    options = {"sigmas": torch.tensor([1.0]), "sample_sigmas": torch.tensor([1.0, 0.0])}
    out_v, out_a = make_context_wrapper(policy)(
        Executor(),
        [video, audio],
        torch.tensor([1000]),
        primary,
        options,
        minimax_payload=conds["minimax_payload"].cond,
    )
    assert out_v.shape == video.shape and out_a.shape == audio.shape
    return seen


def test_sparse_refpack_windows_keep_global_labels_and_share_seam_references(monkeypatch):
    fake_minimax.install(monkeypatch)
    mixed = _mixed_references(include_video=False)
    performer, voice = mixed["groups"]
    actors = [
        {
            **performer,
            "slug": f"actor-{n}",
            "role_id": n,
            "subject_id": n,
            "entries": [performer["entries"][0]],
        }
        for n in range(1, 5)
    ]
    refs = {**mixed, "groups": [*actors, {**voice, "slug": "actor-4"}]}
    prompts = [f"detailed_description: <Subject {n}> enters." for n in range(1, 5)]
    bounds = ((0, 10), (9, 19), (18, 28), (27, 37))
    layouts = [[(i, lo, hi) for i, (lo, hi) in enumerate(bounds)]]
    selection = refpack_windows.selection(refs, prompts, layouts)
    keeps = tuple(keep for keep, _ in selection)
    assert keeps == ((0, 1), (0, 1, 2), (1, 2, 3, 4), (2, 3, 4))
    assert "<subject 4>" in selection[0][1] and "<audio 1>" in selection[0][1]
    declared = [[f"<Picture {n}>"] for n in range(1, 5)]
    assert refpack_windows.selection(refs, prompts, layouts, declared=declared) == selection
    with pytest.raises(ValueError, match="outside its frozen RefPack selection"):
        refpack_windows.selection(refs, [*prompts[:3], prompts[0]], layouts, declared=declared)
    with pytest.raises(ValueError, match="valid take-wide labels"):
        refpack_windows.selection(refs, prompts, layouts, declared=[*declared[:3], ["<Picture 5>"]])
    shared = {
        **refs,
        "groups": [*actors[:3], {**actors[3], "shared_in_take": True}, refs["groups"][4]],
    }
    assert 3 in refpack_windows.selection(shared, prompts, layouts)[0][0]

    class Clip:
        encoded = []

        def tokenize(self, text, minimax_ref_items=()):
            counters = {"image": 0, "audio": 0}
            prefix = ""
            for item in minimax_ref_items:
                kind = item["type"]
                counters[kind] += 1
                label = "Picture" if kind == "image" else "Audio"
                prefix += f"<{label} {counters[kind]}>: " + ("\u25a0" if kind == "image" else "")
            return {"h3": [[(char, 1.0) for char in prefix + text]]}

        def encode_from_tokens_scheduled(self, tokens):
            stream = "".join(char for char, _ in tokens["h3"][0])
            self.encoded.append(stream)
            tags = torch.tensor([2 if char == "\u25a0" else 1 for char in stream])
            context = torch.full((1, len(stream), 2), float(len(self.encoded) - 1))
            return [[context, {"minimax_token_tags": tags}]]

    clip = Clip()
    combined, latent, _ = encode_refpack_pipe_prompt(
        clip,
        refs,
        "|".join(prompts),
        64,
        64,
        124,
        global_prompt="subject_definitions: <Subject 1> uses <Picture 1>.\n<Subject 4> uses <Picture 4>.",
        allow_raw_prompt=True,
        empty_av_latent=_fake_empty_av_latent,
        window_selection=selection,
    )
    assert clip.encoded[-1].startswith("<Picture 3>: \u25a0<Picture 4>: \u25a0<Audio 1>: ")
    assert "<Subject 1>" not in clip.encoded[-1]
    assert "<Picture 4>" not in clip.encoded[0]
    meta = combined[0][1]
    assert meta["h3forge_refpack_selection"] == (5, keeps)
    blocks = meta["minimax_refs"]
    policy = ContextPolicy(10, 1, False, segment_seams="blend", beat_layouts=(bounds,))
    seen = _run_windows(combined, latent, policy)
    assert [beat for beat, _ in seen] == [0, 1, 2, 3]
    for beat, payload in seen:
        assert [id(block) for block in payload["refs"]] == [id(blocks[i]) for i in keeps[beat]]
        assert len(payload["cond_audio_latents"]) == (beat >= 2)
    report = refpack_windows.receipt(refs, selection, layouts, 64, 64, 37)
    assert [window["reference_tokens"] for window in report] == [8, 12, 36, 32]


def test_refpack_pipe_encodes_all_beats_with_shared_blocks_and_no_vae(monkeypatch):
    from h3forge import refpack_prompt

    checked = []
    package = refpack_prompt.payload

    def record(entry):
        checked.append(entry["kind"])
        return package(entry)

    monkeypatch.setattr(refpack_prompt, "payload", record)
    refs = _mixed_references(video_frames=73)
    clip = _RecordingH3Clip()
    combined, latent, _ = encode_refpack_pipe_prompt(
        clip=clip,
        references=refs,
        prompt="<Character 1> enters | <Character 1> draws a silver dagger and steps forward | <Character 1> pauses",
        width=1344,
        height=768,
        length=124,
        global_prompt="Warm dusk courtyard lighting.",
        segment_durations="2,5,3",
        empty_av_latent=_fake_empty_av_latent,
    )

    assert checked == ["image", "image", "video", "audio"]
    assert len(clip.tokenize_calls) == 3
    first_items = clip.tokenize_calls[0][1]["minimax_ref_items"]
    assert [item["type"] for item in first_items] == ["image", "image", "video", "audio"]
    for _, kwargs in clip.tokenize_calls[1:]:
        assert kwargs["minimax_ref_items"] == first_items
        for a, b in zip(first_items, kwargs["minimax_ref_items"], strict=False):
            if "data" in a:
                assert a["data"] is b["data"]

    meta = combined[0][1]
    blocks = meta["minimax_refs"]
    assert [b["kind"] for b in blocks] == ["image", "image", "video", "audio"]
    assert blocks[0]["latent"] is refs["groups"][0]["entries"][0]["latent"]
    assert blocks[1]["latent"] is refs["groups"][0]["entries"][1]["latent"]
    assert blocks[2]["latent"] is refs["groups"][1]["entries"][0]["latent"]
    assert blocks[3]["audio_latent"] is refs["groups"][2]["entries"][0]["audio_latent"]

    segments = meta["h3forge_prompt_segments"]
    assert len(segments) == 3
    lengths = [seg.shape[1] for seg in segments]
    assert lengths[1] > lengths[0] and lengths[1] > lengths[2]
    assert meta["h3forge_prompt_segment_count"] == 3
    assert meta["h3forge_prompt_segment_durations"] == (Fraction(2), Fraction(5), Fraction(3))

    audit = meta["bexplains_refpacks"]
    assert audit["version"] == 1
    assert len(audit["prompts"]) == 3
    assert audit["prompt"] == audit["prompts"][0]
    assert all("Warm dusk courtyard lighting." in text for text in audit["prompts"])
    assert latent["samples"].tensors[0].shape == (1, 24, 37, 48, 84)


def test_refpack_pipe_isolates_tokenizer_item_mutations_across_beats():
    refs = _mixed_references(video_frames=73)
    observed = []

    class MutatingClip(_RecordingH3Clip):
        def tokenize(self, text, **kwargs):
            items = kwargs["minimax_ref_items"]
            observed.append(
                (len(items), "mutated" in items[0], items[0]["data"], list(items[2]["timestamps"]))
            )
            tokens = super().tokenize(text, **kwargs)
            items[0]["mutated"] = True
            items[2]["timestamps"].clear()
            items.append({"type": "corrupted"})
            return tokens

    encode_refpack_pipe_prompt(
        MutatingClip(),
        refs,
        "arrive | walk | exit",
        768,
        448,
        73,
        empty_av_latent=_fake_empty_av_latent,
    )
    assert len(observed) == 3
    for count, mutated, data, stamps in observed:
        assert count == 4 and not mutated
        assert data is refs["groups"][0]["entries"][0]["vision"]
        assert stamps == [i / 24 for i in range(0, 73, 12)]


def _check_raw_dialogue(encode, refs):
    global_anchor = (
        "subject_definitions:\n<Subject 1> is one person shown in <Picture 1> and <Picture 2>."
    )
    beat_1 = (
        "summary:\n<Subject 1> speaks in the hall.\n\n"
        "detailed_description:\nMedium close-up of <Subject 1> turning toward camera.\n\n"
        "overall_soundscape:\nClear female voice: 'Start the clock.'\n\n"
        "non_diegetic_music:\nLow solo cello ostinato."
    )
    beat_2 = (
        "summary:\n<Subject 1> answers quietly.\n\n"
        "detailed_description:\nTight shot as sunlight moves across <Subject 1>.\n\n"
        "overall_soundscape:\nClear female voice: 'One more minute.'\n\n"
        "non_diegetic_music:\nStrings swell gently with distant brass."
    )
    pipe_prompt = f"{beat_1} | {beat_2}"
    clip = _RecordingH3Clip()
    params = dict(
        clip=clip,
        references=refs,
        prompt=pipe_prompt,
        width=768,
        height=448,
        length=73,
        global_prompt=global_anchor,
    )
    with pytest.raises(ValueError):
        encode(**params, allow_raw_prompt=False)
    assert not clip.tokenize_calls
    combined, _, _ = encode(**params, allow_raw_prompt=True)
    sent_texts = [text for text, _ in clip.tokenize_calls]
    assert sent_texts == [f"{global_anchor}\n\n{beat_1}", f"{global_anchor}\n\n{beat_2}"]
    assert (
        clip.tokenize_calls[0][1]["minimax_ref_items"]
        == clip.tokenize_calls[1][1]["minimax_ref_items"]
    )
    assert [b["kind"] for b in combined[0][1]["minimax_refs"]] == ["image", "image"]


def test_refpack_pipe_raw_prompt_preserves_dialogue_and_music_sections():
    from functools import partial

    encode = partial(encode_refpack_pipe_prompt, empty_av_latent=_fake_empty_av_latent)
    refs = _mixed_references(include_video=False, include_audio=False)
    _check_raw_dialogue(encode, refs)
    compiled = []
    for raw in (False, True):
        clip = _RecordingH3Clip()
        encode(
            clip,
            refs,
            "<Character 1> walks | <Character 1> stops",
            768,
            448,
            73,
            allow_raw_prompt=raw,
        )
        compiled.append([text for text, _ in clip.tokenize_calls])
    assert compiled[0] == compiled[1]


@pytest.mark.parametrize("compress,latent_t,vision_t", [(False, 22, 7), (True, 52, 15)])
def test_long_video_ref_window_preserves_the_source(compress, latent_t, vision_t):
    refs = _mixed_references(video_frames=175, include_audio=False)
    source = refs["groups"][1]["entries"][0]
    latent, vision = source["latent"], source["vision"]
    stamps = list(source["timestamps"])
    clip = _RecordingH3Clip()
    combined, _, _ = encode_refpack_pipe_prompt(
        clip,
        refs,
        "<Character 1> follows <Motion 1> | <Character 1> stops",
        768,
        448,
        73,
        compress_motion=compress,
        empty_av_latent=_fake_empty_av_latent,
    )
    block = combined[0][1]["minimax_refs"][2]
    item = clip.tokenize_calls[0][1]["minimax_ref_items"][2]
    assert block["latent"].shape[2] == block["latent_t"] == latent_t
    assert item["data"].shape[0] == len(item["timestamps"]) == vision_t
    assert source["latent"] is latent and latent.shape[2] == 52
    assert source["vision"] is vision and vision.shape[0] == 15
    assert source["frame_count"] == 175 and source["timestamps"] == stamps


def test_invalid_packs_and_canvas_fail_before_clip_and_allocation():
    clip = _RecordingH3Clip()
    refs = _mixed_references(include_video=False, include_audio=False)

    def reject(pack, width=768, height=448, length=73):
        with pytest.raises(ValueError):
            encode_refpack_pipe_prompt(
                clip,
                pack,
                "beat 1 | beat 2",
                width,
                height,
                length,
                empty_av_latent=lambda *_: pytest.fail("Allocated an invalid take"),
            )

    for target in ("flux2", "ltxv"):
        reject({"target": target, "groups": [{**refs["groups"][0], "target": target}]})
    for empty in (None, {}, {"target": None, "groups": []}):
        with pytest.raises(ValueError):
            validate_h3_references(empty)
    for shape in [
        (48, 448, 73),
        (70, 448, 73),
        (1360, 752, 73),
        (768, 464, 73),
        (768, 448, 4),
        (768, 448, True),
    ]:
        reject(refs, *shape)
    assert not clip.tokenize_calls


@pytest.mark.parametrize("settings", [{"emit_tags": False}, {"shift_media_each_call": True}])
def test_missing_or_misaligned_media_tags_are_rejected(settings):
    with pytest.raises(ValueError):
        encode_refpack_pipe_prompt(
            _RecordingH3Clip(**settings),
            _mixed_references(video_frames=73),
            "<Character 1> enters | <Character 1> speaks loudly now",
            64,
            64,
            124,
            empty_av_latent=_fake_empty_av_latent,
        )


def test_refpack_pipe_preserves_non_text_token_tag_invariant_and_runs_through_context_windows(
    monkeypatch,
):
    fake_minimax.install(monkeypatch)
    refs = _mixed_references(video_frames=73, include_video=True, include_audio=True)

    # Valid multi-beat RefPack conditioning with distinct text lengths.
    clip = _RecordingH3Clip(channels=8)
    combined, latent, _ = encode_refpack_pipe_prompt(
        clip=clip,
        references=refs,
        prompt="<Character 1> walks | <Character 1> turns toward the arched stone doorway and speaks clearly",
        width=64,
        height=64,
        length=124,
        empty_av_latent=_fake_empty_av_latent,
    )
    meta = combined[0][1]
    tags_0, tags_1 = meta["h3forge_prompt_segment_tags"]
    assert tags_0.numel() != tags_1.numel()
    for tag_val in (0, 2):
        assert torch.equal(torch.where(tags_0 == tag_val)[0], torch.where(tags_1 == tag_val)[0])
    seen = _run_windows(combined, latent, ContextPolicy(25, 8, False))
    assert {beat for beat, _ in seen} == {1, 2}
    assert all(payload["refs"] is meta["minimax_refs"] for _, payload in seen)


def test_refpack_pipe_works_without_the_external_nodes(monkeypatch):
    monkeypatch.delitem(sys.modules, "nodes", raising=False)
    for name in list(sys.modules):
        if name.startswith(("bexplains_refpacks", "real_bexplains_")):
            monkeypatch.delitem(sys.modules, name)
    nodes = _import_nodes(monkeypatch)
    assert nodes.NODE_CLASS_MAPPINGS["H3ForgeRefPackPipePrompt"] is nodes.H3ForgeRefPackPipePrompt
    clip = _RecordingH3Clip()
    encode_refpack_pipe_prompt(
        clip,
        _mixed_references(include_video=False, include_audio=False),
        "<Character 1> walks | <Character 1> waves",
        768,
        448,
        73,
        empty_av_latent=_fake_empty_av_latent,
    )
    assert len(clip.tokenize_calls) == 2
    assert all("<Subject 1>" in text for text, _ in clip.tokenize_calls)


def assert_same_payload(actual, want):
    if isinstance(want, torch.Tensor):
        torch.testing.assert_close(actual, want, rtol=0, atol=0)
    elif isinstance(want, SimpleNamespace):
        assert_same_payload(vars(actual), vars(want))
    elif isinstance(want, dict):
        assert actual.keys() == want.keys()
        for key in want:
            assert_same_payload(actual[key], want[key])
    elif isinstance(want, (tuple, list)):
        assert len(actual) == len(want)
        for left, right in zip(actual, want, strict=True):
            assert_same_payload(left, right)
    else:
        assert actual == want


def test_refpack_pipe_real_cross_repo_safetensors_roundtrip(monkeypatch, tmp_path):
    pytest.importorskip("safetensors")
    pytest.importorskip("numpy")
    oracle = os.environ.get("REFPACK_PARITY_SOURCE")
    if not oracle:
        pytest.skip("Set REFPACK_PARITY_SOURCE to the pinned v1 oracle checkouts (base/ and h3/).")
    refpacks_dir, h3_refpacks_dir = Path(oracle) / "base", Path(oracle) / "h3"

    # Stub minimal ComfyUI host modules required to import the real packages on CPU.
    nodes = _import_nodes(monkeypatch)
    folder_paths = types.ModuleType("folder_paths")
    folder_paths.models_dir = str(tmp_path / "models")
    folder_paths.add_model_folder_path = lambda *args: None
    folder_paths.get_filename_list = lambda *args: []
    folder_paths.get_folder_paths = lambda *args: [str(refpacks_dir.parent)]
    monkeypatch.setitem(sys.modules, "folder_paths", folder_paths)

    comfy_utils = types.ModuleType("comfy.utils")
    comfy_utils.common_upscale = lambda samples, w, h, method, crop: samples
    comfy_mm = types.ModuleType("comfy.model_management")
    comfy_mm.intermediate_device = lambda: torch.device("cpu")
    sys.modules["comfy"].utils = comfy_utils
    sys.modules["comfy"].model_management = comfy_mm
    monkeypatch.setitem(sys.modules, "comfy.utils", comfy_utils)
    monkeypatch.setitem(sys.modules, "comfy.model_management", comfy_mm)

    comfy_extras = types.ModuleType("comfy_extras")
    comfy_extras.__path__ = []
    minimax_h3 = types.ModuleType("comfy_extras.nodes_minimax_h3")
    minimax_h3._empty_av_latent = _fake_empty_av_latent
    monkeypatch.setitem(sys.modules, "comfy_extras", comfy_extras)
    monkeypatch.setitem(sys.modules, "comfy_extras.nodes_minimax_h3", minimax_h3)

    before_modules = set(sys.modules)
    try:
        for name, directory in (
            ("real_bexplains_refpacks_pkg", refpacks_dir),
            ("real_bexplains_h3_refpacks_pkg", h3_refpacks_dir),
        ):
            spec = importlib.util.spec_from_file_location(
                name, directory / "__init__.py", submodule_search_locations=[str(directory)]
            )
            package = importlib.util.module_from_spec(spec)
            sys.modules[name] = package
            spec.loader.exec_module(package)

        rp_core = sys.modules["bexplains_refpacks.core"]
        rp_storage = sys.modules["bexplains_refpacks.storage"]
        h3_core = sys.modules["real_bexplains_h3_refpacks_pkg.core"]

        def make_pack(name, group, entries):
            kind = "Audio" if group["role"] == "audio" else "Video"
            return h3_core.validate_pack(
                {
                    "format": rp_core.FORMAT,
                    "version": rp_core.VERSION,
                    "name": name,
                    "target": group["target"],
                    "source_target": group["source_target"],
                    "encoder_class": f"comfy.ldm.minimax.vae.MiniMaxH3{kind}VAE",
                    "entries": entries,
                }
            )

        char, motion, voice = _mixed_references()["groups"]
        char_pack = make_pack("performer_one", char, char["entries"])
        outfit_pack = make_pack(
            "work_clothes",
            char,
            [
                {
                    "kind": "image",
                    "latent": torch.full((1, 24, 1, 4, 4), 0.5),
                    "vision": torch.full((1, 32, 32, 3), 0.6),
                }
            ],
        )
        video_pack = make_pack("courtyard_walk", motion, motion["entries"])
        audio_pack = make_pack("performer_voice", voice, voice["entries"])
        refs = rp_core.add_pack(char_pack, role="character")
        refs = rp_core.add_pack(outfit_pack, references=refs, role="outfit")
        refs = rp_core.add_pack(video_pack, references=refs, role="motion")
        refs = rp_core.add_pack(audio_pack, references=refs, role="audio")

        bundle_path = tmp_path / "courtyard_scene.references.safetensors"
        rp_storage.save_references(refs, bundle_path)
        loaded_refs = rp_storage.load_references(bundle_path)

        from h3forge import refpack_prompt, refpack_set

        native = refpack_set.load_set(bundle_path)
        assert_same_payload(native, loaded_refs)
        for compress in (False, True):
            old_window = h3_core.reference_window(loaded_refs, 73, compress)
            new_window = refpack_prompt.reference_window(native, 73, compress)
            assert_same_payload(new_window, old_window)
            for prompt, raw in (
                ("<character 1> follows <Motion 1> and speaks with <Audio 1>.", False),
                ("<Character 1> wears <Picture N>.", False),
                (
                    "subject_definitions:\n<Subject 1> is shown in <Picture 1>.\n\nsummary:\n<Subject 1> crosses.",
                    True,
                ),
            ):
                want = h3_core.assemble(old_window, prompt, "h3_video", allow_raw_prompt=raw)
                actual = refpack_prompt.assemble(
                    new_window, prompt, "h3_video", allow_raw_prompt=raw
                )
                assert_same_payload(actual, want)

        # A colliding ID must not steal a later free ID from the same incoming file.
        later = rp_core.add_pack(char_pack, role="character", alias="Guide")
        later = rp_core.add_pack(char_pack, later, role="character", alias="Pilot")
        for role in ("item", "location", "style", "subject", "reference"):
            later = rp_core.add_pack(outfit_pack, later, role=role)
        native_merge = refpack_set.merge_sets([native, later])
        oracle_merge = rp_core.merge_bundles([loaded_refs, later])
        assert_same_payload(native_merge, oracle_merge)
        prompt = (
            "<guide> hands <Item 1> to <Pilot> in <Location 1>, with <Style 1> and <Picture 12>."
        )
        assert_same_payload(
            refpack_prompt.assemble(native_merge, prompt, "h3_video"),
            h3_core.assemble(oracle_merge, prompt, "h3_video"),
        )

        mixed_group = rp_core.add_pack(
            {
                **video_pack,
                "entries": [
                    video_pack["entries"][0],
                    char_pack["entries"][0],
                    audio_pack["entries"][0],
                ],
            },
            role="reference",
            alias="Example",
        )
        for prompt in ("Follow <Example>.", "summary:\nKeep the original scene."):
            expected = h3_core.assemble(mixed_group, prompt, "h3_video", allow_raw_prompt=True)
            actual = refpack_prompt.assemble(mixed_group, prompt, "h3_video", allow_raw_prompt=True)
            assert_same_payload(actual, expected)
            assert "<Video 1>, <Picture 1>, <Audio 1>" in actual[3]

        # A role ID is not a media slot. A named audio or video group addresses all of its own entries.
        for role, pack in (("audio", audio_pack), ("video", video_pack)):
            first = rp_core.add_pack(pack, role=role)
            named = rp_core.add_pack(
                {**pack, "entries": pack["entries"] * 2}, first, role=role, alias="Chase"
            )
            prompt = "Follow <Chase>."
            assert_same_payload(
                refpack_prompt.assemble(named, prompt, "h3_video"),
                h3_core.assemble(named, prompt, "h3_video"),
            )

        node = nodes.NODE_CLASS_MAPPINGS["H3ForgeRefPackPipePrompt"]()
        clip = _RecordingH3Clip()
        combined, latent, _ = node.encode(
            clip=clip,
            references=native,
            prompt="<Character 1> steps onto the platform following <Motion 1> | <Character 1> speaks with <Audio 1>",
            width=768,
            height=448,
            length=73,
            global_prompt="Stormy rain at dusk.",
            segment_durations="2,3",
            auto_outfit=True,
            compress_motion=False,
            allow_raw_prompt=False,
        )

        # Compare each compiled beat directly with upstream's own window and compiler.
        upstream = h3_core.reference_window(loaded_refs, 73, False)
        for (compiled, kwargs), beat in zip(
            clip.tokenize_calls,
            (
                "<Character 1> steps onto the platform following <Motion 1>",
                "<Character 1> speaks with <Audio 1>",
            ),
            strict=True,
        ):
            text, blocks, items, report = h3_core.assemble(
                upstream,
                "Stormy rain at dusk.\n\n" + beat,
                "h3_video",
                auto_outfit=True,
            )
            assert compiled == text
            assert_same_payload(kwargs["minimax_ref_items"], items)
            assert_same_payload(combined[0][1]["minimax_refs"], blocks)
            assert combined[0][1]["bexplains_refpacks"]["reference_map"] == report

        blocks = combined[0][1]["minimax_refs"]
        assert [b["kind"] for b in blocks] == ["image", "image", "image", "video", "audio"]
        assert blocks[3]["latent"].shape[2] == 22 and blocks[3]["latent_t"] == 22
        assert clip.tokenize_calls[0][1]["minimax_ref_items"][3]["data"].shape[0] == 7
        # Loaded references dict remains unmutated (still T=52, 175 frames).
        assert loaded_refs["groups"][2]["entries"][0]["latent"].shape[2] == 52
        assert loaded_refs["groups"][2]["entries"][0]["frame_count"] == 175
        assert combined[0][1]["h3forge_prompt_segment_durations"] == (Fraction(2), Fraction(3))
        assert combined[0][1]["bexplains_refpacks"]["version"] == h3_core.VERSION
        assert latent["samples"].tensors[0].shape == (1, 24, 22, 28, 48)

        # Exercise image prompts and the video node against the saved image-only set.
        img_only_path = tmp_path / "dialogue_scene.references.safetensors"
        rp_storage.save_references(rp_core.add_pack(char_pack, role="character"), img_only_path)
        loaded_img_only = rp_storage.load_references(img_only_path)
        wardrobe = rp_core.add_pack(outfit_pack, loaded_img_only, role="outfit", alias="Coat")
        image_prompt = "<Character 1> wears <Coat>."
        assert_same_payload(
            refpack_prompt.assemble(wardrobe, image_prompt, "h3_image"),
            h3_core.assemble(wardrobe, image_prompt, "h3_image"),
        )
        _check_raw_dialogue(node.encode, loaded_img_only)

        clip_full = _RecordingH3Clip()
        full_cond, _, _ = node.encode(
            clip=clip_full,
            references=native,
            prompt="<Character 1> follows <Motion 1> | <Character 1> finishes",
            width=768,
            height=448,
            length=73,
            compress_motion=True,
        )
        assert full_cond[0][1]["minimax_refs"][3]["latent"].shape[2] == 52
        assert clip_full.tokenize_calls[0][1]["minimax_ref_items"][3]["data"].shape[0] == 15
        # Foreign packs saved through the upstream storage must fail before CLIP runs.
        flux_pack = {
            "format": rp_core.FORMAT,
            "version": rp_core.VERSION,
            "name": "flux_character",
            "target": "flux2",
            "source_target": "flux2",
            "entries": [
                {
                    "kind": "image",
                    "latent": torch.zeros(1, 16, 1, 4, 4),
                    "vision": torch.full((1, 32, 32, 3), 0.5),
                },
            ],
        }
        flux_path = tmp_path / "flux_scene.references.safetensors"
        rp_storage.save_references(rp_core.add_pack(flux_pack, role="character"), flux_path)
        loaded_flux = rp_storage.load_references(flux_path)
        clip_flux = _RecordingH3Clip()
        with pytest.raises(ValueError, match="Re-encode it using an H3 VAE"):
            node.encode(
                clip=clip_flux,
                references=loaded_flux,
                prompt="beat 1 | beat 2",
                width=768,
                height=448,
                length=73,
            )
        assert clip_flux.tokenize_calls == []
    finally:
        for mod_name in list(sys.modules):
            if mod_name not in before_modules:
                sys.modules.pop(mod_name, None)
