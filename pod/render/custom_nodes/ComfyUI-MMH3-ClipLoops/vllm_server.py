"""FP8 and NVFP4 checkpoints run on vLLM, whose FlashInfer kernels use Blackwell's Tensor Cores directly. Transformers
would decompress NVFP4 on the first forward pass, and it can't load ModelOpt files at all.

vLLM gets its own venv, because it pins a torch ComfyUI doesn't use, and its own process, because ending the process is
what hands all of its VRAM back. The server listens on loopback only and never runs code from a model repo."""

import atexit
import base64
import contextlib
import io
import json
import logging
import os
import queue
import shutil
import signal
import socket
import subprocess
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

import comfy.model_management as mm
import folder_paths
import torch

# The vLLM release the training app's captioner is proven on. Its PyPI wheel is built for CUDA 13, like ComfyUI's torch
# on the kit pods, and pins the FlashInfer these prebuilt kernels belong to.
VLLM_VERSION = "0.31.0"
FLASHINFER_CACHE = "0.7.0.post1"
FLASHINFER_INDEX = "https://flashinfer.ai/whl/cu130"
# Without the prebuilt kernels FlashInfer compiles its own at first start, which needs these headers.
CUDA_HEADERS = "cuda-libraries-dev-13-0"

PORT = 18765
MODEL_NAME = "writer"
# On a pod with two or more GPUs the pod kit's enhancer.sh keeps one vLLM for the coding agent and this writer on a card
# of its own (ComfyUI is pinned to GPU 0 at boot), and the writer runs no server of its own there.
SHARED_PORT = 8000
ENHANCER = Path(
    "/workspace/agent/enhancer.sh"
)  # installed by the kit's boot (kit/llm/agent-setup.sh)
AGENT_REPO = "orcarouter/Qwen3.8-27B-Uncensored-NVFP4"  # what `enhancer.sh agent` serves: enhancer.sh's AGENT_REPO
MAX_UTILIZATION = 0.90  # the captioner's proven setting on a 32 GB card
# A fixed KV cache, not a share of the card: with --max-num-seqs 1 a full 24k-token request needs about 1.1 GiB, and
# a utilization share left a kept server holding 7 GiB of cache on a 96 GB card. 3.5 GiB still holds ~80k tokens.
KV_CACHE_GIB = 3.5
# Gemma 4 keeps far more cache per token than Qwen's hybrid layers: Lilith 31B (NVFP4A16) needed 17.04 GiB for one
# 49152-token request in bf16 (2026-12-01), so its cache grows with the context, with a twentieth to spare. The server
# stores it in FP8 (GEMMA4_FLAGS), which halves that. Measured on an RTX PRO 6000 with the writer's real 22k-token
# request: CUDA graphs and the FP8 cache took a run from 30 s to 16 s (decode 23 to 52 tokens/s, prefill 7.1 to 5.4 s)
# for the same start time once vLLM's compile cache is warm (the first start on a pod compiles, about a minute more).
# Google's draft model (gemma-4-31B-it-assistant) added only 12 percent more decode speed and 18 s to the start.
GEMMA4_KV_GIB_PER_TOKEN = 17.04 / 49152 / 2 * 1.05
GEMMA4_FLAGS = ["--kv-cache-dtype", "fp8"]
WORK_ROOM_GB = (
    4  # non-torch memory, activations and the CUDA context beside the weights and the KV cache
)
MIN_ROOM_GB = 4  # refuse to start with less than this beyond the weights
# Context kept for the system prompt, scene and picture, on top of max_tokens. The full h3-prompt-writing skill opens
# the system prompt at about 19k tokens, the task about 0.75k more, and MAX_IMAGES pictures at most 1280 px a side take up
# to 1.6k each. With the default
# max_tokens a request is 48k (2026-11-09), well inside the ~80k tokens the KV cache above holds.
PROMPT_ROOM = 45056
INSTALL_ROOM_GB = 20
START_SECONDS = 900  # a first start can compile kernels
STOP_SECONDS = 20
# Shared with the Transformers path in writer.py.
SAMPLING = {"top_p": 0.9, "top_k": 20, "repetition_penalty": 1.05}
# Pictures per request, above the writer's six (start and end frame, four references). The kit's
# enhancer.sh serves the agent model with the same limit, since the writer uses that server on a two-GPU pod.
MAX_IMAGES = 8
QUANTIZED_FORMATS = {"modelopt", "compressed-tensors", "fp8"}

STATE = {}
OPENER = urllib.request.build_opener(
    urllib.request.ProxyHandler({})
)  # loopback must never go through a proxy


def read_config(path):
    return json.loads((Path(path) / "config.json").read_text())


def needs_vllm(path):
    """ModelOpt NVFP4 keeps its settings in hf_quant_config.json, everything else in config.json."""
    if (Path(path) / "hf_quant_config.json").exists():
        return True
    return (read_config(path).get("quantization_config") or {}).get(
        "quant_method"
    ) in QUANTIZED_FORMATS


def has_vision(path):
    return "vision_config" in read_config(path)


def home():
    """Outside models/, so the pod kit's sync doesn't push a venv."""
    base = (
        Path("/workspace/llm")
        if Path("/workspace").is_dir()
        else Path(folder_paths.base_path) / ".mmh3-vllm"
    )
    return base / f"writer-vllm-{VLLM_VERSION}"


def installed():
    return (home() / ".complete").exists()


def uv_path():
    return shutil.which("uv") or "/opt/uv/uv"


def nvidia_smi(*args):
    try:
        return subprocess.run(
            ["nvidia-smi", *args], capture_output=True, text=True, timeout=10
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def llm_gpu():
    """None with one GPU. With more, the card enhancer.sh gives the LLM in nvidia-smi's numbering: ENHANCER_GPU, else
    the last. nvidia-smi sees every card, whatever CUDA_VISIBLE_DEVICES ComfyUI runs under."""
    count = sum(line.startswith("GPU ") for line in nvidia_smi("-L").splitlines())
    if count < 2:
        return None
    return int(os.environ.get("ENHANCER_GPU") or count - 1)


def total_vram_gb():
    if not torch.cuda.is_available():
        raise ValueError("FP8 and NVFP4 checkpoints run on vLLM, which needs an NVIDIA GPU.")
    return torch.cuda.get_device_properties(0).total_memory / 1e9


def child_env():
    """ComfyUI's Python settings would leak into vLLM's venv, and the server has no use for a Hub or OpenAI key.
    PYTORCH_CUDA_ALLOC_CONF is one of them: ComfyUI sets backend:cudaMallocAsync in its own process, and vLLM 0.31's
    CUDA graph capture then segfaults (weak_ref_tensor) on every start."""
    env = {
        key: value
        for key, value in os.environ.items()
        if key not in ("VIRTUAL_ENV", "HF_TOKEN", "OPENAI_API_KEY", "PYTORCH_CUDA_ALLOC_CONF")
        and not key.startswith(("PYTHON", "LD_"))
    }
    env.update(
        PATH=f"{home() / 'venv' / 'bin'}:{env.get('PATH', '')}",
        UV_CACHE_DIR=str(home() / "uv-cache"),
        HF_HUB_OFFLINE="1",
        VLLM_NO_USAGE_STATS="1",
        VLLM_USE_FLASHINFER_SAMPLER="0",
    )
    return env


def enhancer_env():
    """For enhancer.sh, which picks the LLM's card itself: none of ComfyUI's Python settings or its GPU-0 pin
    (--cuda-device sets CUDA_VISIBLE_DEVICES for its children too)."""
    return {
        key: value
        for key, value in os.environ.items()
        if key not in ("VIRTUAL_ENV", "CUDA_VISIBLE_DEVICES", "OPENAI_API_KEY")
        and not key.startswith(("PYTHON", "LD_"))
    }


def log_tail(path, lines=25):
    try:
        return "\n".join(Path(path).read_text(errors="replace").splitlines()[-lines:])
    except OSError:
        return "(no log)"


def end_group(pid, finished):
    """SIGTERM, then SIGKILL for whatever is left, because vLLM's engine runs in a child that also holds VRAM."""
    try:
        os.killpg(pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):  # already gone, or no longer ours to signal
        return
    deadline = time.monotonic() + STOP_SECONDS
    while time.monotonic() < deadline and not finished():
        time.sleep(0.1)
    with contextlib.suppress(ProcessLookupError, PermissionError):
        os.killpg(pid, signal.SIGKILL)


def run_step(argv, log):
    process = subprocess.Popen(
        argv, env=child_env(), stdout=log, stderr=subprocess.STDOUT, start_new_session=True
    )
    try:
        while process.poll() is None:
            mm.throw_exception_if_processing_interrupted()
            time.sleep(0.5)
    except mm.InterruptProcessingException:
        end_group(process.pid, lambda: process.poll() is not None)
        process.wait()
        raise
    return process.returncode


def install(report):
    if installed():
        return
    root = home()
    root.mkdir(parents=True, exist_ok=True)
    free = shutil.disk_usage(root).free / 1e9
    if free < INSTALL_ROOM_GB:
        raise ValueError(
            f"Installing vLLM needs about {INSTALL_ROOM_GB} GB and only {free:.0f} GB is free."
        )
    report("Installing vLLM, first use on this machine. This takes a few minutes.")
    shutil.rmtree(root / "venv", ignore_errors=True)  # what an interrupted install left
    uv, python = uv_path(), str(root / "venv" / "bin" / "python")
    steps = [
        (True, [uv, "venv", "--quiet", "--python", "3.12", str(root / "venv")]),
        (True, [uv, "pip", "install", "--quiet", "--python", python, f"vllm=={VLLM_VERSION}"]),
        (
            False,
            [
                uv,
                "pip",
                "install",
                "--quiet",
                "--python",
                python,
                "--index-url",
                FLASHINFER_INDEX,
                f"flashinfer-jit-cache=={FLASHINFER_CACHE}",
            ],
        ),
        (
            False,
            [
                "bash",
                "-c",
                f"dpkg -s {CUDA_HEADERS} >/dev/null 2>&1 || {{ apt-get update -qq && "
                f"DEBIAN_FRONTEND=noninteractive apt-get install -y -qq {CUDA_HEADERS}; }}",
            ],
        ),
    ]
    path = root / "install.log"
    with path.open("w") as log:
        for required, argv in steps:
            log.write(f"$ {' '.join(argv)}\n")
            log.flush()
            code = run_step(argv, log)
            if code and required:
                raise RuntimeError(f"Installing vLLM failed. The end of {path}:\n{log_tail(path)}")
            if code:
                log.write(f"(optional step exited {code}; continuing)\n")
    (root / ".complete").write_text(VLLM_VERSION + "\n")


def group_alive(pid):
    try:
        os.killpg(pid, 0)
        return True
    except (ProcessLookupError, PermissionError):
        return False


def stop_leftover():
    """A server from a ComfyUI that didn't get to clean up, so it isn't holding VRAM. Only ever a process named vLLM."""
    pidfile = home() / "server.pid"
    try:
        pid = int(pidfile.read_text())
    except (OSError, ValueError):
        return
    command = subprocess.run(
        ["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True
    ).stdout
    if "vllm" in command:
        logging.info(f"MMH3 writer: stopping leftover vLLM server {pid}.")
        end_group(pid, lambda: not group_alive(pid))
    pidfile.unlink(missing_ok=True)


def stop():
    process = STATE.pop("process", None)
    STATE.clear()
    if process is None:
        return
    end_group(process.pid, lambda: process.poll() is not None)
    process.wait()
    (home() / "server.pid").unlink(missing_ok=True)


atexit.register(stop)


def port_in_use():
    with socket.socket() as probe:
        probe.settimeout(1)
        return probe.connect_ex(("127.0.0.1", PORT)) == 0


def answering():
    try:
        with OPENER.open(f"http://127.0.0.1:{PORT}/v1/models", timeout=2) as response:
            return response.status == 200
    except (OSError, urllib.error.URLError):
        return False


def shared_models():
    """What the agent's server on SHARED_PORT serves, as {resolved checkpoint path: (served name, max_model_len)}."""
    try:
        with OPENER.open(f"http://127.0.0.1:{SHARED_PORT}/v1/models", timeout=2) as response:
            listed = json.load(response).get("data") or []
    except (OSError, urllib.error.URLError, ValueError):
        return {}
    return {
        str(Path(model.get("root") or model["id"]).resolve()): (
            model["id"],
            model.get("max_model_len") or 0,
        )
        for model in listed
    }


def is_gemma4(path):
    return read_config(path).get("model_type") == "gemma4"


def kv_cache_gib(path, wanted_length):
    if is_gemma4(path):
        return max(KV_CACHE_GIB, wanted_length * GEMMA4_KV_GIB_PER_TOKEN)
    return KV_CACHE_GIB


def start(path, wanted_length, report):
    process = STATE.get("process")
    if (
        process
        and process.poll() is None
        and STATE["path"] == str(path)
        and STATE["max_model_len"] >= wanted_length
    ):
        return
    stop()
    stop_leftover()
    weights = sum(file.stat().st_size for file in Path(path).glob("*.safetensors")) / 1e9
    total = total_vram_gb()
    if weights + MIN_ROOM_GB > total * MAX_UTILIZATION:
        raise ValueError(
            f"{Path(path).name} has {weights:.0f} GB of weights, too many for this {total:.0f} GB GPU."
        )
    if port_in_use():
        raise RuntimeError(
            f"Something else is listening on port {PORT}, which the writer needs for vLLM."
        )
    mm.unload_all_models()
    mm.soft_empty_cache()
    install(report)
    # vLLM refuses to start unless the card has --gpu-memory-utilization free, even with a fixed cache, so ask for no
    # more than the server uses. A small card (a 5090) has no room for the fixed cache: vLLM sizes it from the share.
    kv_gib = kv_cache_gib(path, wanted_length)
    needed = weights + kv_gib * 2**30 / 1e9 + WORK_ROOM_GB
    cache = ["--gpu-memory-utilization", str(round(min(MAX_UTILIZATION, needed / total), 2))]
    if needed <= total * MAX_UTILIZATION:
        cache += ["--kv-cache-memory-bytes", str(int(kv_gib * 2**30))]
    # One request at a time. Qwen runs without CUDA graphs: on a 5090 their warmup runs Qwen 3.8 NVFP4 out of memory.
    # Gemma 4 gets them, and the FP8 cache.
    argv = [
        str(home() / "venv" / "bin" / "vllm"),
        "serve",
        str(path),
        "--served-model-name",
        MODEL_NAME,
        "--host",
        "127.0.0.1",
        "--port",
        str(PORT),
        "--max-model-len",
        str(wanted_length),
        "--max-num-seqs",
        "1",
        *(GEMMA4_FLAGS if is_gemma4(path) else ["--enforce-eager"]),
        *cache,
        "--limit-mm-per-prompt",
        json.dumps({"image": MAX_IMAGES}),
    ]
    logpath = home() / "server.log"
    report(f"Starting vLLM with {Path(path).name}.")
    with logpath.open("w") as log:
        process = subprocess.Popen(
            argv, env=child_env(), stdout=log, stderr=subprocess.STDOUT, start_new_session=True
        )
    (home() / "server.pid").write_text(str(process.pid))
    STATE.update(process=process, path=str(path), max_model_len=wanted_length)
    started = time.monotonic()
    while not answering():
        if process.poll() is not None:
            STATE.clear()
            (home() / "server.pid").unlink(missing_ok=True)
            raise RuntimeError(
                f"vLLM stopped while starting. The end of {logpath}:\n{log_tail(logpath)}"
            )
        if time.monotonic() - started > START_SECONDS:
            stop()
            raise RuntimeError(
                f"vLLM was not ready after {START_SECONDS} s. The end of {logpath}:\n{log_tail(logpath)}"
            )
        try:
            mm.throw_exception_if_processing_interrupted()
        except mm.InterruptProcessingException:
            stop()
            raise
        time.sleep(1)
    report(f"vLLM is ready after {time.monotonic() - started:.0f} s.")


def tokens(request):
    """Read on a thread, so Cancel still works while the model hasn't produced anything yet."""
    arrived = queue.Queue()

    def read():
        try:
            with OPENER.open(request, timeout=3600) as response:
                for raw in response:
                    line = raw.strip()
                    if not line.startswith(b"data: ") or line == b"data: [DONE]":
                        continue
                    arrived.put(json.loads(line[6:])["choices"][0]["delta"].get("content") or "")
            arrived.put(None)
        except urllib.error.HTTPError as error:
            arrived.put(
                RuntimeError(
                    f"vLLM refused the request: {error.read().decode(errors='replace')[:1000]}"
                )
            )
        except Exception as error:  # handed to the waiting thread, which raises it
            arrived.put(error)

    threading.Thread(target=read, daemon=True).start()
    while True:
        mm.throw_exception_if_processing_interrupted()
        try:
            item = arrived.get(timeout=0.25)
        except queue.Empty:
            continue
        if item is None:
            return
        if isinstance(item, Exception):
            raise item
        yield item


def is_agent_model(path):
    return Path(path).resolve().parts[-2:] == tuple(AGENT_REPO.split("/"))


def start_shared(gpu, report):
    """`enhancer.sh agent`, as typed on the pod: the server it starts runs in a session of its own, so it outlives this
    node, and nothing here ever stops it. Its first start installs vLLM and compiles kernels: minutes."""
    if not ENHANCER.is_file():
        raise RuntimeError(
            f"{ENHANCER} is missing, so the shared vLLM on GPU {gpu} can't start. The pod kit's boot "
            "installs it (kit/llm/agent-setup.sh)."
        )
    report(
        f"Starting the shared vLLM ({AGENT_REPO}) on GPU {gpu} for the coding agent and this writer. It stays up."
    )
    path = home().parent / "enhancer-agent.log"
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w") as log:
        process = subprocess.Popen(
            ["bash", str(ENHANCER), "agent"],
            env=enhancer_env(),
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        try:
            while process.poll() is None:
                mm.throw_exception_if_processing_interrupted()
                time.sleep(0.5)
        except mm.InterruptProcessingException:
            end_group(
                process.pid, lambda: process.poll() is not None
            )  # the script, not the server it launched
            process.wait()
            raise
    if process.returncode:
        raise RuntimeError(f"`enhancer.sh agent` failed. The end of {path}:\n{log_tail(path)}")


def serve_for(path, wanted_length, report):
    """The port and served name to ask. The writer's own server for every model but the agent's. The agent's model on two
    or more GPUs: the shared server on the LLM's card (enhancer.sh), started here if it is down."""
    gpu = llm_gpu()
    if gpu is None or not is_agent_model(path):
        start(
            path, wanted_length, report
        )  # another model gets the writer's own server, on ComfyUI's card
        return PORT, MODEL_NAME
    shared = shared_models()
    if not shared:
        start_shared(gpu, report)
        shared = shared_models()
        if not shared:
            raise RuntimeError(
                f"`enhancer.sh agent` finished but nothing answers on port {SHARED_PORT}. See "
                f"{home().parent / 'enhancer-agent.log'} and /workspace/llm/serve.log."
            )
    served = shared.get(str(Path(path).resolve()))
    if not served:
        names = ", ".join(Path(checkpoint).name for checkpoint in shared)
        raise ValueError(
            f"Port {SHARED_PORT} on GPU {gpu} serves {names}, not {Path(path).name}. Stop it with "
            "`enhancer stop`, then run this again."
        )
    if served[1] < wanted_length:
        raise ValueError(
            f"The shared vLLM on GPU {gpu} allows {served[1]} tokens of context and this needs "
            f"{wanted_length}. Lower max_tokens."
        )
    report(
        f"Using the shared vLLM on GPU {gpu} ({served[0]}); it stays up whatever keep_model_loaded says."
    )
    return SHARED_PORT, served[0]


def image_part(picture):
    buffer = io.BytesIO()
    picture.save(buffer, format="PNG")
    return {
        "type": "image_url",
        "image_url": {
            "url": "data:image/png;base64," + base64.b64encode(buffer.getvalue()).decode()
        },
    }


def chat(path, system, user, pictures, max_tokens, temperature, seed, report):
    """pictures: (name, picture) pairs. Each picture goes in after its name, which the task text refers to."""
    port, name = serve_for(path, max_tokens + PROMPT_ROOM, report)
    content = []
    for caption, picture in pictures:  # not `name`: that is the served model's
        content += [{"type": "text", "text": caption}, image_part(picture)]
    content.append({"type": "text", "text": user})
    body = {
        "model": name,
        "stream": True,
        "max_tokens": max_tokens,
        "temperature": temperature,
        "seed": seed,
        "chat_template_kwargs": {"enable_thinking": False},
        **SAMPLING,
        "messages": [{"role": "system", "content": system}, {"role": "user", "content": content}],
    }
    request = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/chat/completions",
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json"},
    )
    return "".join(tokens(request)).split("</think>")[-1].strip()
