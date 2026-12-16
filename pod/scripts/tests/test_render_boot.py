"""Offline boot fixtures for start-comfy.sh, fetch-weights.sh, and optional LTX IC packs."""

from __future__ import annotations

import hashlib
import importlib.util
import os
import shutil
import subprocess
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
RENDER_DIR = ROOT / "pod/images/render"
START_COMFY = RENDER_DIR / "start-comfy.sh"
FETCH_WEIGHTS = RENDER_DIR / "fetch-weights.sh"
WEIGHTS = RENDER_DIR / "weights.txt"
H3_PACKS = RENDER_DIR / "runtime-packs.txt"
LTX_PACKS = RENDER_DIR / "ltx-runtime-packs.txt"
VERSIONS_SCRIPT = RENDER_DIR / "production-versions.py"


def _make_pack_tarball(root: Path) -> Path:
    src = root / "pack-src/repo-rev"
    src.mkdir(parents=True, exist_ok=True)
    (src / "__init__.py").write_text("# stub runtime pack\n")
    archive = root / "pack.tar.gz"
    with tarfile.open(archive, "w:gz") as tar:
        tar.add(src, arcname="repo-rev")
    return archive


def _rewritten_weights(root: Path, payload: bytes) -> Path:
    digest = hashlib.sha256(payload).hexdigest()
    lines = []
    for line in WEIGHTS.read_text().splitlines():
        if not line or line.startswith("#"):
            lines.append(line)
            continue
        group, path, _, source = line.split("|")
        lines.append(f"{group}|{path}|{digest}|{source}")
    manifest = root / "weights.txt"
    manifest.write_text("\n".join(lines) + "\n")
    return manifest


def _run_boot(
    tmp_path: Path,
    name: str,
    *,
    groups: str | None,
    payload: bytes = b"verified-weight-bytes\n",
    served_payload: bytes | None = None,
    args: list[str] | None = None,
    fail_curl_on: str | None = None,
    preseed: dict[str, bytes] | None = None,
) -> tuple[subprocess.CompletedProcess[str], list[str], str | None, Path]:
    root = tmp_path / name
    bin_dir = root / "bin"
    comfy = root / "comfy"
    slim = root / "slim"
    output = root / "outputs/output"
    for directory in (bin_dir, comfy, slim):
        directory.mkdir(parents=True, exist_ok=True)
    manifest = _rewritten_weights(root, payload)
    served = root / "served.bin"
    served.write_bytes(payload if served_payload is None else served_payload)
    pack_tar = _make_pack_tarball(root)
    curl_log = root / "curl.log"
    comfy_log = root / "comfy.log"

    if preseed:
        for rel, data in preseed.items():
            target = comfy / "models" / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)

    fail_check = (
        f'if [[ "$url" == *"{fail_curl_on}"* ]]; then exit 22; fi\n' if fail_curl_on else ""
    )
    curl_stub = bin_dir / "curl"
    curl_stub.write_text(
        "#!/bin/bash\n"
        "set -euo pipefail\n"
        'out=""\n'
        'url=""\n'
        "while (( $# > 0 )); do\n"
        '  case "$1" in\n'
        '    --output|-o) out="$2"; shift 2 ;;\n'
        "    -H|--retry) shift 2 ;;\n"
        '    http://*|https://*) url="$1"; shift ;;\n'
        "    *) shift ;;\n"
        "  esac\n"
        "done\n"
        f'echo "$url" >> "{curl_log}"\n'
        f"{fail_check}"
        'if [[ -n "$out" ]]; then\n'
        f'  cp "{served}" "$out"\n'
        "else\n"
        f'  cat "{pack_tar}"\n'
        "fi\n"
    )
    curl_stub.chmod(0o755)

    if shutil.which("sha256sum") is None:
        sha_stub = bin_dir / "sha256sum"
        sha_stub.write_text('#!/bin/bash\nexec /usr/bin/shasum -a 256 "$@"\n')
        sha_stub.chmod(0o755)

    nvidia_stub = bin_dir / "nvidia-smi"
    nvidia_stub.write_text('#!/bin/bash\necho "GPU 0: NVIDIA RTX PRO 6000 (UUID: GPU-test)"\n')
    nvidia_stub.chmod(0o755)

    py_stub = bin_dir / "render-python"
    py_stub.write_text(f'#!/bin/bash\nprintf "%s\\n" "$*" > "{comfy_log}"\n')
    py_stub.chmod(0o755)

    env = dict(os.environ)
    env.pop("CUDA_VISIBLE_DEVICES", None)
    if groups is None:
        env.pop("RENDER_WEIGHT_GROUPS", None)
    else:
        env["RENDER_WEIGHT_GROUPS"] = groups
    env.update(
        PATH=f"{bin_dir}:{env.get('PATH', '/usr/bin:/bin')}",
        RENDER_ROOT=str(RENDER_DIR),
        RENDER_COMFY_ROOT=str(comfy),
        RENDER_SLIM_DIR=str(slim),
        RENDER_OUTPUT_DIRECTORY=str(output),
        RENDER_RUNTIME_PACKS=str(H3_PACKS),
        RENDER_LTX_RUNTIME_PACKS=str(LTX_PACKS),
        RENDER_FETCH_WEIGHTS=str(FETCH_WEIGHTS),
        RENDER_WEIGHTS_MANIFEST=str(manifest),
        RENDER_VENV_BIN=str(bin_dir),
        RENDER_PYTHON=str(py_stub),
        HF_TOKEN="fixture-token",
    )
    proc = subprocess.run(
        ["/bin/bash", str(START_COMFY), *(args or [])],
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    urls = curl_log.read_text().splitlines() if curl_log.exists() else []
    comfy_args = comfy_log.read_text().strip() if comfy_log.exists() else None
    return proc, urls, comfy_args, comfy


def test_ordinary_h3_and_all_boots_stay_lean_and_skip_ltx_weights_and_ic_pack(tmp_path):
    for label, groups in [("default", None), ("base", "base"), ("all", "all")]:
        proc, urls, comfy_args, comfy = _run_boot(tmp_path, label, groups=groups)
        assert proc.returncode == 0, proc.stderr
        assert comfy_args and "main.py --listen 0.0.0.0 --port 8188" in comfy_args
        assert any("xmarre/Comfyui_Minimax_h3" in u for u in urls)
        assert not any("ComfyUI-LTXVideo" in u for u in urls)
        assert not any("Lightricks/" in u for u in urls)
        assert not (comfy / "custom_nodes/ComfyUI-LTXVideo").exists()


def test_ordinary_ltx_only_boot_stays_lean_five_int8_files_and_no_runtime_packs(tmp_path):
    proc, urls, comfy_args, comfy = _run_boot(tmp_path, "ltx-lean", groups="ltx")
    assert proc.returncode == 0, proc.stderr
    assert comfy_args and "main.py --listen 0.0.0.0 --port 8188" in comfy_args
    assert len(urls) == 5
    assert all("Lightricks/LTX-2.5/resolve/" in u for u in urls)
    assert not any(
        "bf16.safetensors" in u and "vae/" not in u and "upscaler" not in u for u in urls
    )
    assert not any("codeload.github.com" in u for u in urls)
    assert not (comfy / "custom_nodes/ComfyUI-LTXVideo").exists()
    assert not (comfy / "custom_nodes/comfyui-minimax-h3-latent-upscaler").exists()


def test_dedicated_f08_ingredients_boot_fetches_exact_bf16_adapter_and_ic_pack_only(tmp_path):
    proc, urls, comfy_args, comfy = _run_boot(
        tmp_path, "f08-dedicated", groups="ltx-bf16,ltx-ingredients"
    )
    assert proc.returncode == 0, proc.stderr
    assert comfy_args and "main.py --listen 0.0.0.0 --port 8188" in comfy_args
    pack_urls = [u for u in urls if "codeload.github.com" in u]
    weight_urls = [u for u in urls if "huggingface.co" in u]
    assert pack_urls == [
        "https://codeload.github.com/Lightricks/ComfyUI-LTXVideo/tar.gz/ced6bad92b82f90028e1e1fd5a37527302550fc5"
    ]
    assert not any("xmarre/Comfyui_Minimax_h3" in u for u in urls)
    assert len(weight_urls) == 5
    assert any("ltx-2.5-22b-distilled-transformer-bf16.safetensors" in u for u in weight_urls)
    assert any("gemma4-12b-with-proj-ltx-2.5-bf16.safetensors" in u for u in weight_urls)
    assert any("ltx-2.5-ic-lora-ingredients" not in u for u in weight_urls)
    assert any("ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors" in u for u in weight_urls)
    assert not any("int8-convrot" in u for u in weight_urls)
    assert (comfy / "custom_nodes/ComfyUI-LTXVideo/.render-rev").read_text().strip() == (
        "ced6bad92b82f90028e1e1fd5a37527302550fc5"
    )
    assert sorted(
        str(p.relative_to(comfy / "models")) for p in (comfy / "models").rglob("*.safetensors")
    ) == [
        "diffusion_models/ltx-2.5-22b-distilled-transformer-bf16.safetensors",
        "loras/ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors",
        "text_encoders/gemma4-12b-with-proj-ltx-2.5-bf16.safetensors",
        "vae/ltx-2.5-audio-vae-bf16.safetensors",
        "vae/ltx-2.5-video-vae-bf16.safetensors",
    ]


def test_int8_trial_ingredients_boot_adds_only_adapter_and_ic_pack(tmp_path):
    proc, urls, comfy_args, comfy = _run_boot(
        tmp_path, "f08-int8-trial", groups="ltx,ltx-ingredients"
    )
    assert proc.returncode == 0, proc.stderr
    assert comfy_args is not None
    weight_urls = [u for u in urls if "huggingface.co" in u]
    pack_urls = [u for u in urls if "codeload.github.com" in u]
    assert len(weight_urls) == 6
    assert any("ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors" in u for u in weight_urls)
    assert not any("ltx-2.5-22b-distilled-transformer-bf16.safetensors" in u for u in weight_urls)
    assert not any("gemma4-12b-with-proj-ltx-2.5-bf16.safetensors" in u for u in weight_urls)
    assert pack_urls == [
        "https://codeload.github.com/Lightricks/ComfyUI-LTXVideo/tar.gz/ced6bad92b82f90028e1e1fd5a37527302550fc5"
    ]
    assert not any("xmarre/Comfyui_Minimax_h3" in u for u in urls)
    assert (comfy / "models/loras/ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors").is_file()


def test_pixel_upscale_boots_stage_requested_backbone_adapter_and_ic_pack_without_h3(tmp_path):
    int8_proc, int8_urls, int8_comfy, int8_root = _run_boot(
        tmp_path, "f26-int8-pixel-2x", groups="ltx,ltx-pixel-upscale"
    )
    assert int8_proc.returncode == 0, int8_proc.stderr
    assert int8_comfy is not None
    int8_weights = [u for u in int8_urls if "huggingface.co" in u]
    int8_packs = [u for u in int8_urls if "codeload.github.com" in u]
    assert len(int8_weights) == 6
    assert any(
        "ltx-2.5-22b-ic-lora-pixel-spatial-upscaler-x2-1.0.safetensors" in u for u in int8_weights
    )
    assert not any("ltx-2.5-22b-ic-lora-ingredients" in u for u in int8_weights)
    assert not any("ltx-2.5-22b-distilled-transformer-bf16.safetensors" in u for u in int8_weights)
    assert int8_packs == [
        "https://codeload.github.com/Lightricks/ComfyUI-LTXVideo/tar.gz/ced6bad92b82f90028e1e1fd5a37527302550fc5"
    ]
    assert not any("xmarre/Comfyui_Minimax_h3" in u for u in int8_urls)
    assert (
        int8_root / "models/loras/ltx-2.5-22b-ic-lora-pixel-spatial-upscaler-x2-1.0.safetensors"
    ).is_file()

    bf16_proc, bf16_urls, bf16_comfy, bf16_root = _run_boot(
        tmp_path, "f26-bf16-pixel-2x", groups="ltx-bf16,ltx-pixel-upscale"
    )
    assert bf16_proc.returncode == 0, bf16_proc.stderr
    assert bf16_comfy is not None
    bf16_weights = [u for u in bf16_urls if "huggingface.co" in u]
    bf16_packs = [u for u in bf16_urls if "codeload.github.com" in u]
    assert len(bf16_weights) == 5
    assert any("ltx-2.5-22b-distilled-transformer-bf16.safetensors" in u for u in bf16_weights)
    assert any(
        "ltx-2.5-22b-ic-lora-pixel-spatial-upscaler-x2-1.0.safetensors" in u for u in bf16_weights
    )
    assert not any("int8-convrot" in u for u in bf16_weights)
    assert bf16_packs == int8_packs
    assert not any("xmarre/Comfyui_Minimax_h3" in u for u in bf16_urls)
    assert sorted(
        str(p.relative_to(bf16_root / "models"))
        for p in (bf16_root / "models").rglob("*.safetensors")
    ) == [
        "diffusion_models/ltx-2.5-22b-distilled-transformer-bf16.safetensors",
        "loras/ltx-2.5-22b-ic-lora-pixel-spatial-upscaler-x2-1.0.safetensors",
        "text_encoders/gemma4-12b-with-proj-ltx-2.5-bf16.safetensors",
        "vae/ltx-2.5-audio-vae-bf16.safetensors",
        "vae/ltx-2.5-video-vae-bf16.safetensors",
    ]


def test_combined_ltx_and_ingredients_deduplicates_shared_vaes_without_h3_packs(tmp_path):
    proc, urls, comfy_args, comfy = _run_boot(
        tmp_path, "f08-combined", groups="ltx,ltx-bf16,ltx-ingredients"
    )
    assert proc.returncode == 0, proc.stderr
    assert comfy_args is not None
    weight_urls = [u for u in urls if "huggingface.co" in u]
    # 5 ltx + 2 new bf16 + 1 ingredients = 8 downloads (both BF16 VAEs verified and reused once).
    assert len(weight_urls) == 8
    assert sum("ltx-2.5-video-vae-bf16.safetensors" in u for u in weight_urls) == 1
    assert sum("ltx-2.5-audio-vae-bf16.safetensors" in u for u in weight_urls) == 1
    assert any("ComfyUI-LTXVideo" in u for u in urls)
    assert not any("xmarre/Comfyui_Minimax_h3" in u for u in urls)
    assert (comfy / "models/loras/ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors").is_file()


def test_corrupt_download_or_corrupt_resumed_weight_never_exposes_bad_file(tmp_path):
    proc, _, comfy_args, comfy = _run_boot(
        tmp_path,
        "bad-download",
        groups="ltx-bf16,ltx-ingredients",
        payload=b"expected-bytes\n",
        served_payload=b"corrupt-bytes\n",
    )
    assert proc.returncode != 0
    assert comfy_args is None
    assert list((comfy / "models").rglob("*.safetensors")) == []
    assert list((comfy / "models").rglob("*.partial")) == []

    stale = "loras/ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors"
    proc2, _, comfy_args2, comfy2 = _run_boot(
        tmp_path,
        "corrupt-resumed",
        groups="ltx-ingredients",
        payload=b"expected-bytes\n",
        fail_curl_on="ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors",
        preseed={stale: b"truncated-previous-volume-bytes"},
    )
    assert proc2.returncode != 0
    assert comfy_args2 is None
    assert not (comfy2 / "models" / stale).exists()


def test_runtime_pack_only_flags_are_isolated_from_each_other(tmp_path):
    h3_proc, h3_urls, h3_comfy, _ = _run_boot(
        tmp_path, "h3-packs-only", groups="ltx", args=["--runtime-packs-only"]
    )
    assert h3_proc.returncode == 0, h3_proc.stderr
    assert h3_comfy is None
    assert h3_urls == [
        "https://codeload.github.com/xmarre/Comfyui_Minimax_h3_latent_Upscaler-Plus/tar.gz/1ddcc33e9b674aaabbccc3808fe36e1a47bdd36d"
    ]

    ltx_proc, ltx_urls, ltx_comfy, _ = _run_boot(
        tmp_path, "ltx-packs-only", groups="base,enhance", args=["--ltx-runtime-packs-only"]
    )
    assert ltx_proc.returncode == 0, ltx_proc.stderr
    assert ltx_comfy is None
    assert ltx_urls == [
        "https://codeload.github.com/Lightricks/ComfyUI-LTXVideo/tar.gz/ced6bad92b82f90028e1e1fd5a37527302550fc5"
    ]


def test_production_versions_records_both_runtime_pack_pins(tmp_path, monkeypatch):
    spec = importlib.util.spec_from_file_location("production_versions", VERSIONS_SCRIPT)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    comfy = tmp_path / "ComfyUI"
    for name in ("ComfyUI-H3Forge", "ComfyUI-MMH3-ClipLoops"):
        pack = comfy / "custom_nodes" / name
        pack.mkdir(parents=True)
        (pack / "__init__.py").write_text("# stub\n")

    def fake_check_output(cmd, text=True):
        if "rev-parse" in cmd:
            return "a" * 40 + "\n"
        return "\n".join("1.0.0" for _ in cmd[3:]) + "\n"

    monkeypatch.setattr(module, "RENDER", RENDER_DIR)
    monkeypatch.setattr(module, "COMFY", comfy)
    monkeypatch.setattr(module.subprocess, "check_output", fake_check_output)
    result = module.versions()
    assert (
        result["runtime pin Comfyui_Minimax_h3_latent_Upscaler-Plus"]
        == "1ddcc33e9b674aaabbccc3808fe36e1a47bdd36d"
    )
    assert result["runtime pin ComfyUI-LTXVideo"] == "ced6bad92b82f90028e1e1fd5a37527302550fc5"
