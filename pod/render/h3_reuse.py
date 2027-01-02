"""Reuse the middle of the transformer on some of a 30-step take's later steps."""

import torch

# Every step runs the first and last blocks on its own input. On these steps the blocks in between
# add what they added on the last full step. With fewer than six live blocks at the front, the
# sound no longer follows the full model.
LIVE = 6
STEPS = (12, 13, 15, 16, 18, 19, 21, 22, 24, 25, 27, 28)
ROWS = 8192


class MiddleBlocks:
    """One take's copy, kept in system memory so a long clip needs no more GPU memory."""

    def __init__(self, steps=STEPS, live=LIVE):
        self.steps = frozenset(steps)
        self.live = live
        self.added = None

    def __call__(self, step, x, run, blocks):
        middle = range(self.live, blocks - self.live)
        parts = [slice(a, a + ROWS) for a in range(0, len(x), ROWS)]
        run(range(self.live))
        reused = step in self.steps
        if reused:
            for rows in parts:
                x[rows].add_(self.added[rows].to(x.device, non_blocking=True))
        else:
            if self.added is None:
                self.added = torch.empty(x.shape, dtype=x.dtype, pin_memory=x.is_cuda)
            self.added.copy_(x)
            run(middle)
            for rows in parts:
                self.added[rows] = (x[rows] - self.added[rows].to(x.device)).cpu()
        run(range(middle.stop, blocks))
        return reused
