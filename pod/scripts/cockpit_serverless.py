"""Run a reviewed, fixed H3 Cockpit graph in an isolated graph worker.

The Mac prepares prompt text and keeps the selected run between invocations.
No worker-side prompt/image provider or notification credentials are accepted.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import shutil
import tempfile
import time
import zipfile
from pathlib import Path

# The base image checks --help with an isolated interpreter before sibling imports.
if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()

import render_serverless as worker

WEIGHTS = Path("/opt/render/weights.txt")

STAGES = {
    "generateOnly": ("71",),
    "enhanceOnly": ("81",),
    "assembleOnly": ("86",),
    "generateAndEnhance": ("71", "81"),
    "generateAndAssemble": ("71", "86"),
    "enhanceAndAssemble": ("81", "86"),
    "all": ("71", "81", "86"),
}
# ClipLoops produces these files inside a run, plus old versions under _rejected/.
SEGMENT = re.compile(r"[\w .+()·–-]{1,160}")
MEDIA = re.compile(r"[\w .+()·–-]+\.(?:mp4|mov|png|safetensors)")
STATE = re.compile(r"manifest\.json|prompts\.txt|notes\.md|workflow-[\w.-]+\.json")
PACK = re.compile(r"conceptstudio/[a-f0-9]{64}\.references\.safetensors")


def _segment(value):
    if (
        not isinstance(value, str)
        or not SEGMENT.fullmatch(value)
        or value.startswith(".")
        or not value.strip()
    ):
        raise ValueError("Use a single Cockpit name without path separators.")
    return value


def run_path(graph):
    """Match ClipLoops runs.py. The app has already selected the next free number."""
    options = graph["15"]["inputs"]
    fields = [options.get(k, "").strip() for k in ("project", "scene", "shot")]
    number = options["run_number"]
    if type(number) is not int or not 0 <= number <= 999999 or options.get("next_free"):
        raise ValueError("Resolve the Cockpit run number before submission.")
    name = _segment(options["run_name"])
    if number:
        name += f"_{number:03d}"
    if options.get("draft"):
        name += "_draft"
    if not any(fields):
        return Path("MMH3_sequences") / name
    project, scene, shot = map(_segment, fields)
    return Path("production/projects") / project / "scenes" / scene / "shots" / shot / "runs" / name


def _member(name):
    parts = name.split("/")
    if len(parts) == 3 and parts[0] == "_rejected":
        _segment(parts[1])
    elif len(parts) != 1:
        raise ValueError("Unexpected Cockpit archive directory.")
    if not (MEDIA.fullmatch(parts[-1]) or STATE.fullmatch(parts[-1])) or parts[-1].startswith("."):
        raise ValueError("Unexpected Cockpit archive file.")


def _manifest(manifest):
    """Do not let a previously saved filename leave the isolated run."""
    if not isinstance(manifest.get("clips"), dict) or not manifest["clips"]:
        raise ValueError("The saved run has no clips.")
    for key, record in manifest["clips"].items():
        if not re.fullmatch(r"[1-9]\d{0,5}", key):
            raise ValueError("Invalid saved Cockpit shot number.")
        take = record.get("take", {})
        refs = record.get("references", {})
        paths = [
            manifest.get("reference_image"),
            record.get("video"),
            record.get("latent"),
            record.get("first_frame"),
            record.get("last_frame"),
            record.get("end_frame"),
            *refs.get("pictures", []),
            *take.get("references", []),
            *take.get("seams", []),
            *(beat.get("end_frame") for beat in take.get("beats", [])),
        ]
        for suffix, enhancement in record.get("enhancements", {}).items():
            _segment(suffix)
            paths.extend([enhancement.get("video"), enhancement.get("last_frame")])
        if any(
            not MEDIA.fullmatch(name) or name.startswith(".") for name in paths if name is not None
        ):
            raise ValueError("Invalid saved Cockpit media name.")
        if any(
            not PACK.fullmatch(p) for p in [*refs.get("sets", []), *take.get("refpack_sets", [])]
        ):
            raise ValueError("Invalid saved RefPack name.")


def restore(path, directory):
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        if len(names) != len(set(names)) or "manifest.json" not in names:
            raise ValueError("The Cockpit archive needs one manifest.")
        for info in archive.infolist():
            _member(info.filename)
            if info.compress_type != zipfile.ZIP_STORED:
                raise ValueError("Expected an uncompressed Cockpit run.")
        _manifest(json.loads(archive.read("manifest.json")))
        for name in names:
            target = directory / name
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(name) as src, target.open("xb") as dst:
                shutil.copyfileobj(src, dst)


def archive_run(directory, target):
    _manifest(json.loads((directory / "manifest.json").read_bytes()))
    with zipfile.ZipFile(target, "x", compression=zipfile.ZIP_STORED) as archive:
        for path in sorted(directory.rglob("*")):
            if path.is_symlink():
                raise ValueError("A Cockpit run contains a link.")
            if not path.is_file() or ".part." in path.name:
                continue
            name = path.relative_to(directory).as_posix()
            _member(name)
            archive.write(path, name)


def validate(payload, template):
    if set(payload) - {"graph", "assets", "stage", "run"}:
        raise ValueError("Unexpected Cockpit request fields.")
    graph = payload["graph"]
    phases = STAGES.get(payload["stage"])
    if not phases or set(graph) & set(STAGES["all"]) != set(phases):
        raise ValueError("The selected stages do not match the Cockpit graph.")
    allowed = template["base"] | template["optional"]
    for key, node in graph.items():
        if key not in allowed or key in {"87", "111", "112", "127", "171", "236"}:
            raise ValueError("Prepare prompt text and provider operations in Studio first.")
        if node["class_type"] != allowed[key]["class_type"] or set(node) - {
            "inputs",
            "class_type",
            "_meta",
        }:
            raise ValueError("Unexpected Cockpit node.")
        fields = set(allowed[key]["inputs"])
        for selector, choices in template["choices"].get(key, {}).items():
            for values in choices.values():
                fields.update(f"{selector}.{param}" for param in values)
        fields.update(
            {
                "52": {"model"},
                "102": {"model"},
                "206": {"model"},
                "215:205": {"model"},
                "71": {"first_frame"},
                "86": {"external_audio"},
                "192": {
                    "start_frame",
                    "end_frame",
                    "picture_1",
                    "picture_2",
                    "picture_3",
                    "picture_4",
                },
            }.get(key, set())
        )
        if set(node["inputs"]) - fields:
            raise ValueError("Unexpected Cockpit control.")
        for field, value in node["inputs"].items():
            if key == "49" and field == "preset.lora":
                bundled = template["choices"]["49"]["preset"].values()
                if isinstance(value, str) and value in {preset.get("lora") for preset in bundled}:
                    continue
            if isinstance(value, list) and (
                len(value) != 2 or value[0] not in graph or type(value[1]) is not int
            ):
                raise ValueError("Invalid graph connection.")
            if (
                isinstance(value, str)
                and value.lower().endswith((".safetensors", ".pth", ".pt"))
                and key not in {"192", "155"}
                and ("/" in value or "\\" in value or ".." in value)
            ):
                raise ValueError("Only installed Cockpit model names are allowed.")
    run_path(graph)
    previous = "15"
    for phase in phases:
        if graph[phase]["inputs"]["run"] != [previous, 0]:
            raise ValueError("The Cockpit stage order changed.")
        previous = phase
    if "71" in graph:
        if graph["71"]["inputs"]["action"] not in {"generate", "reroll last"}:
            raise ValueError("Choose Generate or Reroll last.")
        if graph["27"]["inputs"]["continuity"] not in {"one take", "relay"}:
            raise ValueError("Invalid Cockpit continuity.")
        if "35" not in graph:
            raise ValueError("Supply the approved shot prompts.")
        references = graph["192"]["inputs"]
        if (
            any(
                field.startswith("picture_") or (field.startswith("item_") and v != "(none)")
                for field, v in references.items()
            )
            and not graph["35"]["inputs"].get("reference_sections", "").strip()
        ):
            raise ValueError("Prepare the reference sections in Studio before generation.")
    needs_run = "71" not in graph or graph["71"]["inputs"]["action"] == "reroll last"
    if needs_run and "run" not in payload:
        raise ValueError("Restore this saved run before continuing.")
    for key, name in (
        ("81", "suffix"),
        ("140", "suffix"),
        ("86", "filename_prefix"),
        ("86", "enhancement_suffix"),
    ):
        if key in graph and graph[key]["inputs"].get(name):
            _segment(graph[key]["inputs"][name])
    if "106" in graph and "86" not in graph:
        raise ValueError("Replacement audio belongs to assembly.")
    if "71" in graph or "81" in graph:
        name = _segment(graph["41"]["inputs"]["unet_name"])
        if not name.endswith(".safetensors"):
            raise ValueError("Invalid H3 checkpoint.")
        if name == template["base"]["41"]["inputs"]["unet_name"] and any(
            value != "(none)"
            for key, value in graph["192"]["inputs"].items()
            if key.startswith("item_")
        ):
            raise ValueError("Choose Ref2VA for saved RefPacks.")
        return Path("diffusion_models") / name
    if set(graph) - {"15", "86", "106"} or graph["86"]["inputs"]["options"] != ["15", 1]:
        raise ValueError("Assembly uses the selected run and optional sound only.")
    return None


def _stage_file(asset, path):
    if (
        set(asset) == {"url", "sha256", "bytes"}
        and type(asset["bytes"]) is int
        and asset["bytes"] > 0
    ):
        worker.fetch(asset, path)
    elif set(asset) == {"data", "sha256"}:
        path.write_bytes(base64.b64decode(asset["data"], validate=True))
    else:
        raise ValueError("Supply one checked file or private Hub pin.")
    worker.verify(path, asset["sha256"], asset.get("bytes"))


def rebind_packs(manifest_path, root, assets):
    """Match only verified digest-named sets. Keep the original table, order and picture hashes."""
    paths = {}
    for name in assets:
        if re.fullmatch(r"conceptstudio/[a-f0-9]{64}\.references\.safetensors", name):
            path = root / "models/refpacks/references" / name
            info = path.stat()
            paths[path.name] = [str(path), [info.st_mtime_ns, info.st_size]]
    if not paths:
        return
    manifest = json.loads(manifest_path.read_bytes())
    for clip in manifest["clips"].values():
        for revision in (
            clip.get("references", {}).get("revision", []),
            clip.get("take", {}).get("reference_revision", []),
        ):
            for i, entry in enumerate(revision):
                if isinstance(entry, list) and len(entry) == 2 and isinstance(entry[0], str):
                    current = paths.get(Path(entry[0]).name)
                    if current and isinstance(entry[1], list) and entry[1][1:] == current[1][1:]:
                        revision[i] = current
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False))


def stage(payload, root):
    graph = payload["graph"]
    assets = dict(payload["assets"])
    if "106" in graph:
        name = graph["106"]["inputs"]["audio"]
        if not re.fullmatch(r"[a-f0-9]{64}\.(wav|mp3|flac|m4a|aiff?)", name):
            raise ValueError("Use a digest-named soundtrack.")
        item = assets.pop(name)
        if item["sha256"] != name[:64]:
            raise ValueError("Soundtrack digest mismatch.")
        (root / "input").mkdir(exist_ok=True)
        _stage_file(item, root / "input" / name)
    if "41" in graph:
        # Restore an existing Cockpit run separately from the Shots single-latent format.
        worker.stage_inputs({k: v for k, v in graph.items() if k != "81"}, assets, root)
    elif assets:
        raise ValueError("Unreferenced Cockpit media.")
    if "run" in payload:
        source = root / "previous.h3run"
        _stage_file(payload["run"], source)
        directory = root / "output" / run_path(graph)
        restore(source, directory)
        rebind_packs(directory / "manifest.json", root, assets)
        source.unlink()


def run_graph(graph, root, deadline):
    with worker.comfy(root, refinement="81" in graph, cpu="41" not in graph) as child:
        response = worker.api("/prompt", {"prompt": graph})
        if response.get("node_errors"):
            raise RuntimeError("The installed worker rejected a Cockpit node.")
        prompt = response["prompt_id"]
        while child.poll() is None and time.monotonic() < deadline:
            history = worker.api(f"/history/{prompt}").get(prompt)
            if history:
                return history
            time.sleep(1)
    raise TimeoutError("Cockpit stopped before returning a result.")


def _results(history, phases, output):
    outputs = history.get("outputs", {})
    partial = history.get("status", {}).get("status_str") != "success"
    report = []
    files = []
    for key in reversed(phases):
        node = outputs.get(key, {})
        report.extend(str(note) for note in node.get("text", []))
        if key != phases[-1] and not partial:
            continue
        for item in node.get("images", []):
            path = (output / item["subfolder"] / item["filename"]).resolve()
            if (
                item["type"] != "output"
                or not path.is_relative_to(output.resolve())
                or path.suffix not in {".mp4", ".mov"}
            ):
                raise ValueError("Invalid Cockpit output path.")
            if path.is_file() and path.stat().st_size and path not in files:
                files.append(path)
    if partial:
        report.append("The workflow stopped before every selected stage finished.")
    return files, "\n".join(report), partial


def link_enhancers(graph, models, cache):
    """Only fetch optional enhancement weights absent from the mounted H3 release."""
    if "81" not in graph:
        return
    settings = graph["140"]["inputs"]
    wanted = set()
    if settings["pixel_upscale"] == "SeedVR2":
        wanted.update(
            [
                "diffusion_models/" + settings["pixel_upscale.dit"],
                "vae/" + settings["pixel_upscale.vae"],
            ]
        )
    if settings["interpolation"] == "RIFE / FILM":
        wanted.add("frame_interpolation/" + settings["interpolation.model"])
    if not wanted:
        return
    entries = {}
    for line in WEIGHTS.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        group, name, digest, source = line.split("|")
        if group in {"seedvr2", "interpolation", "enhance"}:
            entries[name] = {"url": "https://huggingface.co/" + source, "sha256": digest}
    if wanted - entries.keys():
        raise ValueError("Choose an installed enhancement model.")
    for name in sorted(wanted):
        target = models / name
        if not target.is_file():
            cache.mkdir(exist_ok=True)
            source = worker.download(entries[name], cache)
            worker.link_weight(source, target, entries[name]["sha256"])


def handler(job, *, cache=None):
    payload = job["input"]
    deadline = time.monotonic() + int(os.environ["RENDER_TIMEOUT_SECONDS"])
    required = validate(payload, json.loads(worker.GRAPH.read_bytes()))
    graph = payload["graph"]
    with tempfile.TemporaryDirectory(prefix="cockpit-") as scratch:
        root = Path(scratch)
        yield {"phase": "staging"}
        if required:
            worker.link_models(worker.snapshot(), root / "models", required)
            link_enhancers(graph, root / "models", cache or root / "enhancers")
        stage(payload, root)
        yield {"phase": "rendering"}
        history = run_graph(graph, root, deadline)
        source = root / "output" / run_path(graph)
        files, report, partial = _results(history, STAGES[payload["stage"]], root / "output")
        validating = graph["15"]["inputs"]["validate_only"]
        if (
            not validating
            and (source / "manifest.json").is_file()
            and json.loads((source / "manifest.json").read_bytes()).get("clips")
        ):
            archive = root / "state.h3run"
            archive_run(source, archive)
            files.append(archive)
        if (not files and (partial or not report)) or (
            not validating
            and not partial
            and "86" in graph
            and not any(p.suffix in {".mp4", ".mov"} for p in files)
        ):
            raise RuntimeError("Cockpit did not deliver the requested stage.")
        manifest = []
        for index, path in enumerate(files):
            if path.suffix != ".h3run":
                target = root / f"result-{index}{path.suffix}"
                target.hardlink_to(path)
                path = target
            for event in worker.stream(path):
                if "files" in event:
                    manifest.extend(event["files"])
                else:
                    yield event
        yield {
            "files": manifest,
            "cockpit": {
                "report": report,
                "partial": partial,
                "number": graph["15"]["inputs"]["run_number"],
            },
        }


def main():
    if args.check:
        assert (
            json.loads(worker.GRAPH.read_bytes())["base"]["86"]["class_type"] == "MMH3AssembleScene"
        )
        return
    import runpod  # ty: ignore[import-not-found]  # Installed in the worker image.

    with tempfile.TemporaryDirectory(prefix="enhancers-") as cache:

        def serve(job):
            yield from handler(job, cache=Path(cache))

        runpod.serverless.start({"handler": serve, "return_aggregate_stream": False})


if __name__ == "__main__":
    main()
