# /// script
# requires-python = ">=3.11"
# dependencies = ["beautifulsoup4==4.15.0", "weasyprint==70.0"]
# ///
"""Typeset the assembled Guide, retaining its chapter destinations and inline screenshots.

Run with uv run scripts/manual_pdf.py MANUAL_DIR OUTPUT_PDF [RELEASE_DOWNLOAD_URL].
Without the last argument, exercises refer to the offline ZIPs in the same folder.
"""

import logging
import re
import sys
from pathlib import Path
from urllib.parse import unquote

from bs4 import BeautifulSoup
from weasyprint import CSS, HTML

logging.basicConfig(level=logging.WARNING)
src = Path(sys.argv[1]).resolve()
dest = Path(sys.argv[2])
html = BeautifulSoup((src / "index.html").read_text(), "html.parser")
title = html.title.get_text()
studio, version = title.split()[:2]
for tag in html.select("style, header, footer, hr, colgroup"):
    tag.decompose()


def add(name, **kw):
    return html.new_tag(name, **kw)


soup = html.main
cover = add("div", id="cover")
toc = add("div", id="toc")
chaps = []
part = cover
for e in list(soup.find_all(recursive=False)):
    if e.get("id") == "contents":
        part = toc
    if e.name == "p" and re.search(r"· Chapter [0-9]+$", e.get_text()):
        part = add("section", id=f"ch{len(chaps) + 1:02d}")
        chaps.append(part)
        e["class"] = "part"
    if e.get_text(strip=True) == "Contents" and e.name == "p":
        continue
    part.append(e.extract())
soup.clear()
for e in [cover, toc, *chaps]:
    soup.append(e)
tag = add("div", attrs={"class": "edition"})
tag.string = "macOS    /    Version " + version
cover.insert(0, tag)
project = cover.find("p")
project["class"] = "sample"
project.append("   ·   All four checkpoints are listed in chapter 1.")
for a in soup.select('a[href$=".zip"]'):
    name = unquote(a["href"])
    if not (src / name).is_file():
        raise SystemExit(f"Missing practice file: {name}")
    if len(sys.argv) > 3:
        stage = "03-Edit.zip" if name == "City Lights.zip" else name.replace(" ", "-")
        a["href"] = sys.argv[3].rstrip("/") + "/City-Lights-" + stage
    else:
        a.replace_with(a.get_text() + " (" + name + ")")
for a in soup.select("p > a > img"):
    block = a.parent.parent
    a.parent.unwrap()
    caption = block.find_next_sibling()
    assert caption.name == "p" and caption.em
    fig = add("figure")
    block.insert_before(fig)
    # Keep the original screenshots in Help. Frame the controls in the print layout.
    frame = add("div", attrs={"class": Path(a["src"]).stem})
    frame.append(a.extract())
    fig.append(frame)
    block.decompose()
    caption.name = "figcaption"
    fig.append(caption.extract())
# WeasyPrint restarts a list split by a figure even when Pandoc supplies its start.
for steps in soup.select("section ol[start]"):
    steps["style"] = f"counter-reset: list-item {int(steps['start']) - 1}"
for n, li in enumerate(toc.select("li"), 1):
    num = add("span")
    num.string = f"{n:02d}"
    li.insert(0, num)
if [a["href"] for a in toc.select("li a")] != ["#" + part.h2["id"] for part in chaps]:
    raise SystemExit("Contents and chapter headings disagree")
for sec in chaps:
    for p in sec.select("p"):
        if p.strong and p.strong.get_text() == p.get_text():
            p["class"] = "label"
t = f'<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>{title}</title><meta name="author" content="ConceptStudio"></head><body>{soup}</body></html>'
css = Path(__file__).with_suffix(".css").read_text().replace("VERSION_NUMBER", version)
doc = HTML(string=t, base_url=src.as_uri() + "/").render(stylesheets=[CSS(string=css)])
doc.write_pdf(dest, jpeg_quality=96, dpi=360, pdf_tags=True)
print(dest, len(doc.pages), "pages")
