"""Two disk-backed, sequential MMH3 loops. No shot tensors leave a loop node."""

import re
from pathlib import Path
from typing import Any

import comfy.model_management as mm
import comfy.samplers
import comfy.utils
import folder_paths
import nodes
import torch
from aiohttp import web
from comfy.nested_tensor import NestedTensor
from comfy_api.latest import Types
from comfy_extras.nodes_audio import VAEDecodeAudio
from comfy_extras.nodes_custom_sampler import (
    BasicGuider,
    BasicScheduler,
    Noise_EmptyNoise,
    RandomNoise,
    SamplerCustomAdvanced,
)
from comfy_extras.nodes_minimax_h3 import (
    MiniMaxH3AddGuide,
    MiniMaxH3ImageToVideo,
    MiniMaxH3ReferenceToVideo,
    align_frame_count,
    video_latent_t,
)
from comfy_extras.nodes_video import CreateVideo
from safetensors.torch import load_file, save_file
from server import PromptServer

from .assemble import MMH3AssembleScene
from .canvas import draft_canvas, exact_scale
from .cockpit import (
    MMH3EnhanceSettings,
    MMH3LongTake,
    MMH3Notify,
    MMH3ShotPrompts,
    MMH3ShotSettings,
    MMH3SpeedPreset,
    MMH3VRAMProfile,
    delete_speed_preset,
    format_prompt_file,
    save_speed_preset,
    saved_presets,
    seconds_to_frames,
)
from .frames import (
    SeedVR2Frames,
    enhancement_problems,
    load_interpolator,
    seedvr2_upscale,
    stream_enhanced,
)
from .frozen import frozen_sample
from .gpt_image import MMH3GPTImage
from .models import MMH3Models, models_of, owned
from .production import (
    StudioInterpolatePlacement,
    StudioLoadTake,
    StudioRepairDialogue,
    StudioSaveRepair,
    StudioUpscalePlacement,
)
from .references import (
    MMH3References,
    clip_refpack_receipt,
    describe_refpack_receipt,
    describe_refpack_windows,
    load_sets,
    prepare_set,
    refine_refpack_windows,
    take_refpack_windows,
)
from .runs import (
    Stopwatch,
    cleanup,
    clip_files,
    clip_span,
    covering,
    folder_name,
    has_clips,
    load_frame,
    move_to_rejected,
    next_clip,
    next_free_run,
    now_iso,
    parse_selection,
    read_manifest,
    run_base,
    run_directory,
    run_path,
    run_status,
    save_frame,
    saved_indices,
    shot_stem,
    take_start,
    timestamp,
    timing_line,
    write_json,
)
from .takes import (
    DRAFT_FRAMES,
    check_anchor,
    describe,
    encoded_prompt,
    forge_module,
    frozen_hand_overs,
    guidance,
    guided,
    plan_take,
    reference_prompts,
    refine_plan,
    refinement_description,
    seam_frames,
    take_condition,
    take_timing,
    window_layouts,
    windowed,
)
from .writer import (
    MMH3ShotPromptWriter,
    model_status,
    reference_prompts_for,
    resolve_aliases,
)

IF_EXISTS = ["error", "skip", "replace"]
COLOR_MATCH = ["off", "mkl", "hm", "reinhard", "mvgd", "hm-mvgd-hm", "hm-mkl-hm"]
SUFFIX = re.compile(r"[A-Za-z0-9_-][A-Za-z0-9_.-]*")


def condition(text_encoder, vae, prompt, width, height, frames, anchor, options, last_frame=None):
    result = MiniMaxH3ImageToVideo.execute(
        text_encoder, vae, prompt, width, height, frames, first_frame=anchor, last_frame=last_frame
    )
    if options.get("offload_text_encoder", False):
        mm.unload_model_and_clones(text_encoder.patcher)
    return result[0], result[1]


def reference_condition(
    text_encoder,
    vae,
    audio_vae,
    prompt,
    width,
    height,
    frames,
    reference_image,
    anchor,
    options,
    ref_image_size,
):
    positive, latent = MiniMaxH3ReferenceToVideo.execute(
        text_encoder,
        prompt,
        width,
        height,
        frames,
        ref_image_size=ref_image_size,
        vae=vae,
        audio_vae=audio_vae,
        ref_images={"ref_image_1": reference_image},
    )
    if anchor is not None:
        positive = MiniMaxH3AddGuide.execute(positive, latent, 0, vae=vae, image=anchor)[0]
    if options.get("offload_text_encoder", False):
        mm.unload_model_and_clones(text_encoder.patcher)
    return positive, latent


def generation_steps(options):
    sigmas = options.get("generation_sigmas")
    return len(sigmas) - 1 if sigmas else options.get("generation_steps", 30)


def sample(model, positive, latent, seed, options, refine=False, frozen=None):
    """`frozen` is (steps, bounds) from takes.frozen_hand_overs: the frozen hand-over of a one take."""
    prefix = "refine_" if refine else "generation_"
    steps = options.get(prefix + "steps", 8 if refine else 30)
    denoise = options.get("refine_denoise", 0.25) if refine else 1.0
    manual = None if refine else options.get("generation_sigmas")
    if manual:
        sigmas = torch.tensor(manual, dtype=torch.float32)
    else:
        sigmas = BasicScheduler.execute(
            model, options.get(prefix + "scheduler", "simple"), steps, denoise
        )[0]
    sampler = comfy.samplers.sampler_object(options.get(prefix + "sampler", "euler"))
    guider = BasicGuider.execute(model, positive)[0]
    noise = RandomNoise.execute(seed)[0]
    if frozen and not refine:

        def run(noise, sigmas, latent):
            return SamplerCustomAdvanced.execute(noise, guider, sampler, sigmas, latent)

        out, moved = frozen_sample(
            run, noise, Noise_EmptyNoise(), sigmas, latent, frozen[0], frozen[1], NestedTensor
        )
        told = [
            f"latent {bound} reads {reading:.2f}, "
            + ("left as drawn" if change is None else f"redone (moved {change:.3f})")
            for bound, (reading, change) in zip(frozen[1], moved, strict=False)
        ]
        print(
            f"[MMH3] frozen hand-over: {frozen[0]} of {len(sigmas) - 1} steps shared; "
            + "; ".join(told),
            flush=True,
        )
        return out
    return SamplerCustomAdvanced.execute(noise, guider, sampler, sigmas, latent)[1]


def decode(latent, video_vae, audio_vae, options):
    if options.get("tiled_vae", False):
        images = nodes.VAEDecodeTiled().decode(
            video_vae,
            latent,
            options["tile_size"],
            options["tile_overlap"],
            options["temporal_size"],
            options["temporal_overlap"],
        )[0]
    else:
        images = nodes.VAEDecode().decode(video_vae, latent)[0]
    audio = VAEDecodeAudio.execute(audio_vae, {"samples": latent["samples"].unbind()[1]})[0]
    return images, audio


def save_video(path, images, audio, fps, crf):
    temporary = path.with_suffix(".part.mp4")
    video = CreateVideo.execute(images, float(fps), audio)[0]
    video.save_to(
        str(temporary), format=Types.VideoContainer.MP4, codec=Types.VideoCodec.H264, crf=crf
    )
    temporary.replace(path)


def match_colors(image, reference, method, strength):
    """KJNodes' colour matcher; V2 takes the target first, the deprecated V1 takes the reference first."""
    if "ColorMatchV2" in nodes.NODE_CLASS_MAPPINGS:
        matched = nodes.NODE_CLASS_MAPPINGS["ColorMatchV2"].execute(
            image, reference, method, strength
        )[0]
    elif "ColorMatch" in nodes.NODE_CLASS_MAPPINGS:
        matched = nodes.NODE_CLASS_MAPPINGS["ColorMatch"]().colormatch(
            reference, image, method, strength
        )[0]
    else:
        raise RuntimeError("Colour matching needs ComfyUI-KJNodes (Color Match V2).")
    return (matched if matched.dim() == 4 else matched.unsqueeze(0)).float().cpu()


def write_workflow(directory, prompt, extra_pnginfo):
    """Each queue that writes into a run leaves its prompt and workflow there, so the folder explains itself."""
    if prompt is None and not isinstance(extra_pnginfo, dict):
        return None
    name = f"workflow-{timestamp()}.json"
    write_json(
        directory / name, {"prompt": prompt, "workflow": (extra_pnginfo or {}).get("workflow")}
    )
    return name


def preview_ui(directory, videos, text):
    subfolder = str(directory.relative_to(Path(folder_paths.get_output_directory()).resolve()))
    return {
        "text": text,
        "images": [
            {"filename": video, "subfolder": subfolder, "type": "output"} for video in videos
        ],
        "animated": tuple(True for _ in videos),
    }


def shot_guides(anchor, last_frame, frames):
    """A relay shot with references is a one-beat Ref2VA take: its start and end frames become guides."""
    return ([(0, anchor)] if anchor is not None else []) + (
        [(frames - 1, last_frame[:1])] if last_frame is not None else []
    )


def generate_one(
    directory,
    index,
    model,
    text_encoder,
    video_vae,
    audio_vae,
    prompt,
    width,
    height,
    frames,
    seed,
    anchor,
    options,
    crf,
    last_frame=None,
    anchor_offset=0,
    reference_path=None,
    watch=None,
    refs=None,
    sections="",
):
    """The scope boundary releases a whole shot before the next iteration. With references (MMH3 • References) the
    shot is conditioned on them, starting from the anchor frame as a guide instead of image-to-video."""
    watch = watch or Stopwatch()
    if refs:
        positive, latent = take_condition(
            text_encoder,
            video_vae,
            [prompt],
            [frames / 24],
            width,
            height,
            frames,
            shot_guides(anchor, last_frame, frames),
            options,
            sections,
            refs,
        )
    else:
        positive, latent = condition(
            text_encoder, video_vae, prompt, width, height, frames, anchor, options, last_frame
        )
    watch.lap("condition")
    latent = sample(model, positive, latent, seed, options)
    del positive
    watch.lap("sample")
    return save_sampled_one(
        directory,
        index,
        latent,
        video_vae,
        audio_vae,
        encoded_prompt(sections, prompt),
        seed,
        anchor,
        options,
        crf,
        anchor_offset,
        reference_path,
        watch,
    )


def save_sampled_one(
    directory,
    index,
    latent,
    video_vae,
    audio_vae,
    prompt,
    seed,
    anchor,
    options,
    crf,
    anchor_offset=0,
    reference_path=None,
    watch=None,
    extra_frames=None,
):
    """extra_frames maps PNG names to frame indices to keep from the decoded shot, such as a take's seams."""
    watch = watch or Stopwatch()
    stem = shot_stem(directory, index)
    video, audio_latent = latent["samples"].unbind()
    latent_path = directory / f"{stem}.safetensors"
    temporary = latent_path.with_suffix(".part.safetensors")
    save_file(
        {"video": video.cpu().contiguous(), "audio": audio_latent.cpu().contiguous()},
        str(temporary),
    )
    temporary.replace(latent_path)
    watch.lap("save")
    images, audio = decode(latent, video_vae, audio_vae, options)
    del latent, video, audio_latent
    watch.lap("decode")
    # The next shot starts from the anchor frame; a clone, not a view, lets the decoded batch go.
    offset = min(anchor_offset, len(images) - 1)
    last = images[len(images) - 1 - offset : len(images) - offset].clone().cpu()
    save_frame(directory / f"{stem}_last.png", last)
    if reference_path is not None:
        save_frame(reference_path, images[:1].clone().cpu())
    for name, frame in (extra_frames or {}).items():
        save_frame(directory / name, images[frame : frame + 1])
    if anchor is not None:
        save_frame(directory / f"{stem}_first.png", anchor)
    save_video(directory / f"{stem}.mp4", images, audio, 24, crf)
    watch.lap("save")
    return {
        "video": f"{stem}.mp4",
        "latent": latent_path.name,
        "last_frame": f"{stem}_last.png",
        "first_frame": f"{stem}_first.png" if anchor is not None else None,
        "prompt": prompt,
        "seed": seed,
        "frames": len(images),
        "anchor_offset": offset,
        "width": int(images.shape[2]),
        "height": int(images.shape[1]),
        "fps": 24,
        "timing": watch.record(),
    }


def refinement_enabled(options):
    # Old saved workflows coupled refinement to upscale. New generation-only
    # options explicitly initialize refine=False, so bypass means disabled.
    return (
        options.get("refine", options.get("upscale", False))
        and options.get("refine_denoise", 0.25) > 0
    )


def enhancement_active(options):
    return bool(
        options.get("upscale")
        or options.get("interpolate")
        or refinement_enabled(options)
        or options.get("pixel_upscale")
        or options.get("hdr")
    )


def suffix_name(text):
    """A sampler or scheduler name in the characters a suffix allows."""
    return re.sub(r"[^A-Za-z0-9._-]+", "-", str(text))


def derive_suffix(options):
    """'auto' suffixes name the enhancement after what it did, e.g. lat1.5-ref0.25-res_2s-beta57-8st-rife2x, so
    refinements that differ in sampler, scheduler or steps never share a name."""
    parts = []
    if options.get("upscale"):
        parts.append(f"lat{options['scale']:g}")
    if refinement_enabled(options):
        parts += [
            f"ref{options['refine_denoise']:g}",
            suffix_name(options.get("refine_sampler", "euler")),
            suffix_name(options.get("refine_scheduler", "simple")),
            f"{options.get('refine_steps', 8)}st",
        ]
    pixel = options.get("pixel_upscale") or {}
    pixel_size = (
        f"{pixel['width']}x{pixel['height']}" if "width" in pixel else f"{pixel.get('scale', 0):g}"
    )
    pixel_part = (
        [f"{'svr' if pixel['method'] == 'seedvr2' else 'vsr'}{pixel_size}"] if pixel else []
    )
    interp_part = []
    if options.get("interpolate"):
        name = (
            "fg"
            if options.get("interpolation_method") == "rtx"
            else Path(options["interpolation_model"]).stem.split("_")[0]
        )
        interp_part = [f"{name}{options['multiplier']}x"]
    # Named in the order they ran, so the two orders never share a suffix.
    rtx_last = options.get("interpolate_first") and pixel.get("method") == "rtx_vsr"
    parts += interp_part + pixel_part if rtx_last else pixel_part + interp_part
    if options.get("hdr"):
        parts.append(options["hdr"]["colorspace"].lower())
    return "-".join(parts) or "enhanced"


def enhancement_settings(options):
    keys = (
        "speed_preset",
        "refine",
        "refine_denoise",
        "refine_steps",
        "refine_sampler",
        "refine_scheduler",
        "upscale",
        "upscale_model",
        "scale",
        "pixel_upscale",
        "interpolate",
        "interpolation_method",
        "interpolation_model",
        "multiplier",
        "trim_rife_padding",
        "hdr",
        "chunk_frames",
        "interpolate_first",
    )
    return {key: options[key] for key in keys if key in options}


def refined_anchor(directory, manifest, index, suffix):
    """The previous shot's refined anchor frame, so refined shots meet at their seams the way generated ones do.
    Returns (frame, None), (None, why not), or (None, None) when the shot did not continue the one before."""
    record = manifest["clips"][str(index)]
    before = covering(manifest).get(index - 1)
    previous = manifest["clips"].get(str(before)) if before else None
    if index == 1 or previous is None or not record.get("first_frame"):
        return None, None
    refined = previous.get("enhancements", {}).get(suffix, {}).get("last_frame")
    if not refined:
        return None, f"shot {before} has no {suffix!r} refinement"
    frame = load_frame(directory / refined)
    if record.get("color_match"):
        method, strength = record["color_match"]
        return match_colors(
            frame, load_frame(directory / "color_reference.png"), method, strength
        ), None
    if not torch.equal(
        load_frame(directory / record["first_frame"]),
        load_frame(directory / previous["last_frame"]),
    ):
        return None, "its colour match was not recorded"
    return frame, None


def take_settings(record, options):
    """The Long take node's current settings, or the ones the take was generated with when it is set to relay."""
    return options.get("take") or record["take"]["settings"]


def take_bodies(take):
    sections = take["settings"].get("reference_sections", "")
    return [
        beat.get(
            "body",
            beat["prompt"].removeprefix(f"{sections}\n\n"),
        )
        for beat in take["beats"]
    ]


def take_refinement_plan(record, options, plan, width, height, refpack, prompts):
    take = record["take"]
    settings = take_settings(record, options)
    beats = take["beats"]
    if refpack is not None and take.get("refpack_sets") and len(beats) > 1:
        return refine_refpack_windows(
            refpack,
            prompts,
            [beat["seconds"] for beat in beats],
            width,
            height,
            plan,
            settings,
            [beat.get("refpack_labels") for beat in beats],
        )
    return refine_plan(plan, settings), None, None


def take_refinement(directory, record, model, text_encoder, video_vae, shape, anchor, options):
    """A take refines in one windowed pass at the upscaled size, with its beats and guides, so seams stay closed."""
    take = record["take"]
    plan = {**take["plan"], "frames": record["frames"], "latent_t": shape[2]}
    beats = take["beats"]
    guides = ([(0, anchor)] if anchor is not None else []) + [
        (frame, load_frame(directory / beat["end_frame"]))
        for frame, beat in zip(seam_frames(plan), beats, strict=False)
        if beat.get("end_frame")
    ]
    sections = take["settings"].get("reference_sections", "")
    saved = {"sets": take.get("refpack_sets", []), "pictures": take.get("references", [])}
    refpack = record_references(directory, saved, video_vae)
    prompts = take_bodies(take)
    seconds = [beat["seconds"] for beat in beats]
    width, height = shape[-1] * 16, shape[-2] * 16
    refined, selection, _ = take_refinement_plan(
        record, options, plan, width, height, refpack, prompts
    )
    positive = take_condition(
        text_encoder,
        video_vae,
        prompts,
        seconds,
        width,
        height,
        record["frames"],
        guides,
        options,
        sections,
        refpack,
        selection,
    )[0]
    return positive, windowed(model, refined)


def enhance_one(
    directory,
    record,
    model,
    text_encoder,
    video_vae,
    audio_vae,
    options,
    suffix,
    crf,
    interp,
    positive_override=None,
    reference_image=None,
    ref_image_size="match",
    anchor=None,
    replace_index=None,
):
    if not record.get("latent"):
        raise ValueError(
            f"{record['video']}: its latent was deleted after assembly, so it can't be enhanced again."
        )
    watch = Stopwatch()
    tensors = load_file(str(directory / record["latent"]), device="cpu")
    video, original_audio = tensors["video"], tensors["audio"]
    del tensors
    watch.lap("load")
    if options.get("upscale", False):
        folder_paths.get_full_path_or_raise("latent_upscale_models", options["upscale_model"])
        upscale = nodes.NODE_CLASS_MAPPINGS["MinimaxH3LatentUpscaler3D"]
        video = upscale.execute(
            {"samples": video},
            options["upscale_model"],
            {"mode": "scale by multiplier", "scale": latent_scale(video, options["scale"])},
            32,
            True,
            "cuda",
            "fp16",
            options.get("offload_upscaler", True),
        )[0]["samples"]
        watch.lap("latent upscale")
    refine_model = model
    if refinement_enabled(options):
        if positive_override is None:
            if anchor is None and record["first_frame"]:
                anchor = load_frame(directory / record["first_frame"])
            end = load_frame(directory / record["end_frame"]) if record.get("end_frame") else None
            # A refinement is guided by the same negatives when its model line has an H3 Forge NAG node too.
            beats = record["take"]["beats"] if record.get("take") else [record]
            refine_model = guided(
                model, text_encoder, [beat.get("negative") for beat in beats], options, needed=False
            )
            if record.get("take"):
                positive, refine_model = take_refinement(
                    directory,
                    record,
                    refine_model,
                    text_encoder,
                    video_vae,
                    video.shape,
                    anchor,
                    options,
                )
            elif record.get("references"):
                saved = record["references"]
                refpack = record_references(directory, saved, video_vae)
                sections = saved.get("sections", "")
                body = record["prompt"].removeprefix(f"{sections}\n\n")
                positive = take_condition(
                    text_encoder,
                    video_vae,
                    [body],
                    [record["frames"] / 24],
                    video.shape[-1] * 16,
                    video.shape[-2] * 16,
                    record["frames"],
                    shot_guides(anchor, end, record["frames"]),
                    options,
                    sections,
                    refpack,
                )[0]
            elif reference_image is None:
                positive = condition(
                    text_encoder,
                    video_vae,
                    record["prompt"],
                    video.shape[-1] * 16,
                    video.shape[-2] * 16,
                    record["frames"],
                    anchor,
                    options,
                    end,
                )[0]
            else:
                positive = reference_condition(
                    text_encoder,
                    video_vae,
                    audio_vae,
                    record["prompt"],
                    video.shape[-1] * 16,
                    video.shape[-2] * 16,
                    record["frames"],
                    reference_image,
                    anchor,
                    options,
                    ref_image_size,
                )[0]
            del anchor, end
        else:
            positive = positive_override
        watch.lap("condition")
        latent = {
            "samples": NestedTensor((video, original_audio)),
            "noise_mask": NestedTensor((torch.ones_like(video), torch.zeros_like(original_audio))),
        }
        refined = sample(refine_model, positive, latent, record["seed"], options, refine=True)
        video = refined["samples"].unbind()[0]
        del positive, latent, refined, refine_model
        watch.lap("refine")
    # Audio is restored exactly from the saved first pass, even after refinement.
    latent = {"samples": NestedTensor((video, original_audio))}
    images, audio = decode(latent, video_vae, audio_vae, options)
    del latent, video, original_audio
    watch.lap("decode")
    extra, last_frame = {}, None
    if refinement_enabled(options):
        # The next shot's refinement starts from this frame, as its generation started from the unrefined one.
        offset = min(record.get("anchor_offset", 0), len(images) - 1)
        extra["last_frame"] = f"{Path(record['video']).stem}_{suffix}_last.png"
        last_frame = images[len(images) - 1 - offset : len(images) - offset].clone()
    pixel = options.get("pixel_upscale") or {}
    if pixel.get("method") == "seedvr2" and record.get("take"):
        # Upscaled slice by slice as the frames are written; its time lands in the stages that read it.
        images = SeedVR2Frames(images, pixel)
    elif pixel.get("method") == "seedvr2":
        images = seedvr2_upscale(images, pixel)
        watch.lap("seedvr2")
    path = directory / f"{Path(record['video']).stem}_{suffix}.mp4"
    if path.exists() and replace_index is None:
        raise FileExistsError(f"{path.name} already exists; choose another enhancement suffix.")
    temporary = path.with_suffix(".part.mp4")
    result = stream_enhanced(temporary, images, record["fps"], audio, options, crf, interp, watch)
    if replace_index is not None:
        prior = record.get("enhancements", {}).get(suffix, {}).get("video", path.name)
        move_to_rejected(
            directory, [directory / prior], f"enhancement-{suffix}-shot{replace_index:04d}"
        )
    temporary.replace(path)
    if last_frame is not None:
        save_frame(directory / extra["last_frame"], last_frame)
    return {
        "video": path.name,
        **result,
        **extra,
        "created": now_iso(),
        "settings": enhancement_settings(options),
        "timing": watch.record(),
    }


class MMH3Run:
    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {"run_name": ("STRING", {"default": "sequence_001"})},
            "optional": {
                "run_number": (
                    "INT",
                    {
                        "default": 0,
                        "min": 0,
                        "max": 9999,
                        "control_after_generate": "fixed",
                        "tooltip": "Appended as _NNN; 0 leaves the name as typed. Increment gives "
                        "every queue that generates a new take.",
                    },
                ),
                "next_free": (
                    "BOOLEAN",
                    {
                        "default": False,
                        "tooltip": (
                            "Generating from shot 1 into a folder that already has takes moves on to the next free number."
                        ),
                    },
                ),
                "draft": (
                    "BOOLEAN",
                    {
                        "default": False,
                        "tooltip": (
                            "Half resolution and shots of at most 5 s, in a separate _draft folder."
                        ),
                    },
                ),
                "seed_from_run": (
                    "BOOLEAN",
                    {"default": False, "tooltip": "Adds 1000 × run number to every seed."},
                ),
                "validate_only": (
                    "BOOLEAN",
                    {
                        "default": False,
                        "tooltip": (
                            "Every stage checks its inputs, files and models, reports, and stops before sampling."
                        ),
                    },
                ),
                "notes": (
                    "STRING",
                    {
                        "default": "",
                        "multiline": True,
                        "placeholder": "Saved as notes.md in the run.",
                    },
                ),
                "project": (
                    "STRING",
                    {
                        "default": "",
                        "tooltip": (
                            "With scene and shot, the run saves under output/production/projects, mirroring the production "
                            "folders. All three empty: a scratch run in output/MMH3_sequences."
                        ),
                    },
                ),
                "scene": (
                    "STRING",
                    {"default": "", "tooltip": "The scene folder, such as Morning arrival."},
                ),
                "shot": (
                    "STRING",
                    {"default": "", "tooltip": ("The shot folder, such as SH07-Arrival.")},
                ),
                # Both last, so graphs saved before them keep their widget values in place; -1 keeps the old wiring.
                "seed": (
                    "INT",
                    {
                        "default": -1,
                        "min": -1,
                        "max": 0xFFFFFFFFFFFFFFFF,
                        "control_after_generate": "fixed",
                        "tooltip": (
                            "Base seed of the run; shot N uses seed + N - 1. -1 leaves it to the base_seed "
                            "input on Generate takes."
                        ),
                    },
                ),
                "crf": (
                    "INT",
                    {
                        "default": -1,
                        "min": -1,
                        "max": 51,
                        "tooltip": (
                            "Video quality of every file the run saves (generate, enhance, assemble): lower is better. -1 leaves "
                            "it to the crf inputs on those nodes."
                        ),
                    },
                ),
            },
        }

    RETURN_TYPES = ("MMH3_RUN", "MMH3_OPTIONS")
    RETURN_NAMES = ("run", "options")
    FUNCTION = "select"
    CATEGORY = "MMH3/Shots"

    def select(
        self,
        run_name,
        run_number=0,
        next_free=False,
        draft=False,
        seed_from_run=False,
        validate_only=False,
        notes="",
        project="",
        scene="",
        shot="",
        seed=-1,
        crf=-1,
    ):
        base = run_base(run_name, project, scene, shot)
        name = folder_name(base, run_number, draft)
        directory = run_directory(name)
        if notes.strip():
            path, text = directory / "notes.md", notes.strip() + "\n"
            if not path.exists() or path.read_text() != text:
                path.write_text(text)
        options = {
            "run_base": base,
            "run_number": run_number,
            "next_free": next_free,
            "draft": draft,
            "seed_from_run": seed_from_run,
            "validate_only": validate_only,
        }
        if seed >= 0:
            options["seed"] = seed
        if crf >= 0:
            options["crf"] = crf
        return name, options


SHOT_INPUT_OWNERS = {
    "width": "Ignored when MMH3 • Shot settings is on the options wire.",
    "height": "Ignored when MMH3 • Shot settings is on the options wire.",
    "frames_per_shot": "Ignored when MMH3 • Shot settings is on the options wire.",
    "base_seed": "Ignored when MMH3 • Run's seed is 0 or more.",
    "crf": "Ignored when MMH3 • Run's crf is 0 or more.",
}
SHOT_INPUTS = {
    "width": ("INT", {"default": 1344, "min": 32, "max": 8192, "step": 32}),
    "height": ("INT", {"default": 768, "min": 32, "max": 8192, "step": 32}),
    "frames_per_shot": ("INT", {"default": 243, "min": 5, "max": 3600, "step": 17}),
    "base_seed": ("INT", {"default": 42, "min": 0, "max": 0xFFFFFFFFFFFFFFFF}),
    "crf": ("INT", {"default": 18, "min": 0, "max": 51}),
}


def latent_scale(video, scale):
    """The latent upscale snapped to a size of exactly the canvas's shape where one is near (576x1024 x1.4 gives x1.5,
    864x1536), since the upscaler otherwise picks the nearest grid size and can leave 9:16 slightly off."""
    height, width = video.shape[-2] * 16, video.shape[-1] * 16
    snapped = exact_scale(width, height, scale)
    if snapped != scale:
        print(
            f"[MMH3] latent upscale ×{scale:g} -> ×{snapped:.4g}: {round(width * snapped)}×{round(height * snapped)} "
            f"keeps {width}×{height} exactly in shape"
        )
    return snapped


def reject_from(directory, manifest, start, action):
    """Move the saved record at `start` and every later one to _rejected, and say so."""
    later = [index for index in saved_indices(manifest) if index >= start]
    moved = move_to_rejected(
        directory,
        [f for index in later for f in clip_files(directory, index)],
        f"{action.replace(' ', '-')}-shot{start:04d}",
    )
    for index in later:
        rejected = manifest["clips"].pop(str(index))
        manifest.setdefault("rejected", []).append(
            {
                "shot": index,
                "seed": rejected.get("seed"),
                "at": now_iso(),
                "folder": str(moved.relative_to(directory)) if moved else None,
            }
        )
    write_json(directory / "manifest.json", manifest)
    return f"Moved shots {later} to {moved.relative_to(directory)}." if moved else ""


def shot_count_of(options, specs, first):
    """shot_count comes from MMH3 • Long take through options. Without it (the node is bypassed) the take is every
    box from first up to the last one with text."""
    if options.get("shot_count"):
        return options["shot_count"]
    last = max((spec["index"] for spec in specs if spec["prompt"]), default=0)
    if last < first:
        raise ValueError(
            f"No shot from {first} on has a prompt, and MMH3 • Long take, which sets shot_count, is bypassed."
        )
    return last - first + 1


def record_references(directory, saved, vae):
    """Rebuild the reference chain used by a saved shot or take."""
    bundle = {
        "set": load_sets(saved.get("sets", [])),
        "pictures": [load_frame(directory / name) for name in saved.get("pictures", [])],
    }
    return prepare_set(bundle, vae)


def save_references(directory, stem, refs):
    pictures = []
    for batch in refs["pictures"]:
        for image in batch:
            name = f"{stem}_reference_{len(pictures) + 1}.png"
            save_frame(directory / name, image[None])
            pictures.append(name)
    return {
        "sets": refs["set_files"],
        "pictures": pictures,
        "revision": refs["revision"],
    }


def active_references(references):
    return references if references and references.get("table") else None


def write_run_prompts(directory, manifest, shots):
    records = [
        {**record, "index": int(index)}
        for index, record in sorted(manifest["clips"].items(), key=lambda item: int(item[0]))
    ]
    (directory / "prompts.txt").write_text(
        format_prompt_file(shots["prompt_set"], shots["shots"], records), encoding="utf-8"
    )


MODEL_SOCKETS = {
    "text_encoder": ("CLIP", {"lazy": True}),
    "video_vae": ("VAE", {"lazy": True}),
    "audio_vae": ("VAE", {"lazy": True}),
    "models": (
        "MMH3_MODELS",
        {"tooltip": "From MMH3 • Models: the text encoder and both VAEs on one wire."},
    ),
}


class MMH3GenerateTakes:
    @classmethod
    def INPUT_TYPES(cls):
        lazy = {"lazy": True}
        return {
            "required": {
                "run": ("MMH3_RUN",),
                "options": ("MMH3_OPTIONS",),
                "model": ("MODEL", lazy),
                "shots": (
                    "MMH3_SHOTS",
                    {
                        "tooltip": "From MMH3 • Shot prompts, which also sets first_shot. MMH3 • Long take sets shot_count."
                    },
                ),
            },
            "optional": {
                # First among the optional inputs, so saved widget values keep their places. Shot settings on the options
                # wire sets the size and length, and Run the seed and crf; then these are ignored.
                **{
                    name: (kind, {**spec, "tooltip": SHOT_INPUT_OWNERS[name]})
                    for name, (kind, spec) in SHOT_INPUTS.items()
                },
                **MODEL_SOCKETS,
                "first_frame": (
                    "IMAGE",
                    {
                        "tooltip": (
                            "Pins the first frame of the first shot. Each shot also gets its own optional last_frame_N socket."
                        )
                    },
                ),
                "if_exists": (
                    IF_EXISTS,
                    {
                        "tooltip": (
                            "skip keeps saved takes whose prompt and size still match; replace moves the take and every "
                            "later one to _rejected and generates again."
                        )
                    },
                ),
                "action": (
                    ["generate", "reroll last"],
                    {
                        "tooltip": (
                            "reroll last moves the last saved take to _rejected and makes a new take of that shot with seed + 1."
                        )
                    },
                ),
                "anchor_offset": (
                    "INT",
                    {
                        "default": 0,
                        "min": 0,
                        "max": 48,
                        "tooltip": (
                            "Start the next shot this many frames before the end; seamless assembly drops the frames after it."
                        ),
                    },
                ),
                "color_match": (
                    COLOR_MATCH,
                    {
                        "tooltip": (
                            "Match each anchor frame to the run’s first frame before it starts the next shot, against drift."
                        )
                    },
                ),
                "color_match_strength": (
                    "FLOAT",
                    {"default": 1.0, "min": 0.0, "max": 2.0, "step": 0.05},
                ),
                "references": (
                    "MMH3_REFERENCES",
                    {
                        "tooltip": (
                            "From MMH3 • References: RefPack sets (named by alias in the boxes) or plain pictures (<Picture N>) "
                            "condition every shot, relay or one take."
                        )
                    },
                ),
                "anchor_images": ("IMAGE",),
                "anchor_audio": ("AUDIO",),
                "anchor_frame": (
                    "INT",
                    {"default": 0, "min": 0, "tooltip": "Zero-based start in this take."},
                ),
                "anchor_frames": (
                    "INT",
                    {
                        "default": 0,
                        "min": 0,
                        "tooltip": "Approved span. Leave zero without a guide.",
                    },
                ),
            },
            "hidden": {"prompt": "PROMPT", "extra_pnginfo": "EXTRA_PNGINFO"},
        }

    RETURN_TYPES = ("MMH3_RUN",)
    FUNCTION = "generate"
    CATEGORY = "MMH3/Shots"
    OUTPUT_NODE = True

    @classmethod
    def IS_CHANGED(cls, **kwargs):
        return float("nan")

    def check_lazy_status(
        self,
        options,
        model=None,
        text_encoder=None,
        video_vae=None,
        audio_vae=None,
        models=None,
        **kwargs,
    ):
        if options.get("validate_only"):
            return []
        needed = [("model", model)] + (
            []
            if models
            else [
                ("text_encoder", text_encoder),
                ("video_vae", video_vae),
                ("audio_vae", audio_vae),
            ]
        )
        return [name for name, value in needed if value is None]

    def generate(self, run, options, **kwargs):
        try:
            result = self.generate_takes(run, options, **kwargs)
            # The page resyncs its run number only when next-free moved the take to another folder.
            for moved in result["ui"].get("mmh3_run", []):
                moved["reassigned"] = result["result"][0] != run
            return result
        except (ValueError, FileExistsError) as error:
            if options.get("validate_only"):
                return {
                    "ui": {"text": [f"Validate only: generation would fail. {error}"]},
                    "result": (run,),
                }
            raise

    def generate_takes(
        self,
        run,
        options,
        model,
        shots: dict[str, Any],
        text_encoder=None,
        video_vae=None,
        audio_vae=None,
        models=None,
        width=1344,
        height=768,
        frames_per_shot=243,
        base_seed=42,
        crf=18,
        first_frame=None,
        if_exists="error",
        action="generate",
        anchor_offset=0,
        color_match="off",
        color_match_strength=1.0,
        prompt=None,
        extra_pnginfo=None,
        references=None,
        anchor_images=None,
        anchor_audio=None,
        anchor_frame=0,
        anchor_frames=0,
        **last_frames,
    ):
        notes = []
        text_encoder, video_vae, audio_vae = models_of(models, text_encoder, video_vae, audio_vae)
        width, height = owned(options, "width", width), owned(options, "height", height)
        frames_per_shot = owned(options, "frames_per_shot", frames_per_shot)
        base_seed, crf = owned(options, "seed", base_seed), owned(options, "crf", crf)
        refs = active_references(references)
        # The scene's start and end frame may come from MMH3 • References; Generate's own sockets win.
        if first_frame is None and references:
            first_frame = references.get("start_frame")
        scene_end = references.get("end_frame") if references else None
        # Each shot can supply a last_frame_N alongside first_frame.
        shots = {
            **shots,
            "shots": [
                {**spec, "end_frame": last_frames.get(f"last_frame_{spec['index']}")}
                for spec in shots["shots"]
            ],
        }
        first_shot, specs = shots["first_shot"], shots["shots"]
        number = options.get("run_number", 0)
        if (
            options.get("next_free")
            and action == "generate"
            and first_shot == 1
            and has_clips(run_path(run))
        ):
            previous = run
            run, number = next_free_run(
                options.get("run_base", run), number, options.get("draft", False)
            )
            notes.append(f"{previous} already has takes, so this take goes in {run}.")
        directory = run_path(run)
        manifest = read_manifest(directory)
        saved = saved_indices(manifest)
        covered = covering(manifest)
        if options.get("draft"):
            width, height = draft_canvas(width, height)
        anchor = None
        if anchor_images is not None or anchor_audio is not None or anchor_frames or anchor_frame:
            if not options.get("take"):
                raise ValueError("Use one take to anchor movement or sound.")
            anchor = (anchor_frame, anchor_frames, anchor_images, anchor_audio)
        if options.get("take"):
            return self.generate_take(
                run,
                number,
                notes,
                options,
                directory,
                manifest,
                model,
                text_encoder,
                video_vae,
                audio_vae,
                shots,
                width,
                height,
                frames_per_shot,
                base_seed,
                crf,
                first_frame,
                if_exists,
                action,
                color_match,
                color_match_strength,
                prompt,
                extra_pnginfo,
                refs,
                scene_end,
                anchor,
            )
        if action == "reroll last":
            if not saved:
                raise ValueError("There is no saved take to reroll.")
            if "take" in manifest["clips"][str(saved[-1])]:
                raise ValueError(
                    f"Shot {saved[-1]} is a long take; set Long take to one take to reroll it."
                )
            indices = [saved[-1]]
        else:
            first_shot = first_shot or next_clip(manifest)
            indices = list(
                range(first_shot, first_shot + shot_count_of(options, specs, first_shot))
            )
        if len(specs) < indices[-1]:
            raise ValueError(f"Shot {indices[-1]} needs a prompt, but there are only {len(specs)}.")
        if (
            scene_end is not None
            and action == "generate"
            and specs[indices[-1] - 1].get("end_frame") is None
        ):
            specs = [
                *specs[: indices[-1] - 1],
                {**specs[indices[-1] - 1], "end_frame": scene_end},
                *specs[indices[-1] :],
            ]
        empty = [index for index in indices if not specs[index - 1]["prompt"]]
        if empty:
            raise ValueError(f"Shots {empty} have empty prompts.")

        plan: list[dict[str, Any]] = []
        for index in indices:
            spec = specs[index - 1]
            frames = (
                seconds_to_frames(spec["seconds"])
                if spec["seconds"]
                else align_frame_count(frames_per_shot)
            )
            if options.get("draft"):
                frames = min(frames, DRAFT_FRAMES)
            seed = (
                base_seed
                + index
                - 1
                + spec["seed_offset"]
                + (1000 * number if options.get("seed_from_run") else 0)
            )
            plan.append(
                {
                    "index": index,
                    "spec": spec,
                    "frames": frames,
                    "seed": seed % 2**64,
                    "prompt": spec["prompt"],
                    "sections": "",
                }
            )
        existing = [
            p["index"] for p in plan if p["index"] in covered or clip_files(directory, p["index"])
        ]
        inside = [index for index in existing if covered.get(index, index) != index]
        if inside and if_exists != "replace":
            raise ValueError(
                f"Beats {inside} belong to the long take saved as shot {covered[inside[0]]}; set Long take to "
                "one take to regenerate it, or replace it."
            )
        keep, replace_from = set(), None
        if action == "reroll last":
            old = manifest["clips"][str(indices[0])]
            plan[0]["seed"] = (old["seed"] + 1) % 2**64
            plan[0]["rerolls"] = old.get("rerolls", 0) + 1
        elif existing and if_exists == "error":
            raise FileExistsError(
                f"Shots {existing} already have files. Use a new run, start after the saved "
                "shots, or set if_exists to skip or replace."
            )
        if existing and if_exists == "skip" and action != "reroll last":
            for p in plan:
                if p["index"] not in existing:
                    continue
                record = manifest["clips"].get(str(p["index"]))
                if record is None:
                    raise FileExistsError(
                        f"Shot {p['index']} has files but no manifest record; clear them by hand."
                    )
                supplied = shots.get("reference_sections") or ""
                same_text = (
                    record.get("source_prompt") == p["spec"]["inline_prompt"]
                    and record.get("references", {}).get("revision") == refs["revision"]
                    # Sections written elsewhere are part of the text: a change to them is a new take.
                    and (not supplied or record.get("references", {}).get("sections") == supplied)
                    if refs
                    else record.get("prompt") == p["prompt"]
                )
                same = (
                    same_text
                    and record.get("frames") == p["frames"]
                    and (record.get("width"), record.get("height")) == (width, height)
                    and (record.get("rerolls") or record.get("seed") == p["seed"])
                )
                if not same:
                    raise ValueError(
                        f"Shot {p['index']} was saved with a different prompt, length, size or seed. "
                        "Set if_exists to replace, or use a new run."
                    )
                keep.add(p["index"])
        elif existing and action != "reroll last":
            # Replacing part of a take replaces the whole take.
            replace_from = min(covered.get(index, index) for index in existing)

        first = plan[0]["index"]
        if first > 1 and (
            first - 1 not in covered
            or (replace_from is not None and covered[first - 1] >= replace_from)
        ):
            raise ValueError(
                f"Shot {first - 1} is not saved, so shot {first} has nothing to continue from."
            )
        pending = [p for p in plan if p["index"] not in keep]
        if options.get("validate_only"):
            lines = [
                f"Validate only: {run}, shots {indices[0]}–{indices[-1]} at {width}×{height}.",
                *notes,
            ]
            for p in plan:
                extra = " (kept)" if p["index"] in keep else ""
                extra += ", last frame" if p["spec"].get("end_frame") is not None else ""
                lines.append(
                    f"shot {p['index']}: {p['frames']} frames ({p['frames'] / 24:.1f} s), seed {p['seed']}{extra}"
                )
            if refs:
                lines.append("References: " + refs["preview"].replace("\n", "\n  "))
                if refs["set_files"] and refs["pictures"]:
                    lines.append("Reference token counts need the connected pictures encoded.")
                elif refs["set_files"]:
                    for p in pending:
                        receipt = clip_refpack_receipt(refs["set"], width, height, p["frames"])
                        lines.append(f"Shot {p['index']}: {describe_refpack_receipt(receipt)}")
            if replace_from is not None:
                lines.append(
                    f"replace would move shot {replace_from} and every later shot to _rejected."
                )
            return {
                "ui": {"text": ["\n".join(lines)], "mmh3_run": [{"run": run, "number": number}]},
                "result": (run,),
            }

        if refs and pending:
            bodies, sections = reference_prompts_for(
                shots, [p["spec"] for p in pending], refs, "relay", prompt
            )
            for p, body, shared in zip(pending, bodies, sections, strict=True):
                p.update(prompt=body, sections=shared)
        refpack = prepare_set(refs, video_vae) if refs and pending else None
        if refpack is not None and refs["set_files"]:
            for p in pending:
                p["refpack_tokens"] = clip_refpack_receipt(refpack, width, height, p["frames"])
        guidance(
            model, [p["spec"].get("negative") for p in plan if p["index"] not in keep], options
        )
        directory.mkdir(parents=True, exist_ok=True)
        if action == "reroll last" or replace_from is not None:
            notes.append(
                reject_from(
                    directory,
                    manifest,
                    indices[0] if action == "reroll last" else replace_from,
                    action,
                )
            )
        workflow = write_workflow(directory, prompt, extra_pnginfo)
        reference_path = directory / "color_reference.png"
        if color_match != "off" and not reference_path.exists() and first_frame is not None:
            save_frame(reference_path, first_frame[:1])
        if first > 1:
            anchor = load_frame(
                directory / manifest["clips"][str(covered[first - 1])]["last_frame"]
            )
        else:
            anchor = first_frame[:1].clone().cpu() if first_frame is not None else None
        progress = comfy.utils.ProgressBar(len(plan))
        videos, timings = [], []
        for count, p in enumerate(plan, 1):
            nodes.before_node_execution()
            index, spec = p["index"], p["spec"]
            if index in keep:
                anchor = load_frame(directory / manifest["clips"][str(index)]["last_frame"])
                progress.update_absolute(count)
                continue
            watch = Stopwatch()
            start_frame = anchor
            if (
                anchor is not None
                and index > 1
                and color_match != "off"
                and reference_path.exists()
            ):
                start_frame = match_colors(
                    anchor, load_frame(reference_path), color_match, color_match_strength
                )
            needs_reference = color_match != "off" and not reference_path.exists()
            shot_model = guided(model, text_encoder, [spec.get("negative")], options)
            record = generate_one(
                directory,
                index,
                shot_model,
                text_encoder,
                video_vae,
                audio_vae,
                p["prompt"],
                width,
                height,
                p["frames"],
                p["seed"],
                start_frame,
                options,
                crf,
                spec.get("end_frame"),
                anchor_offset,
                reference_path if needs_reference else None,
                watch,
                refpack,
                p["sections"],
            )
            timings.append(timing_line(f"shot {index}", record["timing"]))
            record.update(
                {
                    "text": spec["text"],
                    "seed_offset": spec["seed_offset"],
                    "seconds": spec["seconds"],
                    "negative": spec.get("negative", ""),
                    "created": now_iso(),
                }
            )
            if "refpack_tokens" in p:
                record["refpack_tokens"] = p["refpack_tokens"]
            if workflow:
                record["workflow"] = workflow
            if start_frame is not anchor:
                # Enhance repeats this correction when it chains refined anchor frames.
                record["color_match"] = [color_match, color_match_strength]
            if p.get("rerolls"):
                record["rerolls"] = p["rerolls"]
            if refs:
                record["source_prompt"] = spec["inline_prompt"]
                record["references"] = save_references(directory, shot_stem(directory, index), refs)
                record["references"]["sections"] = p["sections"]
            if spec.get("end_frame") is not None:
                record["end_frame"] = f"{shot_stem(directory, index)}_end.png"
                save_frame(directory / record["end_frame"], spec["end_frame"][:1])
            manifest["clips"][str(index)] = record
            manifest["prompt_set"] = shots["prompt_set"]
            write_run_prompts(directory, manifest, shots)
            write_json(directory / "manifest.json", manifest)
            anchor = load_frame(directory / record["last_frame"])
            videos.append(record["video"])
            cleanup(options)
            progress.update_absolute(count)
        kept = f"Kept the saved takes of shots {sorted(keep)}." if keep else ""
        text = "\n".join(
            [
                " ".join(filter(None, [f"Saved {len(videos)} takes in {run}.", kept, *notes])),
                *timings,
            ]
        )
        return {
            "ui": {
                **preview_ui(directory, videos, [text]),
                "mmh3_run": [{"run": run, "number": number}],
            },
            "result": (run,),
        }

    def generate_take(
        self,
        run,
        number,
        notes,
        options,
        directory,
        manifest,
        model,
        text_encoder,
        video_vae,
        audio_vae,
        shots,
        width,
        height,
        frames_per_shot,
        base_seed,
        crf,
        first_frame,
        if_exists,
        action,
        color_match,
        color_match_strength,
        prompt,
        extra_pnginfo,
        refs=None,
        scene_end=None,
        interior=None,
    ):
        """The selected shots as the beats of one take, saved under the first beat's number."""
        specs, covered = shots["shots"], covering(manifest)
        first, old = take_start(manifest, shots["first_shot"], action)
        rerolls = 0
        last = (
            old["take"]["covers"][1]
            if old is not None
            else first + shot_count_of(options, specs, first) - 1
        )
        if len(specs) < last:
            raise ValueError(f"Shot {last} needs a prompt, but there are only {len(specs)}.")
        beats = specs[first - 1 : last]
        if scene_end is not None and old is None and beats[-1].get("end_frame") is None:
            beats = [*beats[:-1], {**beats[-1], "end_frame": scene_end}]
        empty = [beat["index"] for beat in beats if not beat["prompt"]]
        if empty:
            raise ValueError(f"Shots {empty} have empty prompts.")
        frames, seconds = take_timing(
            [beat["seconds"] for beat in beats], frames_per_shot, options.get("draft")
        )
        seed = (
            base_seed
            + first
            - 1
            + beats[0]["seed_offset"]
            + (1000 * number if options.get("seed_from_run") else 0)
        ) % 2**64
        plan = plan_take(frames, seconds, options["take"])
        if interior is not None:
            if plan["count"] > 1:
                raise ValueError("Interior anchors need a single window.")
            check_anchor(frames, *interior, last_key=beats[-1].get("end_frame") is not None)
        layouts = window_layouts(plan) if "beat_layouts" in plan else None
        frozen = frozen_hand_overs(plan, options["take"], generation_steps(options))
        ends = seam_frames(plan)
        keys = [
            (frame, beat)
            for frame, beat in zip(ends, beats, strict=False)
            if beat.get("end_frame") is not None
        ]
        sections = ""
        if not refs and shots.get("reference_sections"):
            # Sections supplied without reference assets (the app sends its own) still make Ref2VA beats, with any
            # keyframe alignment line kept inside detailed_description.
            sections = shots["reference_sections"]
            beats = [
                {**beat, "prompt": beat.get("inline_prompt", beat["prompt"])} for beat in beats
            ]
        set_files = refs["set_files"] if refs else []
        source_prompts = [beat["inline_prompt"] if refs else beat["prompt"] for beat in beats]
        declared = [beat.get("refpack_labels") for beat in beats]

        indices = range(first, last + 1)
        existing = sorted(
            {covered[i] for i in indices if i in covered}
            | {i for i in indices if clip_files(directory, i)}
        )
        replace_from = None
        if old is not None:
            seed, rerolls, replace_from = (
                (old["seed"] + 1) % 2**64,
                old.get("rerolls", 0) + 1,
                first,
            )
        elif existing and if_exists == "error":
            raise FileExistsError(
                f"Shots {existing} already have files. Use a new run, start after the saved "
                "shots, or set if_exists to skip or replace."
            )
        elif existing and if_exists == "skip":
            saved = manifest["clips"].get(str(first), {})
            if (
                saved.get("take", {}).get("covers") != [first, last]
                or saved.get("frames") != frames
                or saved["take"].get("plan", {}).get("window_layouts") != layouts
                or [b.get("source_prompt", b["prompt"]) for b in saved["take"]["beats"]]
                != source_prompts
                or [b.get("seconds") for b in saved["take"]["beats"]] != list(seconds)
                or [b.get("refpack_labels") for b in saved["take"]["beats"]] != declared
                or len(saved["take"].get("references", []))
                != (sum(image.shape[0] for image in refs["pictures"]) if refs else 0)
                or (refs and saved["take"].get("reference_revision") != refs["revision"])
                or (
                    shots.get("reference_sections")
                    and saved["take"].get("settings", {}).get("reference_sections")
                    != shots["reference_sections"]
                )
                or saved["take"].get("refpack_sets", []) != set_files
                or (saved.get("width"), saved.get("height")) != (width, height)
                or not (saved.get("rerolls") or saved.get("seed") == seed)
            ):
                raise ValueError(
                    f"Shots {first}–{last} were saved differently. Set if_exists to replace, or use a "
                    "new run."
                )
            return {
                "ui": {
                    "text": [f"Kept the saved take of beats {first}–{last}."],
                    "mmh3_run": [{"run": run, "number": number}],
                },
                "result": (run,),
            }
        elif existing:
            replace_from = min(existing)
        if replace_from is not None and replace_from < first:
            raise ValueError(
                f"Beats {first}–{last} overlap the long take saved as shot {replace_from}, which starts "
                f"earlier; start this take at beat {replace_from}."
            )
        if first > 1 and first - 1 not in covered:
            raise ValueError(
                f"Shot {first - 1} is not saved, so shot {first} has nothing to continue from."
            )

        if options.get("validate_only"):
            lines = [
                f"Validate only: {run}, beats {first}–{last} as one take, seed {seed}.",
                *notes,
                *describe(plan, width, height, frozen=frozen, steps=generation_steps(options)),
            ]
            lines += [
                f"Beat {beat['index']}'s last frame anchors {frame / 24:.1f} s."
                for frame, beat in keys
            ]
            if refs:
                lines.append("References: " + refs["preview"].replace("\n", "\n  "))
                if set_files and not refs["pictures"]:
                    texts = [
                        resolve_aliases(beat["inline_prompt"], refs["table"]) for beat in beats
                    ]
                    _, receipt = take_refpack_windows(
                        refs["set"],
                        texts,
                        seconds,
                        width,
                        height,
                        plan,
                        declared=declared,
                    )
                    lines.extend(describe_refpack_windows(receipt))
                elif set_files:
                    lines.append("Reference token counts need the connected pictures encoded.")
            if replace_from is not None:
                lines.append(f"Would move shot {replace_from} and every later shot to _rejected.")
            return {
                "ui": {"text": ["\n".join(lines)], "mmh3_run": [{"run": run, "number": number}]},
                "result": (run,),
            }

        if refs:
            bodies, (sections,) = reference_prompts_for(shots, beats, refs, "one take", prompt)
            beats = [{**beat, "prompt": body} for beat, body in zip(beats, bodies, strict=True)]
        # Recorded as encoded: without reference assets, take_condition turns each beat into detailed_description.
        texts = [beat["prompt"] for beat in beats]
        encoded = [
            encoded_prompt(sections, text)
            for text in (texts if refs or not sections else reference_prompts(texts))
        ]

        refpack = prepare_set(refs, video_vae) if refs else None
        selection = receipt = None
        if refpack is not None and set_files:
            selection, receipt = take_refpack_windows(
                refpack,
                texts,
                seconds,
                width,
                height,
                plan,
                declared=declared,
            )
            scope = forge_module("refpacks").scoped_text
            encoded = [
                scope(text, dropped) for text, (_, dropped) in zip(encoded, selection, strict=True)
            ]
        take_model = guided(model, text_encoder, [beat.get("negative") for beat in beats], options)
        directory.mkdir(parents=True, exist_ok=True)
        if replace_from is not None:
            notes.append(reject_from(directory, manifest, replace_from, action))
        workflow = write_workflow(directory, prompt, extra_pnginfo)
        reference_path = directory / "color_reference.png"
        if color_match != "off" and not reference_path.exists() and first_frame is not None:
            save_frame(reference_path, first_frame[:1])
        if first > 1:
            anchor = load_frame(
                directory / manifest["clips"][str(covered[first - 1])]["last_frame"]
            )
        else:
            anchor = first_frame[:1].clone().cpu() if first_frame is not None else None
        start_frame = anchor
        if anchor is not None and first > 1 and color_match != "off" and reference_path.exists():
            start_frame = match_colors(
                anchor, load_frame(reference_path), color_match, color_match_strength
            )

        nodes.before_node_execution()
        watch = Stopwatch()
        stem = shot_stem(directory, first)
        guides = ([(0, start_frame)] if start_frame is not None else []) + [
            (f, b["end_frame"][:1]) for f, b in keys
        ]
        positive, latent = take_condition(
            text_encoder,
            video_vae,
            [beat["prompt"] for beat in beats],
            seconds,
            width,
            height,
            frames,
            guides,
            options,
            sections,
            refpack,
            selection,
            anchor=interior,
            audio_vae=audio_vae,
        )
        watch.lap("condition")
        latent = sample(windowed(take_model, plan), positive, latent, seed, options, frozen=frozen)
        del take_model
        del positive
        watch.lap("sample")
        seams = {f"{stem}_seam{n}.png": frame for n, frame in enumerate(ends[:-1], 1)}
        record = save_sampled_one(
            directory,
            first,
            latent,
            video_vae,
            audio_vae,
            "\n\n".join(encoded),
            seed,
            start_frame,
            options,
            crf,
            0,
            reference_path if color_match != "off" and not reference_path.exists() else None,
            watch,
            extra_frames=seams,
        )
        del latent
        end_files = [
            f"{stem}_beat{n}_end.png" if beat.get("end_frame") is not None else None
            for n, beat in enumerate(beats, 1)
        ]
        for name, beat in zip(end_files, beats, strict=False):
            if name:
                save_frame(directory / name, beat["end_frame"][:1])
        saved_refs = save_references(directory, stem, refs) if refs else {"pictures": []}
        record.update(
            {
                "text": "\n\n".join(beat["text"] for beat in beats),
                "seed_offset": beats[0]["seed_offset"],
                "seconds": sum(seconds),
                "created": now_iso(),
                "take": {
                    # Refinement reuses the sections with the recorded beats.
                    "covers": [first, last],
                    "settings": {**options["take"], "reference_sections": sections},
                    "seams": list(seams),
                    "references": saved_refs["pictures"],
                    "reference_revision": refs["revision"] if refs else [],
                    "refpack_sets": set_files,
                    **({"refpack_windows": receipt} if receipt is not None else {}),
                    "plan": {
                        **{
                            key: plan[key]
                            for key in (
                                "count",
                                "window",
                                "overlap",
                                "stagger",
                                "freenoise",
                                "frame_cuts",
                            )
                        },
                        **({"window_layouts": layouts} if layouts is not None else {}),
                    },
                    "beats": [
                        {
                            "index": beat["index"],
                            "text": beat["text"],
                            "prompt": text,
                            **({"body": beat["prompt"]} if selection is not None else {}),
                            **(
                                {"refpack_labels": beat["refpack_labels"]}
                                if "refpack_labels" in beat
                                else {}
                            ),
                            "source_prompt": source,
                            "seconds": s,
                            "negative": beat.get("negative", ""),
                            "seed_offset": beat["seed_offset"],
                            "end_frame": name,
                        }
                        for beat, s, name, text, source in zip(
                            beats, seconds, end_files, encoded, source_prompts, strict=True
                        )
                    ],
                },
            }
        )
        if workflow:
            record["workflow"] = workflow
        if start_frame is not anchor:
            record["color_match"] = [color_match, color_match_strength]
        if rerolls:
            record["rerolls"] = rerolls
        manifest["clips"][str(first)] = record
        manifest["prompt_set"] = shots["prompt_set"]
        write_run_prompts(directory, manifest, shots)
        write_json(directory / "manifest.json", manifest)
        cleanup(options)
        text = "\n".join(
            [
                " ".join(
                    filter(None, [f"Saved beats {first}–{last} as one take in {run}.", *notes])
                ),
                *describe(plan, width, height, frozen=frozen, steps=generation_steps(options)),
                *([f"RefPack sets: {', '.join(set_files)}."] if set_files else []),
                *describe_refpack_windows(receipt),
                timing_line(f"take {first}–{last}", record["timing"]),
            ]
        )
        return {
            "ui": {
                **preview_ui(directory, [record["video"]], [text]),
                "mmh3_run": [{"run": run, "number": number}],
            },
            "result": (run,),
        }


def enhance_run(run, options, *args, **kwargs):
    try:
        return enhance_takes(run, options, *args, **kwargs)
    except (ValueError, FileExistsError) as error:
        if options.get("validate_only"):
            return {
                "ui": {"text": [f"Validate only: enhancement would fail. {error}"]},
                "result": (run,),
            }
        raise


def enhance_takes(
    run,
    options,
    model,
    text_encoder,
    video_vae,
    audio_vae,
    selection,
    suffix,
    crf,
    if_exists,
    prompt,
    extra_pnginfo,
    reference=False,
):
    """Shared by the image-chain and Ref2VA enhancers: check everything first, then one shot at a time."""
    if not enhancement_active(options):
        return {
            "ui": {
                "text": [
                    "Nothing to enhance: refinement, upscaling, interpolation and HDR are all off."
                ]
            },
            "result": (run,),
        }
    suffix = derive_suffix(options) if suffix.strip() in ("", "auto") else suffix.strip()
    if not SUFFIX.fullmatch(suffix):
        raise ValueError(
            "Enhancement suffix may contain letters, numbers, dots, underscores and hyphens."
        )
    directory = run_directory(run)
    manifest = read_manifest(directory)
    indices = parse_selection(selection, saved_indices(manifest))
    missing = [index for index in indices if str(index) not in manifest["clips"]]
    if missing:
        raise ValueError(f"Shots {missing} are not saved in {run}.")
    if reference and not manifest.get("reference_image"):
        raise ValueError("This run has no saved Ref2VA image reference.")
    todo, kept, replaced = [], [], []
    for index in indices:
        record = manifest["clips"][str(index)]
        destination = directory / f"{Path(record['video']).stem}_{suffix}.mp4"
        if destination.exists() or suffix in record.get("enhancements", {}):
            if if_exists == "error":
                raise FileExistsError(
                    f"{destination.name} exists; use a new suffix or range, or set if_exists."
                )
            if if_exists == "skip":
                kept.append(index)
                continue
            replaced.append(index)
        if not record.get("latent"):
            raise ValueError(
                f"Shot {index}'s latent was deleted after assembly, so it can't be enhanced again."
            )
        todo.append(index)
    problems = enhancement_problems(options)
    take_lines = []
    for index in todo:
        record = manifest["clips"][str(index)]
        if record.get("take") and refinement_enabled(options):
            forge_module("prompt")  # a take refines through H3Forge; say so before anything runs
            take = record["take"]
            plan = {
                **take["plan"],
                "frames": record["frames"],
                "latent_t": video_latent_t(record["frames"]),
            }
            refpack = receipt = None
            has_pack_windows = take.get("refpack_sets") and len(take["beats"]) > 1
            needs_encode = options.get("upscale") or take.get("references")
            if has_pack_windows and not needs_encode:
                refpack = load_sets(take["refpack_sets"])
            refine, _, receipt = take_refinement_plan(
                record,
                options,
                plan,
                record.get("width"),
                record.get("height"),
                refpack,
                take_bodies(take),
            )
            first, last = take["covers"]
            take_lines.append(
                f"Shot {index} is the long take of beats {first}–{last}: refined in "
                + refinement_description(refine)
            )
            take_lines.extend(describe_refpack_windows(receipt))
    if options.get("validate_only"):
        lines = [
            f"Validate only: would enhance the takes of shots {todo} in {run} as {suffix!r}.",
            *take_lines,
        ]
        lines += [f"Would keep {kept}."] if kept else []
        lines += [f"Would replace {replaced}."] if replaced else []
        return {
            "ui": {"text": ["\n".join(lines + (problems or ["No problems found."]))]},
            "result": (run,),
        }
    if problems:
        raise RuntimeError("\n".join(problems))
    reference_image = load_frame(directory / manifest["reference_image"]) if reference else None
    workflow = write_workflow(directory, prompt, extra_pnginfo)
    interp = load_interpolator(options)
    progress = comfy.utils.ProgressBar(len(todo))
    videos, unchained, timings = [], [], []
    for count, index in enumerate(todo, 1):
        nodes.before_node_execution()
        record = manifest["clips"][str(index)]
        anchor = None
        if refinement_enabled(options):
            anchor, reason = refined_anchor(directory, manifest, index, suffix)
            if reason:
                unchained.append(f"shot {index} ({reason})")
        enhanced = enhance_one(
            directory,
            record,
            model,
            text_encoder,
            video_vae,
            audio_vae,
            options,
            suffix,
            crf,
            interp,
            reference_image=reference_image,
            ref_image_size=manifest.get("ref_image_size", "match"),
            anchor=anchor,
            replace_index=index if index in replaced else None,
        )
        if workflow:
            enhanced["workflow"] = workflow
        record.setdefault("enhancements", {})[suffix] = enhanced
        write_json(directory / "manifest.json", manifest)
        videos.append(enhanced["video"])
        timings.append(timing_line(f"shot {index}", enhanced["timing"]))
        cleanup(options)
        progress.update_absolute(count)
    lines = [
        f"Enhanced {len(videos)} takes of {run} as {suffix!r}."
        + (f" Kept {kept}." if kept else ""),
        *timings,
    ]
    if unchained:
        lines.append(
            "Refined from the unrefined anchor frame, so these seams may not match: "
            + ", ".join(unchained)
            + "."
        )
    covered = covering(manifest)
    following = [
        covered.get(clip_span(index, manifest["clips"][str(index)])[-1] + 1) for index in todo
    ]
    stale = [
        after
        for after in following
        if after
        and refinement_enabled(options)
        and after not in todo
        and suffix in manifest["clips"][str(after)].get("enhancements", {})
    ]
    if stale:
        lines.append(
            f"Shots {stale} were refined from the earlier version of the shot before them; "
            "enhance them again with if_exists replace to match those seams."
        )
    return {"ui": preview_ui(directory, videos, ["\n".join(lines)]), "result": (run,)}


class MMH3EnhanceTakes:
    @classmethod
    def INPUT_TYPES(cls):
        return {
            "required": {
                "run": ("MMH3_RUN",),
                "options": ("MMH3_OPTIONS",),
                "model": ("MODEL", {"lazy": True}),
                "selection": (
                    "STRING",
                    {"default": "all", "tooltip": '"all", or shots and ranges such as "1,3-5".'},
                ),
                "suffix": (
                    "STRING",
                    {
                        "default": "auto",
                        "tooltip": (
                            "auto names the enhancement after its settings. Ignored when Enhance settings' suffix is set."
                        ),
                    },
                ),
                "crf": (
                    "INT",
                    {
                        "default": 18,
                        "min": 0,
                        "max": 51,
                        "tooltip": "Ignored when MMH3 • Run's crf is 0 or more.",
                    },
                ),
            },
            "optional": {
                "if_exists": (
                    IF_EXISTS,
                    {
                        "tooltip": "skip leaves takes that already have this enhancement; "
                        "replace moves the old file to _rejected."
                    },
                ),
                **MODEL_SOCKETS,
            },
            "hidden": {"prompt": "PROMPT", "extra_pnginfo": "EXTRA_PNGINFO"},
        }

    RETURN_TYPES = ("MMH3_RUN",)
    FUNCTION = "enhance"
    CATEGORY = "MMH3/Shots"
    OUTPUT_NODE = True

    @classmethod
    def IS_CHANGED(cls, **kwargs):
        return float("nan")

    def check_lazy_status(
        self,
        options,
        model=None,
        text_encoder=None,
        video_vae=None,
        audio_vae=None,
        models=None,
        **kwargs,
    ):
        if options.get("validate_only"):
            return []
        needed = [] if models else [("video_vae", video_vae), ("audio_vae", audio_vae)]
        if refinement_enabled(options):
            needed += [("model", model)] + ([] if models else [("text_encoder", text_encoder)])
        return [name for name, value in needed if value is None]

    def enhance(
        self,
        run,
        options,
        model,
        selection,
        suffix,
        crf,
        if_exists="error",
        text_encoder=None,
        video_vae=None,
        audio_vae=None,
        models=None,
        prompt=None,
        extra_pnginfo=None,
        reference=False,
    ):
        text_encoder, video_vae, audio_vae = models_of(models, text_encoder, video_vae, audio_vae)
        suffix, crf = owned(options, "enhancement_suffix", suffix), owned(options, "crf", crf)
        return enhance_run(
            run,
            options,
            model,
            text_encoder,
            video_vae,
            audio_vae,
            selection,
            suffix,
            crf,
            if_exists,
            prompt,
            extra_pnginfo,
            **({"reference": True} if reference else {}),
        )


# The cockpit's browser extension (web/mmh3_cockpit.js) and the routes it calls. Kept so the cockpit graph works in
# ComfyUI's own UI on a kit pod; the app submits its fixed graph directly and never loads them.
WEB_DIRECTORY = "./web"


@PromptServer.instance.routes.get("/mmh3/run")
async def run_info(request):
    try:
        return web.json_response(run_status(request.query.get("name", "")))
    except ValueError as error:
        return web.json_response({"error": str(error)}, status=400)


@PromptServer.instance.routes.get("/mmh3/llm_models")
async def llm_models(request):
    return web.json_response(model_status())


@PromptServer.instance.routes.get("/mmh3/speed_presets")
async def speed_presets(request):
    return web.json_response(saved_presets())


@PromptServer.instance.routes.post("/mmh3/speed_presets")
async def save_preset(request):
    try:
        body = await request.json()
        return web.json_response({"name": save_speed_preset(body["name"], body["values"])})
    except (AttributeError, KeyError, TypeError, ValueError) as error:
        return web.json_response({"error": str(error)}, status=400)


@PromptServer.instance.routes.delete("/mmh3/speed_presets")
async def delete_preset(request):
    try:
        delete_speed_preset(request.query.get("name", ""))
        return web.json_response({})
    except ValueError as error:
        return web.json_response({"error": str(error)}, status=400)


NODE_CLASS_MAPPINGS = {
    cls.__name__: cls
    for cls in (
        MMH3AssembleScene,
        MMH3EnhanceSettings,
        MMH3EnhanceTakes,
        MMH3GPTImage,
        MMH3GenerateTakes,
        MMH3LongTake,
        MMH3Models,
        MMH3Notify,
        MMH3References,
        MMH3Run,
        MMH3ShotPromptWriter,
        MMH3ShotPrompts,
        MMH3ShotSettings,
        MMH3SpeedPreset,
        MMH3VRAMProfile,
        StudioInterpolatePlacement,
        StudioLoadTake,
        StudioRepairDialogue,
        StudioSaveRepair,
        StudioUpscalePlacement,
    )
}
NODE_DISPLAY_NAME_MAPPINGS = {
    "MMH3Run": "MMH3 • Run folder",
    "MMH3GenerateTakes": "MMH3 • Generate takes",
    "MMH3EnhanceTakes": "MMH3 • Enhance takes",
    "MMH3AssembleScene": "MMH3 • Assemble scene",
    "MMH3ShotPrompts": "MMH3 • Shot prompts",
    "MMH3References": "MMH3 • References",
    "MMH3Models": "MMH3 • Models",
    "MMH3ShotPromptWriter": "MMH3 • Shot prompt writer",
    "MMH3Notify": "MMH3 • Notify when done",
}
