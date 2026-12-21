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
        {"unet_name": H3_FL2VA, "weight_dtype": "default"},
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


SPECS = [repair_inpaint, lambda: remake("swap"), lambda: remake("edit"), remake_continue]
