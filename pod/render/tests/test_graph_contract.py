"""Check the app contract against /object_info collected from the built render image."""

import json
import os
import re
from pathlib import Path

import pytest

COCKPIT = Path(__file__).resolve().parents[3] / "app/Sources/ConceptStudio/Resources/Cockpit"
GRAPH = json.loads((COCKPIT / "fixed-graph.json").read_text())
NODES = GRAPH["base"] | GRAPH["optional"]
STATIONS = json.loads((COCKPIT / "station-fields.json").read_text())["stations"]

# H3CockpitGraph.configureMedia/configureEngine connect these sockets only when the
# matching branch is enabled. The saved API graph omits those links.
BRANCH_INPUTS = {
    "52": {"model"},
    "71": {"first_frame"},
    "86": {"external_audio"},
    "127": {"start_frame", "end_frame", *(f"reference_{slot}" for slot in range(1, 5))},
    "192": {"start_frame", "end_frame", *(f"picture_{slot}" for slot in range(1, 5))},
}

# Use the same provider list that the Dockerfile installs.
PINS_DIR = Path(__file__).resolve().parents[2] / "images/render"
PINS = {}
for pins_file in ("packs.txt", "runtime-packs.txt", "ltx-runtime-packs.txt"):
    for line in (PINS_DIR / pins_file).read_text().splitlines():
        if line and not line.startswith("#"):
            directory, _, commit = line.split("|")
            PINS[directory] = commit


@pytest.fixture(scope="module")
def registry():
    return json.loads(Path(os.environ["COMFY_OBJECT_INFO"]).read_text())


@pytest.mark.parametrize("kind", sorted({node["class_type"] for node in NODES.values()}))
def test_image_registers_provider(registry, kind):
    module = registry[kind]["python_module"]
    if kind.startswith("MMH3"):
        assert module == "custom_nodes.ComfyUI-MMH3-ClipLoops"
    elif kind.startswith("H3Forge"):
        assert module == "custom_nodes.ComfyUI-H3Forge"
    else:
        if module == "nodes" or module.startswith("comfy_extras."):
            directory = "."
        else:
            assert module.startswith("custom_nodes."), module
            directory = "custom_nodes/" + module.removeprefix("custom_nodes.")
        assert re.fullmatch(r"[0-9a-f]{40}", PINS[directory]), (kind, directory)


def test_all_controls_target_graph_nodes():
    addressed = {
        field["address"]["node"]
        for station in STATIONS
        for field in station["fields"]
        if "address" in field
    }
    assert addressed | GRAPH["choices"].keys() | BRANCH_INPUTS.keys() <= NODES.keys()


def declared_inputs(description):
    return description.get("required", {}) | description.get("optional", {})


def dynamic_inputs(spec):
    return {option["key"]: declared_inputs(option["inputs"]) for option in spec[1]["options"]}


@pytest.mark.parametrize(
    "node_id",
    [key for key, node in NODES.items() if node["class_type"].startswith(("MMH3", "H3Forge"))],
)
def test_app_inputs_exist(registry, node_id):
    node = NODES[node_id]
    schema = declared_inputs(registry[node["class_type"]]["input"])
    inputs = set(node["inputs"]) | BRANCH_INPUTS.get(node_id, set())
    for station in STATIONS:
        for field in station["fields"]:
            address = field.get("address")
            if address and address["node"] == node_id:
                inputs.add(address["input"])
    for name in inputs:
        selector, dot, child = name.partition(".")
        assert selector in schema, name
        if dot:
            assert any(child in group for group in dynamic_inputs(schema[selector]).values()), name

    for selector, choices in GRAPH["choices"].get(node_id, {}).items():
        options = dynamic_inputs(schema[selector])
        for choice, children in choices.items():
            # '*' supplies defaults for unlisted options (including user-saved speed
            # presets). Compare the complete set with a real schema for that shape.
            if node["class_type"] == "MMH3SpeedPreset":
                installed = options["Custom" if choice == "*" else choice]
                assert children.keys() == installed.keys(), choice
                if choice == node["inputs"][selector]:
                    submitted = {
                        key.split(".", 1)[1]
                        for key in node["inputs"]
                        if key.startswith(selector + ".")
                    }
                    assert submitted == installed.keys()
                continue
            candidates = options.values() if choice == "*" else [options[choice]]
            assert any(children.keys() <= fields.keys() for fields in candidates), (
                selector,
                choice,
            )


def test_repair_graph_and_f39_moving_mask_inputs_registered(registry):
    """Every node in fixed-graph.json['repair'] registers, including F39 mask_sha256 on H3ForgeRenoiseWindow."""
    repair = GRAPH["repair"]["graph"]
    for node_id, node in repair.items():
        kind = node["class_type"]
        assert kind in registry, (node_id, kind)
        schema = declared_inputs(registry[kind]["input"])
        required = set(registry[kind]["input"].get("required", {}))
        assert required <= set(node["inputs"]), (node_id, kind)
        assert set(node["inputs"]) <= set(schema), (node_id, kind)
    renoise_optional = registry["H3ForgeRenoiseWindow"]["input"].get("optional", {})
    assert "mask_sha256" in renoise_optional
    assert renoise_optional["mask_sha256"][0] == "STRING"
    # F43 clean refinement selects Custom with lora="None" on MMH3SpeedPreset.
    speed_options = dynamic_inputs(registry["MMH3SpeedPreset"]["input"]["required"]["preset"])
    assert "Custom" in speed_options
    custom_lora = speed_options["Custom"]["lora"]
    lora_choices = custom_lora[0] if isinstance(custom_lora[0], list) else custom_lora[1]["options"]
    assert "None" in lora_choices


@pytest.mark.parametrize(
    ("kind", "required", "output_types"),
    [
        ("StudioLoadTake", {"source"}, ["IMAGE", "STRING"]),
        ("StudioSaveRepair", {"source", "images"}, []),
        ("StudioRepairDialogue", {"source", "audio", "first_frame", "end_frame"}, []),
        ("StudioInterpolatePlacement", {"source", "model_name", "multiplier"}, []),
        ("StudioUpscalePlacement", {"source", "scale"}, []),
    ],
)
def test_image_registers_production_operations(registry, kind, required, output_types):
    node = registry[kind]
    assert node["python_module"] == "custom_nodes.ComfyUI-MMH3-ClipLoops"
    assert required == node["input"]["required"].keys()
    assert node["output"] == output_types
    assert node["output_node"] is (not output_types)


def _assert_graph_sockets(registry, graph):
    for node in graph.values():
        kind = node["class_type"]
        socket_groups = registry[kind]["input"]
        inputs = node["inputs"]
        schema = declared_inputs(socket_groups)
        assert socket_groups.get("required", {}).keys() <= inputs.keys(), kind
        for name in inputs:
            base, dot, child = name.partition(".")
            assert base in schema, (kind, name)
            if dot:
                assert child in dynamic_inputs(schema[base])[inputs[base]], (kind, name)


def test_ltx_clip_sockets_and_staged_adapter(registry):
    """The three native LTX branches share a template. Swift adds the model-only LoRA chain."""
    graph = json.loads((COCKPIT / "ltx-clip.json").read_text())
    graph["adapter"] = {
        "class_type": "LoraLoaderModelOnly",
        "inputs": {"lora_name": "", "strength_model": 1, "model": ["model", 0]},
    }
    _assert_graph_sockets(registry, graph)
    for core_node in (
        "RepeatImageBatch",
        "LTXVCropGuides",
        "CFGGuider",
        "LoadVideo",
        "GetVideoComponents",
    ):
        assert core_node in registry, core_node


def test_ltx_ic_runtime_pack_contract(registry):
    """ComfyUI-LTXVideo stays out of the baked image and registers F08/F26 IC nodes when fetched."""
    ic_nodes = ("LTXICLoRALoaderModelOnly", "LTXAddVideoICLoRAGuide")
    if os.environ.get("CHECK_LTX_IC") != "1":
        for kind in ic_nodes:
            assert kind not in registry, f"{kind} must stay runtime-only, not baked into packs.txt"
        return
    for kind in ic_nodes:
        assert registry[kind]["python_module"] == "custom_nodes.ComfyUI-LTXVideo"
    assert "MinimaxH3LatentUpscaler3D" not in registry
    graph = json.loads((COCKPIT / "ltx-clip.json").read_text())
    graph["portrait"] = {"class_type": "LoadImage", "inputs": {"image": "sheet.png"}}
    graph["sheetRepeat"] = {
        "class_type": "RepeatImageBatch",
        "inputs": {"image": ["portrait", 0], "amount": 121},
    }
    graph["ic"] = {
        "class_type": "LTXICLoRALoaderModelOnly",
        "inputs": {
            "model": ["model", 0],
            "lora_name": "ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors",
            "strength_model": 1.0,
        },
    }
    graph["baseReference"] = {
        "class_type": "LTXAddVideoICLoRAGuide",
        "inputs": {
            "positive": ["conditioning", 0],
            "negative": ["conditioning", 1],
            "latent": ["video", 0],
            "vae": ["videoVAE", 0],
            "image": ["sheetRepeat", 0],
            "frame_idx": 0,
            "strength": 1.0,
            "latent_downscale_factor": 1.0,
            "crop": "disabled",
            "use_tiled_encode": False,
            "tile_size": 256,
            "tile_overlap": 64,
            "use_streaming": False,
            "tile_frames": 97,
        },
    }
    graph["baseCFG"] = {
        "class_type": "CFGGuider",
        "inputs": {
            "model": ["ic", 0],
            "positive": ["baseReference", 0],
            "negative": ["baseReference", 1],
            "cfg": 1.0,
        },
    }
    graph["baseTrim"] = {
        "class_type": "LTXVCropGuides",
        "inputs": {
            "positive": ["baseReference", 0],
            "negative": ["baseReference", 1],
            "latent": ["split", 0],
        },
    }
    _assert_graph_sockets(registry, graph)
    # Also verify F26 Pixel Spatial Upscaler 2x sockets on the same runtime IC pack.
    pixel = json.loads((COCKPIT / "ltx-clip.json").read_text())
    pixel["source"] = {"class_type": "LoadVideo", "inputs": {"file": "draft.mp4"}}
    pixel["sourceFrames"] = {
        "class_type": "GetVideoComponents",
        "inputs": {"video": ["source", 0]},
    }
    pixel["ic"] = {
        "class_type": "LTXICLoRALoaderModelOnly",
        "inputs": {
            "model": ["model", 0],
            "lora_name": "ltx-2.5-22b-ic-lora-pixel-spatial-upscaler-x2-1.0.safetensors",
            "strength_model": 1.0,
        },
    }
    pixel["baseReference"] = {
        **graph["baseReference"],
        "inputs": {
            **graph["baseReference"]["inputs"],
            "image": ["sourceFrames", 0],
            "latent_downscale_factor": 2.0,
        },
    }
    pixel["baseCFG"] = graph["baseCFG"]
    pixel["baseTrim"] = graph["baseTrim"]
    pixel["movie"]["inputs"]["audio"] = ["sourceFrames", 1]
    _assert_graph_sockets(registry, pixel)
