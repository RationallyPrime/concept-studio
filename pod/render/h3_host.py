"""Keep a model in system memory while another one uses the GPU.

The 5090 cannot hold Qwen and the DiT together. Reading them from disk again cost about 26 seconds a take.
"""

import weakref
from pathlib import Path

import torch
from torch import nn

ALIGN = 512  # The CUDA allocator's own alignment, which the packed kernels already rely on.
RESERVE = 12 << 30  # Decoded frames, the movie and the process itself.


def room():
    """Bytes of system memory this container can still use, or None off Linux."""
    limits = []
    try:
        rows = dict(line.split(":") for line in Path("/proc/meminfo").read_text().splitlines())
        limits.append(int(rows["MemAvailable"].split()[0]) * 1024)
    except (OSError, KeyError):
        return None
    for root, most, used in (
        ("/sys/fs/cgroup", "memory.max", "memory.current"),
        ("/sys/fs/cgroup/memory", "memory.limit_in_bytes", "memory.usage_in_bytes"),
    ):
        try:
            limit = int((Path(root) / most).read_text())
            stat = dict(r.split() for r in (Path(root) / "memory.stat").read_text().splitlines())
            # The model files' page cache counts as used, but the kernel gives it back.
            cache = int(stat["active_file"]) + int(stat["inactive_file"])
            limits.append(limit - int((Path(root) / used).read_text()) + cache)
        except (OSError, KeyError, ValueError):
            continue  # Another cgroup version, or "max".
    return min(limits)


def _slots(model):
    for module in model.modules():
        for table in (module._parameters, module._buffers):
            for name, tensor in table.items():
                if tensor is not None:
                    yield table, name, tensor


def size(model):
    return sum(-(-t.nbytes // ALIGN) * ALIGN for _, _, t in _slots(model))


class Block:
    """Locked system memory. Locking takes about 0.4 seconds a GiB, so do it while the files are read."""

    def __init__(self, nbytes):
        self.data = torch.empty(nbytes, dtype=torch.uint8)
        self.pinned = False
        if torch.cuda.is_available() and nbytes:
            # pin_memory() rounds up to a power of two. Registering keeps the exact size.
            runtime, pointer = torch.cuda.cudart(), self.data.data_ptr()
            self.pinned = int(runtime.cudaHostRegister(pointer, nbytes, 0)) == 0
            if self.pinned:
                weakref.finalize(self, runtime.cudaHostUnregister, pointer)


class HostCopy:
    """One model's finished weights in a single block, so they return to the GPU in one transfer."""

    def __init__(self, model, reserved=None):
        self.model = model
        nbytes = size(model)
        if reserved is None or reserved.data.nbytes < nbytes:
            reserved = Block(nbytes)
        self.reserved = reserved
        self.pinned = reserved.pinned
        self.block = reserved.data[:nbytes]
        self.slots = []
        offset = 0
        for table, name, tensor in _slots(model):
            self.slots.append(
                (table, name, tensor.dtype, tensor.shape, offset, isinstance(tensor, nn.Parameter))
            )
            self._view(self.block, self.slots[-1]).copy_(tensor)
            offset += -(-tensor.nbytes // ALIGN) * ALIGN
        self.leave()

    @staticmethod
    def _view(block, slot):
        _, _, dtype, shape, offset, _ = slot
        return block[offset : offset + shape.numel() * dtype.itemsize].view(dtype).view(shape)

    def _point(self, block):
        for slot in self.slots:
            table, name, *_, parameter = slot
            value = self._view(block, slot)
            table[name] = nn.Parameter(value, requires_grad=False) if parameter else value

    def enter(self, device):
        self._point(self.block.to(device))
        return self.model

    def leave(self):
        """Nothing changes the weights during a take, so there is nothing to copy back."""
        self._point(self.block)
