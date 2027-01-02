"""Check the release manual against the app and assemble the offline Help pages."""

import html
import json
import re
import shutil
import struct
import subprocess
import sys
import zipfile
from pathlib import Path
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[1]
MANUAL = ROOT / "app/docs/manual"
GLOSSARY = ROOT / "app/Sources/ConceptStudio/Resources/Glossary"
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
# Existing TargetConcept titles intentionally share lowercase names with general entries.
SHARED_CATALOG_NAMES = {
    "motion": {"motion", "concept-type-motion"},
    "style": {"style", "concept-type-style"},
}
# The existing preview suite exports these screens at several sizes and appearances.
PREVIEWS = {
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


def glossary_headwords(text):
    """Return (line_number, headword) pairs from the manual's Glossary chapter."""
    in_glossary = False
    headwords = []
    seen = {}
    errors = []
    for number, line in enumerate(text.splitlines(), 1):
        if line == "## Glossary":
            in_glossary = True
            continue
        if not in_glossary:
            continue
        if line == "---" or line == "[Contents](#contents)" or line.startswith("## "):
            break
        match = re.match(r"^\*\*([^*]+)\*\*\s+\S", line)
        if not match:
            continue
        term = match.group(1).strip()
        key = term.casefold()
        if key in seen:
            errors.append(
                f"Manual.md:{number}: duplicate glossary headword {term!r} (first at line {seen[key]})"
            )
        else:
            seen[key] = number
            headwords.append((number, term))
    if not in_glossary:
        raise SystemExit("Manual.md is missing a '## Glossary' section.")
    if not headwords:
        raise SystemExit("Manual.md '## Glossary' contains no headwords.")
    if errors:
        raise SystemExit("\n".join(errors))
    return headwords


def load_glossary_catalog(glossary_dir=GLOSSARY):
    """Load the bundled in-app glossary catalogs and validate single-owner resolution."""
    supplied = json.loads((glossary_dir / "concept-studio-glossary.json").read_text())
    operations = json.loads((glossary_dir / "conceptstudio-operations.json").read_text())
    entries = supplied["entries"] + operations
    ids = set()
    owners = {}
    errors = []
    for entry in entries:
        entry_id = entry["id"]
        if entry_id in ids:
            errors.append(f"Duplicate glossary entry id: {entry_id!r}")
        ids.add(entry_id)
        if not entry.get("plain_language", "").strip():
            errors.append(f"Glossary entry {entry_id!r} has an empty plain_language definition.")
        if not entry.get("good_stuff", "").strip():
            errors.append(f"Glossary entry {entry_id!r} has an empty good_stuff definition.")
        for name in [entry["term"], *entry.get("aliases", [])]:
            key = name.strip().casefold()
            if not key:
                errors.append(f"Glossary entry {entry_id!r} has an empty term or alias.")
                continue
            owners.setdefault(key, [])
            if entry_id not in owners[key]:
                owners[key].append(entry_id)
    for key, entry_ids in sorted(owners.items()):
        if len(entry_ids) > 1 and set(entry_ids) != SHARED_CATALOG_NAMES.get(key):
            errors.append(f"Glossary name {key!r} has multiple owners: {entry_ids}")
    if errors:
        raise SystemExit("\n".join(errors))
    return owners


def check_glossary(text, glossary_dir=GLOSSARY):
    """Verify every Manual.md glossary headword resolves unambiguously in the live catalog."""
    headwords = glossary_headwords(text)
    owners = load_glossary_catalog(glossary_dir)
    errors = []
    for number, term in headwords:
        matches = owners.get(term.casefold(), [])
        if not matches:
            errors.append(
                f"Manual.md:{number}: glossary term {term!r} is missing from the app catalog"
            )
        elif len(matches) > 1:
            errors.append(
                f"Manual.md:{number}: glossary term {term!r} resolves ambiguously to {matches}"
            )
    if errors:
        raise SystemExit("\n".join(errors))
    return [term for _, term in headwords]


def figures(text):
    """Validate every Markdown illustration reference in the manual without hard-coding a count."""
    names = []
    seen = {}
    errors = []
    in_code_block = False
    for number, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if stripped.startswith("```"):
            in_code_block = not in_code_block
            continue
        if in_code_block:
            continue
        matches = list(re.finditer(r"!\[([^\]]*)\]\(([^)]+)\)", line))
        if not matches:
            continue
        for match in matches:
            alt, target = match.group(1).strip(), match.group(2).strip()
            if stripped != match.group(0):
                errors.append(
                    f"Manual.md:{number}: illustration {target!r} must be on its own line"
                )
            path_match = re.fullmatch(r"Images/([a-z0-9-]+)\.png", target)
            if not path_match:
                errors.append(
                    f"Manual.md:{number}: illustration {target!r} must match Images/<slug>.png"
                )
                continue
            if len(alt) < 8:
                errors.append(
                    f"Manual.md:{number}: illustration {target!r} needs descriptive alt text"
                )
            slug = path_match.group(1)
            if slug in seen:
                errors.append(
                    f"Manual.md:{number}: duplicate manual figure {slug!r} (first at line {seen[slug]})"
                )
            else:
                seen[slug] = number
                names.append(slug)
    if errors:
        raise SystemExit("\n".join(errors))
    if not names:
        raise SystemExit("Manual.md contains no valid manual figures.")
    return names


def read_png_size(path):
    """Return (width, height) from a PNG file's IHDR chunk, or None if invalid."""
    try:
        header = path.read_bytes()[:24]
    except OSError:
        return None
    if len(header) < 24 or header[:8] != PNG_SIGNATURE or header[12:16] != b"IHDR":
        return None
    width, height = struct.unpack(">II", header[16:24])
    return (width, height) if width > 0 and height > 0 else None


def validate_screens(names, screens):
    """Ensure every referenced manual figure maps to a readable, non-empty PNG capture."""
    resolved = {}
    errors = []
    for name in names:
        source = screens / (PREVIEWS.get(name, name) + ".png")
        if not source.is_file():
            errors.append(f"Missing screen capture for figure {name!r}: {source}")
            continue
        if read_png_size(source) is None:
            errors.append(f"Invalid PNG capture for figure {name!r}: {source}")
            continue
        resolved[name] = source
    if errors:
        raise SystemExit("\n".join(errors))
    return resolved


def check_built_html(page, target, text):
    """Check internal anchors, local asset files, figure coverage and glossary sync in built HTML."""
    anchors = set(re.findall(r'id="([^"]+)"', page))
    missing_anchors = sorted(set(re.findall(r'href="#([^"]+)"', page)) - anchors)
    if missing_anchors:
        raise SystemExit(f"Broken manual links: {missing_anchors}")

    errors = []
    for attr in ("href", "src"):
        for raw_ref in re.findall(rf'{attr}="([^"]+)"', page):
            if raw_ref.startswith(("#", "http://", "https://", "mailto:", "data:")):
                continue
            asset_path = target / unquote(raw_ref.split("#", 1)[0])
            if not asset_path.is_file() or asset_path.stat().st_size == 0:
                errors.append(f"Built manual references missing or empty file: {raw_ref!r}")

    expected_figures = figures(text)
    html_images = re.findall(r'<img src="Images/([a-z0-9-]+)\.png"', page)
    if html_images != expected_figures:
        errors.append(
            f"Built HTML figures {html_images} do not match Manual.md figures {expected_figures}"
        )
    images_dir = target / "Images"
    actual_pngs = sorted(p.stem for p in images_dir.glob("*.png")) if images_dir.is_dir() else []
    if actual_pngs != sorted(expected_figures):
        errors.append(
            f"Built Images directory {actual_pngs} does not match expected {sorted(expected_figures)}"
        )

    glossary_marker = re.search(r'<h2\b[^>]*\bid="glossary"[^>]*>', page)
    if not glossary_marker:
        errors.append("Built manual is missing the #glossary heading.")
    else:
        tail = page[glossary_marker.end() :]
        end_marker = re.search(r"<hr\b|<h2\b", tail)
        glossary_html = tail[: end_marker.start()] if end_marker else tail
        for _, term in glossary_headwords(text):
            expected_tag = f"<strong>{html.escape(term, quote=False)}</strong>"
            if expected_tag not in glossary_html:
                errors.append(f"Built manual glossary is missing headword {term!r}")

    if errors:
        raise SystemExit("\n".join(errors))


def assemble(text, screens, target, glossary_dir=GLOSSARY):
    check_glossary(text, glossary_dir)
    names = figures(text)
    sources = validate_screens(names, screens)
    practice = screens / "City Lights"
    if not practice.is_dir():
        raise SystemExit(f"Missing City Lights practice project directory: {practice}")
    images = target / "Images"
    if images.exists():
        shutil.rmtree(images)
    images.mkdir(parents=True, exist_ok=True)
    shutil.make_archive(
        str(target / "City Lights"), "zip", root_dir=screens, base_dir="City Lights"
    )
    for stage in ("01 Rehearsal", "02 Direction", "04 Screening"):
        root = screens / stage
        if not (root / "City Lights/production.json").is_file():
            raise SystemExit(f"Missing City Lights checkpoint: {stage}")
        shutil.make_archive(str(target / stage), "zip", root_dir=root, base_dir="City Lights")
    for name in names:
        shutil.copyfile(sources[name], images / (name + ".png"))
    resources = ROOT / "app/Sources/ConceptStudio/Resources"
    with zipfile.ZipFile(target / "Nora.zip", "w") as pictures:
        for photo in sorted((resources / "Demo/images").glob("*.jpg")):
            pictures.write(photo, "Nora/images/" + photo.name)
        pictures.write(screens / "skyline.png", "Nora/skyline.png")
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
    check_built_html(page, target, text)
    (target / "index.html").write_text(page)
    # The same words as text, for AI apps that read the published pages.
    (target / "Manual.md").write_text(text)


if __name__ == "__main__":
    markdown = (MANUAL / "Manual.md").read_text()
    check_labels(markdown, ROOT / "app/Sources")
    check_glossary(markdown)
    figures(markdown)
    if len(sys.argv) > 1:
        assemble(markdown, Path(sys.argv[1]), Path(sys.argv[2]))
