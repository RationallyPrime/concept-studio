"""Local, offline, single-window INT8 Ref2VA worker. No endpoint or model downloads."""

import argparse
import hashlib
import json
import os
import resource
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager, nullcontext
from importlib.metadata import version
from pathlib import Path

import torch
from diffusers import MiniMaxH3Scheduler
from diffusers.modular_pipelines.minimax_h3.modular_pipeline import MiniMaxH3ModularPipeline
from safetensors import safe_open
from torch.nn.attention import SDPBackend, sdpa_kernel

from . import h3_components as components
from . import h3_host as host
from . import h3_workloads as workloads
from .h3_attention import uses_sol
from .h3_baseline import verify_movie
from .h3_parity import Parity
from .h3_quant import MODEL_INPUTS, NVFP4, WEIGHTS, Packed, check_mount, check_receipt
from .h3_reuse import LIVE, STEPS
from .h3_sampler import sample
from .native_h3 import Singularity, movie_writer, save_latents, save_movie, take


def load(role, source, device):
    if role == "unet_name":
        with torch.device("meta"):
            model = Singularity()
        return model.read_int8(source, device)
    return components.load_component(role, source, device)


def preflight(headers, files):
    counts = {}
    for role in WEIGHTS:
        if headers:
            source = check_receipt(role, json.loads((headers / f"{role}.json").read_bytes()))
            load(role, source, None)
            counts[role] = len(source.keys())
        else:
            with safe_open(files[role], framework="pt") as source:
                load(role, source, None)
                counts[role] = len(source.keys())
    return counts


def read_job(path, tokenizer, sets=None, pictures=None, packs=None):
    data = path.read_bytes()
    request = json.loads(data)
    inputs = request.get("input", {})
    graph = inputs.get("graph", request)
    if not isinstance(graph, dict) or any(
        not isinstance(n, dict) or "class_type" not in n for n in graph.values()
    ):
        raise ValueError("Expected a saved API graph or a production request")
    if workloads.node(graph, "MMH3Models") != MODEL_INPUTS:
        raise ValueError("Expected the four pinned cockpit weights")
    if (
        not sets
        and not packs
        and any(
            str(v).startswith("refpack: ") for v in workloads.node(graph, "MMH3References").values()
        )
    ):
        raise ValueError("Supply --sets for a graph or --production for a sequence")
    if packs is not None:
        state, clip = workloads.production_take(graph, inputs["assets"], packs)
    elif inputs.get("assets"):
        raise ValueError("A production envelope needs its local source packs")
    elif workloads.node(graph, "MMH3LongTake")["continuity"] == "relay":
        state, clip = workloads.archive_take(graph, tokenizer)
    else:
        state, clip = take(graph, sets, pictures, int8=True)
    clip["job_sha256"] = hashlib.sha256(data).hexdigest()
    profile = clip["source_profile"] = workloads.node(graph, "MMH3VRAMProfile")
    guidance = clip["source_guidance"]
    if not guidance["nag"]:
        clip["negative"] = ""
    if clip["negative"] and guidance["nag_mode"] != "lite":
        raise ValueError("Only NAG-lite is supported")
    if guidance["feta"] and (guidance["feta_start_percent"], guidance["feta_end_percent"]) != (
        0,
        1,
    ):
        raise ValueError("Expected full-schedule FETA")
    if (
        not 1 <= profile["profile.attention_head_chunks"] <= 56
        or profile["profile.feedforward_chunks"] < 1
    ):
        raise ValueError("Unsupported attention or feed-forward chunk count")
    uses_sol(guidance, 1, 0)
    return state, clip


def bound_trace(directory, mode, job_hash, revision, dense):
    path = directory / "source.json"
    source = dict(runner="native", job_sha256=job_hash, revision=revision, dense=dense)
    if mode == "capture":
        parity = Parity(directory, mode)
        workloads.write_json(path, source)
        return parity
    reference = json.loads(path.read_bytes())
    if reference["job_sha256"] != job_hash or reference["revision"] != revision:
        raise ValueError("The parity trace belongs to a different job or snapshot")
    if mode == "denoiser" and reference["runner"] != "comfy":
        raise ValueError("Common-input head comparison requires a Comfy reference")
    if mode == "denoiser" and reference["dense"] != dense:
        raise ValueError("Common-input comparison requires matching dense kernels")
    return Parity(directory, mode)


def hardware(*, encoder=False):
    props = torch.cuda.get_device_properties(0)
    sm = (props.major, props.minor)
    blackwell = sm == (12, 0) and ("RTX PRO 6000" in props.name or "RTX 5090" in props.name)
    ada_encoder = encoder and sm == (8, 9) and "RTX 4090" in props.name
    if torch.cuda.device_count() != 1 or not (blackwell or ada_encoder):
        raise RuntimeError("Expected one Blackwell GPU or an RTX 4090 for the encoder")
    return dict(
        card=props.name,
        sm=props.multi_processor_count,
        bytes=props.total_memory,
        torch=torch.__version__,
        cuda=torch.version.cuda,
        kitchen=version("comfy-kitchen"),
    )


def device_status():
    fields = "name,driver_version,clocks.current.sm,clocks.current.memory,power.draw,temperature.gpu,clocks_event_reasons.active"
    row = subprocess.check_output(
        ["nvidia-smi", "--query-gpu=" + fields, "--format=csv,noheader,nounits"], text=True
    ).strip()
    return dict(zip(fields.split(","), row.split(", "), strict=True))


DEFAULT_QWEN = "bf16"
QWEN_PROJECTIONS = {
    "reference": "NVFP4 dequantize to FP32, FP32 mm",
    "bf16": "NVFP4 dequantize to BF16, BF16 mm",
    "nvfp4": "NVFP4 activations and weights, cuBLAS FP4 mm",
}


class Worker:
    """Reuse only model weights. A model that must leave the GPU waits in system memory."""

    def __init__(
        self, files, tokenizer, device, *, resident, dense, qwen=DEFAULT_QWEN, role="combined"
    ):
        if role not in ("combined", "encoder", "renderer"):
            raise ValueError("Unknown native H3 worker role")
        self.role = role
        self.files = files
        self.tokenizer = tokenizer
        self.device = device
        self.resident = resident
        self.dense = dense
        self.qwen = qwen
        self.models = {}
        self.copies = {}
        self.blocks = {}
        self.pool = ThreadPoolExecutor(max_workers=1)

    def reserve(self, role):
        """Lock the memory for a model's copy while its file is still being read."""
        if self.resident and (self.role != "renderer" or role == "unet_name"):
            return
        # Some weights are wider in use than on disk. The text encoder grows by 8%.
        nbytes = int(self.files[role].stat().st_size * 1.1)
        room = host.room()
        if room is None or room - nbytes >= host.RESERVE:
            self.blocks[role] = self.pool.submit(host.Block, nbytes)

    def model(self, role, clip):
        if role in self.copies and role not in self.models:
            self.models[role] = self.copies[role].enter(self.device)
            clip["cache_hits"].append(role)
        elif role not in self.models:
            self.reserve(role)
            with safe_open(self.files[role], framework="pt") as source:
                self.models[role] = load(role, source, self.device)
            if role == "clip_name" and self.qwen != "reference":
                components.configure_qwen(self.models[role], self.qwen)
        else:
            clip["cache_hits"].append(role)
        return self.models[role]

    def set_aside(self, role):
        """Free the GPU. Without room for a copy the next take reads the file again."""
        model = self.models.pop(role)
        if role == "unet_name":
            from .h3_speed import apply_speed

            apply_speed(model, {}, self.files)
        if role in self.copies:
            self.copies[role].leave()
            return
        if role in self.blocks:
            self.copies[role] = host.HostCopy(model, self.blocks.pop(role).result())

    @torch.inference_mode()
    def run(
        self,
        state,
        clip,
        directory,
        *,
        parity=None,
        progress=None,
        cancelled=None,
        profile_step=None,
        reuse=False,
    ):
        clip.pop("reuse", None)
        if type(reuse) is not bool:
            raise ValueError("Expected a boolean reuse")
        if reuse:
            if parity is not None:
                raise ValueError("Parity traces run every block")
            if (clip["sampler"], clip["steps"]) != ("er_sde", 30):
                raise ValueError("Only a full 30-step take can reuse blocks")
            clip["reuse"] = {"live_blocks": LIVE, "steps": list(STEPS)}
        if parity is not None and self.qwen != "reference":
            raise ValueError("Parity traces require the reference Qwen path")
        directory.mkdir(mode=0o700, parents=True)
        gpu = self.device.type == "cuda"
        clip.update(
            video="shot_0001.mp4",
            latent="shot_0001.safetensors",
            last_frame="shot_0001_last.png",
            cache_hits=[],
            stages={},
            dense=self.dense,
            measurement="diagnostic" if parity or profile_step else "local",
            weights={role: pin["sha256"] for role, pin in WEIGHTS.items()},
        )
        clip["residency"] = "resident" if self.resident else "staged"
        if self.role == "renderer":
            clip["residency"] = "transformer"
        clip["text_projection"] = QWEN_PROJECTIONS[self.qwen]
        clip["text_attention"] = "FP32 math" if self.qwen == "reference" else "BF16 Flash"
        clip["video_attention"] = "comfy-kitchen INT8"
        starts = {}

        def notify(stage, step=None):
            if cancelled and cancelled():
                raise InterruptedError(f"Cancelled before {stage} {step or ''}")
            if progress:
                progress(stage, step)

        @contextmanager
        def stage(name):
            notify(name)
            if gpu:
                torch.cuda.reset_peak_memory_stats()
            start = time.perf_counter()
            yield
            if gpu:
                torch.cuda.synchronize()
            result = dict(
                seconds=time.perf_counter() - start,
                process_peak_rss_bytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
                * (1 if sys.platform == "darwin" else 1024),
            )
            if gpu:
                result.update(
                    peak_allocated=torch.cuda.max_memory_allocated(),
                    peak_reserved=torch.cuda.max_memory_reserved(),
                )
            clip["stages"][name] = result

        def release():
            # The renderer keeps the DiT on the GPU but not the decoders. They can
            # cost the last few GiB on a long sequence.
            if self.resident and self.role != "renderer":
                return
            for role in list(self.models):
                if self.role == "renderer" and role == "unet_name":
                    continue
                with nullcontext() if role in self.copies else stage("keep_" + role):
                    self.set_aside(role)
            if gpu:
                torch.cuda.empty_cache()

        def step(index):
            notify("sample", index)
            if profile_step:
                if index == profile_step:
                    tracing.enter_context(
                        torch.profiler.profile(
                            activities=[
                                torch.profiler.ProfilerActivity.CPU,
                                torch.profiler.ProfilerActivity.CUDA,
                            ],
                            on_trace_ready=lambda p: p.export_chrome_trace(
                                str(directory / f"step-{index}.json")
                            ),
                        )
                    )
                elif index == profile_step + 1:
                    tracing.close()
            elif gpu and not parity:
                starts[index] = torch.cuda.Event(enable_timing=True)
                starts[index].record()

        def calls(role):
            modules = [m for m in self.models[role].modules() if isinstance(m, Packed)]
            if any(m.calls == 0 for m in modules):
                raise RuntimeError(f"Unused packed layer in {role}")
            clip.setdefault("packed_calls", {})[role] = sum(m.calls for m in modules)
            if role == "clip_name":
                projections = [m for m in modules if m.kind == NVFP4]
                if any(m.projection != self.qwen for m in projections):
                    raise RuntimeError("Unexpected Qwen projection kernel")
                clip["text_projection_calls"] = sum(m.calls for m in projections)
            for m in modules:
                m.calls = 0

        try:
            if parity and parity.mode == "decode":
                state.set("latents", parity.load("latent_video"))
                state.set("audio_latents", parity.load("latent_audio")[0].transpose(0, 1))
            else:
                if self.role != "combined" and any(t is None for t in state.condition_latents):
                    raise ValueError("Split workers require compiled picture RefPacks")
                if any(t is None for t in state.condition_latents):
                    with stage("load_encoder"):
                        self.model("video_vae", clip)
                    with stage("references"):
                        components.encode_references(state, self.models["video_vae"])
                    release()
                if self.role != "renderer":
                    with stage("load_text"):
                        self.model("clip_name", clip)
                    with stage("text"):
                        components.condition(state, clip, self.models["clip_name"], self.tokenizer)
                        calls("clip_name")
                        if (
                            "tokens" in clip
                            and state.prompt_embeds.shape[1] != clip["tokens"]["text"]
                        ):
                            raise ValueError(
                                "Text encoder token count differs from the resolved job"
                            )
                    if self.role == "encoder":
                        return clip
                    release()
                elif state.get("prompt_embeds") is None:
                    raise ValueError("Missing Qwen conditioning")
                pipe = MiniMaxH3ModularPipeline()
                pipe.scheduler = MiniMaxH3Scheduler(shift=12)
                pipe.audio_scheduler = MiniMaxH3Scheduler(shift=3)
                with stage("load_transformer"):
                    from .h3_speed import apply_speed

                    pipe.transformer_ref = self.model("unet_name", clip)
                    apply_speed(pipe.transformer_ref, clip, self.files)
                guidance = dict(
                    clip["source_guidance"],
                    dense_kernel=self.dense,
                    feedforward_chunks=clip["source_profile"]["profile.feedforward_chunks"],
                    attention_head_chunks=clip["source_profile"]["profile.attention_head_chunks"],
                    dispatch=[],
                    reuse=reuse,
                )
                with (
                    stage("sample"),
                    ExitStack() as tracing,
                    sdpa_kernel([SDPBackend.FLASH_ATTENTION if gpu else SDPBackend.MATH]),
                ):
                    sample(
                        pipe,
                        state,
                        clip["seed"],
                        clip["steps"],
                        guidance,
                        sampler=clip["sampler"],
                        scheduler=clip["scheduler"],
                        parity=parity,
                        progress=step,
                        inference_dtype=torch.bfloat16,
                    )
                    if starts:
                        starts[clip["steps"] + 1] = torch.cuda.Event(enable_timing=True)
                        starts[clip["steps"] + 1].record()
                del pipe
                calls("unet_name")
                dispatch = guidance["dispatch"]
                if len(dispatch) != clip["steps"]:
                    raise ValueError("Incomplete transformer dispatch")
                clip["attention"] = dispatch
                if starts:
                    clip["step_times"] = [
                        dict(
                            step=i,
                            seconds=starts[i].elapsed_time(starts[i + 1]) / 1000,
                            attention=kind,
                        )
                        for i, kind in enumerate(dispatch, 1)
                    ]
                release()
                if parity:
                    parity.tensor("latent_video", state.latents)
                    parity.tensor("latent_audio", state.audio_latents.transpose(0, 1)[None])
            with stage("retain"):
                if (
                    not torch.isfinite(state.latents).all()
                    or not torch.isfinite(state.audio_latents).all()
                ):
                    raise ValueError("Non-finite H3 latents")
                save_latents(directory / clip["latent"], state)
            with stage("load_audio_vae"):
                self.model("audio_vae", clip)
            with stage("decode_audio"):
                components.decode_audio(state, self.models["audio_vae"])
            release()
            with stage("load_video_vae"):
                self.model("video_vae", clip)
            if parity:
                with stage("decode_video"):
                    components.decode_video(state, self.models["video_vae"])
                    calls("video_vae")
                parity.tensor("decoded_video", state.videos[0].movedim(1, -1))
                parity.tensor("decoded_audio", state.audio)
                clip["parity"] = parity.finish()
                source = parity.directory / "source.json"
                if source.is_file():
                    clip["parity"]["source"] = json.loads(source.read_bytes())
                with stage("save"):
                    save_movie(directory, state, clip)
            else:
                # The movie is encoded while the next frames decode.
                with ExitStack() as saving:
                    writer = saving.enter_context(
                        movie_writer(directory, clip, state.audio[0], state.sampling_rate)
                    )
                    with stage("decode_video"):
                        components.decode_video(state, self.models["video_vae"], writer.write)
                        calls("video_vae")
                    with stage("save"):
                        saving.close()
            release()
            with stage("verify"):
                clip["streams"] = verify_movie(directory / clip["video"], clip)
            clip["host_memory"] = dict(
                room=host.room(),
                copies={role: copy.block.nbytes for role, copy in self.copies.items()},
                pinned=all(copy.pinned for copy in self.copies.values()),
            )
            workloads.write_json(directory / "manifest.json", {"clips": {"1": clip}})
            return clip
        except BaseException:
            self.models.clear()
            self.copies.clear()
            self.blocks.clear()
            raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jobs", type=Path, nargs="+")
    parser.add_argument("--tokenizer", required=True, type=Path)
    parser.add_argument("--sets", type=Path)
    parser.add_argument("--pictures", type=Path)
    parser.add_argument("--production", type=Path)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--headers", type=Path)
    source.add_argument("--snapshot", type=Path)
    parser.add_argument("--revision")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--check", action="store_true")
    action.add_argument("--output", type=Path)
    parser.add_argument("--dense", choices=["flash", "flashinfer"], default="flash")
    parser.add_argument(
        "--qwen",
        choices=QWEN_PROJECTIONS,
        help="Encoder matmul. Normal runs use bf16, parity traces use reference. bf16 and nvfp4 use BF16 Flash.",
    )
    parser.add_argument("--trace", type=Path)
    parser.add_argument("--profile-step", type=int, choices=range(1, 31), metavar="N")
    parser.add_argument("--mode", choices=["capture", "compare", "replay", "denoiser", "decode"])
    args = parser.parse_args()
    if bool(args.snapshot) != bool(args.revision) or (args.headers and not args.check):
        parser.error("Supply --snapshot with --revision. Header receipts are for --check only.")
    if bool(args.mode) != bool(args.trace) or (args.mode and (len(args.jobs) != 1 or args.check)):
        parser.error("Use --mode and --trace together on one diagnostic run")
    if args.qwen is None:
        args.qwen = "reference" if args.mode else DEFAULT_QWEN
    if args.mode and args.qwen != "reference":
        parser.error("Parity traces require the reference Qwen path")
    if args.profile_step and (args.mode or args.check or len(args.jobs) != 1):
        parser.error("Profile one step of a single job without parity probes")
    for path in (args.output, args.trace):
        if path and path.resolve().is_relative_to(Path(__file__).resolve().parents[2]):
            parser.error("Keep private outputs and traces outside Git")
    tokenizer = components.load_tokenizer(args.tokenizer)
    files = check_mount(args.snapshot, args.revision) if args.snapshot else None
    packs = workloads.index_packs(args.production) if args.production else None
    if args.check:
        print(
            json.dumps(dict(descriptors=preflight(args.headers, files), payload_scales=bool(files)))
        )
    else:
        if not torch.cuda.is_available():
            parser.error("Full models require a CUDA device")
        info = hardware()
        if args.dense == "flashinfer":
            info["flashinfer"] = version("flashinfer-python")
        worker = Worker(
            files,
            tokenizer,
            torch.device("cuda"),
            resident="RTX PRO 6000" in info["card"],
            dense=args.dense,
            qwen=args.qwen,
        )
        args.output.mkdir(mode=0o700, parents=True)
        workloads.write_json(
            args.output / "device.json", dict(info, revision=args.revision, before=device_status())
        )
    for index, path in enumerate(args.jobs, 1):
        start = time.perf_counter()
        state, clip = read_job(path, tokenizer, args.sets, args.pictures, packs)
        if args.check:
            print(
                json.dumps(
                    {
                        k: clip[k]
                        for k in (
                            "width",
                            "height",
                            "frames",
                            "pictures",
                            "sampler",
                            "scheduler",
                            "tokens",
                        )
                        if k in clip
                    }
                )
            )
            continue
        directory = args.output / f"{index:02}"
        parity = (
            bound_trace(args.trace, args.mode, clip["job_sha256"], args.revision, args.dense)
            if args.mode
            else None
        )
        worker.run(
            state,
            clip,
            directory,
            parity=parity,
            profile_step=args.profile_step,
            progress=lambda stage, step: print(stage, step if step else "", flush=True),
            cancelled=(args.output / "cancel").exists,
        )
        elapsed = time.perf_counter() - start
        workloads.write_json(
            directory / "local.json", dict(seconds=elapsed, after=device_status(), pid=os.getpid())
        )
        del state
        if parity:
            print(json.dumps(clip["parity"]))
            if args.mode == "denoiser" and not clip["parity"]["within_0.5_percent"]:
                raise SystemExit("Raw head outside the 0.5% limit. See the saved comparison.")


if __name__ == "__main__":
    main()
