"""The four cockpit files, in their on-disk layouts. No conversion or Hub client."""

import hashlib
import json
from pathlib import Path

import torch
import torch.nn.functional as F
from torch import nn

WEIGHTS = json.loads(Path(__file__).with_name("h3_int8_weights.json").read_text())
MODEL_INPUTS = {
    "weight_dtype": "default",
    "clip_type": "minimax",
    "clip_device": "default",
    **{role: Path(pin["path"]).name for role, pin in WEIGHTS.items()},
}
EMBEDDING = {"format": "int8_tensorwise"}
CONVROT = {**EMBEDDING, "convrot": True, "convrot_groupsize": 256}
NVFP4 = {"format": "nvfp4"}


class Header:
    """Descriptor-only safe_open interface for private, bounded header receipts."""

    def __init__(self, raw):
        self.raw = raw

    def metadata(self):
        return self.raw.get("__metadata__", {})

    def keys(self):
        return self.raw.keys() - {"__metadata__"}

    def get_slice(self, key):
        return self.raw[key]


def check_receipt(role, record):
    pin = WEIGHTS[role]
    header = record["hdr"]
    raw = json.dumps(header, ensure_ascii=False, separators=(",", ":")).encode()
    # safetensors pads this JSON with spaces to the next multiple of eight bytes.
    digest = hashlib.sha256(raw + b" " * (-len(raw) % 8)).hexdigest()
    if (
        digest != record["header"]
        or digest != pin["header_sha256"]
        or record["sha"] != pin["sha256"]
        or record["size"] != pin["bytes"]
        or f"/resolve/{pin['revision']}/" not in record["source"]
        or Path(record["source"]).name != Path(pin["path"]).name
    ):
        raise ValueError(f"{role} header receipt differs from the pin")
    return Header(header)


def check_mount(root, revision, *, worker="combined", check_headers=True):
    """Check the pinned inventory, sizes and blob addresses. Offline probes also read headers."""
    if (
        len(revision) != 40
        or any(c not in "0123456789abcdef" for c in revision)
        or root.name != revision
    ):
        raise ValueError("Expected a snapshot directory named by the exact commit")
    inventory = json.loads((root / "inventory.json").read_bytes())
    if worker == "combined":
        required = WEIGHTS
    elif worker == "encoder":
        required = {"clip_name": WEIGHTS["clip_name"]}
    elif worker == "renderer":
        required = {name: pin for name, pin in WEIGHTS.items() if name != "clip_name"}
    else:
        raise ValueError("Unknown native H3 worker role")
    if len(inventory) != len(required):
        raise ValueError(f"Expected only the pinned {worker} files in inventory.json")
    entries = {item["path"]: item for item in inventory}
    files = {}
    for role, pin in required.items():
        path = root / pin["path"]
        row = entries.get(pin["path"], {})
        blob = path.resolve()
        if (
            row.get("sha256") != pin["sha256"]
            or row.get("bytes") != pin["bytes"]
            or path.stat().st_size != pin["bytes"]
            or (blob.parent.name == "blobs" and blob.name != pin["sha256"])
        ):
            raise ValueError(f"{role} differs from the pinned inventory")
        if check_headers:
            with path.open("rb") as file:
                size = int.from_bytes(file.read(8), "little")
                if (
                    size > 1 << 20
                    or hashlib.sha256(file.read(size)).hexdigest() != pin["header_sha256"]
                ):
                    raise ValueError(f"{role} header differs from the pin")
        files[role] = path
    return files


def kernel(name, device):
    # use_backend() can still select a different backend when a constraint fails.
    # An explicit registry lookup cannot. CPU is only for small reference tests.
    from comfy_kitchen.registry import registry

    return registry.get_implementation(name, backend={"cuda": "cuda", "cpu": "eager"}[device.type])


class Packed(nn.Module):
    def __init__(self, kind, weight, scale, global_scale, bias):
        super().__init__()
        self.register_buffer("weight", weight)
        self.register_buffer("scale", scale)
        self.register_buffer("global_scale", global_scale)
        self.register_buffer("bias", bias)
        self.kind = kind
        self.calls = 0
        self.register_buffer("pre_scale", None)
        if kind == CONVROT:
            self.op = kernel("int8_linear", weight.device)
        elif kind == NVFP4:
            self.set_projection("reference")

    def set_projection(self, mode):
        """Select the Heretic linear kernel once, when the model is loaded."""
        if self.kind != NVFP4 or mode not in ("reference", "bf16", "nvfp4"):
            raise ValueError("Unsupported Qwen projection")
        self.projection = mode
        if mode == "nvfp4":
            self.op = kernel("quantize_nvfp4", self.weight.device)
            self.mm = kernel("scaled_mm_nvfp4", self.weight.device)
        else:
            self.op = kernel("dequantize_nvfp4", self.weight.device)

    def _project(self, x):
        if self.projection == "reference":
            weight = self.op(self.weight, self.global_scale, self.scale, x.dtype)
            return F.linear(x, weight, self.bias)
        a = x.bfloat16()
        bias = self.bias.bfloat16() if self.bias is not None else None
        if self.projection == "bf16":
            weight = self.op(self.weight, self.global_scale, self.scale, a.dtype)
            return F.linear(a, weight, bias).to(x.dtype)

        # Kitchen consumes the on-disk nibbles and swizzled scales directly.
        # Pad the token dimension only. K and N are aligned by _packed_descriptor.
        a = a.reshape(-1, x.shape[-1]).contiguous()
        limit = 6.0 * torch.finfo(torch.float8_e4m3fn).max
        scale = (a.abs().amax().float() / limit).clamp_min_(torch.finfo(torch.float32).tiny)
        packed, blocks = self.op(a, scale, pad_16x=True)
        out = self.mm(
            packed,
            self.weight,
            scale,
            self.global_scale,
            blocks,
            self.scale,
            bias=bias,
            out_dtype=a.dtype,
        )
        return out[: a.shape[0]].reshape(*x.shape[:-1], self.weight.shape[0]).to(x.dtype)

    def forward(
        self,
        x,
        *,
        input_act=None,
        input_act_weight=None,
        input_act_eps=0.0,
        residual=None,
        residual_scale=None,
    ):
        if self.kind == CONVROT:
            result = self.op(
                x,
                self.weight,
                self.scale,
                self.bias,
                x.dtype,
                convrot=True,
                convrot_groupsize=CONVROT["convrot_groupsize"],
                input_act=input_act,
                input_act_weight=input_act_weight,
                input_act_eps=input_act_eps,
                residual=residual,
                residual_scale=residual_scale,
            )
        elif self.kind == NVFP4:
            result = self._project(x if self.pre_scale is None else x * self.pre_scale.to(x.dtype))
        else:
            scale = self.scale if not self.scale.ndim else F.embedding(x, self.scale)
            result = F.embedding(x, self.weight).float().mul_(scale).bfloat16().float()
        self.calls += 1
        return result


def _descriptor(source, name):
    value = source.get_slice(name)
    if isinstance(value, dict):
        return value["dtype"], value["shape"]
    return value.get_dtype(), value.get_shape()


def _packed_descriptor(source, key, module, keys, *, awq=False):
    rows, cols = module.weight.shape
    dtype, shape = _descriptor(source, key)
    extra = {}
    if isinstance(module, nn.Embedding):
        kind = EMBEDDING
        expected = ("I8", [rows, cols])
        extra[key + "_scale"] = ("F32", [rows, 1] if awq else [])
    elif isinstance(module, nn.Linear) and dtype == "I8" and cols % 256 == 0:
        kind = CONVROT
        expected = ("I8", [rows, cols])
        extra[key + "_scale"] = ("F32", [rows, 1])
    elif isinstance(module, nn.Linear) and dtype == "U8" and cols % 64 == rows % 128 == 0:
        kind = NVFP4
        expected = ("U8", [rows, cols // 2])
        extra[key + "_scale"] = ("F8_E4M3", [rows, cols // 16])
        extra[key + "_scale_2"] = ("F32", [] if awq else [1])
        if awq and key.endswith((".o_proj.weight", ".down_proj.weight")):
            extra[key.removesuffix("weight") + "pre_quant_scale"] = ("BF16", [cols])
    else:
        raise ValueError(f"Unsupported packed layout at {key}")
    extra[key.removesuffix("weight") + "comfy_quant"] = ("U8", [len(json.dumps(_tag(kind, awq)))])
    if (dtype, shape) != expected or any(
        name not in keys or _descriptor(source, name) != spec for name, spec in extra.items()
    ):
        raise ValueError(f"Invalid packed shape, scale or format tag for {key}")
    return kind, extra


def _tag(kind, awq):
    return dict(kind, full_precision_matrix_mult=True) if awq and kind == NVFP4 else kind


def install(model, source, device, *, names=None, awq=False):
    """Check every tensor before allocating, then install directly from the mmap."""
    state = model.state_dict()
    names = names or {}
    keys = set(source.keys())
    used = set()
    packed = {}
    for name, target in state.items():
        key = names.get(name, name)
        if key not in keys or key in used:
            raise ValueError(f"Missing or repeated tensor {key}")
        used.add(key)
        path, _, field = name.rpartition(".")
        if field == "weight" and key.removesuffix("weight") + "comfy_quant" in keys:
            module = model.get_submodule(path)
            kind, extra = _packed_descriptor(source, key, module, keys, awq=awq)
            used.update(extra)
            packed[path] = (key, kind)
        else:
            dtype, shape = _descriptor(source, key)
            if tuple(shape) != tuple(target.shape) or dtype not in ("BF16", "F16", "F32"):
                raise ValueError(f"Unexpected dense descriptor for {key}: {dtype}, {shape}")
    if unused := keys - used:
        raise ValueError(f"Unused tensors including {min(unused)}")
    if isinstance(source, Header):
        if device is not None:
            raise ValueError("Headers contain no model weights")
        return model

    def scale(key, blocks=False):
        value = source.get_tensor(key)
        check = value.float()
        if not torch.isfinite(check).all() or check.min() < 0 or (not blocks and check.min() == 0):
            raise ValueError(f"Invalid scale in {key}")
        return value if device is None else value.to(device)

    for key, kind in packed.values():
        tag = source.get_tensor(key.removesuffix("weight") + "comfy_quant")
        if json.loads(bytes(tag.tolist())) != _tag(kind, awq):
            raise ValueError(f"Wrong quantization metadata at {key}")

    if device is None:
        for key, kind in packed.values():
            scale(key + "_scale", kind == NVFP4)
            if kind == NVFP4:
                scale(key + "_scale_2")
        return model

    for path, (key, kind) in packed.items():
        bias = None
        if path + ".bias" in state:
            name = path + ".bias"
            bias = source.get_tensor(names.get(name, name)).to(
                device=device, dtype=state[name].dtype
            )
        module = Packed(
            kind,
            source.get_tensor(key).to(device),
            scale(key + "_scale", kind == NVFP4),
            scale(key + "_scale_2").reshape(1) if kind == NVFP4 else None,
            bias,
        )
        pre = key.removesuffix("weight") + "pre_quant_scale"
        if awq and pre in keys:
            module.pre_scale = source.get_tensor(pre).to(device)
        model.set_submodule(path, module)

    for name, target in state.items():
        path, _, field = name.rpartition(".")
        if path in packed:
            continue
        module = model.get_submodule(path)
        value = source.get_tensor(names.get(name, name)).to(device=device, dtype=target.dtype)
        if field in module._parameters:
            value = nn.Parameter(value, requires_grad=False)
        setattr(module, field, value)
    return model.eval()
