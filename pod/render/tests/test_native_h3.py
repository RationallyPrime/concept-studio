"""Run locally with the native H3 dependencies. No model download or GPU."""

import hashlib
import json
import string
import subprocess
from functools import partial
from pathlib import Path

import pytest
import torch
from diffusers import (
    AutoencoderKLMiniMaxH3,
    AutoencoderKLMiniMaxH3Audio,
    MiniMaxH3Scheduler,
    MiniMaxH3Transformer3DModel,
)
from diffusers.modular_pipelines.minimax_h3.encoders import MiniMaxH3Ref2VATextEncoderStep
from diffusers.modular_pipelines.minimax_h3.modular_pipeline import MiniMaxH3ModularPipeline
from diffusers.modular_pipelines.modular_pipeline import PipelineState
from PIL import Image
from safetensors.torch import load_file, save_file
from torch._subclasses.fake_tensor import FakeTensorMode
from transformers import (
    Qwen2TokenizerFast,
    Qwen2VLImageProcessor,
    Qwen3VLConfig,
    Qwen3VLForConditionalGeneration,
    Qwen3VLProcessor,
    Qwen3VLVideoProcessor,
)

from pod.render.h3_sampler import er_sde, picture_rows, sgm_uniform
from pod.render.native_h3 import Singularity, TakeTokenizer, configure, render, take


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
    # A complete direct prompt is supported even when no reference glossary is present.
    direct, _ = take(job, tmp_path, tmp_path)
    assert direct.prompt.startswith("integrated_multimodal_description:")
    job["35"]["inputs"]["shots_json"] = json.dumps([dict(text="A bell swings.", seconds=5)])
    job["35"]["inputs"]["style"] = "Oil painting"
    direct, _ = take(job, tmp_path, tmp_path)
    assert direct.prompt == (
        "integrated_multimodal_description: Oil painting. A bell swings."
        "\n\noverall_soundscape:\n\nnon_diegetic_music:"
    )
    job["35"]["inputs"]["shots_json"] = json.dumps([dict(text=" ", seconds=5)])
    with pytest.raises(ValueError, match="nonempty shot"):
        take(job, tmp_path, tmp_path)


def test_studio_reference_prompt(job, tmp_path):
    prompt = job["35"]["inputs"]
    prompt.update(
        style="Ink wash",
        soundscape="Waves",
        music="None",
        shots_json=json.dumps(
            [dict(text="<Item 1> rings. <d><Item 1></d>\n\noverall_soundscape: Chimes", seconds=5)]
        ),
    )
    state, _ = take(job, tmp_path, tmp_path)
    assert state.prompt == (
        prompt["reference_sections"]
        + "\n\ndetailed_description: Ink wash. <Picture 1> rings. <d><Item 1></d>"
        + "\n\noverall_soundscape: Chimes\n\nnon_diegetic_music: None"
    )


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


def test_singularity_header():
    # SHA-256 of the sorted names, dtypes and shapes from the actual BF16
    # safetensors header at RationallyPrime's ad00372f Hub revision.
    with torch.device("meta"):
        model = Singularity()
    header = model.header()
    assert (
        hashlib.sha256(json.dumps(header, sort_keys=True).encode()).hexdigest()
        == "d3b5b1af8bc661110e9f40d96c7ac7473df80f15f66e26cabd8135191715c624"
    )
    header["adaln_t_table"] = ("F32", [1025, 9])
    with pytest.raises(ValueError, match="adaln_t_table"):
        model.validate(header)
    header["blocks.0.attn.qkv_proj.weight_scale_2"] = ("F32", [])
    with pytest.raises(ValueError, match="Quantized"):
        model.validate(header)


@pytest.mark.parametrize("singularity", [False, True])
def test_cpu_take(job, tmp_path, monkeypatch, singularity):
    checkpoint = None
    if singularity:
        checkpoint = tmp_path / "Minimax-h3_Singularity_ref2va_v2_pruned_bf16_was_r2.safetensors"
        job["41"]["inputs"]["unet_name"] = checkpoint.name
        job["35"]["inputs"]["negative"] = "buzz"
        job["300"]["inputs"].update(feta_first_layer=0, nag_first_block=0)
        tiny = partial(
            Singularity, hidden=32, heads=2, dim=16, ffn=64, layers=1, text_dim=16, frequencies=2
        )
        monkeypatch.setattr("pod.render.native_h3.Singularity", tiny)
        model = tiny()
        model.adaln_t_table.normal_(0, 0.1)
        model.rope.inv_freq.fill_(1)
        save_file(model.state_dict(), checkpoint)
    state, clip = take(job, tmp_path, tmp_path)
    configure(clip, checkpoint, "auto")
    assert clip["nag_lite"] == singularity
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


@torch.inference_mode()
def test_guidance_and_take_cache(job):
    with torch.random.fork_rng(devices=[]):
        torch.manual_seed(123)
        model = Singularity(
            hidden=32, heads=2, dim=16, ffn=64, layers=1, text_dim=16, frequencies=2
        )
        model.blocks[0].adaln_proj.float()
        model.final_layer.adaln_proj.float()
        model.adaln_t_table.normal_(0, 0.2)
        model.rope.inv_freq.fill_(1)
        state = PipelineState(
            dict(
                prompt_embeds=torch.randn(1, 2, 16).bfloat16(),
                position_ids=torch.randn(10, 3),
                token_tags=torch.tensor([1, 0, 0, 2, 2, 2, 0, 0, 0, 0]),
                num_condition_video_rows=1,
                num_condition_audio_rows=1,
                video_indices=torch.tensor([2, 6, 7, 8, 9]),
                audio_indices=torch.tensor([3, 4, 5]),
                latents=torch.randn(5, 96),
                audio_latents=torch.randn(3, 32),
                num_latent_frames=2,
            )
        )
        guidance = job["300"]["inputs"]
        guidance.update(feta_first_layer=0, nag_first_block=0, feta_weight_per_frame=1.0)
        args = (state, [0.9], torch.tensor([[0.1, 0.3, 0.999, 1.0]]))
        baseline = model.prepare(*args, {**guidance, "feta": False})(0)
        video, audio = model.prepare(*args, guidance)(0)
        assert not torch.equal(video, baseline[0])
        torch.testing.assert_close(audio, baseline[1], rtol=0, atol=0)
        state.set("negative_embeds", torch.randn(1, 4, 16).bfloat16())
        step = model.prepare(*args, guidance)
        guided = step(0)
        assert not torch.equal(guided[0], video) and not torch.equal(guided[1], audio)
        # Only generated rows remain live. Conditioning is already projected.
        state.prompt_embeds.zero_()
        state.latents[0].zero_()
        state.audio_latents[0].zero_()
        torch.testing.assert_close(step(0), guided, rtol=0, atol=0)
        state.latents[-1].zero_()
        assert not torch.equal(step(0)[0], guided[0])
        assert not torch.equal(model.prepare(*args, guidance)(0)[0], step(0)[0])


def test_mixed_picture_devices():
    pipe = MiniMaxH3ModularPipeline()
    pipe.scheduler = MiniMaxH3Scheduler()
    with FakeTensorMode():
        compiled = torch.empty(1, 24, 1, 4, 4, device="cpu")
        encoded = torch.empty(1, 24, 1, 4, 4, device="cuda", dtype=torch.float16)
        rows = picture_rows(pipe, [compiled, encoded], 123)
        assert rows.device.type == "cpu" and rows.dtype == torch.float32 and rows.shape == (8, 96)


def test_repeated_sets_and_frozen_take_numbering(job, tmp_path):
    # A, A, B, plain picture. B's audio is its companion via slug.
    groups = [
        dict(
            name="Buoy",
            role="item",
            role_id=1,
            slug="buoy",
            entries=[dict(kind="image", latent_key="image", vision_key="vision")],
        ),
        dict(
            name="Horn",
            role="audio",
            role_id=1,
            slug="buoy",
            entries=[dict(kind="audio", audio_latent_key="voice", ref_audio_t=4)],
        ),
    ]
    metadata = dict(
        bexplains_references=json.dumps(
            dict(
                format="bexplains.references",
                version=1,
                references=dict(target="h3", groups=groups),
            )
        )
    )
    save_file(
        dict(
            image=torch.full((1, 24, 1, 4, 4), 2.0),
            vision=torch.zeros(1, 64, 64, 3),
            voice=torch.ones(1, 32, 2, 4),
        ),
        tmp_path / "buoy.references.safetensors",
        metadata=metadata,
    )
    refs = job["192"]["inputs"]
    refs.update(item_2=refs["item_1"], item_3="refpack: buoy.references.safetensors")
    state, clip = take(job, tmp_path, tmp_path)
    assert clip["refpack_labels"] == [
        "<Picture 1>",
        "<Picture 2>",
        "<Picture 3>",
        "<Audio 1>",
        "<Audio 2>",
    ]
    assert state.condition_latents[1].eq(2).all()
    prompt = job["35"]["inputs"]
    (beat,) = json.loads(prompt["shots_json"])
    beat["refpack_labels"] = ["<Picture 2>"]
    prompt["shots_json"] = json.dumps([beat])
    with pytest.raises(ValueError, match="outside its frozen"):
        take(job, tmp_path, tmp_path)
    beat["text"] = beat["text"].replace("<Audio 1>", "<Audio 2>")
    prompt["shots_json"] = json.dumps([beat])
    prompt["reference_sections"] = prompt["reference_sections"].replace(
        "bell\n", "bell\n<Picture 2> buoy\n"
    )
    state, clip = take(job, tmp_path, tmp_path)
    assert clip["refpack_labels"] == ["<Picture 2>", "<Picture 3>", "<Audio 2>"]
    assert "<Picture 1>" not in state.prompt and "<Picture 2> buoy" in state.prompt
    assert state.condition_latents[0].eq(2).all() and state.condition_latents[1] is None
    assert state.audio_condition_latents[0].shape == (8, 32)
    # Exercise the pinned Diffusers presentation builder and observe actual tokenized labels.
    from unittest.mock import Mock

    tokenizer = Mock(return_value={"input_ids": [42]})
    MiniMaxH3Ref2VATextEncoderStep._build_presentation(
        TakeTokenizer(tokenizer, clip["refpack_labels"]),
        state.prompt,
        state.normalized_references,
        [1, 1],
        [],
        [],
    )
    assert [call.args[0] for call in tokenizer.call_args_list] == [
        "<Picture 2>: ",
        "<Picture 3>: ",
        "<Audio 2>: ",
        state.prompt,
    ]
