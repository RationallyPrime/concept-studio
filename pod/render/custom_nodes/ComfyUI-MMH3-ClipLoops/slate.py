"""Production slate card: extracts ground-truth generation & enhancement provenance from a saved run and renders a
studio spec-sheet PNG to prepend onto assembled videos."""

import json
import re
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

GENERATE_CLASSES = {
    "MMH3GenerateTakes",
    "MMH3GenerateReferenceTakes",
    "MMH3GenerateClips",
    "MMH3GenerateReferenceClips",
}

LORA_TAG = re.compile(r"<lora:([^:>]+):([+-]?\d+(?:\.\d+)?)(?::([+-]?\d+(?:\.\d+)?))?>")

MONO_FONT_CANDIDATES = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
    "/System/Library/Fonts/SFNSMono.ttf",
    "/System/Library/Fonts/Menlo.ttc",
    "/Library/Fonts/Arial Unicode.ttf",
)

BOLD_FONT_CANDIDATES = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
    "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
    "/System/Library/Fonts/HelveticaNeue.ttc",
    *MONO_FONT_CANDIDATES,
)


def _load_font(candidates, size):
    size = max(9, round(size))
    for candidate in candidates:
        path = Path(candidate)
        if path.is_file():
            try:
                return ImageFont.truetype(str(path), size=size)
            except OSError:
                continue
    try:
        return ImageFont.load_default(size=size)
    except TypeError:
        return ImageFont.load_default()


def _stem(name):
    if not name:
        return ""
    text = str(name).strip()
    p = Path(text.replace("\\", "/"))
    return (
        p.stem
        if p.suffix.lower() in {".safetensors", ".ckpt", ".pt", ".pth", ".gguf", ".bin"}
        else p.name
    )


def _follow(wf_prompt, ref):
    if isinstance(ref, (list, tuple)) and len(ref) == 2 and isinstance(wf_prompt, dict):
        node_id = str(ref[0])
        node = wf_prompt.get(node_id)
        if isinstance(node, dict):
            return node_id, node
    return None, None


def _walk_upstream(wf_prompt, start_ref, input_keys=("model",)):
    """Walk upstream links from leaf to root, returning visited (node_id, node_dict) in root-to-leaf order."""
    chain, seen = [], set()
    ref = start_ref
    while ref is not None:
        node_id, node = _follow(wf_prompt, ref)
        if node is None or node_id in seen:
            break
        seen.add(node_id)
        chain.append((node_id, node))
        inputs = node.get("inputs") or {}
        next_ref = None
        for key in input_keys:
            if key in inputs and isinstance(inputs[key], (list, tuple)):
                next_ref = inputs[key]
                break
        ref = next_ref
    chain.reverse()
    return chain


def _parse_lora_manager(inputs):
    """Extract active (name, model_strength, clip_strength) tuples from Lora Loader (LoraManager) inputs."""
    found = []
    loras = inputs.get("loras")
    if isinstance(loras, dict) and "__value__" in loras:
        loras = loras["__value__"]
    if isinstance(loras, list):
        for item in loras:
            if not isinstance(item, dict) or not item.get("active", True):
                continue
            strength = float(item.get("strength", item.get("model_strength", 1.0)) or 0.0)
            if strength == 0.0:
                continue
            clip_strength = item.get("clipStrength", item.get("clip_strength"))
            found.append(
                (
                    _stem(item.get("name", "")),
                    strength,
                    float(clip_strength) if clip_strength is not None else None,
                )
            )
    if not found and isinstance(inputs.get("text"), str):
        for match in LORA_TAG.finditer(inputs["text"]):
            strength = float(match[2])
            if strength != 0.0:
                clip_s = float(match[3]) if match[3] is not None else None
                found.append((_stem(match[1]), strength, clip_s))
    return found


def _extract_speed_preset(inputs):
    """Unpack MMH3SpeedPreset inputs whether serialized as a V3 DynamicCombo dict or flat keys."""
    raw = inputs.get("preset")
    if isinstance(raw, dict):
        return raw
    if isinstance(raw, str):
        out = {"preset": raw}
        for key, value in inputs.items():
            if key.startswith("preset."):
                out[key.split(".", 1)[1]] = value
        return out
    return {}


def _load_saved_workflow(directory, manifest, indices, fallback_prompt, fallback_extra):
    for index in indices:
        wf_name = manifest.get("clips", {}).get(str(index), {}).get("workflow")
        if wf_name:
            path = directory / wf_name
            if path.is_file():
                try:
                    return json.loads(path.read_text())
                except (OSError, ValueError):
                    continue
    for path in sorted(directory.glob("workflow-*.json"), reverse=True):
        try:
            return json.loads(path.read_text())
        except (OSError, ValueError):
            continue
    return {"prompt": fallback_prompt, "workflow": (fallback_extra or {}).get("workflow")}


def _inspect_prompt_graph(wf_prompt):
    """Extract generation model, encoder, LoRAs, speed/sampling, attention, compile, VRAM and ControlNet."""
    info = {
        "unet": None,
        "text_encoder": None,
        "loras": [],
        "speed_preset": None,
        "steps": None,
        "sampler": None,
        "scheduler": None,
        "sigmas": None,
        "shift": None,
        "vram_profile": None,
        "attention": None,
        "compile": None,
        "controlnet": [],
        "guidance": None,
        "color_match": None,
        "anchor_offset": None,
    }
    if not isinstance(wf_prompt, dict) or not wf_prompt:
        return info

    gen_node = next(
        (
            node
            for node in wf_prompt.values()
            if isinstance(node, dict) and node.get("class_type") in GENERATE_CLASSES
        ),
        None,
    )
    if gen_node is None:
        # Fallback scan if assembled outside a standard Generate prompt record.
        for node in wf_prompt.values():
            if not isinstance(node, dict):
                continue
            ctype, inp = node.get("class_type"), node.get("inputs") or {}
            if ctype == "UNETLoader" and not info["unet"]:
                info["unet"] = _stem(inp.get("unet_name"))
            elif ctype == "CLIPLoader" and not info["text_encoder"]:
                info["text_encoder"] = _stem(inp.get("clip_name"))
        return info

    gen_inputs = gen_node.get("inputs") or {}
    if gen_inputs.get("color_match") and gen_inputs.get("color_match") != "off":
        info["color_match"] = (
            f"{gen_inputs['color_match']} ({gen_inputs.get('color_match_strength', 1.0):g})"
        )
    if gen_inputs.get("anchor_offset"):
        info["anchor_offset"] = int(gen_inputs["anchor_offset"])

    # Text encoder
    for _, node in _walk_upstream(
        wf_prompt, gen_inputs.get("text_encoder"), ("clip", "text_encoder")
    ):
        ctype, inp = node.get("class_type"), node.get("inputs") or {}
        if ctype in ("CLIPLoader", "DualCLIPLoader"):
            info["text_encoder"] = _stem(inp.get("clip_name") or inp.get("clip_name1"))

    # Options chain (root -> leaf so later option overrides win)
    seen_preset_nodes = set()
    for node_id, node in _walk_upstream(wf_prompt, gen_inputs.get("options"), ("options",)):
        ctype, inp = node.get("class_type"), node.get("inputs") or {}
        if ctype == "MMH3SpeedPreset":
            seen_preset_nodes.add(node_id)
            preset = _extract_speed_preset(inp)
            info["speed_preset"] = preset.get("preset") or info["speed_preset"]
            info["steps"] = preset.get("steps", info["steps"])
            info["sampler"] = preset.get("sampler", info["sampler"])
            info["scheduler"] = preset.get("scheduler", info["scheduler"])
            if preset.get("sigmas"):
                sigmas = [s for s in re.split(r"[,\s]+", str(preset["sigmas"]).strip()) if s]
                if len(sigmas) >= 2:
                    info["sigmas"] = f"manual ({len(sigmas) - 1} steps)"
                    info["steps"] = len(sigmas) - 1
            if "shift_video" in preset:
                info["shift"] = f"{preset['shift_video']:g}v / {preset.get('shift_audio', 3):g}a"
            lora = preset.get("lora")
            if lora and lora != "None" and float(preset.get("strength", 1.0) or 0.0) != 0.0:
                info["loras"].append(
                    (f"{_stem(lora)} [speed]", float(preset.get("strength", 1.0)), None)
                )
        elif ctype in ("MMH3SamplingOptions", "MMH3GenerationOptions"):
            info["steps"] = inp.get("generation_steps", info["steps"])
            info["sampler"] = inp.get("generation_sampler", info["sampler"])
            info["scheduler"] = inp.get("generation_scheduler", info["scheduler"])
            info["sigmas"] = None
        elif ctype == "MMH3VRAMProfile":
            prof = inp.get("profile")
            if isinstance(prof, dict):
                label = prof.get("profile", "")
                ff, heads = prof.get("feedforward_chunks", 1), prof.get("attention_head_chunks", 1)
                chunks = f" (ff×{ff}, heads×{heads})" if (ff > 1 or heads > 1) else ""
                info["vram_profile"] = f"{label}{chunks}" if label else info["vram_profile"]
            elif isinstance(prof, str):
                info["vram_profile"] = prof

    # Model chain (root -> leaf in exact patch order)
    for node_id, node in _walk_upstream(wf_prompt, gen_inputs.get("model"), ("model",)):
        ctype, inp = node.get("class_type"), node.get("inputs") or {}
        if ctype in ("UNETLoader", "CheckpointLoaderSimple"):
            info["unet"] = _stem(inp.get("unet_name") or inp.get("ckpt_name"))
        elif ctype == "Lora Loader (LoraManager)":
            info["loras"].extend(_parse_lora_manager(inp))
        elif ctype in ("LoraLoaderModelOnly", "LoraLoader"):
            strength = float(inp.get("strength_model", 1.0) or 0.0)
            if strength != 0.0 and inp.get("lora_name"):
                clip_s = (
                    float(inp["strength_clip"])
                    if ctype == "LoraLoader" and "strength_clip" in inp
                    else None
                )
                info["loras"].append((_stem(inp["lora_name"]), strength, clip_s))
        elif ctype == "MMH3SpeedPreset" and node_id not in seen_preset_nodes:
            preset = _extract_speed_preset(inp)
            info["speed_preset"] = preset.get("preset") or info["speed_preset"]
            info["steps"] = preset.get("steps", info["steps"])
            info["sampler"] = preset.get("sampler", info["sampler"])
            info["scheduler"] = preset.get("scheduler", info["scheduler"])
            lora = preset.get("lora")
            if lora and lora != "None" and float(preset.get("strength", 1.0) or 0.0) != 0.0:
                info["loras"].append(
                    (f"{_stem(lora)} [speed]", float(preset.get("strength", 1.0)), None)
                )
        elif ctype == "MiniMaxH3SigmaShift":
            shift_v = inp.get("shift", inp.get("shift_video"))
            shift_a = inp.get("audio_shift", inp.get("shift_audio"))
            if shift_v is not None:
                info["shift"] = f"{shift_v:g}" + (
                    f"v / {shift_a:g}a" if shift_a is not None else ""
                )
        elif ctype == "BlockSparseAttention":
            backend = inp.get("backend", "sol-attn")
            info["attention"] = f"Sol sparse ({backend})"
        elif ctype == "H3ForgeAttention":
            mode = inp.get("mode", "flex_sliding")
            feta = " + FETA" if inp.get("feta_enabled") else ""
            info["attention"] = f"H3Forge Flex ({mode}{feta})"
        elif ctype == "ModelAttentionBackend":
            info["attention"] = str(inp.get("attention", "pytorch attention"))
        elif ctype in ("TorchCompileModelAdvanced", "TorchCompileModel"):
            info["compile"] = f"{inp.get('backend', 'inductor')} ({inp.get('mode', 'default')})"
        elif ctype == "H3ForgeNAG":
            info["guidance"] = f"NAG scale={inp.get('nag_scale', '')}"
        elif ctype == "MiniMaxH3FunControlNetApply":
            _, patch_node = _follow(wf_prompt, inp.get("model_patch"))
            patch_name = _stem((patch_node or {}).get("inputs", {}).get("name", "FunControlNet"))
            strength = inp.get("strength", 1.0)
            start_p, end_p = inp.get("start_percent", 0.0), inp.get("end_percent", 1.0)
            span = "" if (start_p == 0.0 and end_p == 1.0) else f" [{start_p:g}–{end_p:g}]"
            extras = [
                tag
                for tag, key in (
                    ("+video", "control_video"),
                    ("+mask", "mask"),
                    ("+src", "source_video"),
                )
                if inp.get(key) is not None
            ]
            info["controlnet"].append(
                f"{patch_name} @ {strength:g}{span}{' '.join(['', *extras])}".strip()
            )

    if not info["attention"]:
        info["attention"] = "PyTorch dense (unpatched)"
    return info


def _format_enhancement(manifest, indices, source, suffix):
    if source != "enhanced" or not suffix:
        return ["None (original Stage 1 generation decode)"]
    first = manifest["clips"][str(indices[0])]
    enh = first.get("enhancements", {}).get(suffix, {})
    es = enh.get("settings") or {}
    lines = [f"Suffix: {suffix}"]
    if es.get("upscale"):
        lines.append(
            f"Latent upscale: {es.get('scale', 1.5):g}× ({_stem(es.get('upscale_model', '3D'))})"
        )
    if es.get("refine") and float(es.get("refine_denoise", 0) or 0) > 0:
        lines.append(
            f"Refine: denoise {es.get('refine_denoise'):g} · {es.get('refine_steps', 8)} steps · "
            f"{es.get('refine_sampler', 'euler')} / {es.get('refine_scheduler', 'simple')}"
        )
    pixel = es.get("pixel_upscale") or {}
    if pixel:
        method = "SeedVR2" if pixel.get("method") == "seedvr2" else "RTX VSR"
        target = (
            f"{pixel['width']}×{pixel['height']}"
            if "width" in pixel
            else f"{pixel.get('scale', '')}×"
        )
        qual = f" ({pixel['quality']})" if pixel.get("quality") else ""
        lines.append(f"Pixel upscale: {method} {target}{qual}")
    if es.get("interpolate"):
        method = (
            "RTX Frame Gen"
            if es.get("interpolation_method") == "rtx"
            else _stem(es.get("interpolation_model", "RIFE"))
        )
        lines.append(f"Frame gen: {method} ×{es.get('multiplier', 2)}")
    if es.get("hdr"):
        lines.append(f"HDR: {es['hdr'].get('colorspace', 'HLG')}")
    timing = sum(
        manifest["clips"][str(i)]
        .get("enhancements", {})
        .get(suffix, {})
        .get("timing", {})
        .get("total", 0.0)
        for i in indices
    )
    if timing > 0:
        lines.append(f"Enhance time: {timing:.0f} s")
    return lines


def build_slate_sections(
    run,
    directory,
    manifest,
    indices,
    items,
    source,
    suffix,
    seamless,
    codec,
    crf,
    prompt=None,
    extra_pnginfo=None,
):
    wf = _load_saved_workflow(directory, manifest, indices, prompt, extra_pnginfo)
    graph = _inspect_prompt_graph(wf.get("prompt"))

    clips = [manifest["clips"][str(i)] for i in indices]
    first_clip = clips[0]
    created = (first_clip.get("created") or "").replace("T", " ").replace("+00:00", " UTC")

    # Continuity & anchors
    if "take" in first_clip:
        take = first_clip["take"]
        plan = take.get("plan") or {}
        covers = take.get("covers", [indices[0], indices[0]])
        win_count = plan.get("count", 1)
        win_parts = [f"{win_count} win"]
        if win_count > 1:
            win_parts.append(f"ovlp {plan.get('overlap', 0)}L")
        if plan.get("stagger"):
            win_parts.append("stagger")
        if plan.get("freenoise"):
            win_parts.append("FreeNoise")
        refs = len(take.get("references") or [])
        continuity = f"One take · beats {covers[0]}–{covers[1]} ({', '.join(win_parts)})"
        if refs:
            continuity += f" · {refs} Ref2VA plate{'s' * (refs != 1)}"
    else:
        continuity = f"Relay · {len(indices)} shot{'s' * (len(indices) != 1)}"
        if seamless:
            offsets = sorted({c.get("anchor_offset", 0) for c in clips})
            continuity += f" · seamless (offset {offsets[0]}f)"
        cm = first_clip.get("color_match")
        if cm:
            continuity += f" · color_match {cm[0]} ({cm[1]:g})"
        elif graph["color_match"]:
            continuity += f" · color_match {graph['color_match']}"

    guides = []
    if first_clip.get("first_frame"):
        guides.append("start_frame")
    if first_clip.get("end_frame") or any(
        b.get("end_frame") for b in first_clip.get("take", {}).get("beats", [])
    ):
        guides.append("end_frame")
    for cn in graph["controlnet"]:
        guides.append(f"FunCN: {cn}")

    # Seeds
    seeds = []
    for i, c in zip(indices, clips, strict=False):
        s = c.get("seed")
        reroll = f" (r{c['rerolls']})" if c.get("rerolls") else ""
        seeds.append(f"{s}{reroll}" if len(indices) == 1 else f"S{i}:{s}{reroll}")
    seed_line = " · ".join(seeds[:5]) + (f" (+{len(seeds) - 5} more)" if len(seeds) > 5 else "")

    # Sampling summary
    steps = graph["steps"] or "—"
    sampler = graph["sampler"] or "—"
    scheduler = graph["sigmas"] or graph["scheduler"] or "—"
    preset_label = f"{graph['speed_preset']} · " if graph["speed_preset"] else ""
    sampling_line = f"{preset_label}{steps} steps · {sampler} / {scheduler}"
    if graph["shift"]:
        sampling_line += f" · shift {graph['shift']}"

    gen_frames = sum(c.get("frames", 0) for c in clips)
    gen_fps = first_clip.get("fps", 24)
    gen_time = sum((c.get("timing") or {}).get("total", 0.0) for c in clips)
    gen_res = f"{first_clip.get('width', items[0]['width'])}×{first_clip.get('height', items[0]['height'])}"
    gen_summary = f"{gen_res} · {gen_frames}f ({gen_frames / gen_fps:.1f}s @ {gen_fps:g}fps)"
    if gen_time > 0:
        gen_summary += f" · gen {gen_time:.0f}s"

    out_frames = sum(item["last"] - item["first"] for item in items)
    out_fps = items[0]["fps"]
    hdr = f" · HDR ({items[0]['hdr']})" if items[0].get("hdr") else ""
    out_summary = (
        f"{items[0]['width']}×{items[0]['height']} · {out_frames}f "
        f"({out_frames / out_fps:.1f}s @ {out_fps:g}fps) · {codec.upper()} CRF {crf}{hdr}"
    )

    lora_lines = []
    if graph["loras"]:
        for name, m_str, c_str in graph["loras"]:
            clip_part = f" (clip {c_str:+.2f})" if c_str is not None and c_str != m_str else ""
            lora_lines.append(f"{name}  ×{m_str:.2f}{clip_part}")
    else:
        lora_lines.append("None (base checkpoint only)")

    model_rows = [
        f"Checkpoint:   {graph['unet'] or '(unknown)'}",
        f"Text encoder: {graph['text_encoder'] or '(unknown)'}",
        f"Attention:    {graph['attention']}"
        + (f" · compile: {graph['compile']}" if graph["compile"] else ""),
    ]
    if graph["vram_profile"]:
        model_rows.append(f"VRAM profile: {graph['vram_profile']}")
    if graph["guidance"]:
        model_rows.append(f"Guidance:     {graph['guidance']}")

    sampling_rows = [
        f"Mode:         {continuity}",
        f"Sampling:     {sampling_line}",
        f"Seed:         {seed_line or '—'}",
        f"Base take:    {gen_summary}",
        f"Anchors:      {', '.join(guides) if guides else 'none (T2VA / Ref2VA)'}",
    ]

    enhance_rows = [
        *_format_enhancement(manifest, indices, source, suffix),
        f"Final output: {out_summary}",
    ]

    prompt_set = manifest.get("prompt_set") or {}
    footer_rows = []
    if (prompt_set.get("trigger_words") or "").strip():
        footer_rows.append(f"Triggers: {prompt_set['trigger_words'].strip()}")
    if (prompt_set.get("style") or "").strip():
        style_one = " ".join(prompt_set["style"].split())
        footer_rows.append(f"Style: {style_one[:180]}{'…' if len(style_one) > 180 else ''}")
    notes_file = directory / "notes.md"
    if notes_file.is_file():
        try:
            note_one = " ".join(notes_file.read_text().split())
            if note_one:
                footer_rows.append(f"Notes: {note_one[:180]}{'…' if len(note_one) > 180 else ''}")
        except OSError:
            pass

    header = {
        "title": "H3 COCKPIT · PRODUCTION SLATE",
        "run": str(run),
        "badge": f"{source.upper()}{f' · {suffix}' if source == 'enhanced' and suffix else ''}",
        "created": created,
    }
    sections = [
        ("MODEL & RUNTIME", model_rows),
        ("CONTINUITY & SAMPLING", sampling_rows),
        (f"ACTIVE LORAS ({len(graph['loras'])})", lora_lines),
        ("ENHANCEMENT & ENCODE", enhance_rows),
    ]
    if footer_rows:
        sections.append(("PROMPT CONTEXT & NOTES", footer_rows))
    return header, sections


def _wrap_line(draw, text, font, max_width):
    if draw.textlength(text, font=font) <= max_width:
        return [text]
    words = text.split(" ")
    lines, current = [], ""
    for word in words:
        trial = f"{current} {word}".strip() if current else word
        if draw.textlength(trial, font=font) <= max_width:
            current = trial
        else:
            if current:
                lines.append(current)
            # Break very long unbroken tokens (such as long checkpoint filenames).
            while draw.textlength(word, font=font) > max_width and len(word) > 4:
                cut = max(
                    4, int(len(word) * max_width / max(1.0, draw.textlength(word, font=font)))
                )
                lines.append(word[:cut])
                word = "  " + word[cut:]
            current = word
    if current:
        lines.append(current)
    return lines or [""]


def render_slate(
    destination,
    width,
    height,
    run,
    directory,
    manifest,
    indices,
    items,
    source,
    suffix,
    seamless,
    codec,
    crf,
    prompt=None,
    extra_pnginfo=None,
):
    """Render a resolution-adaptive dark spec-sheet PNG at `width x height` and save it to `destination`."""
    header, sections = build_slate_sections(
        run,
        directory,
        manifest,
        indices,
        items,
        source,
        suffix,
        seamless,
        codec,
        crf,
        prompt,
        extra_pnginfo,
    )

    landscape = width >= height * 1.15
    columns = 2 if landscape else 1
    pad = max(16, round(min(width, height) * 0.035))
    gap = max(14, round(width * 0.022))
    base_scale = min(width / (1280 if landscape else 768), height / (720 if landscape else 1152))

    # Auto-fit font scale so dense LoRA lists never clip at 480p.
    for shrink in (1.0, 0.9, 0.82, 0.74, 0.66, 0.58):
        scale = base_scale * shrink
        title_font = _load_font(BOLD_FONT_CANDIDATES, 22 * scale)
        sub_font = _load_font(MONO_FONT_CANDIDATES, 14 * scale)
        sec_font = _load_font(BOLD_FONT_CANDIDATES, 14 * scale)
        body_font = _load_font(MONO_FONT_CANDIDATES, 13.5 * scale)
        line_h = max(13, round(18.5 * scale))
        sec_h = max(16, round(22 * scale))
        header_h = max(48, round(68 * scale))

        image = Image.new("RGB", (width, height), (13, 16, 23))
        draw = ImageDraw.Draw(image)
        col_w = (width - 2 * pad - (columns - 1) * gap) // columns
        inner_w = col_w - 2 * max(10, round(12 * scale))

        # Partition sections across columns (2-col landscape balances heights; 1-col stacks).
        main_sections = sections[:-1] if (columns == 2 and len(sections) == 5) else sections
        footer_section = sections[-1] if (columns == 2 and len(sections) == 5) else None

        prepared = []
        for sec_title, rows in main_sections:
            wrapped = []
            for row in rows:
                wrapped.extend(_wrap_line(draw, row, body_font, inner_w))
            box_h = sec_h + len(wrapped) * line_h + round(16 * scale)
            prepared.append((sec_title, wrapped, box_h))

        col_heights = [0] * columns
        col_Assignments = [[] for _ in range(columns)]
        for item in prepared:
            target_col = min(range(columns), key=lambda c: col_heights[c])
            col_Assignments[target_col].append(item)
            col_heights[target_col] += item[2] + round(10 * scale)

        footer_wrapped, footer_h = [], 0
        if footer_section:
            full_inner = width - 2 * pad - 2 * max(10, round(12 * scale))
            for row in footer_section[1]:
                footer_wrapped.extend(_wrap_line(draw, row, body_font, full_inner))
            footer_h = sec_h + len(footer_wrapped) * line_h + round(18 * scale)

        total_h = pad + header_h + round(12 * scale) + max(col_heights, default=0) + footer_h + pad
        if total_h <= height or shrink == 0.58:
            break

    # Outer frame & header banner
    draw.rectangle([4, 4, width - 5, height - 5], outline=(42, 52, 70), width=2)
    draw.rectangle(
        [pad, pad, width - pad, pad + header_h], fill=(21, 27, 38), outline=(56, 74, 102), width=1
    )

    hx = pad + max(12, round(14 * scale))
    hy = pad + max(8, round(10 * scale))
    draw.text((hx, hy), header["title"], fill=(125, 196, 255), font=title_font)

    badge_text = f" {header['badge']} "
    badge_w = round(draw.textlength(badge_text, font=sec_font)) + round(14 * scale)
    bx = width - pad - badge_w - max(10, round(12 * scale))
    draw.rounded_rectangle(
        [bx, hy, bx + badge_w, hy + sec_h + 2],
        radius=4,
        fill=(35, 62, 94) if source == "enhanced" else (44, 52, 66),
        outline=(96, 152, 214) if source == "enhanced" else (90, 104, 126),
    )
    draw.text((bx + round(7 * scale), hy + 2), badge_text, fill=(235, 244, 255), font=sec_font)

    run_line = f"Run: {header['run']}" + (
        f"   ·   {header['created']}" if header["created"] else ""
    )
    run_wrapped = _wrap_line(draw, run_line, sub_font, width - 2 * pad - 28)[0]
    draw.text((hx, hy + round(28 * scale)), run_wrapped, fill=(196, 206, 222), font=sub_font)

    # Section cards
    card_pad = max(10, round(12 * scale))
    top_start = pad + header_h + round(12 * scale)
    for col_idx, items_in_col in enumerate(col_Assignments):
        cx = pad + col_idx * (col_w + gap)
        cy = top_start
        for sec_title, wrapped, box_h in items_in_col:
            draw.rounded_rectangle(
                [cx, cy, cx + col_w, min(height - pad, cy + box_h)],
                radius=6,
                fill=(18, 22, 31),
                outline=(40, 50, 68),
                width=1,
            )
            draw.text(
                (cx + card_pad, cy + round(6 * scale)),
                sec_title,
                fill=(116, 178, 236),
                font=sec_font,
            )
            ty = cy + sec_h + round(6 * scale)
            for line in wrapped:
                if ty + line_h > height - pad:
                    break
                draw.text((cx + card_pad, ty), line, fill=(226, 232, 240), font=body_font)
                ty += line_h
            cy += box_h + round(10 * scale)

    if (
        footer_section
        and top_start + max(col_heights, default=0) + round(12 * scale) < height - pad
    ):
        fy = top_start + max(col_heights, default=0)
        fw = width - 2 * pad
        draw.rounded_rectangle(
            [pad, fy, pad + fw, min(height - pad, fy + footer_h)],
            radius=6,
            fill=(18, 22, 31),
            outline=(40, 50, 68),
            width=1,
        )
        draw.text(
            (pad + card_pad, fy + round(6 * scale)),
            footer_section[0],
            fill=(116, 178, 236),
            font=sec_font,
        )
        ty = fy + sec_h + round(6 * scale)
        for line in footer_wrapped:
            if ty + line_h > height - pad:
                break
            draw.text((pad + card_pad, ty), line, fill=(208, 216, 228), font=body_font)
            ty += line_h

    image.save(destination, format="PNG")
    return destination
