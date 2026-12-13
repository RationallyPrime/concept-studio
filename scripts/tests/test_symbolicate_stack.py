"""Verify crash and hang stack symbolication against a real macOS dSYM."""

import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scripts/symbolicate-stack.py"

FIXTURE_C = r"""
#include <stdio.h>

__attribute__((noinline))
int concept_studio_crash_leaf(int x) {
    return x * 3 + 1;
}

__attribute__((noinline))
int concept_studio_crash_root(int x) {
    return concept_studio_crash_leaf(x + 2);
}

int main(void) {
    printf("%d\n", concept_studio_crash_root(5));
    return 0;
}
"""


def text_vmaddr(binary: Path) -> int:
    output = subprocess.check_output(["xcrun", "otool", "-l", str(binary)], text=True)
    in_text = False
    for line in output.splitlines():
        stripped = line.strip()
        if stripped == "segname __TEXT":
            in_text = True
        elif in_text and stripped.startswith("vmaddr "):
            return int(stripped.split()[1], 16)
        elif in_text and stripped.startswith("cmd "):
            in_text = False
    raise AssertionError("Could not locate __TEXT vmaddr in fixture binary.")


def symbol_offset(binary: Path, symbol: str, base_vmaddr: int) -> int:
    output = subprocess.check_output(["xcrun", "nm", "-n", str(binary)], text=True)
    target = "_" + symbol
    for line in output.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[2] == target:
            return int(parts[0], 16) - base_vmaddr
    raise AssertionError(f"Could not locate symbol {target} in fixture binary.")


class StackSymbolicationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._temp = tempfile.TemporaryDirectory(prefix="conceptstudio-symbolicate-")
        cls.root = Path(cls._temp.name)
        source = cls.root / "fixture.c"
        source.write_text(FIXTURE_C)
        obj = cls.root / "fixture.o"
        cls.binary = cls.root / "ConceptStudioFixture"
        cls.dsym = cls.root / "ConceptStudioFixture.dSYM"
        subprocess.run(
            ["xcrun", "clang", "-g", "-O0", "-c", str(source), "-o", str(obj)],
            check=True,
        )
        subprocess.run(
            ["xcrun", "clang", "-g", "-O0", str(obj), "-o", str(cls.binary)],
            check=True,
        )
        subprocess.run(
            ["xcrun", "dsymutil", str(cls.binary), "-o", str(cls.dsym)],
            check=True,
        )
        uuids = subprocess.check_output(["xcrun", "dwarfdump", "--uuid", str(cls.dsym)], text=True)
        match = re.search(r"UUID: ([\w-]+) \((\w+)\)", uuids)
        assert match, f"Unexpected dwarfdump output: {uuids}"
        cls.uuid = match.group(1).upper()
        base = text_vmaddr(cls.binary)
        cls.root_offset = symbol_offset(cls.binary, "concept_studio_crash_root", base)
        cls.leaf_offset = symbol_offset(cls.binary, "concept_studio_crash_leaf", base)

    @classmethod
    def tearDownClass(cls):
        cls._temp.cleanup()

    def run_script(self, payload: dict) -> subprocess.CompletedProcess[str]:
        report = self.root / "report.json"
        report.write_text(json.dumps(payload))
        return subprocess.run(
            [sys.executable, str(SCRIPT), str(self.dsym), str(report)],
            capture_output=True,
            text=True,
        )

    def test_symbolicates_otlp_resource_logs_envelope_and_nested_subframes(self):
        tree = {
            "callStacks": [
                {
                    "callStackRootFrames": [
                        {
                            "binaryUUID": self.uuid,
                            "offsetIntoBinaryTextSegment": self.root_offset,
                            "address": 0x100000000 + self.root_offset,
                            "subFrames": [
                                {
                                    "binaryUUID": self.uuid,
                                    "offsetIntoBinaryTextSegment": self.leaf_offset,
                                    "address": 0x100000000 + self.leaf_offset,
                                }
                            ],
                        }
                    ]
                }
            ]
        }
        otlp = {
            "resourceLogs": [
                {
                    "scopeLogs": [
                        {
                            "logRecords": [
                                {
                                    "body": {"stringValue": "Crash diagnostic"},
                                    "attributes": [
                                        {
                                            "key": "call_stack_tree",
                                            "value": {"stringValue": json.dumps(tree)},
                                        }
                                    ],
                                }
                            ]
                        }
                    ]
                }
            ]
        }
        result = self.run_script(otlp)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("concept_studio_crash_root", result.stdout)
        self.assertIn("concept_studio_crash_leaf", result.stdout)
        self.assertIn("fixture.c:", result.stdout)

    def test_symbolicates_raw_logfire_tree_and_ignores_hidden_files_in_dwarf_dir(self):
        ds_store = self.dsym / "Contents/Resources/DWARF/.DS_Store"
        ds_store.write_bytes(b"finder metadata")
        self.addCleanup(lambda: ds_store.unlink(missing_ok=True))

        foreign_uuid = "00000000-0000-0000-0000-000000000099"
        tree = {
            "callStacks": [
                {
                    "callStackRootFrames": [
                        {
                            "binaryUUID": foreign_uuid,
                            "offsetIntoBinaryTextSegment": 0x1234,
                            "subFrames": [
                                {
                                    "binaryUUID": self.uuid.lower(),
                                    "offsetIntoBinaryTextSegment": self.leaf_offset,
                                }
                            ],
                        }
                    ]
                }
            ]
        }
        result = self.run_script(tree)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"{foreign_uuid} + 0x1234 (no matching symbols)", result.stdout)
        self.assertIn("concept_studio_crash_leaf", result.stdout)

    def test_fails_clearly_when_no_frame_matches_dsym_uuid(self):
        tree = {
            "callStacks": [
                {
                    "callStackRootFrames": [
                        {
                            "binaryUUID": "00000000-0000-0000-0000-000000000001",
                            "offsetIntoBinaryTextSegment": 0x200,
                        }
                    ]
                }
            ]
        }
        result = self.run_script(tree)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No reported frame matched the UUID of this dSYM.", result.stderr)


if __name__ == "__main__":
    unittest.main()
