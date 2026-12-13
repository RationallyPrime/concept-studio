#!/usr/bin/env python3
"""Resolve ConceptStudio frames in a crash or hang report using the matching release dSYM.

The report is one request body from "Show what was sent", or the call_stack_tree value of the
record in Logfire.
"""

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path


def walk(frames, depth=0):
    for frame in frames:
        yield depth, frame
        yield from walk(frame.get("subFrames", []), depth + 1)


def stacks(envelope):
    # Logfire shows the record's call_stack_tree attribute already decoded; accept it as is.
    if "callStacks" in envelope:
        yield from envelope["callStacks"]
        return
    for resource in envelope["resourceLogs"]:
        for scope in resource["scopeLogs"]:
            for record in scope["logRecords"]:
                for attribute in record["attributes"]:
                    if attribute["key"] == "call_stack_tree":
                        tree = json.loads(attribute["value"]["stringValue"])
                        yield from tree["callStacks"]


def symbolize(dsym, envelope):
    (dwarf,) = [
        path
        for path in (dsym / "Contents/Resources/DWARF").iterdir()
        if path.is_file() and not path.name.startswith(".")
    ]
    uuids = subprocess.check_output(["xcrun", "dwarfdump", "--uuid", dwarf], text=True)
    arches = {uuid.upper(): arch for uuid, arch in re.findall(r"UUID: ([\w-]+) \((\w+)\)", uuids)}
    found = False
    for index, stack in enumerate(stacks(envelope), start=1):
        print(f"Stack {index}")
        for depth, frame in walk(stack["callStackRootFrames"]):
            uuid = frame.get("binaryUUID", "unknown image").upper()
            offset = frame.get("offsetIntoBinaryTextSegment")
            location = f"+ {offset:#x}" if offset is not None else "(unknown offset)"
            symbol = f"{uuid} {location} (no matching symbols)"
            if offset is not None and (arch := arches.get(uuid)):
                # atos takes a nonzero load address and a PC at that slide. Only
                # their difference matters, so the original ASLR base is unnecessary.
                base = 0x100000000
                symbol = subprocess.check_output(
                    [
                        "xcrun",
                        "atos",
                        "-o",
                        dwarf,
                        "-arch",
                        arch,
                        "-l",
                        hex(base),
                        hex(base + offset),
                    ],
                    text=True,
                ).strip()
                found = True
            print("  " * (depth + 1) + symbol)
    if not found:
        raise SystemExit("No reported frame matched the UUID of this dSYM.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dsym", type=Path, help="archived ConceptStudio.app.dSYM")
    parser.add_argument("report", nargs="?", type=argparse.FileType("r"), default=sys.stdin)
    args = parser.parse_args()
    symbolize(args.dsym, json.load(args.report))
