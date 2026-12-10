"""MMH3 • Models: the four H3 loaders on one node, with the text encoder and both VAEs on one wire.

ComfyUI's own loaders do the loading; their choices are read from them, so this node lists what they list.
"""

import os

import folder_paths
import nodes

from . import bridge

LOADERS = {"unet": "UNETLoader", "clip": "CLIPLoader", "vae": "VAELoader"}


def loader(kind):
    return nodes.NODE_CLASS_MAPPINGS[LOADERS[kind]]


def choices(kind, name):
    """A loader input's spec (choices and options), required or optional (CLIPLoader's device is optional), or an
    empty list when the loader or the input is missing."""
    try:
        spec = loader(kind).INPUT_TYPES()
    except Exception:
        return ([],)
    for section in ("required", "optional"):
        if name in (spec.get(section) or {}):
            return spec[section][name]
    return ([],)


# Semantic bridges live in models/semantic_bridge, where the kit's model library syncs them.
folder_paths.add_model_folder_path(
    bridge.FOLDER, os.path.join(folder_paths.models_dir, bridge.FOLDER)
)
NO_BRIDGE = "None"


def bridges():
    try:
        return [NO_BRIDGE, *folder_paths.get_filename_list(bridge.FOLDER)]
    except Exception:
        return [NO_BRIDGE]


def run_loader(kind, **values):
    cls = loader(kind)
    return getattr(cls(), cls.FUNCTION)(**values)[0]


def preferred(spec, *hints):
    """The first choice containing a hint, as the default."""
    options = spec[0] if spec and isinstance(spec[0], list) else []
    for hint in hints:
        for option in options:
            if hint in str(option).lower():
                return option
    return options[0] if options else None


def owned(options, name, value):
    """A setting from the options wire when the node that owns it put it there, else this node's own input."""
    return options[name] if options.get(name) is not None else value


def models_of(models, text_encoder, video_vae, audio_vae):
    """The text encoder and VAEs from MMH3 • Models where it is linked; the separate sockets win."""
    models = models or {}
    return (
        text_encoder if text_encoder is not None else models.get("text_encoder"),
        video_vae if video_vae is not None else models.get("video_vae"),
        audio_vae if audio_vae is not None else models.get("audio_vae"),
    )


def with_bridge(options, models):
    """Options carrying the semantic bridge MMH3 • Models chose, so the take records it and every encoding uses it."""
    chosen = (models or {}).get("semantic_bridge")
    return {**(options or {}), "semantic_bridge": chosen} if chosen else options


class MMH3Models:
    """The H3 model, text encoder, video VAE and audio VAE, loaded by ComfyUI's own loaders."""

    @classmethod
    def INPUT_TYPES(cls):
        def spec(kind, name, *hints, tooltip=""):
            found = choices(kind, name)
            extra = dict(found[1]) if len(found) > 1 and isinstance(found[1], dict) else {}
            default = preferred(found, *hints)
            if default is not None:
                extra["default"] = default
            if tooltip:
                extra["tooltip"] = tooltip
            return (found[0], extra)

        return {
            "required": {
                "unet_name": spec(
                    "unet",
                    "unet_name",
                    "minimax",
                    "h3",
                    tooltip="The H3 video model (diffusion_models).",
                ),
                "weight_dtype": spec("unet", "weight_dtype"),
                "clip_name": spec(
                    "clip",
                    "clip_name",
                    "gemma",
                    "h3",
                    tooltip="The H3 text encoder (text_encoders).",
                ),
                "clip_type": spec("clip", "type", "minimax", "h3"),
                # Older ComfyUI has no device choice; 'default' keeps a saved graph valid there.
                "clip_device": spec("clip", "device")
                if choices("clip", "device")[0]
                else (["default"], {}),
                "video_vae": spec("vae", "vae_name", "video", tooltip="The H3 video VAE."),
                "audio_vae": spec("vae", "vae_name", "audio", tooltip="The H3 audio VAE."),
            },
            "optional": {
                "semantic_bridge": (
                    bridges(),
                    {
                        "default": NO_BRIDGE,
                        "tooltip": "A small adapter that nudges the encoded prompt of every beat toward what it "
                        "describes (models/semantic_bridge). Only text tokens change; picture tokens stay as encoded.",
                    },
                ),
                "bridge_strength": (
                    "FLOAT",
                    {
                        "default": 0.10,
                        "min": 0.0,
                        "max": 1.0,
                        "step": 0.01,
                        "tooltip": "How far the prompt moves toward the bridge's version; the releases suggest "
                        "0.10 to 0.15.",
                    },
                ),
                "bridge_magnitude": (
                    list(bridge.MAGNITUDES),
                    {
                        "default": "per_token",
                        "tooltip": "How the bridge's output is rescaled to the prompt's.",
                    },
                ),
            },
        }

    RETURN_TYPES = ("MODEL", "MMH3_MODELS")
    RETURN_NAMES = ("model", "models")
    FUNCTION = "load"
    CATEGORY = "MMH3/Cockpit"
    DESCRIPTION = (
        "The four H3 loaders on one node. model goes down the model line (LoRA, References, Speed preset, "
        "VRAM profile, guidance); models carries the text encoder and both VAEs to Generate and Enhance."
    )

    def load(
        self,
        unet_name,
        weight_dtype,
        clip_name,
        clip_type,
        clip_device,
        video_vae,
        audio_vae,
        semantic_bridge=NO_BRIDGE,
        bridge_strength=0.10,
        bridge_magnitude="per_token",
    ):
        model = run_loader("unet", unet_name=unet_name, weight_dtype=weight_dtype)
        device = (
            {"device": clip_device} if clip_device in (choices("clip", "device")[0] or []) else {}
        )
        text_encoder = run_loader("clip", clip_name=clip_name, type=clip_type, **device)
        return (
            model,
            {
                "text_encoder": text_encoder,
                "video_vae": run_loader("vae", vae_name=video_vae),
                "audio_vae": run_loader("vae", vae_name=audio_vae),
                "semantic_bridge": None
                if semantic_bridge in (None, NO_BRIDGE)
                else bridge.spec(
                    folder_paths.get_full_path_or_raise(bridge.FOLDER, semantic_bridge),
                    bridge_strength,
                    bridge_magnitude,
                ),
            },
        )
