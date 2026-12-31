"""Release help must follow the actual UI, catalog glossary, illustrations and links."""

import importlib.util
import json
import os
import stat
import struct
import sys
import tempfile
import unittest
import zipfile
import zlib
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import manual  # noqa: E402

HAS_PIL = importlib.util.find_spec("PIL") is not None


def make_png(width=4, height=4, rgb=(245, 240, 232)):
    """Build a minimal valid RGB PNG without external packages."""
    row = b"\x00" + bytes(rgb) * width
    raw = row * height

    def chunk(kind, data):
        body = kind + data
        return (
            struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)
        )

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        manual.PNG_SIGNATURE
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw))
        + chunk(b"IEND", b"")
    )


def write_fake_pandoc(directory):
    """Install a tiny executable named pandoc that converts the test manual subset to HTML5."""
    script = directory / "pandoc"
    script.write_text(
        "#!/usr/bin/env python3\n"
        "import html, re, sys\n"
        "text = sys.stdin.read()\n"
        "out = []\n"
        "for line in text.splitlines():\n"
        "    if line.startswith('## '):\n"
        "        title = line[3:].strip()\n"
        "        slug = re.sub(r'[^a-z0-9]+', '-', title.casefold()).strip('-')\n"
        "        out.append(f'<h2 id=\"{slug}\">{html.escape(title)}</h2>')\n"
        "    elif line == '---':\n"
        "        out.append('<hr />')\n"
        "    elif re.match(r'^!\\[([^\\]]*)\\]\\(([^)]+)\\)$', line):\n"
        "        m = re.match(r'^!\\[([^\\]]*)\\]\\(([^)]+)\\)$', line)\n"
        '        out.append(f\'<p><img src="{m.group(2)}" alt="{html.escape(m.group(1))}" /></p>\')\n'
        "    elif line.strip():\n"
        "        body = html.escape(line, quote=False)\n"
        "        body = re.sub(r'\\*\\*([^*]+)\\*\\*', r'<strong>\\1</strong>', body)\n"
        "        body = re.sub(r'\\[([^\\]]+)\\]\\((#[^)]+)\\)', r'<a href=\"\\2\">\\1</a>', body)\n"
        "        out.append(f'<p>{body}</p>')\n"
        "sys.stdout.write('\\n'.join(out))\n"
    )
    script.chmod(script.stat().st_mode | stat.S_IEXEC)
    return script


class ManualTests(unittest.TestCase):
    def test_current_guide_labels_glossary_and_figures(self):
        text = (manual.MANUAL / "Manual.md").read_text()
        manual.check_labels(text, manual.ROOT / "app/Sources")
        manual.check_glossary(text)
        manual.figures(text)

    def test_missing_control_in_a_path_is_an_error_even_if_it_survives_in_a_comment(self):
        with tempfile.TemporaryDirectory() as temporary:
            sources = Path(temporary)
            (sources / "Shot.swift").write_text(
                'Button("Rehearse") {}\n// Button("Add mark here") {}'
            )
            with self.assertRaisesRegex(SystemExit, "Add mark here"):
                manual.check_labels("Choose **Rehearse → Add mark here**.", sources)
            manual.check_labels("Choose **Rehearse**.", sources)

    def test_figures_accept_arbitrary_valid_counts_and_reject_bad_references(self):
        for size in (1, 17, 26, 31):
            with self.subTest(size=size):
                names = [f"fig-{i:02d}" for i in range(size)]
                text = "\n\n".join(
                    f"![Detailed illustration of the workspace.](Images/{name}.png)"
                    for name in names
                )
                self.assertEqual(manual.figures(text), names)

        # Code block examples should not be counted as figures.
        with_code = (
            "```markdown\n![Not a real figure](Images/not-a-figure.png)\n```\n\n"
            "![Welcome screen showing the two starting paths.](Images/welcome.png)\n"
        )
        self.assertEqual(manual.figures(with_code), ["welcome"])

        with self.assertRaisesRegex(SystemExit, "duplicate manual figure 'welcome'"):
            manual.figures(
                "![First welcome screen description.](Images/welcome.png)\n"
                "![Second welcome screen description.](Images/welcome.png)\n"
            )

        with self.assertRaisesRegex(SystemExit, "must match Images/<slug>.png"):
            manual.figures("![Bad extension screenshot.](Images/welcome.jpg)\n")

        with self.assertRaisesRegex(SystemExit, "descriptive alt text"):
            manual.figures("![Short](Images/welcome.png)\n")

        with self.assertRaisesRegex(SystemExit, "must be on its own line"):
            manual.figures("Inline ![Screenshot of welcome screen.](Images/welcome.png) text.\n")

        with self.assertRaisesRegex(SystemExit, "no valid manual figures"):
            manual.figures("# Empty manual without images\n")

    def test_validate_screens_checks_preview_aliases_and_png_headers(self):
        with tempfile.TemporaryDirectory() as temporary:
            screens = Path(temporary)
            (screens / "welcome.png").write_bytes(make_png(320, 200))
            (screens / "appearance-second.png").write_bytes(make_png(640, 360))
            resolved = manual.validate_screens(["welcome", "appearance-second"], screens)
            self.assertEqual(resolved["welcome"].name, "welcome.png")
            self.assertEqual(resolved["appearance-second"].name, "appearance-second.png")

            with self.assertRaisesRegex(
                SystemExit, "Missing screen capture for figure 'missing-shot'"
            ):
                manual.validate_screens(["welcome", "missing-shot"], screens)

            (screens / "corrupt.png").write_bytes(b"not a png file at all")
            with self.assertRaisesRegex(SystemExit, "Invalid PNG capture for figure 'corrupt'"):
                manual.validate_screens(["corrupt"], screens)

    def test_glossary_checks_missing_duplicates_and_multi_owner_conflicts(self):
        sample = (
            "## Glossary\n\n"
            "**RefPack**  Prepared pictures and description for H3.\n\n"
            "**Ghost term**  Not present in the live catalog.\n\n"
            "[Contents](#contents)\n"
        )
        with self.assertRaisesRegex(SystemExit, "Ghost term"):
            manual.check_glossary(sample)

        duplicate_headword = (
            "## Glossary\n\n"
            "**RefPack**  First definition.\n\n"
            "**refpack**  Duplicate definition.\n\n"
            "[Contents](#contents)\n"
        )
        with self.assertRaisesRegex(SystemExit, "duplicate glossary headword"):
            manual.check_glossary(duplicate_headword)

        with tempfile.TemporaryDirectory() as temporary:
            glossary_dir = Path(temporary)
            (glossary_dir / "concept-studio-glossary.json").write_text(
                json.dumps(
                    {
                        "entries": [
                            {
                                "id": "first-owner",
                                "term": "Shared",
                                "aliases": [],
                                "plain_language": "Plain one.",
                                "good_stuff": "Technical one.",
                            }
                        ]
                    }
                )
            )
            (glossary_dir / "conceptstudio-operations.json").write_text(
                json.dumps(
                    [
                        {
                            "id": "second-owner",
                            "term": "Other",
                            "aliases": ["Shared"],
                            "plain_language": "Plain two.",
                            "good_stuff": "Technical two.",
                        }
                    ]
                )
            )
            with self.assertRaisesRegex(SystemExit, "multiple owners"):
                manual.load_glossary_catalog(glossary_dir)

    def test_assemble_verifies_built_html_links_figures_and_glossary_sync(self):
        with tempfile.TemporaryDirectory() as temporary:
            temp = Path(temporary)
            bin_dir = temp / "bin"
            bin_dir.mkdir()
            write_fake_pandoc(bin_dir)

            screens = temp / "screens"
            screens.mkdir()
            (screens / "welcome.png").write_bytes(make_png(400, 240))
            (screens / "custom-shot.png").write_bytes(make_png(400, 240))
            (screens / "skyline.png").write_bytes(make_png(400, 240))
            practice = screens / "City Lights"
            for stage in ("01 Rehearsal", "02 Direction", "04 Screening"):
                checkpoint = screens / stage / "City Lights"
                checkpoint.mkdir(parents=True)
                (checkpoint / "production.json").write_text('{"name":"City Lights"}')
            practice.mkdir()
            (practice / "production.json").write_text('{"name":"City Lights"}')

            target = temp / "Manual"
            markdown = (
                "## Contents\n\n"
                "- [Start](#start)\n"
                "- [Glossary](#glossary)\n\n"
                "## Start\n\n"
                "![Welcome screen showing recent projects and starting actions.](Images/welcome.png)\n\n"
                "![Custom shot screen showing appearance and wardrobe controls.](Images/custom-shot.png)\n\n"
                "## Glossary\n\n"
                "**Appearance**  One look of a character, location or artifact.\n\n"
                "**RefPack**  A prepared set of pictures or clips and a description.\n\n"
                "**Upscaling**  Upscaling uses a model to reconstruct detail at a larger size.\n\n"
                "[Contents](#contents)\n\n"
                "---\n\n"
                "## Appendix\n\n"
                "Done.\n"
            )
            env_path = f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '')}"
            with mock.patch.dict(os.environ, {"PATH": env_path}):
                manual.assemble(markdown, screens, target)

            built = (target / "index.html").read_text()
            self.assertIn('<a href="Images/welcome.png"><img src="Images/welcome.png"', built)
            self.assertIn(
                '<a href="Images/custom-shot.png"><img src="Images/custom-shot.png"', built
            )
            self.assertIn("<strong>RefPack</strong>", built)
            for archive in ("01 Rehearsal", "02 Direction", "City Lights", "04 Screening"):
                with zipfile.ZipFile(target / (archive + ".zip")) as checkpoint:
                    self.assertIn("City Lights/production.json", checkpoint.namelist())
            with zipfile.ZipFile(target / "Nora.zip") as photos:
                self.assertIn("Nora/skyline.png", photos.namelist())
                self.assertIn("Nora/images/rooftop.jpg", photos.namelist())
            self.assertEqual(
                sorted(p.name for p in (target / "Images").glob("*.png")),
                ["custom-shot.png", "welcome.png"],
            )

            # The bundle can have the right count and the wrong files.
            (target / "Images/custom-shot.png").rename(target / "Images/stale.png")
            with self.assertRaisesRegex(SystemExit, "custom-shot.png"):
                manual.check_built_html(built, target, markdown)
            (target / "Images/stale.png").rename(target / "Images/custom-shot.png")

            # Broken internal link fails assembly.
            broken = markdown.replace("[Start](#start)", "[Start](#no-such-section)")
            with (
                mock.patch.dict(os.environ, {"PATH": env_path}),
                self.assertRaisesRegex(SystemExit, "Broken manual links"),
            ):
                manual.assemble(broken, screens, temp / "BrokenManual")

            # Missing glossary headword in built HTML fails sync verification.
            with self.assertRaisesRegex(SystemExit, "missing headword 'RefPack'"):
                manual.check_built_html(
                    built.replace("<strong>RefPack</strong>", "RefPack"), target, markdown
                )


@unittest.skipUnless(HAS_PIL, "Pillow is required for pixel comparison tests")
class CompareManualTests(unittest.TestCase):
    def test_compare_manual_reports_empty_vs_occupied_home_size_new_and_removed(self):
        import importlib.machinery

        from PIL import Image, ImageDraw

        loader = importlib.machinery.SourceFileLoader(
            "compare_manual", str(SCRIPTS / "compare-manual.py")
        )
        spec = importlib.util.spec_from_loader(loader.name, loader)
        compare_manual = importlib.util.module_from_spec(spec)
        loader.exec_module(compare_manual)

        with tempfile.TemporaryDirectory() as temporary:
            temp = Path(temporary)
            previous = temp / "previous"
            current = temp / "current"
            previous.mkdir()
            current.mkdir()

            # 1. Empty vs occupied home screen (same dimensions, different pixels).
            empty_home = Image.new("RGB", (64, 40), (248, 245, 240))
            occupied_home = empty_home.copy()
            draw = ImageDraw.Draw(occupied_home)
            draw.rectangle((6, 10, 58, 22), fill=(163, 54, 21))
            empty_home.save(previous / "welcome.png")
            occupied_home.save(current / "welcome.png")

            # 2. Identical pixels should be skipped even when saved separately.
            unchanged = Image.new("RGB", (32, 32), (36, 30, 43))
            unchanged.save(previous / "unchanged.png")
            unchanged.save(current / "unchanged.png")

            # 3. Dimension change.
            Image.new("RGB", (32, 32), (100, 100, 100)).save(previous / "resized.png")
            Image.new("RGB", (48, 32), (100, 100, 100)).save(current / "resized.png")

            # 4. New and removed figures.
            Image.new("RGB", (24, 24), (80, 120, 160)).save(current / "added-figure.png")
            Image.new("RGB", (24, 24), (160, 80, 80)).save(previous / "removed-figure.png")

            report = temp / "report.html"
            compare_manual.compare(previous, current, report)
            html_text = report.read_text()

            self.assertIn("4 figures to review.", html_text)
            self.assertIn("<h2>welcome.png</h2>", html_text)
            self.assertIn("Pixel difference", html_text)
            self.assertNotIn("unchanged.png", html_text)
            self.assertIn("Size changed from (32, 32) to (48, 32)", html_text)
            self.assertIn("<h2>added-figure.png · new</h2>", html_text)
            self.assertIn("<h2>removed-figure.png · removed</h2>", html_text)
