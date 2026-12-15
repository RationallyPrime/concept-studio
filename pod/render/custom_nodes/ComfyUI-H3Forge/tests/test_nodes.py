# Modified for the ConceptStudio import. See H3FORGE-IMPORT.md.
import importlib
import sys
import types
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import pytest
import torch


def _import_nodes(monkeypatch):
    comfy = types.ModuleType("comfy")
    patcher_extension = types.ModuleType("comfy.patcher_extension")

    class WrappersMP:
        OUTER_SAMPLE = "outer"
        DIFFUSION_MODEL = "diffusion"
        SAMPLER_SAMPLE = "sampler_sample"

    patcher_extension.WrappersMP = WrappersMP
    comfy.patcher_extension = patcher_extension
    monkeypatch.setitem(sys.modules, "comfy", comfy)
    monkeypatch.setitem(sys.modules, "comfy.patcher_extension", patcher_extension)
    return importlib.import_module("h3forge.nodes")


class FakePatcher:
    def __init__(self):
        self.model_options = {}
        self.wrappers = []
        self.model = None

    def clone(self):
        clone = FakePatcher()

        # Mirrors ComfyUI's ModelPatcher.clone: model_options are deep-copied
        # (functions survive as themselves), patches are carried over.
        def copy_options(value):
            if isinstance(value, dict):
                return {k: copy_options(v) for k, v in value.items()}
            if isinstance(value, list):
                return [copy_options(v) for v in value]
            return value

        clone.model_options = copy_options(self.model_options)
        clone.wrappers = list(self.wrappers)
        clone.model = self.model
        return clone

    def add_wrapper_with_key(self, kind, key, wrapper):
        self.wrappers.append((kind, key, wrapper))

    def remove_wrappers_with_key(self, kind, key):
        self.wrappers = [entry for entry in self.wrappers if entry[:2] != (kind, key)]

    def set_model_patch_replace(self, fn, *keys):
        name, block, index = keys
        opts = self.model_options.setdefault("transformer_options", {}).copy()
        opts["patches_replace"] = opts.get("patches_replace", {}).copy()
        opts["patches_replace"][name] = opts["patches_replace"].get(name, {}).copy()
        opts["patches_replace"][name][(block, index)] = fn
        self.model_options["transformer_options"] = opts

    def get_model_object(self, name):
        return getattr(self.model, name)

    def add_object_patch(self, name, value):
        self.object_patch = (name, value)


class MiniMaxH3Model:
    def __init__(self):
        self.blocks = [object()] * 4


def h3_model():
    model = FakePatcher()
    model.model = SimpleNamespace(
        diffusion_model=MiniMaxH3Model(), extra_conds=lambda **kwargs: kwargs
    )
    return model


def load_cliploops(monkeypatch, nodes):
    monkeypatch.syspath_prepend(str(Path(__file__).parents[3] / "tests/cliploops"))
    from test_long_take_handoff import load_takes

    return load_takes(nodes.NODE_CLASS_MAPPINGS["H3ForgeContextWindows"])


def test_cliploops_installs_lead_handoff_and_freenoise(monkeypatch):
    nodes = _import_nodes(monkeypatch)
    takes = load_cliploops(monkeypatch, nodes)
    layouts = (((0, 85), (64, 149), (128, 213)),)
    plan = dict(count=3, window=85, overlap=21, stagger=True, freenoise=True, beat_layouts=layouts)
    with patch.object(nodes, "make_context_wrapper", wraps=nodes.make_context_wrapper) as build:
        patched = takes.windowed(h3_model(), plan)
    (policy,) = build.call_args.args
    assert policy == nodes.ContextPolicy(
        85,
        21,
        True,
        "pyramid",
        segment_seams="blend",
        freenoise=True,
        handoff="lead",
        lead=0.5,
        beat_layouts=layouts,
    )
    assert {
        kind for kind, key, fn in patched.wrappers if key == nodes.CTX_KEY and callable(fn)
    } == {"diffusion", "sampler_sample"}
    name, extra_conds = patched.object_patch
    assert name == "extra_conds" and callable(extra_conds)


def test_context_stride_limit_only_applies_with_stagger(monkeypatch):
    patch = _import_nodes(monkeypatch).H3ForgeContextWindows().patch
    model = h3_model()
    for stride in (1, 2):
        with pytest.raises(ValueError):
            patch(model, 25, 25 - stride, True, "pyramid")
    for overlap, stagger in ((23, False), (22, True)):
        assert patch(model, 25, overlap, stagger, "pyramid")[0].wrappers


def test_forward_uses_the_sampled_clone_even_when_comfy_rebuilds_options(monkeypatch):
    nodes = _import_nodes(monkeypatch)

    model = h3_model()

    negative = [[torch.zeros(1, 5, 8), {}]]
    (nag_only,) = nodes.H3ForgeNAG().patch(
        model, negative, "lite", 3.0, 2.5, 0.15, 0.70, 8, 28, 1.0, 0.5
    )
    (with_both,) = nodes.H3ForgeAttention().patch(
        nag_only, "flex_sliding", 40.0, 8.0, 40, 2, 0.15, False, 2.0, 1.15, 6, 42
    )

    nag_opts = nag_only.model_options["transformer_options"]
    both_opts = with_both.model_options["transformer_options"]
    state = nag_opts[nodes.STATE_GETTER]()
    assert state is both_opts[nodes.STATE_GETTER]()
    # Configuration is per model clone: applying the attention node downstream
    # must not leak a policy back into the NAG-only branch's options.
    assert nodes.POLICY_KEY not in nag_opts
    assert both_opts[nodes.POLICY_KEY].mode == "flex_sliding"
    assert nag_opts[nodes.NAG_KEY].scale == 3.0
    assert both_opts[nodes.NAG_KEY].scale == 3.0

    def run(wrapper, options):
        def executor(x, timestep, context, transformer_options, **kwargs):
            return (state.policy.mode, state.nag is not None)

        return wrapper(
            executor, [None, None], None, None, dict(options), minimax_payload={"layout": object()}
        )

    # When ComfyUI rebuilds transformer_options the installed wrapper carries the branch settings.
    for branch, mode in ((with_both, "flex_sliding"), (nag_only, "dense")):
        (bound,) = [
            fn for kind, key, fn in branch.wrappers if kind == "diffusion" and key == nodes.ATTN_KEY
        ]
        assert run(bound, {}) == (mode, True)

    wrapper = nodes._forward_wrapper(state)
    assert run(wrapper, both_opts) == ("flex_sliding", True)
    # The NAG-only branch runs with the dense default policy, not with a policy
    # a sibling node applied elsewhere.
    assert run(wrapper, nag_opts) == ("dense", True)
    # A clone whose options carry no NAG key (e.g. the NAG node was bypassed and
    # ComfyUI reused a cached upstream output) must not inherit stale NAG state.
    plain = {key: value for key, value in both_opts.items() if key != nodes.NAG_KEY}
    assert run(wrapper, plain) == ("flex_sliding", False)


def test_reference_pipe_node_prepares_native_refs_once(monkeypatch):
    nodes = _import_nodes(monkeypatch)
    core = types.ModuleType("comfy_extras.nodes_minimax_h3")
    calls, texts = [], []
    shared = [{"kind": "image", "latent": torch.ones(1)}]

    class Clip:
        def tokenize(self, text, **kwargs):
            texts.append((text, kwargs))
            return text

        def encode_from_tokens_scheduled(self, text):
            count = len(text.split())
            return [
                [
                    torch.ones(1, count, 3),
                    {"minimax_token_tags": torch.ones(count, dtype=torch.long)},
                ]
            ]

    class MiniMaxH3ReferenceToVideo:
        @classmethod
        def execute(cls, **kwargs):
            calls.append(kwargs)
            tokens = kwargs["clip"].tokenize(
                kwargs["prompt"], minimax_ref_items=["prepared image and voice"]
            )
            conditioning = kwargs["clip"].encode_from_tokens_scheduled(tokens)
            conditioning[0][1]["minimax_refs"] = shared
            return conditioning, {"samples": "native-latent"}

    core.MiniMaxH3ReferenceToVideo = MiniMaxH3ReferenceToVideo
    monkeypatch.setitem(sys.modules, "comfy_extras", types.ModuleType("comfy_extras"))
    monkeypatch.setitem(sys.modules, "comfy_extras.nodes_minimax_h3", core)
    image, voice, video = object(), object(), object()
    conditioning, latent = nodes.H3ForgeReferencePipePrompt().encode(
        clip=Clip(),
        vae=object(),
        audio_vae=object(),
        ref_image_1=image,
        ref_audio_1=voice,
        ref_video_2=video,
        ref_video_audio_2=voice,
        prompt="short segment | a deliberately longer segment",
        width=864,
        height=480,
        length=124,
        global_prompt="same woman and red coat",
        segment_durations="2,8",
    )
    assert len(calls) == 1
    assert calls[0]["ref_images"] == {"ref_image_1": image}
    assert calls[0]["ref_audios"] == {"ref_audio_1": voice}
    assert calls[0]["ref_videos"] == {"ref_video_2": video}
    assert calls[0]["ref_video_audios"] == {"ref_video_audio_2": voice}
    assert [text for text, _ in texts] == [
        "same woman and red coat\n\nshort segment",
        "same woman and red coat\n\na deliberately longer segment",
    ]
    assert texts[0][1] == texts[1][1]
    assert conditioning[0][1]["minimax_refs"] is shared
    assert conditioning[0][1]["h3forge_prompt_segment_durations"] == (2, 8)
    assert latent == {"samples": "native-latent"}


def test_nag_takes_one_negative_per_prompt_segment(monkeypatch):
    nodes = _import_nodes(monkeypatch)
    model = h3_model()
    knobs = ("lite", 3.0, 2.5, 0.15, 0.70, 8, 28, 1.0, 0.5)
    a, b, c = (torch.full((1, 5, 8), float(n)) for n in range(3))

    def patch(off):
        negative = [[a, {"h3forge_prompt_segments": (a, b, c), "h3forge_nag_off": off}]]
        return nodes.H3ForgeNAG().patch(model, negative, *knobs)[0]

    config = patch((1,)).model_options["transformer_options"][nodes.NAG_KEY]
    assert config.segments[0] is a and config.segments[1] is None and config.segments[2] is c
    # Nothing to guide with: no negative at all, or every segment switched off.
    assert patch((0, 1, 2)) is model


def test_a_sampling_node_can_supply_the_negatives_to_the_nag_settings(monkeypatch):
    nodes = _import_nodes(monkeypatch)
    model = h3_model()
    a, b, wired = (torch.full((1, 5, 8), float(n)) for n in range(3))

    # No negative connected: the node holds its settings and guides nothing by itself.
    (settings,) = nodes.H3ForgeNAG().patch(model, nag_scale=4.5)
    held = nodes.nag_settings(settings)
    assert held.negative_context is None and held.scale == 4.5
    state = SimpleNamespace(nag=held, current_sigma=1.0)
    assert not nodes.nag_scheduled(state)

    both = nodes.nag_settings(nodes.nag_with_negatives(settings, [a, None, b]))
    assert both.scale == 4.5 and both.negative_context is a
    assert both.segments[0] is a and both.segments[1] is None and both.segments[2] is b
    assert nodes.nag_scheduled(SimpleNamespace(nag=both, current_sigma=1.0))
    # The settings node itself is untouched, so the next take starts clean.
    assert nodes.nag_settings(settings).negative_context is None

    one = nodes.nag_settings(nodes.nag_with_negatives(settings, [b]))
    assert one.negative_context is b and one.segments == ()
    none = nodes.nag_settings(nodes.nag_with_negatives(settings, [None]))
    assert none.negative_context is None

    # A negative wired into the node covers the segments the caller leaves empty.
    (with_own,) = nodes.H3ForgeNAG().patch(model, [[wired, {}]])
    mixed = nodes.nag_settings(nodes.nag_with_negatives(with_own, [a, None]))
    assert mixed.segments[0] is a and mixed.segments[1] is wired

    with pytest.raises(ValueError, match="no H3 Forge NAG node"):
        nodes.nag_with_negatives(model, [a])
