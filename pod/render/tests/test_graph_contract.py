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
for pins_file in ("packs.txt", "runtime-packs.txt"):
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
            candidates = options.values() if choice == "*" else [options[choice]]
            assert any(children.keys() <= fields.keys() for fields in candidates), (
                selector,
                choice,
            )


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
