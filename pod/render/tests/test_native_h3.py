"""Run locally with the native H3 dependencies. No model download or GPU."""

import json
import string
import subprocess
from pathlib import Path

import pytest
import torch
from diffusers import (
    AutoencoderKLMiniMaxH3,
    AutoencoderKLMiniMaxH3Audio,
    MiniMaxH3Transformer3DModel,
)
from diffusers.modular_pipelines.minimax_h3.encoders import MiniMaxH3Ref2VATextEncoderStep
from diffusers.modular_pipelines.minimax_h3.modular_pipeline import MiniMaxH3ModularPipeline
from PIL import Image
from safetensors.torch import load_file, save_file
from transformers import (
    Qwen2TokenizerFast,
    Qwen2VLImageProcessor,
    Qwen3VLConfig,
    Qwen3VLForConditionalGeneration,
    Qwen3VLProcessor,
    Qwen3VLVideoProcessor,
)

from pod.render.h3_sampler import er_sde, sgm_uniform
from pod.render.native_h3 import render, take


@pytest.fixture
def job(tmp_path):
    path = (
        Path(__file__).parents[3] / "app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json"
    )
    graph = json.loads(path.read_text())["base"]
    graph["162"]["inputs"].pop("any_01")
    graph["18"]["inputs"].update(
        {"aspect_ratio": "custom", "aspect_ratio.width": 64, "aspect_ratio.height": 64}
    )
    graph["27"]["inputs"]["shot_count"] = 1
    graph["49"]["inputs"].update({"preset.sampler": "er_sde", "preset.scheduler": "sgm_uniform"})
    graph["35"]["inputs"].update(
        reference_sections="subject_definitions: <Picture 1> bell\n\nsummary: A bell rings.\n\nretention_analysis: Keep its shape.",
        shots_json=json.dumps(
            [
                dict(
                    text="integrated_multimodal_description: A bell swings.\n\noverall_soundscape: <Audio 1>\n\nnon_diegetic_music: N/A",
                    seconds=5,
                    seed_offset=3,
                )
            ]
        ),
    )
    graph["192"]["inputs"].update(
        item_1="refpack: bell.references.safetensors", picture_1=["500", 0]
    )
    graph["500"] = dict(class_type="LoadImage", inputs={"image": "plain.png"})
    Image.new("RGB", (64, 64), "blue").save(tmp_path / "plain.png")
    groups = [
        dict(
            name="Bell",
            role="item",
            role_id=1,
            entries=[dict(kind="image", latent_key="image", vision_key="vision")],
        ),
        dict(
            name="Ring",
            role="audio",
            role_id=1,
            entries=[dict(kind="audio", audio_latent_key="voice", ref_audio_t=8)],
        ),
    ]
    tensors = {
        "image": torch.ones(1, 24, 1, 4, 4),
        "vision": torch.ones(1, 64, 64, 3),
        "voice": torch.ones(1, 32, 2, 8),
    }
    metadata = dict(
        bexplains_references=json.dumps(
            dict(
                format="bexplains.references",
                version=1,
                references=dict(target="h3", groups=groups),
            )
        )
    )
    save_file(tensors, tmp_path / "bell.references.safetensors", metadata=metadata)
    return graph


def test_declines_unsupported_inputs(job, tmp_path):
    job["27"]["inputs"]["shot_count"] = 2
    with pytest.raises(ValueError, match="one beat"):
        take(job, tmp_path, tmp_path)
    job["27"]["inputs"]["shot_count"] = 1
    job["49"]["inputs"]["preset.sampler"] = "euler"
    with pytest.raises(ValueError, match="er_sde"):
        take(job, tmp_path, tmp_path)
    job["49"]["inputs"]["preset.sampler"] = "er_sde"
    job["35"]["inputs"]["reference_sections"] = ""
    with pytest.raises(ValueError, match="six"):
        take(job, tmp_path, tmp_path)


def test_solver():
    # CPU reference from Comfy c5751c81, fixed noise to isolate the integrator.
    sigmas = sgm_uniform(30, 12)
    initial = torch.tensor([[0.5, 1.0, -1.0]])
    result = er_sde(
        sigmas,
        initial,
        lambda i, x: x * 0.95 + 0.01 * sigmas[i],
        lambda: torch.full_like(initial, 0.5),
    )
    torch.testing.assert_close(
        result, torch.tensor([[2.2482681, 2.2483168, 2.2481201]]), rtol=0, atol=0.000002
    )


def tiny_models(weights):
    # Real modules with small channels and random local weights, including Qwen's
    # 51st layer so hidden_states[50] precedes the final normalization.
    tokens = [
        "<|endoftext|>",
        "<|image_pad|>",
        "<|video_pad|>",
        "<|vision_start|>",
        "<|vision_end|>",
    ]
    vocab = {
        tok: i
        for i, tok in enumerate(tokens + list(string.ascii_letters + string.digits + "<>_:.,ĠĊ"))
    }
    tok = Qwen2TokenizerFast(vocab=vocab, merges=[], additional_special_tokens=tokens)
    tok.save_pretrained(weights / "tokenizer")
    processor = Qwen3VLProcessor(
        image_processor=Qwen2VLImageProcessor(
            patch_size=16, size={"shortest_edge": 1024, "longest_edge": 4096}
        ),
        tokenizer=tok,
        video_processor=Qwen3VLVideoProcessor(),
    )
    processor.save_pretrained(weights / "processor")
    cfg = Qwen3VLConfig(
        text_config=dict(
            hidden_size=16,
            intermediate_size=32,
            num_hidden_layers=52,
            num_attention_heads=2,
            num_key_value_heads=2,
            head_dim=8,
            vocab_size=128,
            rope_parameters={
                "rope_theta": 10000,
                "rope_type": "default",
                "mrope_section": [2, 1, 1],
            },
        ),
        vision_config=dict(
            depth=1,
            hidden_size=16,
            intermediate_size=32,
            num_heads=2,
            out_hidden_size=16,
            deepstack_visual_indexes=[],
            num_position_embeddings=16,
        ),
        image_token_id=1,
        video_token_id=2,
        vision_start_token_id=3,
        vision_end_token_id=4,
    )
    encoder = Qwen3VLForConditionalGeneration(cfg).eval()
    encoder.save_pretrained(weights / "text_encoder")
    MiniMaxH3Transformer3DModel(
        num_attention_heads=2,
        attention_head_dim=16,
        hidden_size=32,
        num_layers=1,
        num_refiner_layers=1,
        ffn_dim=64,
        text_dim=16,
        freq_dim=16,
        time_embed_hidden_dim=32,
        time_embed_dim=16,
        rope_freq_dim=2,
    ).save_pretrained(weights / "transformer_ref")
    AutoencoderKLMiniMaxH3(
        block_out_channels=(8, 8, 8, 8, 8, 8),
        norm_num_groups=4,
        layers_per_block=1,
        decoder_num_layers=1,
        decoder_num_attention_heads=2,
        decoder_attention_head_dim=16,
    ).save_pretrained(weights / "vae")
    AutoencoderKLMiniMaxH3Audio(
        encoder_dim=2,
        latent_dim=32,
        decoder_dim=128,
        resblock_kernel_sizes=(3,),
        resblock_dilation_sizes=((1, 3, 5),),
        latents_mean=[0.0] * 32,
        latents_std=[1.0] * 32,
    ).save_pretrained(weights / "audio_vae")


def test_cpu_take(job, tmp_path):
    state, clip = take(job, tmp_path, tmp_path)
    assert (clip["seed"], clip["crf"], clip["frames"]) == (45, 15, 124)
    assert "detailed_description: A bell swings." in state.prompt
    assert state.condition_latents[0].eq(1).all() and state.condition_latents[1] is None
    assert state.audio_condition_latents[0].shape == (16, 32)
    folder = tmp_path / "take"
    with torch.random.fork_rng(devices=[]):
        torch.manual_seed(1)
        tiny_models(tmp_path)
        full = MiniMaxH3ModularPipeline()
        full.text_encoder = Qwen3VLForConditionalGeneration.from_pretrained(
            tmp_path / "text_encoder", dtype=torch.bfloat16
        ).eval()
        full.tokenizer = Qwen2TokenizerFast.from_pretrained(tmp_path / "tokenizer")
        full.processor = Qwen3VLProcessor.from_pretrained(tmp_path / "processor")
        with torch.inference_mode():
            MiniMaxH3Ref2VATextEncoderStep()(full, state)
        expected = state.prompt_embeds
        render(state, clip, tmp_path, folder, torch.device("cpu"))
    torch.testing.assert_close(state.prompt_embeds, expected, rtol=0, atol=0)
    entry = json.loads((folder / "manifest.json").read_text())["clips"]["1"]
    assert (folder / entry["last_frame"]).is_file()
    saved = load_file(folder / entry["latent"])
    assert saved["video"].shape == (1, 24, 37, 4, 4)
    assert saved["audio"].shape == (1, 32, 2, 207)
    assert all(torch.isfinite(t).all() for t in saved.values())
    movie = folder / entry["video"]
    streams = json.loads(
        subprocess.check_output(["ffprobe", "-v", "error", "-show_streams", "-of", "json", movie])
    )["streams"]
    video, audio = streams
    assert (video["nb_frames"], video["r_frame_rate"]) == ("124", "24/1")
    assert (audio["channels"], audio["sample_rate"]) == (2, "32000")
    assert abs(float(audio["duration"]) - float(video["duration"])) < 0.001
    subprocess.run(
        ["ffmpeg", "-v", "error", "-xerror", "-i", movie, "-map", "0", "-f", "null", "-"],
        check=True,
    )
