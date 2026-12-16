"""Compare rendered pixels, ignoring PNG metadata. Differences need a human, not an automatic veto."""

import base64
import io
import sys
from html import escape
from pathlib import Path

from PIL import Image, ImageChops


def panel(label, image):
    data = io.BytesIO()
    image.save(data, format="PNG")
    encoded = base64.b64encode(data.getvalue()).decode()
    return f'<figure><figcaption>{label}</figcaption><img alt="{label}" src="data:image/png;base64,{encoded}"></figure>'


def compare(previous, current, report):
    sections = []
    for path in sorted(current.glob("*.png")):
        before = previous / path.name
        with Image.open(path) as image:
            new = image.convert("RGB")
        if not before.exists():
            sections.append(f"<h2>{escape(path.name)} · new</h2>")
            continue
        with Image.open(before) as image:
            old = image.convert("RGB")
        if old.size == new.size:
            diff = ImageChops.difference(old, new)
            if not diff.getbbox():
                continue
            change = panel("Pixel difference", diff)
        else:
            change = f"<p>Size changed from {old.size} to {new.size}</p>"
        sections.append(
            f"<h2>{escape(path.name)}</h2>"
            + panel("Last release", old)
            + panel("Candidate", new)
            + change
        )
    for path in sorted(previous.glob("*.png")):
        if not (current / path.name).exists():
            sections.append(f"<h2>{escape(path.name)} · removed</h2>")
    summary = (
        f"{len(sections)} figures to review."
        if previous.is_dir()
        else "The previous release has no manual figures."
    )
    report.write_text(
        '<!doctype html><html lang="en"><title>Manual review</title><style>body{font:16px system-ui;margin:3%}'
        "figure{display:inline-block;width:31%;margin:1%;vertical-align:top}img{width:100%;cursor:zoom-in}"
        "figure:has(img:focus){width:98%}</style><h1>Manual review</h1><p>"
        + summary
        + "</p>"
        + "".join(sections)
        + '<script>document.querySelectorAll("img").forEach(i=>i.tabIndex=0)</script></html>'
    )
    print(f"{summary} {report}")


if __name__ == "__main__":
    compare(*map(Path, sys.argv[1:]))
