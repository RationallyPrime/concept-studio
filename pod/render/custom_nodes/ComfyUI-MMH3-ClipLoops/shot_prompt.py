"""Shot fields shared by the cockpit node and offline replay, with no ComfyUI imports."""

import re

FIELD_LABEL = re.compile(
    r"^\s*(integrated_multimodal_description|overall_soundscape|non_diegetic_music)\s*:\s*",
    re.MULTILINE,
)
ALIGNMENT_LINE = re.compile(
    r"\s*(For the target video, at |How the reference pictures align with the target video)"
)


def split_fields(text):
    """A shot box may carry its own soundscape or music; text before any label is the description."""
    parts = FIELD_LABEL.split(text)
    fields = {"integrated_multimodal_description": parts[0].strip()}
    for name, value in zip(parts[1::2], parts[2::2], strict=False):
        fields[name] = value.strip()
    return fields


def join_nonempty(parts, separator):
    return separator.join(part.strip() for part in parts if part and part.strip())


def split_alignment(description):
    """H3's keyframe alignment line (I2VA 'For the target video, at …', FL2VA/L2VA 'How the reference pictures
    align …') goes above the description field label, not inside it. Leading lines of either kind are lifted out."""
    lines = description.split("\n")
    lead = []
    while lines and (ALIGNMENT_LINE.match(lines[0]) or (lead and not lines[0].strip())):
        lead.append(lines.pop(0))
    return "\n".join(lead).strip(), "\n".join(lines).strip()


def compose_prompt(
    text, style="", trigger_words="", soundscape="", music="", hoist=True, complete=False
):
    """Style and LoRA triggers open the description field; shared sound and music apply unless the shot overrides.
    A keyframe alignment line at the top of the box is placed ahead of the field label, as H3's native format has it.
    hoist=False keeps it inside the field, for the Ref2VA one take, whose format has no alignment line."""
    fields = split_fields(text)
    if hoist:
        alignment, body = split_alignment(fields["integrated_multimodal_description"])
    else:
        alignment, body = "", fields["integrated_multimodal_description"]
    prefix = join_nonempty([trigger_words.strip(" ,"), style], ", ").rstrip(" ,.")
    description = join_nonempty([prefix + "." if prefix else "", body], " ")
    blocks = ([alignment] if alignment else []) + [
        f"integrated_multimodal_description: {description}"
    ]
    sound = fields.get("overall_soundscape") or soundscape.strip()
    score = fields.get("non_diegetic_music") or music.strip()
    if sound or complete:
        blocks.append(f"overall_soundscape: {sound}".rstrip())
    if score or complete:
        blocks.append(f"non_diegetic_music: {score}".rstrip())
    return "\n\n".join(blocks)


def resolve_aliases(text, table):
    """Only explicit <alias> spans change, and dialogue remains literal."""
    aliases = {
        row["alias"].casefold(): " and ".join(row["labels"]) for row in table if row["alias"]
    }
    return re.sub(
        r"<d>.*?</d>|<[^<>\n]+>",
        lambda match: aliases.get(match[0][1:-1].casefold(), match[0]),
        text,
        flags=re.DOTALL,
    )
