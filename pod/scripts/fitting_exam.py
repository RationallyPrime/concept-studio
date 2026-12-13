"""The fitting-room exam: does a reference adapter put this outfit on this person?

A plan, a blind sheet and a tally for comparing takes rendered with the adapter off and on. It
renders nothing and reads no pictures: it decides which takes an exam needs, hides which is which
from whoever chooses, and counts the choices afterwards.

    fitting_exam.py plan  spec.json  exam.json
    fitting_exam.py blind exam.json  sheet.json key.json
    fitting_exam.py tally exam.json  key.json choices.json report.json

An outfit exam crosses every customer with every other person the outfit was photographed on (the
catalogue wearer): three people give six ordered transfers for each outfit and pose. A room or an
object has no catalogue wearer, so those exams cross people with things. Every transfer is rendered
twice on each seed, adapter off and adapter on, and nothing else differs between the two.

The report says which arm was preferred, which takes were rejected and why, and how the takes
compared with a photograph of the real dressed person where one exists. It says nothing about
whether a garment would fit: the exam does not measure that.
"""

from __future__ import annotations

import argparse
import hashlib
import itertools
import json
import random
from pathlib import Path
from typing import Any

KINDS = ("outfit", "room", "object")
CHECKS = ("shoulders", "limbs", "identity", "motion")  # judged against the real dressed target
ARMS = ("off", "on")


def _names(spec: dict[str, Any], key: str, *, required: bool = True) -> list[str]:
    value = spec.get(key, [])
    if not isinstance(value, list) or not all(isinstance(v, str) and v for v in value):
        raise ValueError(f"{key} must be a list of names")
    if required and not value:
        raise ValueError(f"{key} must name at least one")
    if len(set(value)) != len(value):
        raise ValueError(f"{key} repeats a name")
    return value


def plan(spec: dict[str, Any]) -> dict[str, Any]:
    """Every transfer the exam needs, each with the reference order its takes are rendered with."""
    kind = spec.get("kind")
    if kind not in KINDS:
        raise ValueError(f"kind must be one of {', '.join(KINDS)}")
    people, things = _names(spec, "people"), _names(spec, "things")
    poses = _names(spec, "poses")
    held_out = set(_names(spec, "held_out", required=False))
    unknown = held_out - set(people) - set(things)
    if unknown:
        raise ValueError(f"held_out names something the exam does not list: {sorted(unknown)[0]}")
    seeds = spec.get("seeds")
    if (
        not isinstance(seeds, list)
        or not seeds
        or not all(type(s) is int and 0 <= s < 2**64 for s in seeds)
    ):
        raise ValueError("seeds must be a nonempty list of unsigned 64-bit integers")
    if len(set(seeds)) != len(seeds):
        raise ValueError("seeds repeats a number")
    if kind == "outfit":
        if len(people) < 2:
            raise ValueError("An outfit exam needs at least two people: a customer and a wearer")
        casts = [
            {"customer": customer, "wearer": wearer}
            for customer, wearer in itertools.permutations(people, 2)
        ]
        order = ["customer", "outfit on the wearer"]
    else:
        casts = [{"customer": person} for person in people]
        order = ["customer", kind]
    transfers = []
    for cast, thing, pose in itertools.product(casts, things, poses):
        index = len(transfers) + 1
        transfers.append(
            {
                "id": f"t{index:03d}",
                **cast,
                "thing": thing,
                "pose": pose,
                # Separate a transfer if it includes any held-out person or thing.
                "held_out": bool(held_out & {*cast.values(), thing}),
                "takes": [
                    {"id": f"t{index:03d}-s{seed}-{arm}", "seed": seed, "adapter": arm}
                    for seed in seeds
                    for arm in ARMS
                ],
            }
        )
    swaps = []
    if kind == "outfit":
        # Two transfers that differ in one person only: what changes on screen is that person.
        for change, hold in (("wearer", "customer"), ("customer", "wearer")):
            for a, b in itertools.combinations(transfers, 2):
                same = all(a[key] == b[key] for key in (hold, "thing", "pose"))
                if same and a[change] != b[change]:
                    swaps.append({"changes": change, "transfers": [a["id"], b["id"]]})
    return {
        "version": 1,
        "kind": kind,
        "reference_order": order,
        "seeds": seeds,
        "transfers": transfers,
        "swaps": swaps,
    }


def _exam_id(exam: dict[str, Any]) -> str:
    return hashlib.sha256(
        json.dumps(exam, sort_keys=True, separators=(",", ":")).encode()
    ).hexdigest()


def blind(exam: dict[str, Any], seed: int) -> tuple[dict[str, Any], dict[str, Any]]:
    """A sheet of coded pairs to choose between, and the key that says which code was which."""
    identity = _exam_id(exam)
    shuffle = f"{identity}:{seed}"
    rng = random.Random(shuffle)
    pairs = [
        (transfer, run_seed)
        for transfer in exam["transfers"]
        for run_seed in sorted({take["seed"] for take in transfer["takes"]})
    ]
    rng.shuffle(pairs)
    # Position-based take names recur in other exams. Bind every copied code to this
    # exact plan and shuffle without disclosing a name or which side has the adapter.
    prefix = hashlib.sha256(shuffle.encode()).hexdigest()[:12]
    codes = [f"{prefix}-{n:04d}" for n in range(2 * len(pairs))]
    rng.shuffle(codes)
    sheet, key = [], {}
    for number, (transfer, run_seed) in enumerate(pairs, start=1):
        takes = [take for take in transfer["takes"] if take["seed"] == run_seed]
        rng.shuffle(takes)
        shown = []
        for take in takes:
            code = codes.pop()
            key[code] = take["id"]
            shown.append(code)
        sheet.append({"pair": number, "left": shown[0], "right": shown[1]})
    return {"version": 1, "checks": list(CHECKS), "pairs": sheet}, {
        "version": 1,
        "exam": identity,
        "codes": key,
    }


def tally(exam: dict[str, Any], key: dict[str, Any], choices: dict[str, Any]) -> dict[str, Any]:
    """Count blind choices and rejected takes per arm, apart for held-out transfers."""
    if key.get("exam") != _exam_id(exam):
        raise ValueError("This key does not match the exam")
    takes = {
        take["id"]: (transfer, take) for transfer in exam["transfers"] for take in transfer["takes"]
    }
    codes = key.get("codes")
    if (
        not isinstance(codes, dict)
        or len(codes) != len(takes)
        or not all(isinstance(name, str) for name in codes.values())
        or set(codes.values()) != takes.keys()
    ):
        raise ValueError("The key must name every take in the exam exactly once")

    def take_of(code: object) -> tuple[dict[str, Any], dict[str, Any]]:
        if not isinstance(code, str) or code not in codes:
            raise ValueError(f"{code!r} is not a code on this exam's sheet")
        return takes[codes[code]]

    groups: dict[str, dict[str, Any]] = {
        name: {
            "pairs": 0,
            "preferred": dict.fromkeys(ARMS, 0),
            "neither": 0,
            "rejected": dict.fromkeys(ARMS, 0),
            "checks": {arm: {check: [0, 0] for check in CHECKS} for arm in ARMS},
        }
        for name in ("trained", "held_out")
    }
    rejected, seen, assessed = [], set(), set()
    for row in choices.get("pairs", []):
        # A row copied from the sheet and not yet answered has no "chosen" at all; an answer of
        # neither is an explicit null.
        if "chosen" not in row:
            continue
        left, right = take_of(row.get("left")), take_of(row.get("right"))
        together = left[0]["id"] == right[0]["id"] and left[1]["seed"] == right[1]["seed"]
        if not together or left[1]["adapter"] == right[1]["adapter"]:
            raise ValueError(f"{row.get('left')} and {row.get('right')} were not shown together")
        pair = (left[0]["id"], left[1]["seed"])
        if pair in seen:
            raise ValueError(f"The pair {row.get('left')}/{row.get('right')} is chosen twice")
        seen.add(pair)
        group = groups["held_out" if left[0]["held_out"] else "trained"]
        group["pairs"] += 1
        chosen = row["chosen"]
        if chosen is None:
            group["neither"] += 1
        elif chosen in (row["left"], row["right"]):
            group["preferred"][take_of(chosen)[1]["adapter"]] += 1
        else:
            raise ValueError(f"{chosen!r} is not one of the two takes in its pair")
    for row in choices.get("takes", []):
        transfer, take = take_of(row.get("code"))
        if take["id"] in assessed:
            raise ValueError(f"The take {row.get('code')} is assessed twice")
        assessed.add(take["id"])
        group = groups["held_out" if transfer["held_out"] else "trained"]
        reason = row.get("rejected")
        if reason:
            group["rejected"][take["adapter"]] += 1
            rejected.append({"take": take["id"], "adapter": take["adapter"], "reason": reason})
        # Checks compare a take with a photograph of the real dressed person. Without that
        # photograph there is nothing to compare with, so the check is not counted either way.
        has_target = row.get("has_target", False)
        if not isinstance(has_target, bool):
            raise ValueError("has_target must be true or false")
        if not has_target:
            continue
        for check, passed in (row.get("checks") or {}).items():
            if check not in CHECKS or not isinstance(passed, bool):
                raise ValueError(f"{check!r} is not a check this exam records as passed or failed")
            counts = group["checks"][take["adapter"]][check]
            counts[0] += passed
            counts[1] += 1
    planned = sum(len(exam["seeds"]) for _ in exam["transfers"])
    return {
        "version": 1,
        "kind": exam["kind"],
        "reference_order": exam["reference_order"],
        "pairs_planned": planned,
        "pairs_chosen": len(seen),
        "complete": len(seen) == planned,
        **groups,
        "rejected_takes": rejected,
        "limits": (
            "Blind preference and listed checks only. Nothing here measures whether a garment "
            "would fit a person, and stills cannot judge motion."
        ),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    commands = parser.add_subparsers(dest="command", required=True)
    for name, files in (
        ("plan", ("spec", "exam")),
        ("blind", ("exam", "sheet", "key")),
        ("tally", ("exam", "key", "choices", "report")),
    ):
        command = commands.add_parser(name)
        for file in files:
            command.add_argument(file, type=Path)
    commands.choices["blind"].add_argument("--seed", type=int, default=0)
    args = parser.parse_args(argv)

    def read(path: Path) -> dict[str, Any]:
        return json.loads(path.read_text())

    def write(path: Path, value: dict[str, Any]) -> None:
        path.write_text(json.dumps(value, indent=2) + "\n")

    try:
        if args.command == "plan":
            write(args.exam, plan(read(args.spec)))
        elif args.command == "blind":
            sheet, key = blind(read(args.exam), args.seed)
            write(args.sheet, sheet)
            write(args.key, key)
        else:
            write(args.report, tally(read(args.exam), read(args.key), read(args.choices)))
    except ValueError as error:
        parser.exit(2, f"{error}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
