"""Single-take Blackwell attention. Never dispatch a declined Sol call as dense."""

import os
from itertools import pairwise

import torch
import torch.nn.functional as F

from .h3_quant import kernel


def uses_sol(settings, sigma, tokens):
    from .h3_sampler import _shift

    if settings["sparse_attention"] == "off":
        return False
    if (
        settings["sparse_attention"] != "sol-attn"
        or settings["sol_sink_conditioning"] != "exact_kv_and_rows"
    ):
        raise ValueError("Expected Sol with exact conditioning keys and audio rows")
    # Comfy's BlockSparseAttention gates on shifted sigma, not a step number.
    start = _shift(1 - settings["sol_start_percent"], 12)
    end = _shift(1 - settings["sol_end_percent"], 12)
    return end <= sigma <= start and tokens >= settings["sol_min_tokens"]


def flashinfer(q, k, v, scale=None):
    os.environ["FLASHINFER_DISABLE_JIT"] = "1"
    from flashinfer import diffusion_ops

    n = q.shape[2]
    bounds = torch.tensor([0, n], device=q.device, dtype=torch.int32)
    out = diffusion_ops.minimax_h3_sm120_varlen_attention_nvfp4(
        *(x[0].transpose(0, 1).contiguous() for x in (q, k, v)),
        bounds,
        cu_seqlens_host=[0, n],
        softmax_scale=scale,
        pv_mode="fp4",
    )
    return out.transpose(0, 1).unsqueeze(0)


def rope_table(rope):
    c, s = rope
    return torch.stack((c, -s, s, c), dim=-1).unflatten(-1, (2, 2)).unsqueeze(0)


def qkv(attn, raw, table):
    q, k, v = raw.view(1, len(raw), 3, -1, 128).unbind(2)
    kernel("rms_rope_split_half_", raw.device)(
        q,
        k,
        table,
        attn.q_norm.weight,
        attn.k_norm.weight,
        epsilon=attn.q_norm.eps,
        rot_dim=table.shape[-3] * 2,
    )
    return q.transpose(1, 2), k.transpose(1, 2), v.transpose(1, 2)


class Attention:
    """One branch and one layout. Previous-step pooling belongs to this take alone."""

    def __init__(self, settings, dense, heads, audio_start, video_start, rope):
        self.settings = settings
        self.dense = {"flash": F.scaled_dot_product_attention, "flashinfer": flashinfer}[dense]
        self.heads = heads
        groups = settings.get("attention_head_chunks", 1)
        if not 1 <= groups <= heads:
            raise ValueError("Expected between one group and one per attention head")
        size, extra = divmod(heads, groups)
        edges = [i * size + min(i, extra) for i in range(groups + 1)]
        self.groups = [slice(a, b) for a, b in pairwise(edges)]
        self.sink = [0, (video_start + 63) // 64]
        self.audio = [audio_start // 64, self.sink[1]]
        self.table = rope_table(rope)
        self.pool = {}

    def __call__(self, attn, hidden, index, sparse, guided):
        grouped = len(self.groups) > 1
        if not sparse:
            q, k, v = qkv(attn, attn.qkv_proj(hidden), self.table)
            if grouped:
                output = hidden.new_empty((1, len(hidden), self.heads, 128)).transpose(1, 2)
                for span in self.groups:
                    output[:, span].copy_(self.dense(q[:, span], k[:, span], v[:, span]))
                return output, q, k, v
            if self.dense is flashinfer:
                # Release the interleaved projection before allocating the result.
                q, k, v = (t.transpose(1, 2).contiguous().transpose(1, 2) for t in (q, k, v))
            return self.dense(q, k, v), q, k, v

        # Share one projection across groups. Sol needs the unmodified Q/K
        # until every group has finished. NAG and FETA use the full head order.
        raw = attn.qkv_proj(hidden) if guided or grouped else None
        if grouped:
            output = hidden.new_empty((1, len(hidden), self.heads, 128))
            for span in self.groups:
                output[:, :, span].copy_(self._sol(attn, hidden, raw, index, span))
        else:
            output = self._sol(attn, hidden, raw, index, self.groups[0])
        sides = qkv(attn, raw, self.table) if guided else (None, None, None)
        return output.transpose(1, 2), *sides

    def _sol(self, attn, hidden, raw, index, span):
        import comfy_kitchen as ck

        if not ck.sol_attn_is_available(hidden.device):
            raise RuntimeError("Missing compiled Sol kernel")
        heads = span.stop - span.start

        def chunks():
            if raw is None:
                for part in hidden.split(4096):
                    yield attn.qkv_proj(part)
            elif heads == self.heads:
                yield from raw.split(4096)
            else:
                for part in raw.split(4096):
                    yield part.view(len(part), 3, self.heads, 128)[:, :, span].flatten(1)

        key = index, span.start
        mean, scale = self.pool.get(key, (None, None))
        output, mean, scale = ck.sol_attn_chunked(
            chunks,
            len(hidden),
            heads,
            self.table,
            (attn.q_norm.weight, attn.k_norm.weight),
            kmean=mean,
            vscale=scale,
            tau=self.settings["sol_tau"],
            token_aug=self.settings["sol_extra_tokens"],
            sink_blocks=self.sink,
            sink_q=self.audio,
            rope_eps=attn.q_norm.eps,
        )
        self.pool[key] = mean.clone(), scale.clone()
        return output
