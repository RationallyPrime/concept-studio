"""Record the assembled H3 runtimes in the agent's service response and take receipts."""

import hashlib
import json
import subprocess
from pathlib import Path

RENDER = Path("/opt/render")
COMFY = Path("/opt/ComfyUI")


def pack_digest(directory: Path) -> str:
    """Identify the checked-in files actually shipped, including local changes since import."""
    digest = hashlib.sha256()
    for path in sorted(directory.rglob("*")):
        if path.is_file() and "__pycache__" not in path.parts:
            digest.update(path.relative_to(directory).as_posix().encode() + b"\0")
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    return "sha256:" + digest.hexdigest()


def versions() -> dict[str, str]:
    result = {}
    for line in (RENDER / "packs.txt").read_text().splitlines():
        if line and not line.startswith("#"):
            directory, repo, revision = line.split("|")
            result["ComfyUI" if directory == "." else repo.split("/")[-1]] = revision
    # Runtime-only packs are fetched on demand at service start. Keep their pins distinct from baked sources.
    for manifest_name in ("runtime-packs.txt", "ltx-runtime-packs.txt"):
        manifest = RENDER / manifest_name
        if not manifest.is_file():
            continue
        for line in manifest.read_text().splitlines():
            if line and not line.startswith("#"):
                _, repo, revision = line.split("|")
                result["runtime pin " + repo.split("/")[-1]] = revision
    for name in ("ComfyUI-H3Forge", "ComfyUI-MMH3-ClipLoops"):
        result[name] = pack_digest(COMFY / "custom_nodes" / name)
    result["ai-toolkit"] = subprocess.check_output(
        ["git", "-C", "/opt/ai-toolkit", "rev-parse", "HEAD"], text=True
    ).strip()
    for name, venv, packages in (
        ("trainer", "/opt/venvs/aitoolkit", ["torch", "flash-attn", "natten"]),
        ("report", "/opt/venvs/vllm", ["torch", "vllm"]),
        ("render", "/opt/render-venv", ["torch", "sageattn3", "nvidia-vfx"]),
    ):
        output = subprocess.check_output(
            [
                str(Path(venv) / "bin/python"),
                "-c",
                "import sys; from importlib.metadata import version; "
                "print(*(version(p) for p in sys.argv[1:]), sep='\\n')",
                *packages,
            ],
            text=True,
        )
        for package, version in zip(packages, output.splitlines(), strict=True):
            result[f"{name} {package}"] = version
    return result


if __name__ == "__main__":
    print(json.dumps(versions(), sort_keys=True))
