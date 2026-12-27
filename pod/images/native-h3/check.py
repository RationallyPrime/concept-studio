"""Exercise the packaged worker offline on Linux amd64 without a model mount."""

import os
import subprocess
from importlib.metadata import version
from pathlib import Path

import comfy_kitchen
import runpod
import torch

from pod.render import h3_serverless as server

role = os.environ["H3_ROLE"]
assert torch.__version__ == "2.10.0+cu130"
assert version("comfy-kitchen") == "0.2.41"
assert Path(comfy_kitchen.__file__).is_relative_to("/opt/native/deps")
assert callable(runpod.serverless.start)
assert server.load_tokenizer(Path("/opt/native/tokenizer")).encode("A short take")
for unused in ("/opt/render-venv", "/opt/ComfyUI", "/tmp/h3-int8-backend-wheel-cache"):
    assert not Path(unused).exists(), unused
assert not Path("/usr/local/lib/python3.12/dist-packages/comfy_kitchen").exists()
if role != "renderer":
    from hf_xet import XetSession

    assert callable(XetSession)
assert (Path("deps/nvidia_cutlass_dsl").is_dir()) == (role != "encoder")
for name in ("attn.o", "prep.o", "deco7/prep.o", "deco_aot.py", "deco7/deco_aot.py"):
    assert Path(name).is_file() == (role != "encoder"), name
for binary in ("ffmpeg", "ffprobe"):
    subprocess.run([binary, "-version"], check=True, stdout=subprocess.DEVNULL)
print(role, torch.__version__, comfy_kitchen.__file__, "offline checks passed")
