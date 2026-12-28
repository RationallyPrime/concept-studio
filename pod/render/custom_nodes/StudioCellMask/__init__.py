"""Convert a cell-aligned rectangle to the H3 temporal groups touched by [lo, hi)."""

import torch


class StudioCellMask:
    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "samples": ("LATENT",),
                **{k: ("INT", {"min": 0, "max": 4096}) for k in ("x", "y", "w", "h", "lo", "hi")},
            }
        }

    RETURN_TYPES = ("LATENT",)
    FUNCTION = "mask"
    CATEGORY = "Studio"

    def mask(self, samples, x, y, w, h, lo, hi):
        _, _, t, a, b = samples["samples"].shape
        if x + w > b * 16 or y + h > a * 16 or any(v % 32 for v in (x, y, w, h)):
            raise ValueError("Use whole H3 cells inside the source.")
        mask = torch.zeros(t, 1, a, b)
        for i in range(t):
            first = 17 * (i // 5) + (0, 1, 5, 9, 13)[i % 5]
            last = first + (1 if i % 5 == 0 else 4)
            if first < hi and last > lo:
                mask[i, 0, y // 16 : (y + h) // 16, x // 16 : (x + w) // 16] = 1
        return (dict(samples, noise_mask=mask),)


NODE_CLASS_MAPPINGS = {"StudioCellMask": StudioCellMask}
