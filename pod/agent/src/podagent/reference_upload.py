"""Admission and ownership of a staged reference-asset build."""

from __future__ import annotations

import json
import runpy
from pathlib import Path
from typing import Any

from .errors import InvalidParams
from .settings import Paths
from .uploads import INSTALLING, STAGING_LOCK, stage_bytes, upload_folder


def validated_stage(paths: Paths, name: str) -> Path:
    folder = upload_folder(paths, name)
    stage_bytes(folder)
    if not folder.is_dir() or not any(folder.iterdir()):
        raise InvalidParams("Upload manifest.json and reference media first")
    if (folder / INSTALLING).exists() or any(folder.glob("*.part")):
        raise InvalidParams("Wait for every upload to finish")
    manifest = folder / "manifest.json"
    if not manifest.is_file():
        raise InvalidParams("Upload manifest.json before building reference assets")
    script = paths.scripts / "reference_manifest.py"
    if not script.is_file():
        script = Path(__file__).resolve().parents[3] / "scripts/reference_manifest.py"
    try:
        raw = json.loads(manifest.read_text(encoding="utf-8"))
        runpy.run_path(str(script))["validate_manifest"](raw, input_dir=folder)
    except (OSError, ValueError) as error:
        raise InvalidParams(str(error)) from None
    return folder


def prepare(paths: Paths, run_id: str, upload: str, params: dict[str, Any]) -> None:
    run = paths.run_dir(run_id)
    with STAGING_LOCK:
        stage = validated_stage(paths, upload)
        run.mkdir(parents=True, exist_ok=False)
        params_file = run / "reference-asset.json"
        try:
            params_file.write_text(json.dumps(params, indent=2) + "\n", encoding="utf-8")
            stage.rename(run / "inputs")
        except OSError:
            # The stage move is last. Only the newly created run belongs to this failed attempt.
            params_file.unlink(missing_ok=True)
            run.rmdir()
            raise
