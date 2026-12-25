"""Write the standalone H3 graphs.

    python build_graphs.py [--server http://127.0.0.1:8188]

The API files are written from ``specs.py``. The UI files are exported by a real ComfyUI frontend, so the server
must have ComfyUI-H3Forge, ComfyUI-MMH3-ClipLoops and ComfyUI-Viggle-Remake loaded (a CPU server is enough) and
Playwright must be installed for Node. Model and input files need not exist.
"""

import argparse
import json
import subprocess
import sys
from pathlib import Path

import check_graphs
import specs

HERE = Path(__file__).parent


def api_of(spec: dict) -> dict:
    return {
        nid: {"class_type": n["class_type"], "inputs": n["inputs"], "_meta": {"title": n["title"]}}
        for nid, n in spec["nodes"].items()
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--server", default="http://127.0.0.1:8188")
    parser.add_argument("--api-only", action="store_true", help="skip the frontend export")
    parser.add_argument(
        "--object-info",
        help="a saved /object_info of a server that has every node (a pod); the frontend uses it for the node "
        "schemas, the graphs are checked against it and node_schemas.json is rewritten from it",
    )
    args = parser.parse_args()
    jobs = []
    for make in specs.SPECS:
        spec = make()
        api_path, ui_path = HERE / f"{spec['name']}.api.json", HERE / f"{spec['name']}.ui.json"
        api_path.write_text(json.dumps(api_of(spec), indent=2) + "\n")
        jobs.append(
            {
                "name": spec["name"],
                "api": str(api_path),
                "ui": str(ui_path),
                "groups": spec["groups"],
                "note": spec["note"],
                "nodes": {nid: n["group"] for nid, n in spec["nodes"].items()},
            }
        )
    if args.api_only:
        return 0
    layout = HERE / ".layout.json"
    layout.write_text(json.dumps(jobs))
    try:
        command = ["node", str(HERE / "export_ui.mjs"), args.server, str(layout)]
        if args.object_info:
            command.append(args.object_info)
        status = subprocess.run(command, check=False).returncode
    finally:
        layout.unlink()
    if args.object_info:
        info = json.loads(Path(args.object_info).read_text())
        apis = {job["name"]: json.loads(Path(job["api"]).read_text()) for job in jobs}
        for name, api in apis.items():
            errors, warnings = check_graphs.check(api, info)
            for line in errors:
                print(f"{name}: ERROR {line}")
            for line in warnings:
                print(f"{name}: note {line}")
            status = status or int(bool(errors))
        snapshot = check_graphs.snapshot(apis.values(), info)
        (HERE / "node_schemas.json").write_text(
            json.dumps(snapshot, indent=1, sort_keys=True) + "\n"
        )
    return status


if __name__ == "__main__":
    sys.exit(main())
