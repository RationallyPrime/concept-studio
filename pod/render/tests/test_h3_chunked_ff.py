"""Compare the streamed feed-forward residual with the original full activation."""

import weakref

import pytest
import torch

from pod.render.native_h3 import Singularity
from pod.render.singularity import _modulation_rows
from pod.render.tests.test_h3_int8 import DIMS, load_tiny, small_checkpoint


def original(block, x, modulation, video_start, shift, scale, gate, chunks):
    audio_start = len(modulation)
    hidden = block.norm2(x)
    hidden[:audio_start].mul_(1 + scale[modulation]).add_(shift[modulation])
    hidden[audio_start:video_start].mul_(1 + scale[5]).add_(shift[5])
    hidden[video_start:].mul_(1 + scale[0]).add_(shift[0])
    if chunks > 1 and len(x) > 4096:
        for part in hidden.chunk(chunks):
            part.copy_(block.feedforward(part))
    else:
        hidden = block.feedforward(hidden)
    x[:audio_start].addcmul_(hidden[:audio_start], gate[modulation])
    x[audio_start:video_start].addcmul_(hidden[audio_start:video_start], gate[5])
    x[video_start:].addcmul_(hidden[video_start:], gate[0])


@pytest.mark.parametrize("rows,chunks", [(4096, 8), (4115, 1), (4115, 2), (4115, 3), (4115, 8)])
@pytest.mark.parametrize("packed", [False, True])
@torch.inference_mode()
def test_chunked_feedforward(tmp_path, rows, chunks, packed):
    if packed:
        path = tmp_path / "tiny"
        small_checkpoint(path)
        block = load_tiny(path).blocks[0]
    else:
        with torch.random.fork_rng():
            torch.manual_seed(37)
            block = Singularity(**DIMS).blocks[0]
    generator = torch.Generator().manual_seed(17)
    x = torch.randn(rows, DIMS["hidden"], dtype=torch.bfloat16, generator=generator)
    shift, scale, gate = torch.randn(3, 12, DIMS["hidden"], dtype=x.dtype, generator=generator)
    # Prefix includes text, vision, picture and audio references. Neither boundary
    # lines up with a chunk, and at eight chunks the prefix itself spans three.
    modulation = torch.tensor([1, 0, 6, 11]).repeat(265)[:1057]
    video_start = 1699
    expected = x.clone()
    original(block, expected, modulation, video_start, shift, scale, gate, chunks)
    _, parts = _modulation_rows(modulation, video_start, rows, chunks)

    activations = []

    def record(module, args, result):
        assert not activations or activations[-1][1]() is None
        activations.append((len(result), weakref.ref(result)))

    block.norm2.register_forward_hook(record)
    block.feedforward_residual(x, shift, scale, gate, parts)
    assert torch.equal(x, expected)
    expected_parts = x.chunk(chunks) if rows > 4096 else [x]
    assert [size for size, _ in activations] == [len(part) for part in expected_parts]
    assert activations[-1][1]() is None
