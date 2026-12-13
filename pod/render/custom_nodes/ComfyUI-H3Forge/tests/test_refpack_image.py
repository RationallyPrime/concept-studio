"""CPU contract for a single saved cast, wardrobe and location in H3 Image and Ref2VA."""

import json
import sys
from types import SimpleNamespace

import pytest
import torch
from h3forge import refpack_set
from h3forge.refpacks import encode_refpack_image, encode_refpack_pipe_prompt
from safetensors.torch import save_file
from test_nodes import _import_nodes
from test_refpacks_pipe import _fake_empty_av_latent, _mixed_references, _RecordingH3Clip


@pytest.fixture
def image_node(tmp_path, monkeypatch):
    nodes = _import_nodes(monkeypatch)
    monkeypatch.setitem(sys.modules, "folder_paths", SimpleNamespace(models_dir=tmp_path))
    monkeypatch.setitem(
        sys.modules, "comfy.model_management", SimpleNamespace(intermediate_device=lambda: "cpu")
    )
    refpack_set.set_root().mkdir(parents=True)
    return nodes.NODE_CLASS_MAPPINGS["H3ForgeRefPackImageConditioning"]


def save_scene(groups, tensors):
    scene = refpack_set.set_root() / "fitting.references.safetensors"
    manifest = {"format": "bexplains.references", "version": 1, "references": {"groups": groups}}
    save_file(tensors, scene, metadata={"bexplains_references": json.dumps(manifest)})
    return scene


def test_image_and_video_share_the_same_six_cached_pictures(image_node, monkeypatch):
    tensors, groups = {}, []
    for role, name, numbers in (
        ("character", "Ava", (1, 2, 3)),
        ("outfit", "Coat", (4, 5)),
        ("location", "Room", (6,)),
    ):
        entries = []
        for i in numbers:
            tensors[f"z{i}"] = torch.full((1, 24, 1, 4, 6), float(i))
            tensors[f"v{i}"] = torch.full((1, 32, 48, 3), i / 8)
            entries.append({"kind": "image", "latent_key": f"z{i}", "vision_key": f"v{i}"})
        groups.append(
            dict(role=role, role_id=1, name=name, source_target="h3_video", entries=entries)
        )
    scene = save_scene(groups, tensors)

    # Give both renderers the same loaded scene so even a tensor copy breaks identity.
    refs = refpack_set.load_set(scene)

    def load(path):
        assert path == scene
        return refs

    monkeypatch.setattr(refpack_set, "load_set", load)
    clip = _RecordingH3Clip()
    prompt = "<Character 1> wears the outfit in <Outfit 1> beside the window at <Location 1>."
    assert image_node.VALIDATE_INPUTS(scene.name) is True
    positive, latent, report = image_node().encode(clip, scene.name, prompt, 768, 448)
    ((text, kwargs),) = clip.tokenize_calls
    assert kwargs.keys() == {"images", "picture_label"}
    assert kwargs["picture_label"] == "Picture %d: "
    assert report.splitlines() == [
        "<Character 1> -> <Subject 1>: Ava -> <Picture 1>, <Picture 2>, <Picture 3>",
        "<Outfit 1>: Coat -> <Picture 4>, <Picture 5>",
        "<Location 1>: Room -> <Picture 6>",
    ]
    assert text.startswith("subject_definitions:\n<Subject 1>")
    assert text.split("\n\n")[1:] == [
        "description:\n<Subject 1> wears the outfit in <Picture 4> and <Picture 5> "
        "beside the window at the location shown in <Picture 6>."
    ]
    assert latent["samples"].shape == (1, 24, 1, 28, 48)
    assert positive[0][1]["bexplains_refpacks"]["prompt"] == text

    video_clip = _RecordingH3Clip()
    video, _, _ = encode_refpack_pipe_prompt(
        video_clip, refs, prompt, 768, 448, 124, empty_av_latent=_fake_empty_av_latent
    )
    ((video_text, video_kwargs),) = video_clip.tokenize_calls
    assert video_text.split("\n\nsummary:")[0] == text.split("\n\ndescription:")[0]
    assert video[0][1]["bexplains_refpacks"]["reference_map"] == report
    entries = [entry for group in refs["groups"] for entry in group["entries"]]
    assert len(entries) == len(kwargs["images"]) == len(positive[0][1]["minimax_refs"]) == 6
    for i, entry in enumerate(entries):
        assert torch.equal(entry["vision"], tensors[f"v{i + 1}"])
        assert torch.equal(entry["latent"], tensors[f"z{i + 1}"])
        assert (
            kwargs["images"][i] is video_kwargs["minimax_ref_items"][i]["data"] is entry["vision"]
        )
        assert (
            positive[0][1]["minimax_refs"][i]["latent"]
            is video[0][1]["minimax_refs"][i]["latent"]
            is entry["latent"]
        )


@pytest.mark.parametrize("kind", ["video", "audio"])
def test_image_rejects_mixed_media_before_encoding(image_node, kind):
    refs = _mixed_references(include_video=kind == "video", include_audio=kind == "audio")
    stills, other = refs["groups"]
    # Neither a permissive role nor a raw prompt should quietly discard a non-still entry.
    stills["role"] = "reference"
    stills["entries"].extend(other["entries"])
    refs["groups"] = [stills]
    # Preflight can read the manifest without materializing even one tensor.
    scene = save_scene([{**stills, "entries": [{"kind": "image"}, {"kind": kind}]}], {})
    reason = image_node.VALIDATE_INPUTS(scene.name)
    clip = _RecordingH3Clip()
    with pytest.raises(ValueError, match=rf"performer.*{kind}.*Remove.*Ref2VA") as error:
        encode_refpack_image(
            clip, refs, "description: A portrait.", 768, 448, allow_raw_prompt=True
        )
    assert reason == str(error.value)
    assert clip.tokenize_calls == []
