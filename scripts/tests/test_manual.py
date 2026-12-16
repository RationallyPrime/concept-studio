"""Release help must follow the actual UI, including controls in menus and nested views."""

import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import manual


class ManualTests(unittest.TestCase):
    def test_current_guide(self):
        text = (manual.MANUAL / "Manual.md").read_text()
        manual.check_labels(text, manual.ROOT / "app/Sources")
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
