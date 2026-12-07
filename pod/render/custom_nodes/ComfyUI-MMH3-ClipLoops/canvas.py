"""Canvas sizes on H3's 32-pixel grid.

H3 takes widths and heights in multiples of 32: the video VAE downsamples 16x and the transformer patches 2x2 in
latent space (comfy/ldm/minimax/model.py patch_size (1, 2, 2)), so 32 is the real grid, not a convention.
`grid_canvas` turns a shape and a megapixel count into a size on that grid. The other helpers keep an existing canvas
exactly in shape when it is halved for a draft or latent-upscaled.
"""

import math

GRID = 32


def grid_unit(width, height):
    """The smallest grid size with exactly this shape: 9:16 gives (288, 512)."""
    w, h = max(1, round(width / GRID)), max(1, round(height / GRID))
    common = math.gcd(w, h)
    return w // common * GRID, h // common * GRID


def exact_size(width, height, megapixels, tolerance=None):
    """The size of exactly this shape on the grid whose area is nearest `megapixels` (nearest by ratio, ties to the
    smaller). With `tolerance`, a natural-log bound on the area ratio, None when the nearest exact size is further off."""
    unit_w, unit_h = grid_unit(width, height)
    target = megapixels * 1e6 / (unit_w * unit_h)
    low = max(1, math.floor(math.sqrt(target)))
    multiple = min((low, low + 1), key=lambda n: (abs(math.log(n * n / target)), n))
    if tolerance is not None and abs(math.log(multiple * multiple / target)) > tolerance:
        return None
    return unit_w * multiple, unit_h * multiple


def grid_canvas(width, height, megapixels):
    """The canvas for a shape at a megapixel count: the long side from the area (long = sqrt(MP * 1e6 * long/short)),
    rounded to the nearest multiple of 32, then the short side from the rounded long side, also rounded to 32. 1 MP at
    9:16 gives 768x1344, not 864x1536. `width` and `height` only give the shape; 9:16 may be passed as (9, 16)."""
    long, short = max(width, height), min(width, height)
    long_side = max(
        GRID, math.floor(math.sqrt(megapixels * 1e6 * long / short) / GRID + 0.5) * GRID
    )
    short_side = max(GRID, math.floor(long_side * short / long / GRID + 0.5) * GRID)
    return (long_side, short_side) if width >= height else (short_side, long_side)


def exact_scale(width, height, scale, tolerance=0.15):
    """A latent-upscale multiplier near `scale` that takes this canvas to a larger size of exactly the same shape, as
    576x1024 x1.4 becomes x1.5 (864x1536). It rounds down where it can, so a request never grows by more than
    `tolerance` (natural log of the linear ratio); `scale` itself when no exact size is that close."""
    unit_w, unit_h = grid_unit(width, height)
    if width % unit_w or height % unit_h:
        return scale
    multiple = width // unit_w
    wanted = multiple * scale
    for n in (math.floor(wanted), math.ceil(wanted)):
        if n > multiple and abs(math.log(n / wanted)) <= tolerance:
            return n / multiple
    return scale


def draft_canvas(width, height):
    """Half each side for a draft, keeping the shape exact when an exact size is near; otherwise each side halved."""
    exact = exact_size(width, height, width * height / 4e6, tolerance=0.3)
    return exact or tuple(max(256, value // 2 // GRID * GRID) for value in (width, height))
