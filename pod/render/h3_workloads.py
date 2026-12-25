"""Prepare private H3 comparison graphs offline. No server, downloads or model weights."""

import argparse
import hashlib
import json
import tempfile
from copy import deepcopy
from pathlib import Path
from runpy import run_path

from diffusers.modular_pipelines.minimax_h3.modular_pipeline import (
    align_num_frames,
    audio_latent_num_frames,
    video_latent_num_frames,
)
from diffusers.modular_pipelines.modular_pipeline import PipelineState

from pod.scripts import render_serverless

from .h3_quant import MODEL_INPUTS

# Load only the two pure ClipLoops modules. Importing the package registers Comfy nodes.
CLIPLOOPS = Path(__file__).parent / "custom_nodes/ComfyUI-MMH3-ClipLoops"
_prompts = run_path(str(CLIPLOOPS / "shot_prompt.py"))
compose_prompt = _prompts["compose_prompt"]
resolve_aliases = _prompts["resolve_aliases"]
grid_canvas = run_path(str(CLIPLOOPS / "canvas.py"))["grid_canvas"]
ER = {"preset.sampler": "er_sde", "preset.scheduler": "sgm_uniform"}


def node(graph, kind):
    matches = [n["inputs"] for n in graph.values() if n["class_type"] == kind]
    if len(matches) != 1:
        raise ValueError(f"Expected one {kind} node")
    return matches[0]


def archive_take(graph, tokenizer):
    """Resolve the original direct relay wiring, without inserting references or prompt headings."""

    upstream = set()

    def connected(inputs, socket, kind, slot=0):
        target = node(graph, kind)
        link = inputs.get(socket)
        if (
            not isinstance(link, list)
            or len(link) != 2
            or link[1] != slot
            or graph.get(link[0], {}).get("inputs") is not target
        ):
            raise ValueError(f"Expected {socket} from {kind} output {slot}")
        upstream.add(link[0])
        return target

    output = node(graph, "MMH3GenerateTakes")
    run = connected(output, "run", "MMH3Run")
    prompts = connected(output, "shots", "MMH3ShotPrompts")
    models = connected(output, "models", "MMH3Models", 1)
    refs = connected(output, "references", "MMH3References", 1)
    guidance = connected(output, "model", "H3ForgeGuidance")
    enhance = connected(output, "options", "MMH3EnhanceSettings")
    profile = connected(enhance, "options", "MMH3VRAMProfile", 1)
    speed = connected(profile, "options", "MMH3SpeedPreset", 1)
    timeline = connected(speed, "options", "MMH3LongTake")
    size = connected(timeline, "options", "MMH3ShotSettings", 4)
    connected(size, "options", "MMH3Run", 1)
    connected(guidance, "model", "MMH3VRAMProfile")
    connected(profile, "model", "MMH3SpeedPreset")
    connected(speed, "model", "MMH3References")
    connected(refs, "model", "MMH3Models")

    if models != MODEL_INPUTS:
        raise ValueError("Expected the pinned Ref2VA INT8, Heretic, video and audio VAE files")
    beats = json.loads(prompts["shots_json"])
    if (
        len(graph) != len(upstream) + 1
        or output["action"] != "generate"
        or output["color_match"] != "off"
        or run["draft"]
        or run["seed_from_run"]
        or run["validate_only"]
        or timeline["continuity"] != "relay"
        or timeline["shot_count"] != 1
        or timeline["frozen_steps"] != -1
        or size["aspect_ratio"] != "9:16"
        or prompts["first_shot"] != 1
        or len(beats) != 1
        or prompts.get("reference_sections")
        or prompts.get("draft")
        or prompts.get("trigger_words")
        or any(k.startswith("text_") for k in prompts)
    ):
        raise ValueError("Expected one direct 9:16 relay shot with no draft or prompt overrides")
    if (
        {k: v for k, v in refs.items() if k.startswith("item_")}
        != {f"item_{n}": "(none)" for n in range(1, 7)}
        or refs.get("refmods_per_beat")
        or refs.get("labels")
        or any(k.startswith("picture_") or k.endswith("_frame") for k in refs)
        or any(
            k.startswith(
                ("first_frame", "last_frame", "anchor_images", "anchor_audio", "anchor_frame")
            )
            for k in output
        )
        or {"text_encoder", "video_vae", "audio_vae"} & output.keys()
    ):
        raise ValueError("Expected six empty reference slots and no anchors or model overrides")
    recipe = speed["preset.sampler"], speed["preset.scheduler"]
    if (
        speed["preset"] != "Full 30-step"
        or speed["preset.steps"] != 30
        or recipe not in (("euler", "simple"), tuple(ER.values()))
        or any(k.startswith(("preset.lora", "preset.shift", "preset.sigmas")) for k in speed)
    ):
        raise ValueError(
            "Expected Full 30-step Euler/Simple or ER SDE/SGM Uniform with no overrides"
        )

    beat = beats[0]
    if not beat["text"].strip() or beat.get("refpack_labels"):
        raise ValueError("Expected a nonempty shot without reference selection")
    text = compose_prompt(
        beat["text"].strip(),
        prompts["style"],
        soundscape=prompts["soundscape"],
        music=prompts["music"],
    )
    negative = (beat.get("negative") or "").strip() or (prompts.get("negative") or "").strip()
    width, height = grid_canvas(9, 16, float(size["aspect_ratio.megapixels"]))
    seconds = float(beat.get("seconds") or size["seconds"])
    frames = align_num_frames(round(seconds * 24), 17, 5)
    ids = tokenizer(text, add_special_tokens=False)["input_ids"]
    tokens = dict(
        video=(width // 32) * (height // 32) * video_latent_num_frames(frames, 17, 5),
        audio=2 * audio_latent_num_frames(frames),
        text=len(ids),
    )
    tokens["total"] = sum(tokens.values())
    if (width, height, frames, tokens["total"]) != (640, 1120, 243, 51405):
        raise ValueError(f"Archive mismatch at {width}x{height}, {frames} frames, {tokens} tokens")

    state = PipelineState(
        dict(
            prompt=text,
            width=width,
            height=height,
            num_frames=frames,
            output_type="pt",
            normalized_references=[],
            condition_latents=[],
            audio_condition_latents=[],
        )
    )
    seed = run["seed"] if run["seed"] >= 0 else output["base_seed"]
    receipt = dict(
        prompt=text,
        source_negative=negative,
        negative=negative if guidance["nag"] else "",
        seed=(seed + int(beat.get("seed_offset") or 0)) % 2**64,
        crf=run["crf"] if run["crf"] >= 0 else output["crf"],
        width=width,
        height=height,
        frames=frames,
        fps=24,
        steps=speed["preset.steps"],
        sampler=recipe[0],
        scheduler=recipe[1],
        pictures=0,
        refpack_labels=[],
        voices=0,
        source_weights=models,
        source_guidance=guidance,
        source_enhancement=enhance,
        source_profile=profile,
        source_timeline=timeline,
        tokens=tokens,
        token_ids_sha256=hashlib.sha256(json.dumps(ids).encode()).hexdigest(),
    )
    return state, receipt


def variants(original, v4):
    """Keep Run, shot, model, empty selection, wiring and output ownership from the archive."""
    if node(original, "MMH3Models") != node(v4, "MMH3Models"):
        raise ValueError("Archive and v4 model settings differ")
    if node(v4, "MMH3VRAMProfile")["profile.tiled_vae"]:
        raise ValueError("Expected the untiled v4 profile")
    euler = deepcopy(original)
    node(euler, "MMH3VRAMProfile")["profile.tiled_vae"] = False
    er = deepcopy(euler)
    node(er, "MMH3SpeedPreset").update(ER)
    matched = deepcopy(er)
    for kind in ("MMH3VRAMProfile", "H3ForgeGuidance"):
        target = node(matched, kind)
        source = node(v4, kind)
        if target.keys() != source.keys():
            raise ValueError(f"Different {kind} fields in archive and v4")
        target.update({k: v for k, v in source.items() if k not in ("model", "options")})
    return {"original": original, "euler": euler, "er_sde_only": er, "er_sde": matched}


def changes(original, graph):
    """Record every edited input by graph node, including inactive settings."""
    return [
        dict(
            node=key,
            kind=n["class_type"],
            field=name,
            before=value,
            after=graph[key]["inputs"][name],
        )
        for key, n in original.items()
        for name, value in n["inputs"].items()
        if value != graph[key]["inputs"][name]
    ]


def write_json(file, data):
    raw = json.dumps(data, ensure_ascii=False, indent=2).encode() + b"\n"
    file.write_bytes(raw)
    return hashlib.sha256(raw).hexdigest()


def prepare(jobs, v4_path, tokenizer, output):
    paths = sorted(jobs.glob("int8-convrot_stock_s*.json"))
    if len(paths) != 3:
        raise ValueError("Expected the three archived stock graphs")
    v4_data = v4_path.read_bytes()
    v4 = json.loads(v4_data)
    seeds = set()
    for i, path in enumerate(paths, 1):
        folder = output / f"{i:02}"
        folder.mkdir()
        raw = path.read_bytes()
        original = json.loads(raw)
        _, source = archive_take(original, tokenizer)
        if source["sampler"] != "euler" or source["seed"] in seeds:
            raise ValueError("Expected three distinct Euler/Simple controls")
        seeds.add(source["seed"])
        (folder / "original.json").write_bytes(raw)
        cases = {}
        for name, graph in variants(original, v4).items():
            _, resolved = archive_take(graph, tokenizer)
            digest = (
                hashlib.sha256(raw).hexdigest()
                if name == "original"
                else write_json(folder / f"{name}.json", graph)
            )
            cases[name] = dict(sha256=digest, changes=changes(original, graph), resolved=resolved)
        write_json(
            folder / "receipt.json",
            dict(source=path.name, v4_sha256=hashlib.sha256(v4_data).hexdigest(), cases=cases),
        )
    return node(v4, "MMH3Models")


def index_packs(root):
    """Index local private source builds by content, independent of filenames."""
    packs = {}
    for path in (root / "packs").glob("*/*.safetensors"):
        with path.open("rb") as stream:
            packs[hashlib.file_digest(stream, "sha256").hexdigest()] = path
    return packs


def production_take(graph, assets, packs):
    """Verify the complete set bytes and read the pinned tensors without a network client."""
    from .native_h3 import take

    if render_serverless.inputs_for(graph).keys() != assets.keys():
        raise ValueError("Request assets and graph differ")
    with tempfile.TemporaryDirectory() as temporary:
        sets = Path(temporary)
        for name, asset in assets.items():
            if "layout" not in asset or not name.endswith(".references.safetensors"):
                raise ValueError("This sequence requires compiled RefPack sets only")
            if Path(name).name.split(".")[0] != asset["sha256"]:
                raise ValueError("RefPack filename and assembled digest differ")
            if {part["digest"] for part in asset["layout"]["parts"].values()} != set(
                asset["sources"]
            ):
                raise ValueError("RefPack layout and source pins differ")
            for digest, pin in asset["sources"].items():
                if (
                    digest not in packs
                    or digest != pin["sha256"]
                    or packs[digest].stat().st_size != pin["bytes"]
                ):
                    raise ValueError("Missing or mismatched full-resolution source RefPack")
            target = sets / name
            target.parent.mkdir(parents=True, exist_ok=True)
            render_serverless.assemble(asset["layout"], packs, target)
            render_serverless.verify(target, asset["sha256"], asset["bytes"])
        state, clip = take(graph, sets, None, int8=True)
    clip.update(
        source_profile=node(graph, "MMH3VRAMProfile"),
        source_negative=clip["negative"],
        negative=clip["negative"] if clip["source_guidance"]["nag"] else "",
    )
    return state, clip


def production_sequence(root, first, models, output):
    """Validate ten consecutive cut entries locally, retaining the pinned source layouts verbatim."""
    shots = json.loads((root / "cut.json").read_text())[first - 1 : first + 9]
    picks = set(json.loads((root / "select.json").read_text()))
    if first < 1 or len(shots) != 10:
        raise ValueError("Expected ten consecutive entries in the cut")
    packs = index_packs(root)
    output.mkdir()
    rows = []
    for i, entry in enumerate(shots, 1):
        key = entry["id"] + ("b" if entry["id"] in picks else "")
        folder = root / "takes" / key
        shot = json.loads((folder / "shot.json").read_text())
        raw = (folder / "request.json").read_bytes()
        request = json.loads(raw)
        graph = request["input"]["graph"]
        assets = request["input"]["assets"]
        source = deepcopy(graph)
        if node(graph, "MMH3Models").keys() != models.keys():
            raise ValueError("Unexpected production model fields")
        node(graph, "MMH3Models").update(models)
        _, clip = production_take(graph, assets, packs)
        if (clip["seed"], clip["frames"]) != (shot["seed"], shot["frames"]):
            raise ValueError("Request seed or frame count differs from selected shot")
        case = output / f"{i:02}"
        case.mkdir()
        (case / "original.json").write_bytes(raw)
        rows.append(
            dict(
                order=i,
                take=key,
                source_sha256=hashlib.sha256(raw).hexdigest(),
                request_sha256=write_json(case / "request.json", request),
                changes=changes(source, graph),
                **{
                    k: clip[k]
                    for k in ("seed", "frames", "width", "height", "pictures", "refpack_labels")
                },
                sets=[a["sha256"] for a in assets.values()],
                sources={
                    key: str(packs[key].relative_to(root))
                    for a in assets.values()
                    for key in a["sources"]
                },
            )
        )
    write_json(
        output / "manifest.json",
        dict(first=first, submit="after previous playable file", shots=rows),
    )


def main():
    from .h3_components import load_tokenizer

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jobs", required=True, type=Path)
    parser.add_argument("--v4", required=True, type=Path)
    parser.add_argument("--tokenizer", required=True, type=Path)
    parser.add_argument(
        "--output", required=True, type=Path, help="New private directory outside Git"
    )
    parser.add_argument(
        "--production", type=Path, help="Local folder with cut, selections, takes and packs"
    )
    parser.add_argument("--first", type=int, help="First cut entry to include, counting from one")
    args = parser.parse_args()
    if (args.first is None) != (args.production is None):
        parser.error("Supply --production and --first together")
    if args.output.resolve().is_relative_to(Path(__file__).resolve().parents[2]):
        parser.error("Keep private cases outside the repository")
    args.output.mkdir(mode=0o700)
    models = prepare(args.jobs, args.v4, load_tokenizer(args.tokenizer), args.output)
    print("Verified three 243-frame, 51,405-token controls and their derived cases")
    if args.production:
        production_sequence(args.production, args.first, models, args.output / "sequence")
        print(
            "Verified ten consecutive production requests with full source and assembled set digests"
        )


if __name__ == "__main__":
    main()
