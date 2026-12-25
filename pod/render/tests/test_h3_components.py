"""CPU checks for the cockpit component path. Only oracle tests import Comfy."""

import json
import sys
from functools import partial
from types import SimpleNamespace
from unittest.mock import patch

import pytest
import torch
from diffusers import AutoencoderKLMiniMaxH3, AutoencoderKLMiniMaxH3Audio
from diffusers.modular_pipelines.minimax_h3.references import (
    MiniMaxH3AudioReference,
    MiniMaxH3ImageReference,
)
from diffusers.modular_pipelines.modular_pipeline import PipelineState
from PIL import Image
from safetensors import safe_open
from safetensors.torch import save_file
from transformers import Qwen2Tokenizer, Qwen3VLConfig

import pod.render.h3_components as components
from pod.render.h3_quant import CONVROT, EMBEDDING, NVFP4, Packed, kernel

CPU = torch.device("cpu")


@pytest.fixture
def tiny(monkeypatch):
    torch.manual_seed(312)
    text = dict(
        hidden_size=128,
        intermediate_size=256,
        num_hidden_layers=2,
        num_attention_heads=2,
        num_key_value_heads=1,
        vocab_size=128,
    )
    config = Qwen3VLConfig(
        text_config={**text, "rope_parameters": dict(rope_type="default", rope_theta=5_000_000.0)},
        vision_config=dict(
            depth=1,
            hidden_size=16,
            intermediate_size=32,
            num_heads=2,
            out_hidden_size=128,
            deepstack_visual_indexes=[],
            num_position_embeddings=16,
        ),
        image_token_id=1,
        vision_start_token_id=2,
        vision_end_token_id=3,
        attn_implementation="sdpa",
    )
    monkeypatch.setattr(components, "Qwen3VLConfig", lambda **_: config)
    monkeypatch.setattr(
        components,
        "AutoencoderKLMiniMaxH3",
        partial(
            AutoencoderKLMiniMaxH3,
            block_out_channels=(32, 32, 32, 32),
            layers_per_block=1,
            spatial_downsample_factors=(2, 2, 2, 2),
            temporal_downsample_factors=(1, 2, 2, 1),
            decoder_num_layers=1,
            decoder_num_attention_heads=4,
            decoder_attention_head_dim=64,
        ),
    )
    monkeypatch.setattr(
        components,
        "AutoencoderKLMiniMaxH3Audio",
        partial(AutoencoderKLMiniMaxH3Audio, encoder_dim=2, latent_dim=32, decoder_dim=128),
    )
    return text


def _load(tmp_path, role, weights):
    path = tmp_path / f"{role}.safetensors"
    save_file(weights, path)
    with safe_open(path, framework="pt") as source:
        model = components.load_component(role, source, CPU)
    assert all(t.device == CPU for t in [*model.parameters(), *model.buffers()])
    return model


def _tokenizer():
    tokens = ["<|endoftext|>", "<|image_pad|>", "<|vision_start|>", "<|vision_end|>"]
    vocab = {t: i for i, t in enumerate(tokens + list("ABCudioPictre<>12:Ġ"))}
    return Qwen2Tokenizer(vocab=vocab, merges=[], additional_special_tokens=tokens)


def test_text_and_sparse_reference_labels(tiny):
    model = components._qwen().eval()
    tokenizer = _tokenizer()
    text = PipelineState(dict(prompt="ABC", normalized_references=[]))
    clip = dict(refpack_labels=[], negative="")
    components.condition(text, clip, model, tokenizer)
    assert text.prompt_embeds.shape == (1, 3, 128)
    assert text.text_token_tags.tolist() == [1, 1, 1]
    assert text.get("negative_embeds") is None
    refs = [
        MiniMaxH3ImageReference(Image.new("RGB", (64, 64), "red")),
        MiniMaxH3AudioReference(torch.ones(2, 32)),
    ]
    state = PipelineState(dict(prompt="C", normalized_references=refs))
    components.condition(
        state, dict(negative="ABC", refpack_labels=["<Picture 2>", "<Audio 1>"]), model, tokenizer
    )
    assert state.text_token_tags.tolist() == [1] * len("<Picture 2>: ") + [0] * 6 + [1] * len(
        "<Audio 1>: C"
    )
    assert torch.equal(state.negative_embeds, text.prompt_embeds)
    assert model.rope_deltas is None
    repeated = PipelineState(dict(prompt="ABC", normalized_references=[]))
    components.condition(repeated, clip, model, tokenizer)
    assert torch.equal(repeated.prompt_embeds, text.prompt_embeds)


@torch.inference_mode()
def test_qwen_flash_keeps_picture_and_language_attention_distinct(tiny, monkeypatch):
    model = components._qwen().eval()
    components.configure_qwen(model, "bf16")
    state = PipelineState(
        dict(
            prompt="ABC",
            normalized_references=[MiniMaxH3ImageReference(Image.new("RGB", (64, 64)))],
        )
    )
    seen = []

    def attention(q, k, v, *, is_causal, enable_gqa, scale):
        assert q.dtype == k.dtype == v.dtype == torch.bfloat16
        assert (
            torch.backends.cuda.flash_sdp_enabled() and not torch.backends.cuda.math_sdp_enabled()
        )
        assert enable_gqa == (q.size(1) != k.size(1))
        seen.append((is_causal, enable_gqa))
        return torch.zeros_like(q)

    monkeypatch.setattr(torch.nn.functional, "scaled_dot_product_attention", attention)
    components.condition(
        state, dict(negative="ABC", refpack_labels=["<Picture 1>"]), model, _tokenizer()
    )
    assert seen == [(False, False)] + [(True, True)] * 4
    assert state.prompt_embeds.dtype == torch.float32
    assert state.negative_embeds.shape == (1, 3, 128)


def test_audio_stereo_level_and_layout():
    def decode(x):
        assert torch.equal(x, torch.tensor([[[3.0, 5.0]], [[-1.0, 3.0]]]))
        return SimpleNamespace(sample=x / 5)

    vae = SimpleNamespace(
        dec_in_proj=SimpleNamespace(weight=torch.empty(0)),
        config=SimpleNamespace(latent_channels=1, sampling_rate=32000),
        latent_mean=torch.ones(1),
        latent_std=torch.full((1,), 2.0),
        decode=decode,
    )
    state = PipelineState(dict(audio_latents=torch.tensor([[[1.0, 2.0]], [[-1.0, 1.0]]])))
    components.decode_audio(state, vae)
    assert state.sampling_rate == 32000
    assert state.audio.shape == (1, 2, 2)
    assert state.audio.std().item() == pytest.approx(0.2)
    state.set("audio_latents", torch.empty(1, 1, 2))
    with pytest.raises(ValueError, match="stereo"):
        components.decode_audio(state, vae)


@pytest.fixture
def comfy(monkeypatch):
    pytest.importorskip("comfy")
    import comfy.options

    monkeypatch.setattr(sys, "argv", ["pytest", "--offline", "--cpu"])
    comfy.options.enable_args_parsing()


def _tag(value):
    return torch.tensor(list(json.dumps(value).encode()), dtype=torch.uint8)


@torch.inference_mode()
def test_qwen_against_comfy(tiny, tmp_path, comfy):
    import comfy.ops
    import comfy_kitchen as ck
    from comfy.text_encoders.llama import Llama2_, Qwen3VL_32BConfig

    weights = {}
    for key, value in components._qwen().state_dict().items():
        key = components._source_key(key)
        if key == "model.embed_tokens.weight":
            weights[key] = torch.randint(-100, 100, value.shape, dtype=torch.int8)
            weights[key + "_scale"] = torch.tensor(0.001)
            weights[key.replace("weight", "comfy_quant")] = _tag(EMBEDDING)
        elif key.startswith("model.") and key.endswith("_proj.weight"):
            scale = torch.tensor([0.0001])
            packed, blocks = kernel("quantize_nvfp4", CPU)(value, scale)
            weights[key] = packed
            weights[key + "_scale"] = blocks
            weights[key + "_scale_2"] = scale
            weights[key.replace("weight", "comfy_quant")] = _tag(NVFP4)
        else:
            weights[key] = value.bfloat16()
    model = _load(tmp_path, "clip_name", weights)
    tokenizer = _tokenizer()
    state = PipelineState(dict(prompt="ABC" * 65, normalized_references=[]))
    components.condition(state, dict(negative="", refpack_labels=[]), model, tokenizer)
    assert state.prompt_embeds.shape == (1, 195, 128)
    assert sum(layer.calls for layer in model.modules() if isinstance(layer, Packed)) == 15
    ops = comfy.ops.mixed_precision_ops({}, torch.bfloat16, full_precision_mm=True)
    ref = Llama2_(Qwen3VL_32BConfig(**tiny), device=CPU, dtype=torch.bfloat16, ops=ops)
    ref.load_state_dict(
        {k.removeprefix("model."): v for k, v in weights.items() if k.startswith("model.")}
    )
    ids = torch.tensor([tokenizer(state.prompt)["input_ids"]])
    embed = ref.embed_tokens(ids, out_dtype=torch.float32)
    with patch.object(ck, "dequantize_nvfp4", wraps=ck.dequantize_nvfp4) as expand:
        target = ref(None, embeds=embed, dtype=torch.float32)[0]
    assert expand.call_count == 14
    assert all(call.args[3] == torch.float32 for call in expand.call_args_list)
    assert all(
        m.op is kernel("dequantize_nvfp4", CPU)
        for m in model.modules()
        if isinstance(m, Packed) and m.kind == NVFP4
    )
    torch.testing.assert_close(state.prompt_embeds, target, atol=2e-6, rtol=2e-5)


@torch.inference_mode()
def test_audio_against_comfy(tiny, tmp_path, comfy):
    from comfy.ldm.minimax.audio_vae import MiniMaxH3AudioVAE

    weights = components._audio_vae().state_dict()
    weights.update(latents_mean=torch.randn(32), latents_std=torch.rand(32) + 0.5)
    model = _load(tmp_path, "audio_vae", weights)
    ref = MiniMaxH3AudioVAE(encoder_dim=2, latent_dim=32, decoder_dim=128)
    ref.load_state_dict(weights)
    z = torch.randn(1, 32, 2, 4)
    target = ref.decode(z)
    target /= (target.std() * 5).clamp_min(1)
    state = PipelineState(dict(audio_latents=z[0].transpose(0, 1)))
    components.decode_audio(state, model)
    assert state.audio.shape == (1, 2, 3200)
    torch.testing.assert_close(state.audio, target, atol=1e-6, rtol=1e-5)


@torch.inference_mode()
def test_tokens_and_vision_against_comfy(comfy, tmp_path):
    from pathlib import Path

    from comfy.text_encoders import minimax, qwen_vl

    directory = Path(minimax.__file__).parent / "qwen25_tokenizer"
    tokenizer = components.load_tokenizer(directory)
    for name in components.TOKENIZER_FILES:
        (tmp_path / name).write_bytes((directory / name).read_bytes())
    vocab = tmp_path / "vocab.json"
    vocab.write_bytes(vocab.read_bytes().replace(b'":0,', b'":1,', 1))
    with pytest.raises(ValueError, match=r"digest for vocab\.json"):
        components.load_tokenizer(tmp_path)
    prompt = "A blue bell. <d>Time!</d> <|cutoff|>\n<|caption_start|>abc<|caption_end|>"
    expected = minimax.MiniMaxH3Tokenizer().tokenize_with_weights(prompt)["qwen3vl_32b"][0]
    assert tokenizer(prompt, add_special_tokens=False)["input_ids"] == [
        token for token, _ in expected
    ]
    for h, w in [(64, 96), (32, 32), (75, 119)]:
        pixels = torch.randint(0, 256, (1, h, w, 3), dtype=torch.uint8)
        patches, grid = components._image_patches(Image.fromarray(pixels[0].numpy()))
        target, shape = qwen_vl.process_qwen2vl_images(
            pixels.float() / 255, patch_size=16, image_mean=[0.5] * 3, image_std=[0.5] * 3
        )
        assert grid == tuple(shape[0].tolist())
        assert torch.equal(patches, target)


@torch.inference_mode()
def test_picture_against_comfy(tiny, tmp_path, comfy, monkeypatch):
    import comfy.ops
    import comfy_kitchen as ck
    from comfy.ldm.minimax import vae

    weights = {}
    for key, value in components._video_vae().state_dict().items():
        key = components._source_key(key)
        if key.endswith(("scale1", "scale2")):
            weights[key] = torch.full_like(value, 0.25, dtype=torch.float32)
        elif key.endswith(".weight") and (".attn." in key or ".ff." in key):
            weights[key] = torch.randint(-8, 9, value.shape, dtype=torch.int8)
            weights[key + "_scale"] = torch.full((value.size(0), 1), 0.005)
            weights[key.replace("weight", "comfy_quant")] = _tag(CONVROT)
        else:
            weights[key] = value.float()
    weights.update(latents_mean=torch.randn(24), latents_std=torch.rand(24) + 0.5)
    model = _load(tmp_path, "video_vae", weights)
    model.enable_tiling(64, 64, 16, 16)
    ref = vae.MiniMaxH3VideoVAE(
        ch=32,
        ch_mult=(1, 1, 1, 1),
        space_down=(2, 2, 2, 2),
        time_down=(1, 2, 2, 1),
        num_res_blocks=1,
        tile_size=64,
        tile_overlap_min=16,
        decoder=False,
    )
    ref.post_quant_conv = torch.nn.Conv3d(24, 24, 1)
    ref.decoder = vae.ViT3DDecoder(
        num_layers=1,
        heads=4,
        dim_head=64,
        operations=comfy.ops.mixed_precision_ops({}, torch.float16),
    )
    ref.half()
    ref.load_state_dict(weights)
    z = torch.randn(1, 24, 12, 6, 6)
    pixels = torch.randint(0, 256, (96, 96, 3), dtype=torch.uint8)
    image = MiniMaxH3ImageReference(Image.fromarray(pixels.numpy()))
    cached = torch.randn(1, 24, 1, 6, 6)
    state = PipelineState(
        dict(latents=z, normalized_references=[image, image], condition_latents=[None, cached])
    )
    components.encode_references(state, model)
    assert state.condition_latents[1] is cached
    target = ref.encode((pixels.float() / 255 * 2 - 1).half().permute(2, 0, 1)[None, :, None])
    torch.testing.assert_close(state.condition_latents[0], target, atol=1e-5, rtol=1e-5)

    # Force the same CPU attention on both sides only inside this geometry
    # test. All four ConvRot projections and fused activations run in Kitchen.
    monkeypatch.setattr(ck, "int8_attention_is_available", lambda _: False)
    with pytest.raises(RuntimeError, match="INT8 attention"):
        components.decode_video(state, model)
    monkeypatch.setattr(ck, "int8_attention_is_available", lambda _: True)
    monkeypatch.setattr(ck, "int8_attention", torch.nn.functional.scaled_dot_product_attention)
    monkeypatch.setattr(vae, "COMFY_KITCHEN_INT8_ATTENTION_IS_AVAILABLE", True)
    target = ref.decode(z.half()).transpose(1, 2)
    components.decode_video(state, model)
    assert state.videos.shape == (1, 39, 3, 96, 96)
    torch.testing.assert_close(state.videos, target, atol=1e-5, rtol=1e-5)
    assert sum(layer.calls for layer in model.modules() if isinstance(layer, Packed)) == 16
