"""Singularity Ref2VA v2 pruned BF16 or INT8 ConvRot. Fused QKV, no checkpoint conversion."""

from types import SimpleNamespace

import torch
import torch.nn.functional as F
from h3forge.attention import feta_indices, sampled_feta_raw_gain
from h3forge.nag import NAG_CHUNK, NAGConfig, lite_delta
from h3forge.state import AttentionPolicy
from safetensors import safe_open
from torch import nn

from .h3_attention import Attention, qkv, rope_table, uses_sol
from .h3_quant import Packed, install
from .h3_reuse import ResidualReuse


def rotation(positions, frequencies, dtype):
    angles = (positions.float().unsqueeze(-1) * frequencies).flatten(1)
    return angles.cos()[:, None].to(dtype), angles.sin()[:, None].to(dtype)


def rotate(x, rope):
    cos, sin = rope
    width = cos.shape[-1]
    left, right = x[..., :width], x[..., width : 2 * width]
    return torch.cat(
        (left * cos - right * sin, right * cos + left * sin, x[..., 2 * width :]), dim=-1
    )


def _modulation_rows(modulation, video_start, rows, chunks):
    """Clip the prefix tags and the two broadcast gates to each feed-forward chunk."""

    def spans(start, end):
        tags = modulation[start:end]
        audio = len(tags)
        video = max(0, min(video_start, end) - start)
        groups = []
        if audio:
            groups.append((slice(0, audio), tags))
        if video > audio:
            groups.append((slice(audio, video), 5))
        if end - start > video:
            groups.append((slice(video, None), 0))
        return groups

    full = spans(0, rows)
    if chunks <= 1 or rows <= 4096:
        return full, [(slice(None), full)]

    # Match torch.chunk, including its short final chunk. Set up once per take.
    width = (rows + chunks - 1) // chunks
    parts = []
    for start in range(0, rows, width):
        end = min(start + width, rows)
        parts.append((slice(start, end), spans(start, end)))
    return full, parts


def _modulate(x, shift, scale, spans):
    for rows, tag in spans:
        x[rows].mul_(1 + scale[tag]).add_(shift[tag])
    return x


def _residual(x, y, gate, spans):
    for rows, tag in spans:
        x[rows].addcmul_(y[rows], gate[tag])


class Block(nn.Module):
    def __init__(self, hidden, heads, dim, ffn, curve):
        super().__init__()

        def norm(size):
            return nn.RMSNorm(size, eps=1e-5, dtype=torch.bfloat16)

        def linear(inputs, outputs):
            return nn.Linear(inputs, outputs, bias=False, dtype=torch.bfloat16)

        self.norm1 = norm(hidden)
        self.norm2 = norm(hidden)
        self.attn = nn.Module()
        self.attn.qkv_proj = linear(hidden, 3 * heads * dim)
        self.attn.q_norm = norm(dim)
        self.attn.k_norm = norm(dim)
        self.attn.out_proj = linear(heads * dim, hidden)
        self.mlp = nn.Module()
        self.mlp.fc1 = linear(hidden, 2 * ffn)
        self.mlp.fc2 = linear(ffn, hidden)
        if curve:
            self.adaln_proj = nn.Module()
            self.adaln_proj.linear = nn.Linear(curve, 18 * hidden, dtype=torch.float16)

    def qkv(self, x, rope=None):
        dim = self.attn.q_norm.weight.numel()
        q, k, v = self.attn.qkv_proj(x).view(len(x), 3, -1, dim).unbind(1)
        q, k = self.attn.q_norm(q), self.attn.k_norm(k)
        if rope is not None:
            q, k = rotate(q, rope), rotate(k, rope)
        return tuple(t.transpose(0, 1)[None] for t in (q, k, v))

    def feedforward(self, x):
        if isinstance(self.mlp.fc2, Packed):
            return self.mlp.fc2(self.mlp.fc1(x), input_act="swiglu")
        gate, up = self.mlp.fc1(x).chunk(2, dim=-1)
        return self.mlp.fc2(F.silu(gate).mul_(up))

    def feedforward_residual(self, x, shift, scale, gate, parts):
        for rows, spans in parts:
            part = x[rows]
            hidden = _modulate(self.norm2(part), shift, scale, spans)
            _residual(part, self.feedforward(hidden), gate, spans)
            del hidden


class Singularity(nn.Module):
    """Directly address the pruned file's native parameter names and dtypes."""

    config = SimpleNamespace(patch_size=(1, 2, 2))

    def __init__(
        self, hidden=5376, heads=56, dim=128, ffn=14336, layers=50, text_dim=5120, frequencies=16
    ):
        super().__init__()
        self.heads = heads
        self.condition_proj = nn.Linear(text_dim, hidden, dtype=torch.bfloat16)
        self.video_patch_proj = nn.Linear(96, hidden)
        self.audio_patch_proj = nn.Linear(32, hidden)
        self.rope = nn.Module()
        self.rope.register_buffer("inv_freq", torch.empty(frequencies))
        self.register_buffer("adaln_t_table", torch.empty(1025, 8))
        self.token_refiner = nn.Module()
        self.token_refiner.blocks = nn.ModuleList(
            Block(hidden, heads, dim, ffn, 0) for _ in range(2)
        )
        self.token_refiner.final_norm = nn.RMSNorm(hidden, eps=1e-5, dtype=torch.bfloat16)
        self.blocks = nn.ModuleList(Block(hidden, heads, dim, ffn, 8) for _ in range(layers))
        self.final_layer = nn.Module()
        self.final_layer.norm = nn.RMSNorm(hidden, eps=1e-5, dtype=torch.bfloat16)
        self.final_layer.adaln_proj = nn.Module()
        self.final_layer.adaln_proj.linear = nn.Linear(8, 2 * hidden, dtype=torch.float16)
        self.final_layer.video_out = nn.Linear(hidden, 96)
        self.final_layer.audio_out = nn.Linear(hidden, 32)

    @property
    def device(self):
        return self.adaln_t_table.device

    def header(self):
        names = {torch.float16: "F16", torch.float32: "F32", torch.bfloat16: "BF16"}
        return {key: (names[t.dtype], list(t.shape)) for key, t in self.state_dict().items()}

    def validate(self, header):
        expected = self.header()
        if expected.keys() != header.keys():
            raise ValueError(
                "Expected Singularity Ref2VA v2 pruned BF16 keys. Quantized files are unsupported."
            )
        for key, descriptor in expected.items():
            if header[key] != descriptor:
                raise ValueError(f"Singularity tensor mismatch for {key}: {header[key]}")

    def read(self, path, device=None):
        # Validate the complete header before even the first device allocation.
        with safe_open(path, framework="pt", device="cpu") as source:
            keys = source.keys()
            self.validate(
                {
                    key: (source.get_slice(key).get_dtype(), source.get_slice(key).get_shape())
                    for key in keys
                }
            )
            if device is not None:
                self.load_state_dict(
                    {key: source.get_tensor(key).to(device) for key in keys}, assign=True
                )
        if device is not None:
            for layer in [*self.blocks, self.final_layer]:
                layer.adaln_proj.float()
        return self

    def read_int8(self, source, device, *, prefix="model.diffusion_model."):
        names = {name: prefix + name for name in self.state_dict()}
        install(self, source, device, names=names)
        # Comfy MixedPrecisionOps stores even the dense linear weights at
        # its BF16 compute dtype. Dynamic load retains checkpoint biases.
        # AdaLN, patch and final head inputs promote those weights to FP32.
        for layer in [*self.blocks, self.final_layer]:
            layer.adaln_proj.float()
        for layer in self.modules():
            if isinstance(layer, nn.Linear) and layer.weight.dtype == torch.float32:
                layer.weight = nn.Parameter(layer.weight.bfloat16().float(), requires_grad=False)
        return self

    def refine(self, context):
        x = self.condition_proj(context[0].to(self.condition_proj.weight.dtype))
        for block in self.token_refiner.blocks:
            attn = F.scaled_dot_product_attention(*block.qkv(block.norm1(x)))
            x.add_(block.attn.out_proj(attn[0].transpose(0, 1).flatten(1)))
            x.add_(block.feedforward(block.norm2(x)))
        return self.token_refiner.final_norm(x)

    def curve(self, times):
        p = times.clamp(0, 1) * (len(self.adaln_t_table) - 1)
        lo = p.long().clamp_max(len(self.adaln_t_table) - 2)
        return torch.lerp(
            self.adaln_t_table[lo], self.adaln_t_table[lo + 1], (p - lo).unsqueeze(-1)
        )

    def prepare(self, state, sigmas, times, guidance):
        """Take-local tensors only. Both targets change every call, all anchors stay fixed."""
        text = self.refine(state.prompt_embeds)
        rope = rotation(state.position_ids, self.rope.inv_freq, text.dtype)
        nv, na = state.num_condition_video_rows, state.num_condition_audio_rows
        video, audio = state.latents[nv:], state.audio_latents[na:]
        # The pinned Diffusers Ref2VA layout ends with the generated stereo
        # soundtrack followed by generated video. The two heads only need those rows.
        video_start = len(state.token_tags) - len(video)
        audio_start = video_start - len(audio)
        prefix = text.new_empty((audio_start, text.shape[-1]))
        prefix[: len(text)] = text
        prefix[state.video_indices[:nv]] = self.video_patch_proj(state.latents[:nv]).to(text.dtype)
        prefix[state.audio_indices[:na]] = self.audio_patch_proj(state.audio_latents[:na]).to(
            text.dtype
        )
        # Four fixed timestep slots (video, audio, visual refs, audio refs).
        # The image pads within Qwen text keep their visual modality tags.
        modulation = state.token_tags[:audio_start].clone()
        modulation[state.video_indices[:nv]] += 6
        modulation[state.audio_indices[:na]] += 9
        basis = self.curve(times)
        policy = AttentionPolicy(
            feta_enabled=guidance["feta"],
            feta_strength=guidance["feta_weight"],
            feta_weight_per_frame=guidance["feta_weight_per_frame"],
            feta_max_gain=guidance["feta_max_gain"],
            feta_first_layer=guidance["feta_first_layer"],
            feta_last_layer=guidance["feta_last_layer"],
        )
        frames = state.num_latent_frames
        rows, heads, _ = feta_indices(
            policy, video_start, frames, len(video) // frames, self.heads, self.device
        )
        indices = (slice(None), heads[:, None, None], rows[None], slice(None))
        nag = None
        if state.get("negative_embeds") is not None:
            negative = self.refine(state.negative_embeds)
            positions = torch.zeros(len(negative), 3, device=self.device)
            positions[:, 0] = torch.arange(len(negative), device=self.device)
            neg_rope = rotation(positions, self.rope.inv_freq, text.dtype)
            nag = NAGConfig(
                state.negative_embeds,
                **{k.removeprefix("nag_"): v for k, v in guidance.items() if k.startswith("nag_")},
            )

        attention = None
        chunks = 1
        if "dense_kernel" in guidance:
            attention = Attention(
                guidance, guidance["dense_kernel"], self.heads, audio_start, video_start, rope
            )
            chunks = guidance["feedforward_chunks"]
            if nag:
                neg_table = rope_table(neg_rope)

        spans, parts = _modulation_rows(modulation, video_start, len(state.token_tags), chunks)

        reuse = None
        if guidance.get("reuse") is not None:
            reuse = ResidualReuse(guidance["reuse"], len(audio), len(sigmas))

        def step(i):
            x = torch.cat(
                (
                    prefix,
                    self.audio_patch_proj(audio).to(text.dtype),
                    self.video_patch_proj(video).to(text.dtype),
                )
            )
            sparse = attention is not None and uses_sol(guidance, sigmas[i], len(x))
            nag_active = nag is not None and sigmas[i] >= nag.sigma_end
            hit = False
            for index, block in enumerate(self.blocks):
                m = block.adaln_proj.linear(basis[i]).view(12, -1).to(x.dtype)
                shift, scale, gate, shift2, scale2, gate2 = m.chunk(6, -1)
                use_nag = nag_active and nag.first_block <= index <= nag.last_block
                use_feta = (
                    policy.feta_enabled
                    and (policy.feta_weight_per_frame > 0 or policy.feta_strength != 0)
                    and policy.feta_max_gain > 1
                    and policy.feta_first_layer <= index <= policy.feta_last_layer
                )
                hidden = _modulate(block.norm1(x), shift, scale, spans)
                if reuse is not None and index == 0:
                    hit = reuse.begin(
                        i + 1, hidden[audio_start:], x[audio_start:], (sparse, nag_active)
                    )
                    if hit:
                        del hidden
                        if attention is not None:
                            attention.pool.clear()
                        break
                if attention is None:
                    q, k, v = block.qkv(hidden, rope)
                    output = F.scaled_dot_product_attention(q, k, v)
                else:
                    output, q, k, v = attention(
                        block.attn, hidden, index, sparse, use_nag or use_feta
                    )
                del hidden
                if use_nag:
                    h = block.norm1(negative) * (1 + scale[1]) + shift[1]
                    if attention is None:
                        _, kn, vn = block.qkv(h, neg_rope)
                    else:
                        _, kn, vn = qkv(block.attn, block.attn.qkv_proj(h), neg_table)
                    for a, b, strength in (
                        (audio_start, video_start, nag.audio_strength),
                        (video_start, len(x), nag.video_strength),
                    ):
                        for start in range(a, b, NAG_CHUNK):
                            span = slice(start, min(start + NAG_CHUNK, b))
                            delta = lite_delta(
                                q[:, :, span],
                                (k[:, :, : len(text)], v[:, :, : len(text)]),
                                (kn, vn),
                                nag,
                            )
                            output[:, :, span].add_(delta, alpha=strength)
                if use_feta:
                    gain = sampled_feta_raw_gain(policy, q[indices], k[indices])
                    output[:, :, video_start:].mul_(gain.clamp(1, policy.feta_max_gain).reshape(1))
                del q, k, v
                _residual(x, block.attn.out_proj(output[0].transpose(0, 1).flatten(1)), gate, spans)
                del output
                block.feedforward_residual(x, shift2, scale2, gate2, parts)
            final = self.final_layer
            shift, scale = final.adaln_proj.linear(basis[i][:2]).chunk(2, -1)

            def project(rows, idx, head):
                return head(final.norm(rows) * (1 + scale[idx]) + shift[idx])

            def heads(targets):
                return project(targets[len(audio) :], 0, final.video_out), project(
                    targets[: len(audio)], 1, final.audio_out
                )

            if attention is not None and "dispatch" in guidance:
                kind = "sol" if sparse else guidance["dense_kernel"]
                guidance["dispatch"].append("reuse" if hit else kind)
            targets = x[audio_start:]
            return heads(targets) if reuse is None else reuse.finish(targets, heads)

        return step
