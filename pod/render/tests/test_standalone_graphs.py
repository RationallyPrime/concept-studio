"""The standalone H3 graphs in pod/render/graphs: files agree and every link resolves."""

import json
import sys
from pathlib import Path

import pytest

GRAPHS = Path(__file__).resolve().parents[1] / "graphs"
sys.path.insert(0, str(GRAPHS))

import check_graphs  # noqa: E402

NAMES = sorted(p.name.removesuffix(".api.json") for p in GRAPHS.glob("*.api.json"))
GROUPS = {"Models", "Inputs", "Prompt", "Sampling", "Output"}


def test_every_graph_has_both_files_and_the_set_is_complete():
    assert NAMES == [
        "h3_assemble_takes",
        "h3_dialogue_replace",
        "h3_enhance_saved_takes",
        "h3_generate_from_frame",
        "h3_generate_guided_span",
        "h3_generate_takes",
        "h3_interpolate_placement",
        "h3_repair_inpaint",
        "h3_upscale_placement",
        "h3_viggle_continue",
        "h3_viggle_edit",
        "h3_viggle_swap",
    ]
    for name in NAMES:
        assert (GRAPHS / f"{name}.ui.json").exists()


@pytest.mark.parametrize("name", NAMES)
def test_graph_matches_the_node_schemas_of_a_pod(name):
    """Classes, required inputs, link types and ranges, against the snapshot taken from a kit pod's /object_info."""
    schemas = json.loads((GRAPHS / "node_schemas.json").read_text())
    errors, _ = check_graphs.check(load(name, "api"), schemas)
    assert not errors


@pytest.mark.parametrize("name", NAMES)
def test_a_guided_span_is_asked_of_a_one_shot_take(name):
    """Generate refuses an anchor when the take has more than one shot."""
    nodes = load(name, "api").values()
    if any("anchor_images" in n["inputs"] for n in nodes):
        assert [n["inputs"]["shot_count"] for n in nodes if "shot_count" in n["inputs"]] == [1]


def load(name: str, kind: str) -> dict:
    return json.loads((GRAPHS / f"{name}.{kind}.json").read_text())


@pytest.mark.parametrize("name", NAMES)
def test_api_links_point_at_real_outputs(name):
    api = load(name, "api")
    for nid, node in api.items():
        assert node["_meta"]["title"], f"{name} node {nid} has no title"
        for key, value in node["inputs"].items():
            if (
                isinstance(value, list)
                and len(value) == 2
                and isinstance(value[0], str)
                and isinstance(value[1], int)
            ):
                assert value[0] in api, f"{name} node {nid} {key} links to missing node {value[0]}"


@pytest.mark.parametrize("name", NAMES)
def test_ui_graph_is_the_api_graph(name):
    api, ui = load(name, "api"), load(name, "ui")
    nodes = {str(n["id"]): n for n in ui["nodes"] if n["type"] != "MarkdownNote"}
    assert set(nodes) == set(api)
    for nid, node in nodes.items():
        assert node["type"] == api[nid]["class_type"]
        assert node["title"] == api[nid]["_meta"]["title"]
    # Every API link is a link in the UI graph, between the same sockets.
    ui_links = {(str(origin), slot, str(target)) for _, origin, slot, target, _, _ in ui["links"]}
    for nid, node in api.items():
        for value in node["inputs"].values():
            if isinstance(value, list) and len(value) == 2 and isinstance(value[0], str):
                assert (value[0], value[1], nid) in ui_links, (
                    f"{name}: link {value} -> {nid} is missing in the UI file"
                )
    assert len(ui_links) == sum(
        isinstance(v, list) and len(v) == 2 and isinstance(v[0], str)
        for n in api.values()
        for v in n["inputs"].values()
    )


@pytest.mark.parametrize("name", NAMES)
def test_ui_graph_has_the_shared_groups_and_a_note(name):
    ui = load(name, "ui")
    assert {g["title"] for g in ui["groups"]} <= GROUPS
    notes = [n for n in ui["nodes"] if n["type"] == "MarkdownNote"]
    assert len(notes) == 1 and notes[0]["widgets_values"][0].startswith("## H3 ")


def test_no_graph_carries_a_key_or_a_private_path():
    for path in GRAPHS.glob("*.json"):
        text = path.read_text()
        for needle in ("sk-", "hf_", "/Users/", "/workspace/"):
            assert needle not in text, f"{path.name} contains {needle}"
