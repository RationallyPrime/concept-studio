"""Check API graphs against ComfyUI's /object_info: classes, inputs, link types, literal values.

Used by build_graphs.py against a running server's schema, and by the tests against the committed snapshot
(node_schemas.json) of just the classes these graphs use.
"""

SKIP_TYPES = {"COMFY_DYNAMICCOMBO_V3", "COMFY_AUTOGROW_V3"}


def kind(spec):
    """The type name of an input spec: a string for sockets and widgets, 'COMBO' for a choice list."""
    first = spec[0]
    if isinstance(first, list):
        return "COMBO"
    return first


def options(spec):
    first = spec[0]
    if isinstance(first, list):
        return first
    if first == "COMBO" and len(spec) > 1 and isinstance(spec[1], dict):
        return spec[1].get("options", [])
    return None


def is_link(value):
    return (
        isinstance(value, list)
        and len(value) == 2
        and isinstance(value[0], str)
        and isinstance(value[1], int)
    )


def check(api, schemas):
    """Return (errors, warnings). Errors are wiring faults; warnings are values this server has no file for."""
    errors, warnings = [], []
    for nid, node in api.items():
        cls = node["class_type"]
        schema = schemas.get(cls)
        if schema is None:
            errors.append(f"node {nid}: class {cls} is not on the server")
            continue
        required = schema["input"].get("required") or {}
        optional = schema["input"].get("optional") or {}
        known = {**required, **optional}
        dynamic = {k for k, v in known.items() if kind(v) in SKIP_TYPES}
        for key in required:
            if key not in node["inputs"]:
                errors.append(f"node {nid} ({cls}): required input {key} is missing")
        for key, value in node["inputs"].items():
            if key not in known:
                if key.split(".")[0] in dynamic:
                    continue
                errors.append(f"node {nid} ({cls}): {key} is not an input of this class")
                continue
            spec = known[key]
            if is_link(value):
                src = api.get(value[0])
                if src is None:
                    errors.append(f"node {nid}: {key} links to missing node {value[0]}")
                    continue
                outs = schemas.get(src["class_type"], {}).get("output", [])
                if value[1] >= len(outs):
                    errors.append(
                        f"node {nid}: {key} links to output {value[1]} of {src['class_type']}, which has {len(outs)}"
                    )
                    continue
                want, have = kind(spec), outs[value[1]]
                if want not in SKIP_TYPES and want not in ("*", have) and have != "*":
                    errors.append(
                        f"node {nid} ({cls}): {key} wants {want} but node {value[0]} gives {have}"
                    )
                continue
            choices = options(spec)
            if choices and value not in choices:
                warnings.append(f"node {nid} ({cls}): {key}={value!r} is not in this server's list")
            if (
                kind(spec) in ("INT", "FLOAT")
                and isinstance(spec[1:], (list, tuple))
                and len(spec) > 1
                and isinstance(spec[1], dict)
            ):
                lo, hi = spec[1].get("min"), spec[1].get("max")
                if isinstance(value, (int, float)) and (
                    (lo is not None and value < lo) or (hi is not None and value > hi)
                ):
                    errors.append(f"node {nid} ({cls}): {key}={value} is outside {lo}..{hi}")
    return errors, warnings


def snapshot(api_graphs, object_info):
    """The part of /object_info the graphs use, trimmed to what check() reads.

    Choice lists are dropped: on a pod they are file names (models, RefPacks, LoRAs) that belong to its owner.
    """
    used = {n["class_type"] for api in api_graphs for n in api.values()}
    out = {}
    for cls in sorted(used):
        info = object_info[cls]
        trimmed = {}
        for section in ("required", "optional"):
            entries = {}
            for key, spec in (info["input"].get(section) or {}).items():
                keep = ["COMBO" if isinstance(spec[0], list) else spec[0]]
                if len(spec) > 1 and isinstance(spec[1], dict):
                    meta = {k: spec[1][k] for k in ("min", "max") if k in spec[1]}
                    if meta:
                        keep.append(meta)
                entries[key] = keep
            trimmed[section] = entries
        out[cls] = {"input": trimmed, "output": info["output"]}
    return out
