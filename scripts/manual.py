"""Check the release manual against the app and assemble the offline Help pages."""

import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANUAL = ROOT / "app/docs/manual"
# The existing preview suite exports these screens at several sizes and appearances.
PREVIEWS = {
    "welcome": "production-launcher-light-canvas",
    "new-scene": "production-new-scene-light-sheet",
    "compute": "compute-light-default",
    "review": "production-training-light-default",
}


def normalized(text):
    return text.strip().rstrip(".…").replace("’", "'").casefold()


def labels(source):
    # SwiftUI's English controls are mostly inline literals. Exclude comments and test fixtures.
    result = set()
    for file in source.rglob("*.swift"):
        for line in file.read_text().splitlines():
            if line.lstrip().startswith("//"):
                continue
            for value in re.findall(r'"([^"\n]+)"', line):
                if r"\(Int(" in value:
                    result.add(normalized(re.sub(r"\\\(Int\([^)]+\)\)", "#", value)))
                result.add(normalized(value))
                if " · " in value:
                    result.add(normalized(value.partition(" · ")[0]))
                if r"\(" in value:
                    result.add(normalized(value.partition(r"\(")[0].rstrip(" (")))
    return result


def check_labels(text, source):
    words = labels(source)
    chapters = {normalized(name) for name in re.findall(r"^## (.+)$", text, re.M)}
    missing = []
    for number, line in enumerate(text.splitlines(), 1):
        if line == "## Glossary":
            break
        if re.match(r"^\*\*[IVX]+  /  ", line):
            continue
        for phrase in re.findall(r"\*\*([^*]+)\*\*", line):
            for name in phrase.split(" → "):
                key = normalized(name)
                if (
                    key not in words
                    and key not in chapters
                    and re.sub(r"\d+", "#", key) not in words
                ):
                    missing.append(f"Manual.md:{number}: unknown control {name!r}")
    if missing:
        raise SystemExit("\n".join(missing))


def figures(text):
    names = re.findall(r"^!\[.*?\]\(Images/([a-z0-9-]+)\.png\)$", text, re.M)
    if len(names) != 18 or len(set(names)) != len(names):
        raise SystemExit(
            "Expected 18 different manual figures. Check the Markdown image references."
        )
    return names


def assemble(text, screens, target):
    images = target / "Images"
    images.mkdir(parents=True, exist_ok=True)
    shutil.make_archive(str(target / "City Lights"), "zip", root_dir=screens, base_dir="City Lights")
    for name in figures(text):
        source = screens / (PREVIEWS.get(name, name) + ".png")
        shutil.copyfile(source, images / (name + ".png"))
    resources = ROOT / "app/Sources/ConceptStudio/Resources"
    for portrait in ("window.jpg", "rooftop.jpg", "studio.jpg"):
        shutil.copyfile(resources / "Demo/images" / portrait, target / portrait)
    version = (resources / "Version.txt").read_text().strip()
    body = subprocess.run(
        [
            "pandoc",
            "--from=markdown-smart-implicit_figures",
            "--to=html5",
            "--wrap=none",
            "--fail-if-warnings",
        ],
        input=text,
        text=True,
        check=True,
        stdout=subprocess.PIPE,
    ).stdout
    body = re.sub(r'<img src="(Images/[^"]+)"[^>]*>', r'<a href="\1">\g<0></a>', body)
    page = (MANUAL / "page.html").read_text().replace("@VERSION@", version).replace("@BODY@", body)
    anchors = set(re.findall(r'id="([^"]+)"', page))
    missing = set(re.findall(r'href="#([^"]+)"', page)) - anchors
    if missing:
        raise SystemExit(f"Broken manual links: {sorted(missing)}")
    (target / "index.html").write_text(page)


if __name__ == "__main__":
    markdown = (MANUAL / "Manual.md").read_text()
    check_labels(markdown, ROOT / "app/Sources")
    if len(sys.argv) > 1:
        assemble(markdown, Path(sys.argv[1]), Path(sys.argv[2]))
