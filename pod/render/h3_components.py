"""Local H3 Heretic Qwen3-VL and the paired picture and sound autoencoders."""

import hashlib
import math
from pathlib import Path

import numpy as np
import torch
import torch.nn.functional as F
from diffusers import AutoencoderKLMiniMaxH3, AutoencoderKLMiniMaxH3Audio
from diffusers.models.autoencoders.autoencoder_kl_minimax_h3 import MiniMaxH3VideoRotaryPosEmbed
from diffusers.modular_pipelines.minimax_h3.encoders import MiniMaxH3Ref2VATextEncoderStep
from torch import nn
from torch.nn.attention import SDPBackend, sdpa_kernel
from transformers import AttentionInterface, Qwen2Tokenizer, Qwen3VLConfig, Qwen3VLModel

from .h3_quant import NVFP4, Packed, install, kernel

# Comfy c5751c81, comfy/text_encoders/qwen25_tokenizer
TOKENIZER_FILES = {
    "merges.txt": "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5",
    "tokenizer_config.json": "49292bd4a58a43382bf01311bc3ed7a151a7f16fe07d155e900ea1af281555db",
    "vocab.json": "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910",
}
H3_TOKENS = [
    "<d>",
    "</d>",
    "<|cutoff|>",
    "<|lyrics_start|>",
    "<|lyrics_end|>",
    "<|caption_start|>",
    "<|caption_end|>",
]


def load_tokenizer(path):
    """Use the pinned qwen25_tokenizer vocabulary, including H3's seven extra tokens."""
    path = Path(path)
    if {f.name for f in path.iterdir() if f.is_file()} != TOKENIZER_FILES.keys():
        raise ValueError("Expected only the three pinned H3 tokenizer files")
    for name, expected in TOKENIZER_FILES.items():
        if hashlib.sha256((path / name).read_bytes()).hexdigest() != expected:
            raise ValueError(f"Unexpected H3 tokenizer digest for {name}")
    tokenizer = Qwen2Tokenizer.from_pretrained(path, local_files_only=True)
    tokenizer.add_special_tokens({"additional_special_tokens": H3_TOKENS})
    tokens = ["<|vision_start|>", "<|vision_end|>", "<|image_pad|>", *H3_TOKENS]
    if tokenizer.convert_tokens_to_ids(tokens) != [151652, 151653, 151655, *range(151669, 151676)]:
        raise ValueError("Unexpected H3 / Qwen tokenizer vocabulary")
    return tokenizer


QWEN_WIDTH = 5120


def _qwen():
    # Heretic ends after block 49. There is no language head or terminal RMSNorm.
    config = Qwen3VLConfig(
        text_config=dict(
            hidden_size=QWEN_WIDTH,
            intermediate_size=25600,
            num_hidden_layers=50,
            num_attention_heads=64,
            num_key_value_heads=8,
            max_position_embeddings=262144,
            rope_parameters=dict(
                rope_type="default", rope_theta=5_000_000.0, mrope_section=[24, 20, 20]
            ),
            use_cache=False,
        ),
        vision_config=dict(out_hidden_size=QWEN_WIDTH),
        attn_implementation="sdpa",
    )
    model = Qwen3VLModel(config)
    model.language_model.norm = nn.Identity()
    return model


_QWEN_FLASH = "h3_sdpa_bf16"


def _qwen_flash(module, query, key, value, attention_mask, *, dropout, scaling, **kwargs):
    """Single unpadded prompt or picture. Retain causal GQA in the language model."""
    if attention_mask is not None or dropout or query.size(-2) != key.size(-2):
        raise ValueError("Qwen Flash requires unpadded, equal-length inference")
    out = F.scaled_dot_product_attention(
        query.bfloat16(),
        key.bfloat16(),
        value.bfloat16(),
        is_causal=module.is_causal,
        scale=scaling,
        enable_gqa=query.size(1) != key.size(1),
    )
    return out.transpose(1, 2).to(query.dtype), None


def configure_qwen(model, projection):
    """Use full-context BF16 Flash on both Qwen branches and change only packed linears."""
    AttentionInterface.register(_QWEN_FLASH, _qwen_flash)
    model.set_attn_implementation(_QWEN_FLASH)
    if any(
        m.config._attn_implementation != _QWEN_FLASH for m in (model.visual, model.language_model)
    ):
        raise RuntimeError("Unable to enable Flash for both Qwen branches")
    for layer in model.modules():
        if isinstance(layer, Packed) and layer.kind == NVFP4:
            layer.set_projection(projection)


class PictureRotary(MiniMaxH3VideoRotaryPosEmbed):
    """Kitchen consumes one matrix per split-half pair, shared across all 36 blocks."""

    def forward(self, positions):
        # The cockpit normalizes cell centers at the VAE's activation precision.
        centers = ((positions + 1) / 2).half()
        cos, sin = super().forward((2 * centers - 1).float())
        cos, sin = cos.chunk(2, -1)[0], sin.chunk(2, -1)[0]
        return torch.stack((cos, -sin, sin, cos), -1).unflatten(-1, (2, 2)).half()


class PictureBlock(nn.Module):
    """The VAE interleaves Q, K and V per head and stores gate before up."""

    def __init__(self, block):
        super().__init__()
        self.norm1, self.norm2 = block.norm1, block.norm2
        self.scale1, self.scale2 = block.scale1, block.scale2
        self.head_size = block.attn.dim_head
        dim = block.attn.to_q.in_features
        self.attn = nn.Module()
        self.attn.to_qkv = nn.Linear(dim, 3 * dim)
        self.attn.to_out = block.attn.to_out[0]
        self.ff = nn.Module()
        self.ff.w1 = block.ff.net[0].proj
        self.ff.w2 = block.ff.net[2]

    def forward(self, x, rotary):
        from comfy_kitchen import int8_attention

        if isinstance(self.attn.to_qkv, nn.Linear):
            qkv = self.attn.to_qkv(self.norm1(x))
        else:
            qkv = self.attn.to_qkv(
                x,
                input_act="rms_norm",
                input_act_weight=self.norm1.weight,
                input_act_eps=self.norm1.eps,
            )
        q, k, v = qkv.view(*x.shape[:2], -1, 3 * self.head_size).chunk(3, dim=-1)
        kernel("rms_rope_split_half_", x.device)(
            q,
            k,
            rotary,
            x.new_ones(self.head_size),
            epsilon=self.norm1.eps,
            rot_dim=rotary.size(-3) * 2,
        )
        out = int8_attention(q.transpose(1, 2), k.transpose(1, 2), v.transpose(1, 2))
        out = out.transpose(1, 2).reshape_as(x).nan_to_num()
        if isinstance(self.attn.to_out, nn.Linear):
            x = x + self.attn.to_out(out) * self.scale1
            gate, up = self.ff.w1(self.norm2(x)).chunk(2, dim=-1)
            return x + self.ff.w2(F.silu(gate) * up) * self.scale2
        x = self.attn.to_out(out, residual=x, residual_scale=self.scale1)
        h = self.ff.w1(
            x,
            input_act="rms_norm",
            input_act_weight=self.norm2.weight,
            input_act_eps=self.norm2.eps,
        )
        return self.ff.w2(h, input_act="swiglu", residual=x, residual_scale=self.scale2)


def _video_vae():
    model = AutoencoderKLMiniMaxH3()
    decoder = model.decoder
    decoder.transformer_blocks = nn.ModuleList(PictureBlock(b) for b in decoder.transformer_blocks)
    # Present on disk, but the inference suffix is the four registers and one zero.
    decoder.register_buffer("mask_token", torch.empty_like(decoder.register_tokens[:, :1]))
    return model.half()


def _audio_vae():
    model = AutoencoderKLMiniMaxH3Audio()
    # The FP32 checkpoint already folds weight normalization into each convolution.
    for module in model.modules():
        if hasattr(module, "weight_g"):
            nn.utils.remove_weight_norm(module)
    return model


def _source_key(key):
    return (
        key.replace("latent_", "latents_")
        .replace("language_model.", "model.")
        .replace("decoder.proj_in.", "decoder.x_embedder.")
        .replace("encoder.down_blocks.", "encoder.down.")
        .replace(".resnets.", ".block.")
        .replace(".conv_shortcut.", ".nin_shortcut.")
        .replace(".downsamplers.0.", ".downsample.")
    )


def load_component(role, source, device, *, solar=False):
    """Check the layout and available quantization data. device=None skips model allocation."""
    with torch.device("meta"):
        model = {"clip_name": _qwen, "video_vae": _video_vae, "audio_vae": _audio_vae}[role]()
        if role != "clip_name":
            for name in ("latent_mean", "latent_std"):
                model.register_buffer(
                    name, next(model.parameters()).new_empty(model.config.latent_channels)
                )
    names = {key: _source_key(key) for key in model.state_dict()}
    install(model, source, device, names=names, awq=solar and role == "clip_name")
    if device is None:
        return model

    # Non-persistent rotary frequencies do not come from safetensors.
    if role == "clip_name":
        for part, name in ((model.visual, "rotary_pos_emb"), (model.language_model, "rotary_emb")):
            setattr(part, name, type(getattr(part, name))(part.config).to(device))
    else:
        if not (
            torch.isfinite(model.latent_mean).all()
            and torch.isfinite(model.latent_std).all()
            and (model.latent_std > 0).all()
        ):
            raise ValueError(f"Invalid {role} latent normalization")
        if role == "video_vae":
            # The supported loose references are stills. Comfy's causal_zero
            # path omits temporal taps that multiply only front padding.
            for layer in () if solar else model.encoder.modules():
                if getattr(layer, "temporal_padding", 0):
                    layer.weight = nn.Parameter(
                        layer.weight[:, :, -1:].contiguous(), requires_grad=False
                    )
                    layer.temporal_padding = 0
            cfg = model.config
            model.decoder.rope = PictureRotary(
                int(cfg.decoder_attention_head_dim * cfg.decoder_rope_dim_ratio),
                theta=cfg.decoder_rope_theta,
            ).to(device=device, dtype=torch.float16)
    return model


def vision_size(w, h):
    height, width = round(h / 32) * 32, round(w / 32) * 32
    if height * width < 3136:
        scale = math.sqrt(3136 / (h * w))
        height, width = math.ceil(h * scale / 32) * 32, math.ceil(w * scale / 32) * 32
    elif height * width > 12845056:
        scale = math.sqrt(12845056 / (h * w))
        height, width = max(1, int(h * scale / 32)) * 32, max(1, int(w * scale / 32)) * 32
    return height, width


def _image_patches(image):
    """Qwen3-VL's 16-pixel patches, two identical temporal slices and 2x2 spatial merge."""
    pixels = torch.from_numpy(np.array(image)).permute(2, 0, 1)[None].float() / 255
    h, w = pixels.shape[-2:]
    height, width = vision_size(w, h)
    resized = F.interpolate(pixels, (height, width), mode="bilinear", align_corners=False)
    pair = ((resized - 0.5) / 0.5).expand(2, -1, -1, -1)
    patches = pair.reshape(2, 3, height // 32, 2, 16, width // 32, 2, 16)
    return patches.permute(2, 5, 3, 6, 1, 0, 4, 7).reshape(-1, 1536), (1, height // 16, width // 16)


def presentation(state, clip, tokenizer, counts):
    from .native_h3 import TakeTokenizer

    return MiniMaxH3Ref2VATextEncoderStep._build_presentation(
        TakeTokenizer(tokenizer, clip["refpack_labels"]),
        state.prompt,
        state.normalized_references,
        counts,
        [],
        [],
    )


@torch.inference_mode()
def condition(state, clip, text_encoder, tokenizer):
    """Use raw prompt IDs and retained reference numbers. A voice contributes only its label."""
    device = next(text_encoder.parameters()).device
    images = [
        _image_patches(ref.image) for ref in state.normalized_references if ref.kind == "image"
    ]
    ids, tags = presentation(state, clip, tokenizer, [len(patches) // 4 for patches, _ in images])
    tokens = torch.tensor([ids], device=device)
    vision = {}
    if images:
        vision = dict(
            pixel_values=torch.cat([patches for patches, _ in images]).to(device),
            image_grid_thw=torch.tensor([grid for _, grid in images], device=device),
            mm_token_type_ids=(tokens == text_encoder.config.image_token_id).long(),
        )
    # Fail if the selected kernel cannot handle a new sequence length.
    flash = text_encoder.config._attn_implementation == _QWEN_FLASH
    with sdpa_kernel([SDPBackend.FLASH_ATTENTION if flash else SDPBackend.MATH]):
        try:
            output = text_encoder(input_ids=tokens, use_cache=False, **vision)
            state.set("prompt_embeds", output.last_hidden_state)
            state.set("text_token_tags", torch.tensor(tags))
            if clip["negative"]:
                negative = tokenizer(clip["negative"], add_special_tokens=False)["input_ids"]
                output = text_encoder(
                    input_ids=torch.tensor([negative], device=device), use_cache=False
                )
                state.set("negative_embeds", output.last_hidden_state)
        finally:
            text_encoder.rope_deltas = None


_PIXEL_MEAN = (0.485, 0.456, 0.406)
_PIXEL_STD = (0.229, 0.224, 0.225)


@torch.inference_mode()
def encode_references(state, video_vae):
    """Keep compiled normalized latents intact. Only loose sockets enter the encoder."""
    for index, latent in enumerate(state.condition_latents):
        if latent is not None:
            continue
        image = state.normalized_references[index].image
        pixels = torch.from_numpy(np.array(image)).permute(2, 0, 1)[None, :, None].float()
        # The VAE wrapper maps [0,1] to [-1,1] before its FP16 cast.
        x = pixels.div_(255).mul_(2).sub_(1).to(video_vae.encoder.conv_in.weight)
        mean = x.new_tensor(_PIXEL_MEAN).view(1, 3, 1, 1, 1)
        std = x.new_tensor(_PIXEL_STD).view_as(mean)
        x = x.add_(1).mul_(0.5).sub_(mean).div_(std)
        # VideoVAE.encode uses the posterior mean. Sampling (even with a fixed
        # seed) would be a different conditioning input.
        z = video_vae.encode(x).latent_dist.mode().float()
        z = (z - video_vae.latent_mean.view(1, -1, 1, 1, 1)) / video_vae.latent_std.view(
            1, -1, 1, 1, 1
        )
        state.condition_latents[index] = z.cpu()


def _picture_tiles(vae, z):
    # This is the H3 model's intrinsic 256px spatial window, used by both
    # VAEDecode and VAEDecodeTiled. No additional outer tiling.
    r = vae.spatial_compression_ratio
    height, width = z.shape[3] * r, z.shape[4] * r
    ys, heights, dy = vae._split_tiles(
        height, vae.tile_sample_min_height, vae.tile_sample_min_overlap_height
    )
    xs, widths, dx = vae._split_tiles(
        width, vae.tile_sample_min_width, vae.tile_sample_min_overlap_width
    )
    canvas = z.new_empty(1, 3, z.size(2) * vae.temporal_compression_ratio, height, width)
    above = None
    for i, (y, h) in enumerate(zip(ys, heights, strict=True)):
        # Blend against the already-composited row above and tile to the left,
        # including at all four-way intersections. Keep the previous strip
        # separate until the complete row has replaced it.
        row = canvas[..., y : y + h, :]
        left = None
        for start in range(0, len(xs), 4):
            batch = torch.cat(
                [
                    z[..., y // r : (y + h) // r, x // r : (x + w) // r]
                    for x, w in zip(xs[start : start + 4], widths[start : start + 4], strict=True)
                ]
            )
            decoded = vae.decoder(vae.post_quant_conv(batch))
            for j, tile in enumerate(decoded.split(1), start):
                x, w = xs[j], widths[j]
                if above is not None:
                    tile = vae._blend(above[..., x : x + w], tile, dy[i - 1], -2)
                if left is not None:
                    tile = vae._blend(left, tile, dx[j - 1], -1)
                row[..., x : x + w] = tile
                left = tile
        if i < len(dy):
            above = row[..., -dy[i] :, :].clone()
    return canvas


@torch.inference_mode()
def decode_video(state, video_vae, sink=None):
    """Decode the aligned 5k+2 H3 lattice. Hand finished 8-bit frames to sink, or keep them all."""
    from comfy_kitchen import int8_attention_is_available

    vae = video_vae
    z = state.latents.to(vae.post_quant_conv.weight)
    if not int8_attention_is_available(z.device):
        raise RuntimeError("H3 video decode requires prebuilt comfy-kitchen INT8 attention")
    stride, tail = vae.tokens_chunk_size, vae.token_overlap
    count, extra = divmod(z.shape[2] - tail, stride)
    if z.shape[:2] != (1, vae.config.latent_channels) or count < 1 or extra:
        raise ValueError("Expected one H3 video with 5k+2 latent frames")
    z = z * vae.latent_std.view(1, -1, 1, 1, 1).to(z) + vae.latent_mean.view(1, -1, 1, 1, 1).to(z)
    mean = z.new_tensor(_PIXEL_MEAN).float().view(1, 3, 1, 1, 1)
    std = z.new_tensor(_PIXEL_STD).float().view_as(mean)
    ratio = vae.spatial_compression_ratio
    frames = count * vae.config.clip_length + vae.frame_overlap
    if sink is None:
        pixels = torch.empty(
            1, 3, frames, z.size(3) * ratio, z.size(4) * ratio, dtype=torch.float32, device="cpu"
        )
    overlap = None
    pad = vae.frame_pre_padding
    boundary = stride * vae.temporal_compression_ratio
    for i in range(count):
        tile = _picture_tiles(vae, z[:, :, i * stride : (i + 1) * stride + tail])
        chunk = tile[:, :, pad:boundary]
        if overlap is not None:
            chunk = vae._blend(overlap, chunk, vae.frame_overlap, -3)
        overlap = tile[:, :, boundary + pad :].clone()
        if i == count - 1:
            chunk = torch.cat((chunk, overlap), dim=2)
        start = i * vae.config.clip_length
        chunk = (chunk * std + mean).clamp_(0, 1)
        if sink is None:
            pixels[:, :, start : start + chunk.size(2)].copy_(chunk)
        else:
            rgb = chunk[0].mul_(255).round_().byte().permute(1, 2, 3, 0).contiguous()
            sink(rgb.cpu().numpy())
        del tile, chunk
    if sink is None:
        state.set("videos", pixels.transpose(1, 2))


@torch.inference_mode()
def decode_audio(state, audio_vae):
    """Decode two independent mono batches, then apply VAEDecodeAudio's shared level."""
    z = state.audio_latents.to(audio_vae.dec_in_proj.weight)
    if z.ndim != 3 or z.shape[:2] != (2, audio_vae.config.latent_channels):
        raise ValueError("Expected channel-major stereo latents")
    z = z * audio_vae.latent_std.view(1, -1, 1) + audio_vae.latent_mean.view(1, -1, 1)
    audio = audio_vae.decode(z).sample.transpose(0, 1).cpu()
    audio /= (audio.std(dim=(1, 2), keepdim=True) * 5).clamp_min_(1)
    state.set("audio", audio)
    state.set("sampling_rate", audio_vae.config.sampling_rate)
