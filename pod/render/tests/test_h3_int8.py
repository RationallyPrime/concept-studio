"""Exercise the packed path with synthetic weights, including both joint-flow streams."""

import hashlib
import json
from contextlib import contextmanager
from pathlib import Path
from types import SimpleNamespace

import pytest
import torch
from diffusers.modular_pipelines.modular_pipeline import PipelineState
from safetensors import safe_open
from safetensors.torch import load_file, save_file
from torch import nn

from pod.render import h3_attention, h3_int8, h3_quant
from pod.render.h3_attention import Attention, uses_sol
from pod.render.h3_parity import Parity
from pod.render.h3_quant import CONVROT, EMBEDDING, NVFP4, check_mount, install, kernel
from pod.render.h3_sampler import sgm_uniform, simple
from pod.render.native_h3 import Singularity, movie_writer, save_movie

CPU = torch.device("cpu")
DIMS = dict(hidden=256, heads=2, dim=128, ffn=256, layers=1, text_dim=64, frequencies=16)


def metadata(settings):
    return torch.tensor(list(json.dumps(settings).encode()), dtype=torch.uint8)


def small_checkpoint(path):
    with torch.random.fork_rng():
        torch.manual_seed(37)
        model = Singularity(**DIMS)
        model.adaln_t_table.normal_(0, 0.02)
        model.rope.inv_freq.uniform_(0, 0.1)
        tensors = {}
        for name, tensor in model.state_dict().items():
            key = "model.diffusion_model." + name
            if name.startswith(("blocks.0.mlp.", "blocks.0.attn.")) and tensor.ndim == 2:
                weight, scale = kernel("quantize_int8_convrot_weight", CPU)(tensor.float(), 256)
                tensors[key] = weight
                tensors[key + "_scale"] = scale
                tensors[key.removesuffix("weight") + "comfy_quant"] = metadata(CONVROT)
            else:
                tensors[key] = tensor
        save_file(tensors, path)


def load_tiny(path):
    with torch.device("meta"):
        model = Singularity(**DIMS)
    with safe_open(path, framework="pt") as src:
        return model.read_int8(src, CPU)


def test_packed_text_and_embedding(tmp_path):
    table = torch.randint(-120, 120, (128, 64), dtype=torch.int8)
    weights = torch.randn(128, 64)
    scale = torch.tensor([0.125])
    packed, blocks = kernel("quantize_nvfp4", CPU)(weights, scale)
    path = tmp_path / "text.safetensors"
    save_file(
        {
            "0.weight": table,
            "0.weight_scale": torch.tensor(0.05),
            "0.comfy_quant": metadata(EMBEDDING),
            "1.weight": packed,
            "1.weight_scale": blocks,
            "1.weight_scale_2": scale,
            "1.comfy_quant": metadata(NVFP4),
        },
        path,
    )
    with torch.device("meta"):
        model = nn.Sequential(nn.Embedding(128, 64), nn.Linear(64, 128, bias=False))
    with safe_open(path, framework="pt") as source:
        install(model, source, CPU)
    ids = torch.tensor([[2, 5, 5]])
    expected = (table[ids].float() * 0.05).bfloat16().float()
    assert torch.equal(model[0](ids), expected)
    unpacked = kernel("dequantize_nvfp4", CPU)(packed, scale, blocks, torch.float32)
    assert torch.equal(model(ids), expected @ unpacked.T)
    assert model[1].weight.dtype == torch.uint8
    assert model[1].weight.shape == (128, 32)


@pytest.mark.parametrize("rows", [1, 16, 29, 145])
def test_qwen_projection_uses_packed_weights_and_crops_padding(monkeypatch, rows):
    # CPU Kitchen does not implement the Blackwell GEMM. Verify the actual
    # packed operands with an independent unpack on the CPU test backend.
    scale = torch.tensor([0.002])
    pack = kernel("quantize_nvfp4", CPU)
    unpack = kernel("dequantize_nvfp4", CPU)
    weight, blocks = pack(torch.randn(128, 64), scale)
    layer = h3_quant.Packed(NVFP4, weight, blocks, scale, None)
    x = torch.randn(1, 64, rows).transpose(1, 2)
    layer.set_projection("bf16")
    expected = nn.functional.linear(x.bfloat16(), unpack(weight, scale, blocks, torch.bfloat16))
    assert torch.equal(layer(x), expected.float())

    layer.set_projection("nvfp4")

    def mm(a, b, sa, sb, ba, bb, *, bias, out_dtype):
        assert b is weight and bb is blocks and sb is scale
        assert a.shape == ((rows + 15) // 16 * 16, 32)
        assert out_dtype == torch.bfloat16 and bias is None
        assert sa.isfinite() and sa > 0
        return nn.functional.linear(unpack(a, sa, ba, out_dtype), unpack(b, sb, bb, out_dtype))

    monkeypatch.setattr(layer, "mm", mm)
    actual = layer(x)
    assert actual.dtype == x.dtype and actual.shape == (1, rows, 128)
    assert actual.isfinite().all() and actual.abs().max() > 0
    assert layer(torch.zeros_like(x)).eq(0).all()
    assert layer.calls == 3

    def failed(*args, **kwargs):
        raise RuntimeError("missing GEMM")

    monkeypatch.setattr(layer, "mm", failed)
    with pytest.raises(RuntimeError, match="missing GEMM"):
        layer(x)


@pytest.mark.parametrize("failure", ["rotation", "scale", "layout", "missing", "extra"])
def test_invalid_checkpoint(tmp_path, failure):
    path = tmp_path / "dit.safetensors"
    small_checkpoint(path)
    data = load_file(path)
    root = "model.diffusion_model.blocks.0.attn.qkv_proj."
    if failure == "rotation":
        data[root + "comfy_quant"] = metadata({**CONVROT, "convrot_groupsize": 128})
    elif failure == "scale":
        data[root + "weight_scale"][2] = float("nan")
    elif failure == "layout":
        data[root + "weight"] = data[root + "weight"].T.contiguous()
    elif failure == "missing":
        del data[root + "weight_scale"]
    else:
        data["extra"] = torch.zeros(1)
    save_file(data, tmp_path / "bad")
    with pytest.raises(ValueError):
        load_tiny(tmp_path / "bad")


def test_inventory(tmp_path, monkeypatch):
    revision = "a" * 40
    root = tmp_path / revision
    root.mkdir()
    path = root / "model.safetensors"
    small_checkpoint(path)
    data = path.read_bytes()
    size = int.from_bytes(data[:8], "little")
    pin = dict(
        path=path.name,
        bytes=len(data),
        sha256=hashlib.sha256(data).hexdigest(),
        header_sha256=hashlib.sha256(data[8 : 8 + size]).hexdigest(),
    )
    monkeypatch.setattr(h3_quant, "WEIGHTS", {"test": pin})
    (root / "inventory.json").write_text(json.dumps([pin]))
    assert check_mount(root, revision) == {"test": path}
    with pytest.raises(ValueError, match="commit"):
        check_mount(root, "b" * 40)
    (root / "inventory.json").write_text(json.dumps([dict(pin, sha256="b" * 64)]))
    with pytest.raises(ValueError, match="inventory"):
        check_mount(root, revision)
    (root / "inventory.json").write_text(json.dumps([pin]))
    path.write_bytes(data[:10] + b"x" + data[11:])
    with pytest.raises(ValueError, match="header"):
        check_mount(root, revision)


def guidance():
    graph = json.loads(
        (
            Path(__file__).parents[3]
            / "app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json"
        ).read_text()
    )["base"]
    settings = graph["300"]["inputs"]
    settings.update(feta_first_layer=0, nag_first_block=0)
    return settings


def test_sparse_switch_and_no_fallback():
    policy = guidance()
    for recipe in (sgm_uniform, simple):
        phases = [uses_sol(policy, s, 51405) for s in recipe(30, 12)]
        assert phases == [False] * 7 + [True] * 23
    assert not uses_sol(policy, 0.5, 12287)
    with pytest.raises(ValueError):
        uses_sol(dict(policy, sol_sink_conditioning="off"), 0.5, 51500)
    attn = Attention(policy, "flash", 2, 195, 1005, (torch.ones(8, 1, 48), torch.zeros(8, 1, 48)))
    assert (attn.sink, attn.audio) == ([0, 16], [3, 16])
    with pytest.raises(RuntimeError, match="Sol"):
        attn(None, torch.ones(8, 256), 0, True, False)


@torch.inference_mode()
def test_flashinfer_reuses_contiguous_inputs_for_guidance(monkeypatch):
    attn = Singularity(**DIMS).requires_grad_(False).blocks[0].attn
    hidden = torch.randn(71, 256, dtype=torch.bfloat16)
    rope = torch.ones(71, 1, 48, dtype=torch.bfloat16), torch.zeros(71, 1, 48, dtype=torch.bfloat16)
    reference = Attention(guidance(), "flash", 2, 3, 5, rope)
    expected = reference(attn, hidden, 0, False, True)

    def dense(q, k, v):
        for t in (q, k, v):
            # FlashInfer consumes THD. Packing here would keep the original
            # interleaved projection alive throughout the call.
            assert t[0].transpose(0, 1).is_contiguous()
        return torch.nn.functional.scaled_dot_product_attention(q, k, v)

    monkeypatch.setattr(h3_attention, "flashinfer", dense)
    attention = Attention(guidance(), "flashinfer", 2, 3, 5, rope)
    split = attention(attn, hidden, 0, False, True)
    for actual, target in zip(split, expected, strict=True):
        assert torch.equal(actual, target)


def synthetic_take(seed):
    state = PipelineState(
        dict(
            prompt="bell",
            width=32,
            height=32,
            num_frames=124,
            normalized_references=[],
            condition_latents=[],
            audio_condition_latents=[],
        )
    )
    clip = dict(
        source_profile={"profile.feedforward_chunks": 4, "profile.attention_head_chunks": 1},
        source_guidance=guidance(),
        width=32,
        height=32,
        frames=124,
        fps=24,
        crf=20,
        seed=seed,
        steps=30,
        sampler="er_sde",
        scheduler="sgm_uniform",
    )
    return state, clip


def silence(state, model):
    state.set("audio", torch.zeros(1, 2, round(124 * 32000 / 24)))
    state.set("sampling_rate", 32000)


def black(state, model, sink=None):
    frames = torch.zeros(1, 124, 3, 32, 32)
    if sink is None:
        state.set("videos", frames)
    else:
        sink(frames[0].movedim(1, -1).byte().contiguous().numpy())


@contextmanager
def no_movie(*args):
    yield SimpleNamespace(write=None)


def test_overlapped_saving_writes_the_same_movie(tmp_path):
    frames = torch.rand(1, 24, 3, 64, 96)
    clip = dict(frames=24, height=64, width=96, fps=24, crf=18)
    clip.update(video="a.mp4", last_frame="a.png")
    state = PipelineState(
        dict(videos=frames, audio=torch.rand(1, 2, 32000) * 2 - 1, sampling_rate=32000)
    )
    for name in ("whole", "parts"):
        (tmp_path / name).mkdir()
    save_movie(tmp_path / "whole", state, clip)
    rgb = frames[0].movedim(1, -1).mul(255).round().byte().contiguous()
    with movie_writer(tmp_path / "parts", clip, state.audio[0], 32000) as writer:
        for part in rgb.split(7):
            writer.write(part.numpy())
    for file in ("a.mp4", "a.png"):
        assert (tmp_path / "whole" / file).read_bytes() == (tmp_path / "parts" / file).read_bytes()
    with (
        pytest.raises(ValueError, match="length"),
        movie_writer(tmp_path / "parts", clip, state.audio[0], 32000) as writer,
    ):
        writer.write(rgb[:7].numpy())


def test_qwen_default_and_parity_are_separate(tmp_path):
    worker = h3_int8.Worker({}, None, CPU, resident=True, dense="flash")
    assert worker.qwen == "bf16"
    with pytest.raises(ValueError, match="reference Qwen"):
        worker.run(None, {}, tmp_path / "unmatched", parity=object())
    assert not (tmp_path / "unmatched").exists()


def test_worker_isolation_and_replay(tmp_path, monkeypatch):
    path = tmp_path / "tiny"
    small_checkpoint(path)
    model = load_tiny(path)
    assert model.blocks[0].mlp.fc1.weight.dtype == torch.int8
    assert model.blocks[0].adaln_proj.linear.weight.dtype == torch.float32
    encoder = nn.Identity()
    monkeypatch.setattr(
        h3_int8, "load", lambda role, source, device: model if role == "unet_name" else encoder
    )

    def condition(state, clip, *args):
        state.set("prompt_embeds", torch.ones(1, 3, 64))
        state.set("text_token_tags", torch.ones(3, dtype=torch.long))
        state.set("negative_embeds", -torch.ones(1, 4, 64))

    for name, func in (
        ("condition", condition),
        ("decode_video", black),
        ("decode_audio", silence),
    ):
        monkeypatch.setattr(h3_int8.components, name, func)
    worker = h3_int8.Worker(
        dict.fromkeys(h3_quant.WEIGHTS, path),
        None,
        CPU,
        resident=True,
        dense="flash",
        qwen="reference",
    )
    trace = tmp_path / "trace"

    def run(folder, seed, mode=None, **kwargs):
        state, clip = synthetic_take(seed)
        return worker.run(
            state, clip, tmp_path / folder, parity=Parity(trace, mode) if mode else None, **kwargs
        )

    first = run("a", 27, "capture")
    assert first["text_attention"] == "FP32 math"
    assert first["text_projection"] == "NVFP4 dequantize to FP32, FP32 mm"
    assert first["packed_calls"]["unet_name"] >= 4 * 30
    assert (tmp_path / "a" / first["video"]).stat().st_size
    assert not first["cache_hits"]
    second = run("b", 28)
    assert set(second["cache_hits"]) == set(h3_quant.WEIGHTS)
    assert not torch.equal(
        load_file(tmp_path / "a" / first["latent"])["video"],
        load_file(tmp_path / "b" / second["latent"])["video"],
    )
    steps = []
    with pytest.raises(InterruptedError, match="sample 3"):
        run(
            "cancelled",
            28,
            progress=lambda stage, i: steps.append(i) if i else None,
            cancelled=lambda: len(steps) == 2,
        )
    assert steps == [1, 2] and not worker.models
    for mode in ("compare", "replay", "denoiser", "decode"):
        result = run(mode, 27, mode)["parity"]
        assert all(m["relative_l2"] == 0 for m in result["metrics"].values())
        assert result["verified_draws"] == (mode in ("compare", "denoiser"))
    assert (tmp_path / "decode/manifest.json").exists()


def test_models_wait_in_system_memory_between_takes(tmp_path, monkeypatch):
    path = tmp_path / "tiny"
    small_checkpoint(path)
    reads = []

    def load(role, source, device):
        reads.append(role)
        return load_tiny(path) if role == "unet_name" else nn.Linear(2, 2)

    monkeypatch.setattr(h3_int8, "load", load)

    def condition(state, *args):
        state.set("prompt_embeds", torch.ones(1, 3, 64))
        state.set("text_token_tags", torch.ones(3, dtype=torch.long))
        state.set("negative_embeds", -torch.ones(1, 4, 64))

    for name, func in (
        ("condition", condition),
        ("decode_video", black),
        ("decode_audio", silence),
    ):
        monkeypatch.setattr(h3_int8.components, name, func)
    files = dict.fromkeys(h3_quant.WEIGHTS, path)

    def run(worker, folder):
        clip = worker.run(*synthetic_take(27), tmp_path / folder)
        assert not worker.models  # Nothing stays on the card between stages.
        return clip, load_file(tmp_path / folder / clip["latent"])["video"]

    worker = h3_int8.Worker(files, None, CPU, resident=False, dense="flash", qwen="reference")
    first, picture = run(worker, "first")
    again, repeat = run(worker, "again")
    assert sorted(reads) == sorted(h3_quant.WEIGHTS) and not first["cache_hits"]
    assert set(again["cache_hits"]) == set(h3_quant.WEIGHTS)
    assert torch.equal(picture, repeat)

    # A machine without room reads the files again and still finishes.
    monkeypatch.setattr(h3_int8.host, "room", lambda: h3_int8.host.RESERVE)
    small = h3_int8.Worker(files, None, CPU, resident=False, dense="flash", qwen="reference")
    run(small, "small")
    clip, same = run(small, "small-again")
    assert not clip["cache_hits"] and not small.copies
    assert torch.equal(picture, same)


def test_trace_is_bound_to_source(tmp_path):
    t = tmp_path / "private"
    h3_int8.bound_trace(t, "capture", "job", "revision", "flashinfer").finish()
    for mode, job, revision, dense in (
        ("compare", "other", "revision", "flashinfer"),
        ("decode", "job", "another", "flashinfer"),
        ("denoiser", "job", "revision", "flash"),
        ("denoiser", "job", "revision", "flashinfer"),
    ):
        with pytest.raises(ValueError):
            h3_int8.bound_trace(t, mode, job, revision, dense)
    h3_int8.bound_trace(t, "compare", "job", "revision", "flashinfer").finish()


@pytest.mark.skipif(not torch.cuda.is_available(), reason="Requires a dedicated Blackwell card")
@torch.inference_mode()
def test_prebuilt_blackwell_kernels():
    """No checkpoints or private files. Test both Sol passes and a ragged tail at real size."""
    import comfy_kitchen as ck
    from torch.nn.attention import SDPBackend, sdpa_kernel

    info = h3_int8.hardware()
    print(info)
    device = torch.device("cuda")
    n = 51405
    torch.manual_seed(17)
    assert ck.int8_attention_is_available(device) and ck.sol_attn_is_available(device)

    def packed(rows, cols):
        return h3_quant.Packed(
            CONVROT,
            torch.randint(-10, 11, (rows, cols), device=device, dtype=torch.int8),
            torch.full((rows, 1), 0.002, device=device),
            None,
            None,
        )

    attn = nn.Module()
    attn.qkv_proj = packed(21504, 5376)
    attn.q_norm = nn.RMSNorm(128, eps=1e-5, device=device, dtype=torch.bfloat16)
    attn.k_norm = nn.RMSNorm(128, eps=1e-5, device=device, dtype=torch.bfloat16)
    attn.requires_grad_(False)
    h = torch.randn(n, 5376, device=device, dtype=torch.bfloat16)
    rope = torch.randn(n, 1, 48, device=device)
    table = rope.cos().bfloat16(), rope.sin().bfloat16()
    reference = Attention(guidance(), "flashinfer", 56, 195, 1005, table)
    split = Attention(dict(guidance(), attention_head_chunks=8), "flashinfer", 56, 195, 1005, table)
    with sdpa_kernel([SDPBackend.FLASH_ATTENTION]):
        for sparse, guided in ((False, True), (True, False), (True, True)):
            out, *sides = reference(attn, h, 0, sparse, guided)
            assert out.shape == (1, 56, n, 128) and torch.isfinite(out).all()
            actual, *grouped = split(attn, h, 0, sparse, guided)
            assert torch.equal(out, actual)
            assert all(
                b is None if a is None else torch.equal(a, b)
                for a, b in zip(sides, grouped, strict=True)
            )
            del out, sides, actual, grouped
    # The grouped path shares a single projection per block across all groups.
    assert attn.qkv_proj.calls == 5 + 2 * ((n + 4095) // 4096)
    assert torch.isfinite(
        packed(5376, 14336)(packed(28672, 5376)(h[:4096]), input_act="swiglu")
    ).all()
    q = torch.randn(1, 32, 1797, 64, device=device, dtype=torch.float16)
    assert torch.isfinite(ck.int8_attention(q, q, q)).all()
    packed_fp4 = torch.full((128, 32), 0x22, device=device, dtype=torch.uint8)
    block = torch.ones((128, 4), device=device).to(torch.float8_e4m3fn)
    unpack = kernel("dequantize_nvfp4", device)
    assert unpack(packed_fp4, torch.ones(1, device=device), block, torch.float32).eq(1).all()
    # Match a ragged prompt against the same quantized operands unpacked
    # independently. Non-unit scales and nonuniform nibbles catch layout errors.
    x = torch.randn(1, 145, 128, device=device)
    scale = torch.tensor(0.002, device=device)
    pack = kernel("quantize_nvfp4", device)
    weight, blocks = pack(torch.randn(256, 128, device=device, dtype=torch.bfloat16), scale)
    layer = h3_quant.Packed(NVFP4, weight, blocks, scale, None)
    layer.set_projection("nvfp4")
    out = layer(x)
    activation = x[0].bfloat16()
    sx = activation.abs().amax().float() / (6 * 448)
    qx, bx = pack(activation, sx, pad_16x=True)
    expected = nn.functional.linear(
        unpack(qx, sx, bx, torch.bfloat16)[:145], unpack(weight, scale, blocks, torch.bfloat16)
    )
    assert out.shape == (1, 145, 256)
    assert (out[0] - expected.float()).norm() < 0.012 * expected.float().norm()
    assert layer(torch.zeros_like(x)).eq(0).all()
    torch.cuda.synchronize()


@torch.inference_mode()
def test_sol_pool_is_per_take_and_per_block(monkeypatch):
    import comfy_kitchen as ck

    hidden = torch.randn(71, 256, dtype=torch.bfloat16)
    rope = torch.ones(71, 1, 48, dtype=torch.bfloat16), torch.zeros(71, 1, 48, dtype=torch.bfloat16)
    attn = Singularity(**DIMS).requires_grad_(False).blocks[0].attn
    seen = []

    def producer(chunks, n, heads, table, weights, **kw):
        assert kw["sink_blocks"] == [0, 1] and kw["sink_q"] == [0, 1] and kw["token_aug"] == 256
        assert kw["tau"] == 1.3 and n == 71 and heads == 2 and table.shape == (1, n, 1, 48, 2, 2)
        seen.append(None if kw["kmean"] is None else kw["kmean"].item())
        assert sum(len(c) for c in chunks()) == n
        return hidden.view(1, n, heads, 128), torch.tensor(len(seen)), torch.tensor(1)

    monkeypatch.setattr(ck, "sol_attn_is_available", lambda _: True)
    monkeypatch.setattr(ck, "sol_attn_chunked", producer)
    for _ in range(2):
        attention = Attention(guidance(), "flash", 2, 3, 5, rope)
        for idx in [0, 1, 0]:
            out, q, k, v = attention(attn, hidden, idx, True, idx == 0)
            assert out.shape == (1, 2, 71, 128)
            assert (q is None and k is None and v is None) == (idx == 1)
    assert seen == [None, None, 1, None, None, 4]


@torch.inference_mode()
def test_head_groups_preserve_order_and_sol_history(monkeypatch):
    import comfy_kitchen as ck

    heads, n = 5, 71
    attn = Singularity(**dict(DIMS, heads=heads)).requires_grad_(False).blocks[0].attn
    hidden = torch.randn(n, 256, dtype=torch.bfloat16)
    rope = torch.ones(n, 1, 48, dtype=torch.bfloat16), torch.zeros(n, 1, 48, dtype=torch.bfloat16)
    seen = []

    def producer(chunks, tokens, width, table, weights, **kw):
        assert tokens == n and table.shape[1] == n
        q, k, v = torch.cat(list(chunks())).view(n, 3, width, 128).unbind(1)
        mean, scale = k.float().mean(0), v.float().abs().amax(0)
        seen.append(width)
        if kw["kmean"] is not None:
            assert torch.equal(kw["kmean"], mean)
            assert torch.equal(kw["vscale"], scale)
        return (q + k - v).unsqueeze(0), mean, scale

    monkeypatch.setattr(ck, "sol_attn_is_available", lambda _: True)
    monkeypatch.setattr(ck, "sol_attn_chunked", producer)
    reference = Attention(guidance(), "flash", heads, 3, 5, rope)
    policy = dict(guidance(), attention_head_chunks=2)
    split = Attention(policy, "flash", heads, 3, 5, rope)
    for sparse, guided in ((False, True), (True, True), (True, False)):
        expected = reference(attn, hidden, 0, sparse, guided)
        actual = split(attn, hidden, 0, sparse, guided)
        for a, b in zip(actual, expected, strict=True):
            if b is None:
                assert a is None
            else:
                assert torch.equal(a, b)
    assert seen == [5, 3, 2] * 2
    with pytest.raises(ValueError, match="group"):
        Attention(dict(policy, attention_head_chunks=6), "flash", heads, 3, 5, rope)


def test_solar_awq_scales_are_applied_to_the_right_axis(tmp_path):
    table = torch.randint(-120, 120, (128, 64), dtype=torch.int8)
    rows = torch.arange(1, 129, dtype=torch.float32)[:, None] / 128
    pre = torch.linspace(0.3, 2, 64, dtype=torch.bfloat16)
    scale = torch.tensor(0.125)
    packed, blocks = kernel("quantize_nvfp4", CPU)(torch.randn(128, 64), scale.reshape(1))
    path = tmp_path / "awq.safetensors"
    save_file(
        {
            "0.weight": table,
            "0.weight_scale": rows,
            "0.comfy_quant": metadata(EMBEDDING),
            "1.o_proj.weight": packed,
            "1.o_proj.weight_scale": blocks,
            "1.o_proj.weight_scale_2": scale,
            "1.o_proj.pre_quant_scale": pre,
            "1.o_proj.comfy_quant": metadata(dict(NVFP4, full_precision_matrix_mult=True)),
        },
        path,
    )
    with torch.device("meta"):
        model = nn.Sequential(nn.Embedding(128, 64), nn.Module())
        model[1].o_proj = nn.Linear(64, 128, bias=False)
    with safe_open(path, framework="pt") as source:
        install(model, source, CPU, awq=True)
    ids = torch.tensor([[3, 10, 3]])
    values = (table[ids].float() * rows[ids]).bfloat16().float()
    torch.testing.assert_close(model[0](ids), values)
    unpacked = kernel("dequantize_nvfp4", CPU)(packed, scale.reshape(1), blocks, torch.float32)
    torch.testing.assert_close(model[1].o_proj(values), (values * pre) @ unpacked.T)


def test_solar_blocks_and_shared_timeline():
    from pod.render.solar_quant import MiniMaxH3VideoReference, presentation

    guide = torch.zeros(25, 32, 32, 3, dtype=torch.uint8)
    guide[12:] = 255
    first = guide[:1].expand(13, -1, -1, -1)
    blocks, times = presentation([guide, first])
    assert blocks.shape == (12, 1536)
    assert times == [[0.25, 1.0], [0.25]]
    assert blocks[0, :256].eq(-1).all() and blocks[0, 256:512].eq(1).all()
    state, clip = synthetic_take(39)
    state.set("num_frames", 22)
    state.set("condition_latents", [torch.zeros(1, 24, 7, 2, 2), torch.zeros(1, 24, 1, 2, 2)])
    state.set(
        "normalized_references",
        [MiniMaxH3VideoReference(frames=v, fps=24.0) for v in (guide[:22], first)],
    )
    state.set("prompt_embeds", torch.randn(1, 7, 64))
    state.set("text_token_tags", torch.ones(7, dtype=torch.long))
    pipe = h3_int8.MiniMaxH3ModularPipeline()
    pipe.scheduler = h3_int8.MiniMaxH3Scheduler(shift=12)
    pipe.audio_scheduler = h3_int8.MiniMaxH3Scheduler(shift=3)
    pipe.transformer_ref = Singularity(**DIMS)
    for p in pipe.transformer_ref.modules():
        if hasattr(p, "adaln_proj"):
            p.adaln_proj.float()
    pipe.transformer_ref.adaln_t_table.zero_()
    pipe.transformer_ref.rope.inv_freq.zero_()
    with torch.inference_mode():
        h3_int8.sample(
            pipe,
            state,
            clip["seed"],
            4,
            guidance(),
            sampler="lcm",
            scheduler="solar",
            solar_silence=torch.zeros(1, 32, 2, 280),
        )
    pos = state.position_ids[state.video_indices]
    assert torch.equal(pos[:7], pos[8:]) and torch.equal(pos[0], pos[7])
    assert torch.isfinite(state.latents).all()
