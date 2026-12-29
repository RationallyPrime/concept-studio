"""Fuse both SolarRenderer adapters into a pruned BF16 Ref2VA release, then round once."""

import hashlib
import json
import re
import tempfile
from contextlib import ExitStack
from pathlib import Path

import torch
from safetensors import safe_open
from safetensors.torch import save_file

from pod.render.h3_quant import CONVROT, NVFP4
from pod.scripts import render_serverless as transport

REVISION = "6a84d2ec7f5a4aa0c4e46f49ca0fc3d166915ec0"
INVENTORY = "fd10f67f8b64d69f7c049dee9bcba2d94fafe1a458a75ad5aea9f0651cf3975b"
TARGET = re.compile(
    r"(token_refiner\.)?blocks\.(\d+)\.(attn\.qkv_proj|attn\.out_proj|mlp\.fc1|mlp\.fc2)\.weight"
)
MODULES = {
    "attn.qkv_proj": ("attn.to_q", "attn.to_k", "attn.to_v"),
    "attn.out_proj": ("attn.to_out.0",),
    "mlp.fc1": ("ff.net.0.proj",),
    "mlp.fc2": ("ff.net.2",),
}


def fuse(weight, match, adapters, used):
    refiner, index, layer = match.groups()
    prefix = "token_refiner.refiner_blocks" if refiner else "transformer_blocks"
    modules = MODULES[layer]
    result = weight.float()
    parts = result.chunk(len(modules), dim=0)
    for rows, module in zip(parts, modules, strict=True):
        base = f"{prefix}.{index}.{module}"
        for adapter in adapters:
            a = adapter.get_tensor(base + ".lora_A.weight").to(weight.device, torch.float32)
            b = adapter.get_tensor(base + ".lora_B.weight").to(weight.device, torch.float32)
            if layer == "mlp.fc1":
                value, gate = b.chunk(2)
                b = torch.cat((gate, value))
            rows.addmm_(b, a, alpha=float(adapter.metadata()["alpha"]) / a.shape[0])
        used.update((base + ".lora_A.weight", base + ".lora_B.weight"))
    return result


def quantize(matrix, kind):
    from comfy_kitchen.tensor.int8 import TensorWiseINT8Layout
    from comfy_kitchen.tensor.nvfp4 import TensorCoreNVFP4Layout

    if not torch.isfinite(matrix).all():
        raise ValueError("Nonfinite merged weight")
    if kind == "int8":
        layout, meta = TensorWiseINT8Layout, CONVROT
        data, params = layout.quantize(
            matrix, per_channel=True, convrot=True, convrot_groupsize=256
        )
    elif kind == "nvfp4":
        layout, meta = TensorCoreNVFP4Layout, NVFP4
        data, params = layout.quantize(matrix.bfloat16())
    else:
        raise ValueError("Unknown precision")
    return {
        **{
            "weight" + suffix: t.cpu().contiguous()
            for suffix, t in layout.state_dict_tensors(data, params).items()
        },
        "comfy_quant": torch.tensor(list(json.dumps(meta).encode()), dtype=torch.uint8),
    }


@torch.no_grad()
def convert(source, adapters, kind):
    if len(adapters) != 2 or any(len(a.keys()) != 624 for a in adapters):
        raise ValueError("Expected both rank-384 SolarRenderer adapters")
    tensors = {}
    used = set()
    for name in sorted(source.keys()):
        match = TARGET.fullmatch(name)
        weight = source.get_tensor(name)
        if not match:
            tensors[name] = weight
            continue
        merged = fuse(weight.cuda(), match, adapters, used)
        if match.group(1):
            tensors[name] = merged.to(weight.dtype).cpu()
        else:
            layer = name.removesuffix("weight")
            for suffix, value in quantize(merged, kind).items():
                tensors[layer + suffix] = value
        del merged
    if (
        any(set(a.keys()) != used for a in adapters)
        or sum(k.endswith(".comfy_quant") for k in tensors) != 200
    ):
        raise ValueError("Incomplete adapter coverage")
    return tensors


def handler(job):
    from pod.render.h3_conditioning import upload

    cache = (
        transport.CACHE / "models--RationallyPrime--h3-solar-fusion-source" / "snapshots" / REVISION
    )
    raw = (cache / "inventory.json").read_bytes()
    if hashlib.sha256(raw).hexdigest() != INVENTORY:
        raise ValueError("Wrong fusion source")
    with ExitStack() as stack, tempfile.TemporaryDirectory() as folder:
        inputs = []
        for item in json.loads(raw):
            file = cache / item["path"]
            transport.verify(file, item["sha256"], item["bytes"])
            inputs.append(stack.enter_context(safe_open(file, framework="pt")))
        for kind, ticket in job["input"]["uploads"].items():
            if kind not in ("int8", "nvfp4"):
                raise ValueError("Invalid conversion request")
            yield {"phase": "merging", "format": kind}
            tensors = convert(inputs[0], inputs[1:], kind)
            target = Path(folder) / f"solar_{kind}.safetensors"
            save_file(tensors, str(target), metadata={"source": REVISION, "format": "pt"})
            del tensors
            with safe_open(target, framework="pt") as check:
                if len(check.keys()) != {"int8": 932, "nvfp4": 1132}[kind]:
                    raise ValueError("Unexpected fused header size")
            yield {"checkpoint": upload(target, ticket), "format": kind}
            target.unlink()


if __name__ == "__main__":
    import runpod

    runpod.serverless.start({"handler": handler, "return_aggregate_stream": False})
