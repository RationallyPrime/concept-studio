"""Specifications of the standalone H3 graphs.

Each spec is one ComfyUI API-format graph plus the layout facts the UI export needs: which group every node
sits in, and a note that explains the graph. ``build_graphs.py`` writes the API files and asks a real ComfyUI
frontend to turn them into UI files, so widget order and dynamic widgets are always the frontend's own.

Group names are shared by every graph so one graph folds into the cockpit's lanes by group: Models, Inputs,
Prompt, Sampling, Output.
"""

# Names are the files the pod kit puts in ComfyUI's models folders. Change them on the node if a pod differs.
H3_FL2VA = "minimax_h3_fl2va_pruned_int8_convrot.safetensors"
H3_TEXT_ENCODER = "qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors"
H3_VIDEO_VAE = "minimax_h3_video_vae_fp16.safetensors"
H3_AUDIO_VAE = "minimax_h3_audio_vae_fp32.safetensors"
REMAKE_SWAP = "viggle_remake_swap_pruned_int8_convrot.safetensors"
REMAKE_EDIT = "viggle_remake_edit_pruned_int8_convrot.safetensors"

# Six forward passes; swap and edit differ only here, in the model and in the prompt.
SWAP_SIGMAS = "1.0, 0.990476, 0.965243, 0.923077, 0.8, 0.631579, 0.0"
EDIT_SIGMAS = "1.0, 0.983607, 0.96, 0.923077, 0.857143, 0.705882, 0.0"

REMAKE_PROMPT = """subject_definitions:
<Video 1> is the source video for the editing task: describe the one continuous take, its place, camera and action.
<Picture 1> and <Picture 2> are two frames of the target video, both from [Shot 1].
<Subject 1> is the new subject as it looks in <Picture 1> and <Picture 2>: describe it in full. It replaces the original subject of <Video 1>.

summary:
[video editing + character replacement] The target video is an edited version of <Video 1> in which the original subject becomes <Subject 1>, looking exactly as in <Picture 1> and <Picture 2>. The place, the camera, the motion, the timing and the actions of <Video 1> are kept.

retention_analysis:
<Video 1> (source video editing): fully_preserved - the shot, the camera move, the place, the light and the motion and timing of every action are copied frame for frame.
<Picture 1> (appears in [Shot 1]): reference - a frame of the target video; the figure and its surroundings are taken from <Picture 1>.
<Picture 2> (appears in [Shot 1]): reference - a frame of the target video; the figure and its surroundings are taken from <Picture 2>.
<Subject 1> (appears in [Shot 1]): fully_preserved - it stays identical in every frame, also when close to the lens.

detailed_description:
The target video is a realistic scene. [Shot 1] From 00:00.000, describe what <Subject 1> does, beat by beat with times, matching <Picture 1> and <Picture 2> at their frames. In every frame the replaced subject is <Subject 1>; only this one figure changes and everything else stays as in <Video 1>.

overall_soundscape:
The source soundtrack continues throughout.

non_diegetic_music:
N/A
"""

REPAIR_PROMPT = (
    "Live-action, cinematic. Describe the whole window as it should look after the fix: the same people, "
    "set and camera as the source clip, with the corrected action in the masked region."
)


def group(spec_nodes, name, *ids):
    for i in ids:
        spec_nodes[i]["group"] = name


def node(spec_nodes, nid, class_type, title, inputs, grp):
    spec_nodes[nid] = {"class_type": class_type, "title": title, "inputs": inputs, "group": grp}


def repair_inpaint():
    n = {}
    node(
        n,
        "1",
        "UNETLoader",
        "H3 video model (FL2VA)",
        {"unet_name": COCKPIT_FL2VA, "weight_dtype": "default"},
        "Models",
    )
    node(
        n,
        "2",
        "CLIPLoader",
        "H3 text encoder",
        {"clip_name": H3_TEXT_ENCODER, "type": "minimax", "device": "default"},
        "Models",
    )
    node(n, "3", "VAELoader", "H3 video VAE", {"vae_name": H3_VIDEO_VAE}, "Models")
    node(n, "4", "VAELoader", "H3 audio VAE", {"vae_name": H3_AUDIO_VAE}, "Models")
    node(
        n,
        "5",
        "MiniMaxH3SigmaShift",
        "Sigma shift",
        {"model": ["1", 0], "shift_video": 12.0, "shift_audio": 3.0},
        "Models",
    )
    node(
        n,
        "10",
        "LoadVideo",
        "Clip to repair (24 fps, sides multiples of 32)",
        {"file": "clip.mp4"},
        "Inputs",
    )
    node(n, "11", "GetVideoComponents", "Clip frames, audio, fps", {"video": ["10", 0]}, "Inputs")
    node(
        n,
        "12",
        "LoadImageMask",
        "Region mask (white = redraw)",
        {"image": "region_mask.png", "channel": "red"},
        "Inputs",
    )
    node(
        n,
        "13",
        "LoadImage",
        "Fixed keyframe (painted or inpainted)",
        {"image": "inpainted_keyframe.png"},
        "Inputs",
    )
    node(
        n,
        "20",
        "H3ForgeRenoiseWindow",
        "Masked interval renoise",
        {
            "images": ["11", 0],
            "vae": ["3", 0],
            "frame_start": 96,
            "frame_end": 132,
            "denoise": 1.0,
            "ramp_frames": 12,
            "context_frames": 17,
            "crop_to_window": True,
            "mask_grow": 8,
            "mask_feather": 16,
            "mask": ["12", 0],
            "audio": ["11", 1],
            "audio_vae": ["4", 0],
            "renoise_audio": False,
            "inpainted_frames": ["13", 0],
            "inpainted_frame_idx": 96,
        },
        "Inputs",
    )
    node(
        n,
        "21",
        "MiniMaxH3ImageToVideo",
        "Prompt for the repaired window",
        {
            "clip": ["2", 0],
            "vae": ["3", 0],
            "prompt": REPAIR_PROMPT,
            "width": ["20", 2],
            "height": ["20", 3],
            "length": ["20", 4],
        },
        "Prompt",
    )
    node(
        n,
        "22",
        "MiniMaxH3AddGuide",
        "Pin the fixed keyframe",
        {
            "positive": ["21", 0],
            "latent": ["20", 0],
            "vae": ["3", 0],
            "image": ["13", 0],
            "frame_idx": ["20", 5],
        },
        "Prompt",
    )
    node(n, "23", "ConditioningZeroOut", "Zero negative", {"conditioning": ["22", 0]}, "Prompt")
    node(
        n,
        "30",
        "KSampler",
        "Sample the window",
        {
            "model": ["5", 0],
            "seed": 1018,
            "steps": 30,
            "cfg": 1.0,
            "sampler_name": "res_multistep",
            "scheduler": "simple",
            "positive": ["22", 0],
            "negative": ["23", 0],
            "latent_image": ["20", 0],
            "denoise": 0.6,
        },
        "Sampling",
    )
    node(
        n,
        "31",
        "LTXVSeparateAVLatent",
        "Split video and audio latents",
        {"av_latent": ["30", 0]},
        "Sampling",
    )
    node(n, "32", "VAEDecode", "Decode window", {"samples": ["31", 0], "vae": ["3", 0]}, "Sampling")
    node(
        n,
        "33",
        "H3ForgeRenoiseStitch",
        "Paste window into the clip",
        {"plan": ["20", 1], "renoised_images": ["32", 0]},
        "Sampling",
    )
    node(
        n,
        "40",
        "CreateVideo",
        "Repaired clip with original audio",
        {"images": ["33", 0], "fps": ["11", 2], "audio": ["11", 1]},
        "Output",
    )
    node(
        n,
        "41",
        "SaveVideo",
        "Save repaired clip",
        {
            "video": ["40", 0],
            "filename_prefix": "h3/repair/clip_fix",
            "format": "mp4",
            "codec": "h264",
        },
        "Output",
    )
    node(n, "42", "CreateVideo", "Window only", {"images": ["32", 0], "fps": 24.0}, "Output")
    node(
        n,
        "43",
        "SaveVideo",
        "Save window only",
        {
            "video": ["42", 0],
            "filename_prefix": "h3/repair/clip_fix_window",
            "format": "mp4",
            "codec": "h264",
        },
        "Output",
    )
    note = (
        "## H3 repair by inpainting\n"
        "Re-draws one span of a finished clip under a mask and pastes it back, leaving every other frame, the sound and "
        "the length alone.\n\n"
        "1. **Clip to repair**: 24 fps, both sides multiples of 32.\n"
        "2. **Region mask**: white where the picture must change. One still mask, one per frame, or one per frame of the span.\n"
        "3. **Fixed keyframe**: the corrected frame (paint or inpaint it elsewhere), full clip size. "
        "`inpainted_frame_idx` is the clip frame it lands on; the pin below uses the same frame.\n"
        "4. **Masked interval renoise**: `frame_start` to `frame_end` is the span (inclusive). Keep `ramp_frames` and "
        "`context_frames` so the edges blend.\n"
        "5. **Prompt**: describe the whole window as it should look after the fix.\n\n"
        "Denoise 0.6 on the sampler keeps the clip's own motion; raise it to redraw more. Source: "
        "`ComfyUI-H3Forge/docs/renoise-workflows/masked_interval_renoise.api.json`, with Load Video and Video Combine "
        "swapped for ComfyUI's own nodes so no extra pack is needed."
    )
    return {
        "name": "h3_repair_inpaint",
        "nodes": n,
        "note": note,
        "groups": ["Models", "Inputs", "Prompt", "Sampling", "Output"],
    }


def remake_base(n, unet, sigmas, source_note):
    node(
        n,
        "1",
        "UNETLoader",
        "H3 Viggle Remake model",
        {"unet_name": unet, "weight_dtype": "default"},
        "Models",
    )
    node(
        n,
        "4",
        "CLIPLoader",
        "H3 text encoder",
        {"clip_name": H3_TEXT_ENCODER, "type": "minimax", "device": "default"},
        "Models",
    )
    node(n, "5", "VAELoader", "H3 video VAE", {"vae_name": H3_VIDEO_VAE}, "Models")
    node(n, "6", "VAELoader", "H3 audio VAE", {"vae_name": H3_AUDIO_VAE}, "Models")
    node(
        n,
        "3",
        "RemakeKeyframeUntil",
        "Drop keyframes below sigma 0.9",
        {"model": ["1", 0], "keyframe_until": 0.9},
        "Models",
    )
    node(n, "14", "KSamplerSelect", "Sampler", {"sampler_name": "euler"}, "Sampling")
    node(n, "15", "ManualSigmas", "Sigmas (6 forwards)", {"sigmas": sigmas}, "Sampling")
    node(n, "17", "VAEDecode", "Decode video", {"samples": ["16", 0], "vae": ["5", 0]}, "Output")
    node(
        n, "18", "VAEDecodeAudio", "Decode audio", {"samples": ["16", 0], "vae": ["6", 0]}, "Output"
    )


def remake(kind):
    swap = kind == "swap"
    n = {}
    remake_base(n, REMAKE_SWAP if swap else REMAKE_EDIT, SWAP_SIGMAS if swap else EDIT_SIGMAS, kind)
    node(
        n, "7", "LoadVideo", "Source clip (24 fps)", {"file": f"remake_{kind}_source.mp4"}, "Inputs"
    )
    node(n, "8", "GetVideoComponents", "Source frames, audio, fps", {"video": ["7", 0]}, "Inputs")
    node(
        n,
        "9",
        "LoadImage",
        "Reference 1 (painted frame)",
        {"image": f"remake_{kind}_ref1.png"},
        "Inputs",
    )
    node(
        n,
        "10",
        "LoadImage",
        "Reference 2 (painted frame)",
        {"image": f"remake_{kind}_ref2.png"},
        "Inputs",
    )
    node(
        n,
        "11",
        "RemakeConditioning",
        "Viggle Remake conditioning",
        {
            "clip": ["4", 0],
            "vae": ["5", 0],
            "audio_vae": ["6", 0],
            "source": ["8", 0],
            "audio": ["8", 1],
            "prompt": REMAKE_PROMPT,
            "ref_1": ["9", 0],
            "ref_2": ["10", 0],
            "pins": "12, 184",
            "frames": 226,
            "short_edge": 480,
        },
        "Prompt",
    )
    node(
        n,
        "12",
        "RemakeNoise",
        "Viggle Remake noise",
        {"positive": ["11", 0], "seed": 0},
        "Sampling",
    )
    node(
        n, "13", "BasicGuider", "Guider", {"model": ["3", 0], "conditioning": ["11", 0]}, "Sampling"
    )
    node(
        n,
        "16",
        "SamplerCustomAdvanced",
        "Sample",
        {
            "noise": ["12", 0],
            "guider": ["13", 0],
            "sampler": ["14", 0],
            "sigmas": ["15", 0],
            "latent_image": ["11", 1],
        },
        "Sampling",
    )
    node(
        n,
        "19",
        "CreateVideo",
        "Video with decoded audio",
        {"images": ["17", 0], "audio": ["18", 0], "fps": 24.0},
        "Output",
    )
    node(
        n,
        "20",
        "SaveVideo",
        "Save",
        {
            "video": ["19", 0],
            "filename_prefix": f"h3/viggle_remake/{kind}",
            "format": "mp4",
            "codec": "h264",
        },
        "Output",
    )
    what = (
        "Character swap: the source clip keeps its shot, camera, motion, timing and sound, and one subject is replaced by "
        "the figure painted in the two reference frames."
        if swap
        else "Edit: the source clip keeps everything except what the prompt removes or changes (for example an object "
        "taken out, or weather added), shown in the two painted frames."
    )
    note = (
        f"## H3 Viggle Remake, {kind}\n{what}\n\n"
        "1. **Source clip**: 24 fps. It supplies motion, camera, framing and the soundtrack.\n"
        "2. **References**: paint one or two frames of the source in an image editor to show the result. "
        "`pins` lists, in order, the output frame each reference stands for (for example `12, 184`).\n"
        "3. **Prompt**: the six-section format (`subject_definitions`, `summary`, `retention_analysis`, "
        "`detailed_description`, `overall_soundscape`, `non_diegetic_music`). The text here is a blank template; "
        "see `PROMPTING.md` in the Viggle/Viggle-Remake model repository.\n"
        "4. **frames** is 17n+5 (226 is 9.4 s). **short_edge** 480 for a draft, 736 for a final.\n\n"
        f"The model is the int8 merge `{REMAKE_SWAP if swap else REMAKE_EDIT}`, so no LoRA node is needed. "
        "Needs the Viggle Remake node pack (`ComfyUI-Viggle-Remake`, which the pod kit fetches)."
    )
    return {
        "name": f"h3_viggle_{kind}",
        "nodes": n,
        "note": note,
        "groups": ["Models", "Inputs", "Prompt", "Sampling", "Output"],
    }


def remake_continue():
    n = {}
    remake_base(n, REMAKE_SWAP, SWAP_SIGMAS, "swap")
    node(
        n,
        "7",
        "LoadVideo",
        "Whole source clip (24 fps)",
        {"file": "remake_source_long.mp4"},
        "Inputs",
    )
    node(n, "8", "GetVideoComponents", "Source frames, audio, fps", {"video": ["7", 0]}, "Inputs")
    node(
        n,
        "21",
        "ImageFromBatch",
        "This segment's source frames",
        {"image": ["8", 0], "batch_index": 243, "length": 260},
        "Inputs",
    )
    node(
        n,
        "22",
        "TrimAudioDuration",
        "This segment's soundtrack",
        {"audio": ["8", 1], "start_index": 10.125, "duration": 10.833333},
        "Inputs",
    )
    node(
        n,
        "9",
        "LoadImage",
        "Reference 1 (painted frame)",
        {"image": "remake_seg2_ref1.png"},
        "Inputs",
    )
    node(
        n,
        "10",
        "LoadImage",
        "Reference 2 (painted frame)",
        {"image": "remake_seg2_ref2.png"},
        "Inputs",
    )
    node(
        n, "23", "LoadVideo", "Previous segment's output", {"file": "remake_segment1.mp4"}, "Inputs"
    )
    node(n, "24", "GetVideoComponents", "Previous frames", {"video": ["23", 0]}, "Inputs")
    node(
        n,
        "11",
        "RemakeConditioning",
        "Viggle Remake conditioning",
        {
            "clip": ["4", 0],
            "vae": ["5", 0],
            "audio_vae": ["6", 0],
            "source": ["21", 0],
            "audio": ["22", 0],
            "prompt": REMAKE_PROMPT,
            "ref_1": ["9", 0],
            "ref_2": ["10", 0],
            "pins": "12, 184",
            "frames": 260,
            "short_edge": 736,
        },
        "Prompt",
    )
    node(
        n,
        "25",
        "RemakePrefix",
        "Open with the previous segment's frames",
        {
            "vae": ["5", 0],
            "latent": ["11", 1],
            "prefix": ["24", 0],
            "prefix_frames": 17,
            "prefix_at": 243,
        },
        "Prompt",
    )
    node(
        n,
        "12",
        "RemakeNoise",
        "Viggle Remake noise",
        {"positive": ["11", 0], "seed": 0},
        "Sampling",
    )
    node(
        n, "13", "BasicGuider", "Guider", {"model": ["3", 0], "conditioning": ["11", 0]}, "Sampling"
    )
    node(
        n,
        "16",
        "SamplerCustomAdvanced",
        "Sample",
        {
            "noise": ["12", 0],
            "guider": ["13", 0],
            "sampler": ["14", 0],
            "sigmas": ["15", 0],
            "latent_image": ["25", 0],
        },
        "Sampling",
    )
    node(
        n,
        "19",
        "CreateVideo",
        "Video with decoded audio",
        {"images": ["17", 0], "audio": ["18", 0], "fps": 24.0},
        "Output",
    )
    node(
        n,
        "20",
        "SaveVideo",
        "Save segment",
        {
            "video": ["19", 0],
            "filename_prefix": "h3/viggle_remake/segment",
            "format": "mp4",
            "codec": "h264",
        },
        "Output",
    )
    note = (
        "## H3 Viggle Remake, next segment of a long take\n"
        "One Remake render covers at most 345 frames. A longer clip is done in overlapping segments of 260 frames "
        "(17n+5), each starting where the last one's final 17 frames sit, and each opened with those frames so the "
        "join has no cut.\n\n"
        "- Segment starts in a 736-frame clip: 0, 243, 476. The first segment is the plain swap or edit graph, but set its `frames` to 260 and `short_edge` to 736 first: its default of 226 frames has no frames 243 to 259 to hand over.\n"
        "- **This segment's source frames** starts at `batch_index` (this segment's start) for `length` frames. "
        "**This segment's soundtrack** starts at `start_index` seconds (start / 24) for `duration` seconds (260 / 24).\n"
        "- **Previous segment's output** must be rendered at the same `short_edge` (736 here), so it sits on this canvas.\n"
        "- `prefix_at` is the frame of the previous output where this segment begins: this start minus the previous start (243).\n"
        "- Pins are frames of this segment, not of the whole clip. Keep the first 243 frames of segment 1, "
        "233 of segment 2, and all of the last, then join.\n\n"
        "Swap model and sigmas are set. For an edit, load the edit model and the edit sigmas from the edit graph."
    )
    return {
        "name": "h3_viggle_continue",
        "nodes": n,
        "note": note,
        "groups": ["Models", "Inputs", "Prompt", "Sampling", "Output"],
    }


# The cockpit's own settings (fixed-graph.json): the 96 GB profile, Full 30-step preset, Sol + FETA + NAG.
COCKPIT_FL2VA = "minimax_h3_fl2va_pruned_bf16.safetensors"
COCKPIT_VIDEO_VAE = "minimax_h3_video_vae_int8_convrot.safetensors"


def cockpit_models(n):
    node(
        n,
        "41",
        "MMH3Models",
        "H3 models",
        {
            "unet_name": COCKPIT_FL2VA,
            "weight_dtype": "default",
            "clip_name": H3_TEXT_ENCODER,
            "clip_type": "minimax",
            "clip_device": "default",
            "video_vae": COCKPIT_VIDEO_VAE,
            "audio_vae": H3_AUDIO_VAE,
        },
        "Models",
    )


def cockpit_run(n, title):
    node(
        n,
        "15",
        "MMH3Run",
        title,
        {
            "run_name": "cockpit",
            "run_number": 1,
            "next_free": False,
            "draft": False,
            "seed_from_run": False,
            "validate_only": False,
            "notes": "",
            "project": "",
            "scene": "",
            "shot": "",
            "seed": 42,
            "crf": 15,
        },
        "Inputs",
    )


def cockpit_sampling(n):
    node(
        n,
        "49",
        "MMH3SpeedPreset",
        "Speed preset (Full 30-step)",
        {
            "preset": "Full 30-step",
            "preset.steps": 30,
            "preset.refine_steps": 8,
            "preset.sampler": "euler",
            "preset.scheduler": "simple",
            "preset.refine_sampler": "lcm",
            "preset.refine_scheduler": "normal",
            "preset.refine_denoise": 0.25,
            "model": ["41", 0],
            "options": ["15", 1],
        },
        "Sampling",
    )
    node(
        n,
        "50",
        "MMH3VRAMProfile",
        "VRAM profile (96 GB)",
        {
            "profile": "96 GB \u00b7 RTX PRO 6000",
            "profile.feedforward_chunks": 4,
            "profile.attention_head_chunks": 1,
            "profile.tiled_vae": False,
            "profile.tile_size": 1024,
            "profile.tile_overlap": 64,
            "profile.temporal_size": 64,
            "profile.temporal_overlap": 8,
            "profile.offload_text_encoder": True,
            "profile.clear_allocator": True,
            "model": ["49", 0],
            "options": ["49", 1],
        },
        "Sampling",
    )
    node(
        n,
        "300",
        "H3ForgeGuidance",
        "Guidance (Sol, FETA, NAG)",
        {
            "model": ["50", 0],
            "sparse_attention": "sol-attn",
            "sol_tau": 1.3,
            "sol_start_percent": 0.2,
            "sol_end_percent": 1,
            "sol_min_tokens": 12288,
            "sol_extra_tokens": 256,
            "sol_sink_conditioning": "exact_kv_and_rows",
            "feta": True,
            "feta_weight_per_frame": 0.25,
            "feta_weight": -1,
            "feta_max_gain": 2,
            "feta_first_layer": 6,
            "feta_last_layer": 42,
            "feta_start_percent": 0,
            "feta_end_percent": 1,
            "nag": True,
            "nag_mode": "lite",
            "nag_scale": 7,
            "nag_tau": 2.5,
            "nag_alpha": 0.5,
            "nag_sigma_end": 0.7,
            "nag_first_block": 8,
            "nag_last_block": 28,
            "nag_video_strength": 1,
            "nag_audio_strength": 0.5,
        },
        "Sampling",
    )


def enhance_saved_takes():
    n = {}
    cockpit_models(n)
    cockpit_run(n, "Run to enhance (name and number of its folder)")
    cockpit_sampling(n)
    node(
        n,
        "140",
        "MMH3EnhanceSettings",
        "Enhance settings",
        {
            "refine": True,
            "latent_upscale": "H3 latent 3D",
            "latent_upscale.model": "minimax_h3_latent_upscaler_3d_conv_v1_fp16.safetensors",
            "latent_upscale.scale": 1.5,
            "latent_upscale.offload": True,
            "pixel_upscale": "RTX Video Super Resolution \u00b7 target size",
            "pixel_upscale.width": 1920,
            "pixel_upscale.height": 1080,
            "pixel_upscale.quality": "HIGHBITRATE_ULTRA",
            "interpolation": "RIFE / FILM",
            "interpolation.model": "rife_v4.26_heavy.safetensors",
            "interpolation.multiplier": 3,
            "trim_interpolation_pad": True,
            "hdr": "off",
            "chunk_frames": 24,
            "interpolate_first": False,
            "options": ["50", 1],
            "suffix": "auto",
        },
        "Sampling",
    )
    node(
        n,
        "81",
        "MMH3EnhanceTakes",
        "Enhance the run's takes",
        {
            "selection": "all",
            "suffix": "auto",
            "crf": 18,
            "if_exists": "skip",
            "run": ["15", 0],
            "options": ["140", 0],
            "model": ["300", 0],
            "models": ["41", 1],
        },
        "Output",
    )
    note = (
        "## H3 enhance saved takes\n"
        "Gives takes that are already generated their finishing: a learned 3D latent upscale, a low-denoise refinement "
        "pass at the new size, RTX Video Super Resolution to the target size, and RIFE interpolation. Every enhancement "
        "starts from the take's saved original latent, never from a previous enhancement, and the original sound is kept.\n\n"
        "1. **Run to enhance**: `run_name` and `run_number` name the folder under `output/MMH3_sequences` that holds the "
        "takes. `next_free` stays off so it reads that folder instead of starting a new one.\n"
        "2. **Enhance settings**: switch any step to `off`. Refinement off skips the diffusion pass; upscale and "
        "interpolation still work. Refinement on with upscale off refines at native size.\n"
        "3. **Speed preset** sets the refinement steps, sampler and denoise (8 steps, 0.25). **VRAM profile** is the "
        "96 GB card's; pick yours.\n"
        "4. `selection` is `all` or shots and ranges such as `1,3-5`. `if_exists` skip leaves takes that already "
        "have this enhancement; use a new `suffix` to compare settings.\n\n"
        "Settings are the cockpit's own (`fixed-graph.json`). NAG uses the negatives saved with each take, so it "
        "acts only on takes that were generated with one."
    )
    return {
        "name": "h3_enhance_saved_takes",
        "nodes": n,
        "note": note,
        "groups": ["Models", "Inputs", "Sampling", "Output"],
    }


def assemble_takes():
    n = {}
    cockpit_run(n, "Run to assemble")
    node(
        n,
        "86",
        "MMH3AssembleScene",
        "Assemble the takes into one scene",
        {
            "source": "auto",
            "selection": "all",
            "enhancement_suffix": "auto",
            "filename_prefix": "scene",
            "seamless": False,
            "embed_metadata": False,
            "codec": "h264",
            "crf": 18,
            "loudnorm": False,
            "compare": False,
            "delete_latents": False,
            "slate_frames": 72,
            "run": ["15", 0],
            "options": ["15", 1],
        },
        "Output",
    )
    note = (
        "## H3 assemble takes\n"
        "Joins a run's takes, in order, into one scene file.\n\n"
        "- `source` auto uses the enhanced takes if every selected take has them, otherwise the originals.\n"
        "- `seamless` joins without a cut where the takes were made as one; `loudnorm` brings each take to -16 LUFS first; "
        "`compare` also writes original beside enhanced.\n"
        "- `slate_frames` puts that many frames of a workflow spec sheet at the start (0 for none). "
        "`delete_latents` frees the saved latents afterwards, after which the takes can no longer be enhanced.\n\n"
        "Takes are read from the run folder named on the Run node; `next_free` stays off."
    )
    return {"name": "h3_assemble_takes", "nodes": n, "note": note, "groups": ["Inputs", "Output"]}


def dialogue_replace():
    n = {}
    node(
        n,
        "1",
        "StudioRepairDialogue",
        "Replace a line of dialogue",
        {"source": "take.mp4", "audio": "line.wav", "first_frame": 0, "end_frame": 48},
        "Output",
    )
    note = (
        "## H3 dialogue replacement\n"
        "Lays a recorded line over a marked span of a take's soundtrack. Picture and every other sample of sound are "
        "untouched, and the length stays the same.\n\n"
        "- `source` is the take (one mono or stereo audio track starting with the picture), a file in ComfyUI's input folder.\n"
        "- `audio` is the replacement as a mono or stereo PCM WAV that fills **exactly** the span: `(end_frame - first_frame) / 24` seconds.\n"
        "- `first_frame` to `end_frame` is the span, end exclusive.\n\n"
        "It runs ffmpeg only, with no model, and writes the new movie to the output folder."
    )
    return {"name": "h3_dialogue_replace", "nodes": n, "note": note, "groups": ["Output"]}


def upscale_placement():
    n = {}
    node(
        n,
        "1",
        "StudioUpscalePlacement",
        "RTX Video Super Resolution on a clip",
        {"source": "placement.mp4", "scale": 2},
        "Output",
    )
    note = (
        "## H3 pixel upscale of a finished clip\n"
        "RTX Video Super Resolution on an already trimmed clip, by the multiplier on the node, with the sound kept. "
        "Both sides of the result must be multiples of eight. Needs the RTX Video node pack and an RTX card."
    )
    return {"name": "h3_upscale_placement", "nodes": n, "note": note, "groups": ["Output"]}


def interpolate_placement():
    n = {}
    node(
        n,
        "1",
        "StudioInterpolatePlacement",
        "RIFE / FILM interpolation of a clip",
        {"source": "placement.mp4", "model_name": "rife_v4.26_heavy.safetensors", "multiplier": 2},
        "Output",
    )
    note = (
        "## H3 frame interpolation of a finished clip\n"
        "Multiplies the frame rate of an already trimmed clip with RIFE or FILM (2x to 4x), keeping the sound. "
        "`film_net_fp16`, `rife_v4.25` and `rife_v4.26` in lite, standard and heavy are the models the pod carries."
    )
    return {"name": "h3_interpolate_placement", "nodes": n, "note": note, "groups": ["Output"]}


SAMPLE_SHOTS = (
    '[{"text":"Rain falls on an empty train platform.","seconds":0,"seed_offset":0},'
    '{"text":"The camera moves gently toward the station clock.","seconds":0,"seed_offset":0}]'
)


def generate(kind):
    """The cockpit's generate path on its own: prompts, references, run, shot settings, long take, guidance, generate."""
    n = {}
    cockpit_models(n)
    cockpit_run(n, "Run (name of the folder the takes go to)")
    n["15"]["inputs"]["next_free"] = True
    node(
        n,
        "18",
        "MMH3ShotSettings",
        "Shot settings",
        {
            "aspect_ratio": "16:9",
            "aspect_ratio.megapixels": 0.5,
            "seconds": 10,
            "options": ["15", 1],
        },
        "Inputs",
    )
    node(
        n,
        "27",
        "MMH3LongTake",
        "Continuity (one take or relay)",
        {
            "continuity": "one take",
            "continuity.overlap_seconds": 3,
            "continuity.max_window_seconds": 33,
            "continuity.refine_window_seconds": 15.5,
            "continuity.stagger": True,
            "continuity.freenoise": True,
            "shot_count": 2,
            "frozen_steps": 0,
            "options": ["18", 4],
        },
        "Inputs",
    )
    node(
        n,
        "192",
        "MMH3References",
        "References (RefPacks, up to six)",
        {
            "item_1": "(none)",
            "item_2": "(none)",
            "item_3": "(none)",
            "item_4": "(none)",
            "item_5": "(none)",
            "item_6": "(none)",
            "labels": "",
            "model": ["41", 0],
        },
        "Prompt",
    )
    node(
        n,
        "35",
        "MMH3ShotPrompts",
        "Shot prompts",
        {
            "first_shot": 1,
            "style": "",
            "soundscape": "",
            "music": "",
            "shots_json": SAMPLE_SHOTS,
            "negative": "",
            "draft_applied": "",
        },
        "Prompt",
    )
    cockpit_sampling(n)
    n["49"]["inputs"]["model"] = ["192", 0]
    n["49"]["inputs"]["options"] = ["27", 0]
    node(
        n,
        "140",
        "MMH3EnhanceSettings",
        "Enhance settings (all off here)",
        {
            "refine": False,
            "latent_upscale": "off",
            "pixel_upscale": "off",
            "interpolation": "off",
            "trim_interpolation_pad": True,
            "hdr": "off",
            "chunk_frames": 24,
            "interpolate_first": False,
            "options": ["50", 1],
            "suffix": "auto",
        },
        "Sampling",
    )
    gen = {
        "width": 1344,
        "height": 768,
        "frames_per_shot": 243,
        "base_seed": 42,
        "crf": 18,
        "if_exists": "skip",
        "action": "generate",
        "anchor_offset": 0,
        "color_match": "off",
        "color_match_strength": 1,
        "run": ["15", 0],
        "options": ["140", 0],
        "model": ["300", 0],
        "shots": ["35", 0],
        "models": ["41", 1],
        "references": ["192", 1],
    }
    what = "Writes the takes from the shot prompts, as one take or a relay, with RefPack references if any are chosen."
    if kind == "frame":
        node(
            n,
            "88",
            "LoadImage",
            "First frame (pins the first frame of shot 1)",
            {"image": "first_frame.png"},
            "Inputs",
        )
        gen["first_frame"] = ["88", 0]
        what = "Image to video: the picture is pinned as the first frame of shot 1, and the prompts say what happens next."
    elif kind == "anchor":
        node(
            n,
            "88",
            "LoadVideo",
            "Guide clip: exactly 22 frames at 24 fps (5 + 17), with its sound",
            {"file": "guide.mp4"},
            "Inputs",
        )
        node(n, "106", "GetVideoComponents", "Split the guide clip", {"video": ["88", 0]}, "Inputs")
        gen.update(
            {
                "anchor_images": ["106", 0],
                "anchor_audio": ["106", 1],
                "anchor_frame": 96,
                "anchor_frames": 22,
            }
        )
        # Generate refuses an anchor in a take of more than one window, and every shot adds one.
        n["27"]["inputs"]["shot_count"] = 1
        what = (
            "Inside the shot: a still, a movement or a sound is placed at a frame of one H3 window (here 22 frames "
            "starting at frame 96) and the model generates around it. It works in a one-shot take only, so `shot_count` "
            "is 1 and the second prompt box is not used."
        )
    node(n, "71", "MMH3GenerateTakes", "Generate", gen, "Output")
    title = {
        "text": "H3 generate takes",
        "frame": "H3 generate from a first frame",
        "anchor": "H3 generate around a guided span",
    }[kind]
    note = (
        f"## {title}\n{what}\n\n"
        "This is the cockpit's generate path on its own, with the writer, enhance and assemble stations left out, so it "
        "folds back by station. The shot prompts carry the negatives, which is how NAG gets its text; Sol and FETA act "
        "as in the cockpit.\n\n"
        "1. **Run**: `run_name` and `run_number` name the folder under `output/MMH3_sequences`. `next_free` is on, "
        "so each queue goes to a new numbered folder. Give the enhance and assemble graphs that number.\n"
        "2. **Shot settings**, **Continuity**: aspect, megapixels and seconds for the shot; one take in overlapping windows, or a relay.\n"
        "3. **References**: choose RefPacks (they appear once built or pulled); name each by its alias in the prompts.\n"
        "4. **Shot prompts**: one box per shot in `shots_json` (text, seconds, seed_offset), plus `negative`.\n"
        "5. **Speed preset** is Full 30-step; the cockpit's other presets (Turbo, Pika Flex) are on that node.\n\n"
        "Finish the takes with the enhance and assemble graphs."
    )
    names = {
        "text": "h3_generate_takes",
        "frame": "h3_generate_from_frame",
        "anchor": "h3_generate_guided_span",
    }
    return {
        "name": names[kind],
        "nodes": n,
        "note": note,
        "groups": ["Models", "Inputs", "Prompt", "Sampling", "Output"],
    }


SPECS = [
    lambda: generate("text"),
    lambda: generate("frame"),
    lambda: generate("anchor"),
    repair_inpaint,
    lambda: remake("swap"),
    lambda: remake("edit"),
    remake_continue,
    enhance_saved_takes,
    assemble_takes,
    dialogue_replace,
    upscale_placement,
    interpolate_placement,
]
