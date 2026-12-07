"""MMH3 • GPT Image: OpenAI's gpt-image-2.6 Flare and Sunburst, for plates and keyframes that don't need a LoRA.

No images connected generates, and connected images edit. Every image the API returns has been paid for, so it goes
straight to the output folder with a JSON record beside it, even if the run was cancelled while waiting, and the same
request later is read back from there instead of being billed again. The key comes from the environment and never from
a widget, because widgets are saved into graphs and into the files made with them."""

import base64
import hashlib
import json
import logging
import os
import threading
import time
from io import BytesIO
from pathlib import Path

import comfy.model_management as mm
import folder_paths
import numpy as np
import requests
import torch
from comfy_api.latest import io, ui
from PIL import Image
from server import PromptServer

MODELS = ["gpt-image-2.6-sunburst", "gpt-image-2.6-flare"]
MAX_INPUT_IMAGES = 16
ATTEMPTS = 4
RETRIED_STATUSES = {408, 409, 429, 500, 502, 503, 504}
# Connect, read. requests holds the whole upload to the first number, not just the connect: at 30, a three-image edit
# (about 20 MB) on a slow uplink was cut 30 s in, which the log called a dropped connection. The read covers OpenAI's
# silence while it renders: complex prompts take up to 2 minutes, and that's before xhigh and max.
TIMEOUT = (300, 600)
# Each partial costs 100 output tokens, $0.003. Sunburst edits have sent none and held the response headers until the
# finished image, a minute in, so this doesn't keep the connection busy; nothing on the way cut it for being idle.
STREAMING = {"stream": True, "partial_images": 2}
DOLLARS_PER_MILLION_TOKENS = {
    "text input": 5,
    "image input": 8,
    "image output": 30,
}  # the same for both models


def api_key():
    key = os.environ.get("OPENAI_API_KEY", "").strip()
    # RunPod leaves the reference as written when the secret doesn't exist.
    if not key or key.startswith("{{"):
        raise ValueError(
            "No OpenAI key. Set OPENAI_API_KEY for ComfyUI: on a pod, "
            "{{ RUNPOD_SECRET_OPENAI_API_KEY }} in the environment."
        )
    return key


def as_bytes(tensor):
    return (tensor.cpu().numpy() * 255).round().clip(0, 255).astype(np.uint8)


def png(array):
    buffer = BytesIO()
    Image.fromarray(array).save(buffer, "PNG", compress_level=4)
    return buffer.getvalue()


def input_frames(images):
    """Every frame of every connected socket, in socket order. The first one is the frame an edit changes."""
    frames = []
    for name in sorted(images or {}, key=lambda name: int(name.rsplit("_", 1)[1])):
        if images[name] is not None:
            frames.extend(images[name])
    if len(frames) > MAX_INPUT_IMAGES:
        raise ValueError(
            f"{len(frames)} input images, and the API takes at most {MAX_INPUT_IMAGES}."
        )
    return frames


def request_size(width, height, frames):
    if bool(width) != bool(height):
        raise ValueError("Set both width and height, or 0 for both.")
    if width:
        return f"{width}x{height}"
    if not frames:
        return "auto"
    frame_height, frame_width = frames[0].shape[:2]
    return f"{frame_width - frame_width % 16}x{frame_height - frame_height % 16}"


def alpha_from_mask(mask, size, what):
    """A ComfyUI mask is 1 where it selects: the inverse of the alpha of the PNG that LoadImage read it from."""
    mask = mask[0] if mask.dim() == 3 else mask
    if (mask.shape[1], mask.shape[0]) != size:
        raise ValueError(
            f"The {what} is {mask.shape[1]}x{mask.shape[0]}, but image_1 is {size[0]}x{size[1]}."
        )
    return as_bytes(1 - mask)


def mask_upload(mask, size):
    """The API changes where the mask's alpha is transparent, which is where a ComfyUI mask is 1."""
    alpha = alpha_from_mask(mask, size, "mask")
    if alpha.min() == 255:
        raise ValueError("The mask is empty, so it selects nothing to change.")
    layer = np.zeros((*alpha.shape, 4), np.uint8)
    layer[..., 3] = alpha
    return png(layer)


def markup_upload(markup, markup_mask, size):
    frame = markup[0]
    if frame.shape[-1] == 4:
        layer = as_bytes(frame)
    elif markup_mask is None:
        raise ValueError("Markup needs its transparency: link LoadImage's MASK to markup_mask.")
    else:
        layer = np.dstack(
            [as_bytes(frame[..., :3]), alpha_from_mask(markup_mask, size, "markup_mask")]
        )
    if (layer.shape[1], layer.shape[0]) != size:
        raise ValueError(
            f"The markup is {layer.shape[1]}x{layer.shape[0]}, but image_1 is {size[0]}x{size[1]}."
        )
    if layer[..., 3].max() == 0 or layer[..., 3].min() == 255:
        raise ValueError("The markup must be annotations on a transparent background.")
    return png(layer)


def failure_message(response):
    try:
        error = response.json().get("error") or {}
    except ValueError:
        error = {}
    if error.get("code") == "moderation_blocked":
        details = error.get("moderation_details") or {}
        categories = ", ".join(details.get("categories") or []) or "no category given"
        return (
            f"OpenAI's moderation blocked this at the {details.get('moderation_stage', 'unknown')} stage "
            f"({categories}). The same prompt and images will be blocked again."
        )
    return f"OpenAI answered {response.status_code}: {error.get('message') or response.text[:500]}"


def never_sent(error):
    """Whether the request failed before all of it reached OpenAI: the one failure a second try can't bill twice for.
    An upload that timed out never finished, and OpenAI can't run an edit whose images it hasn't got."""
    return (
        isinstance(error, requests.ConnectTimeout)
        or "NewConnectionError" in repr(error)
        or "The write operation timed out" in repr(error)
    )


def maybe_billed(started, error=None):
    cause = f" ({error!r:.300})" if error else ""
    return RuntimeError(
        f"The connection to OpenAI dropped {time.monotonic() - started:.0f} s after the request was "
        f"sent{cause}. It may have been billed anyway, so it is not being sent again."
    )


def post(path, fields, uploads, report):
    """Rate limits and server errors get retried, as OpenAI advises. A request that was sent and then lost doesn't: it
    may still be running and billing, and a second one would bill again."""
    url = f"{os.environ.get('OPENAI_BASE_URL', 'https://api.openai.com/v1').rstrip('/')}/images/{path}"
    headers = {"Authorization": f"Bearer {api_key()}"}
    for attempt in range(1, ATTEMPTS + 1):
        started = time.monotonic()
        try:
            if uploads:
                form = {
                    k: str(v).lower() if isinstance(v, bool) else str(v) for k, v in fields.items()
                }
                response = requests.post(
                    url, headers=headers, data=form, files=uploads, timeout=TIMEOUT, stream=True
                )
            else:
                response = requests.post(
                    url, headers=headers, json=fields, timeout=TIMEOUT, stream=True
                )
        except requests.ConnectionError as error:
            if not never_sent(error):
                raise maybe_billed(started, error) from None
            if attempt == ATTEMPTS:
                raise RuntimeError(
                    f"Could not reach OpenAI or finish the upload ({error!r:.300})."
                ) from None
            reason = (
                "the upload did not finish"
                if "write operation" in repr(error)
                else "could not connect"
            )
        except requests.Timeout as error:
            raise maybe_billed(started, error) from None
        else:
            if response.ok:
                return response, started
            try:
                code = (response.json().get("error") or {}).get("code")
            except ValueError:
                code = None
            if (
                response.status_code not in RETRIED_STATUSES
                or code == "insufficient_quota"
                or attempt == ATTEMPTS
            ):
                raise RuntimeError(failure_message(response))
            reason = f"OpenAI answered {response.status_code}"
        delay = 2**attempt
        report(f"{reason}, trying again in {delay} s")
        time.sleep(delay)


def read_images(response, started, show):
    """The finished images and their usage, from the event stream, or from a plain answer if OpenAI sends one."""
    if "event-stream" not in response.headers.get("Content-Type", ""):
        body = response.json()
        return body.get("data") or [], body.get("usage"), body.get("created")
    images, usage, created, partials = [], None, None, 0
    try:
        for line in response.iter_lines(chunk_size=1 << 16):
            if not line.startswith(b"data:"):
                continue
            event = json.loads(line[5:])
            kind = event.get("type", "")
            if kind == "error" or "error" in event:
                error = event.get("error") or event
                raise RuntimeError(f"OpenAI stopped with an error: {error.get('message') or error}")
            if kind.endswith(".partial_image"):
                partials += 1
                show(f"partial image {partials} arrived, {time.monotonic() - started:.0f} s")
            elif kind.endswith(".completed"):
                images.append({"b64_json": event["b64_json"]})
                usage, created = event.get("usage") or usage, event.get("created_at") or created
    except requests.RequestException as error:
        raise maybe_billed(started, error) from None
    if not images:
        raise RuntimeError(
            f"OpenAI's answer ended without an image, {time.monotonic() - started:.0f} s after the "
            "request was sent. It may have been billed anyway, so it is not being sent again."
        )
    return images, usage, created


def dollars(usage):
    """An estimate from the token counts and list prices. The bill is OpenAI's to state."""
    if not usage:
        return None
    given = usage.get("input_tokens_details") or {}
    output = (usage.get("output_tokens_details") or {}).get(
        "image_tokens", usage.get("output_tokens", 0)
    )
    prices = DOLLARS_PER_MILLION_TOKENS
    return (
        given.get("text_tokens", 0) * prices["text input"]
        + given.get("image_tokens", 0) * prices["image input"]
        + output * prices["image output"]
    ) / 1e6


def store(response, started, show, request, key, folder, name, take):
    images, usage, created = read_images(response, started, show)
    if not images:
        raise RuntimeError("OpenAI answered without an image.")
    folder.mkdir(parents=True, exist_ok=True)
    stem = f"{name}_take{take}_{key}"
    files = []
    for number, item in enumerate(images, 1):
        files.append(f"{stem}_{number}.png")
        (folder / files[-1]).write_bytes(base64.b64decode(item["b64_json"]))
    record = {
        "files": files,
        "request": request,
        "take": take,
        "created": created,
        "request_id": response.headers.get("x-request-id"),
        "usage": usage,
        "seconds": round(time.monotonic() - started, 1),
        "estimated_dollars": dollars(usage),
    }
    # Written last and in one step: a record that exists means its images do too.
    partial = folder / f"{stem}.json.partial"
    partial.write_text(json.dumps(record, indent=1, ensure_ascii=False), encoding="utf-8")
    partial.replace(folder / f"{stem}.json")
    return folder / f"{stem}.json", record


def stored(key):
    for path in Path(folder_paths.get_output_directory()).rglob(f"*_{key}.json"):
        record = json.loads(path.read_text(encoding="utf-8"))
        if all((path.parent / name).exists() for name in record["files"]):
            return path, record
    return None, None


def request_key(request, uploads, take):
    digest = hashlib.sha256(json.dumps({**request, "take": take}, sort_keys=True).encode())
    for field, (_, data, _) in uploads:
        digest.update(field.encode())
        digest.update(hashlib.sha256(data).digest())
    return digest.hexdigest()[:12]


# Paid requests still running, by request key. Cancel stops the waiting, not the request, so a requeue of the same
# request joins the call already under way instead of paying for it a second time.
_running = {}
_running_lock = threading.Lock()


def _still_saved(outcome):
    """A finished request is reusable only while its record and images are still on disk."""
    if "value" not in outcome:
        return False
    path, record = outcome["value"]
    return path.exists() and all((path.parent / name).exists() for name in record["files"])


def wait_for(work, model, show, key=None):
    """On a separate thread so Cancel works during a call that can take minutes. Cancelling stops the waiting, not the
    request, so an image that still arrives is saved and the next run reads it back. A run with the same `key` while
    that request is still under way waits for it rather than sending another."""
    with _running_lock:
        entry = _running.get(key) if key else None
        if entry is not None and (entry[0].is_alive() or _still_saved(entry[1])):
            thread, outcome = entry
            show(f"{model}: the same request is already under way; waiting for it")
        else:
            outcome = {}

            def run():
                try:
                    outcome["value"] = work()
                except Exception as error:
                    outcome["error"] = error
                finally:
                    with _running_lock:
                        # A failed request leaves nothing to reuse; the next run tries again.
                        if (
                            "error" in outcome
                            and _running.get(key, (None,))[0] is threading.current_thread()
                        ):
                            del _running[key]

            thread = threading.Thread(target=run, daemon=True)
            if key:
                _running[key] = (thread, outcome)
            thread.start()
    started = time.monotonic()
    while thread.is_alive():
        thread.join(1)
        mm.throw_exception_if_processing_interrupted()
        if thread.is_alive():
            show(f"{model}: waiting, {time.monotonic() - started:.0f} s")
    if "error" in outcome:
        raise outcome["error"]
    return outcome["value"]


def node_output(path, record):
    pictures = [
        np.asarray(Image.open(path.parent / name).convert("RGBA"), np.float32) / 255
        for name in record["files"]
    ]
    if len({picture.shape for picture in pictures}) > 1:
        raise ValueError(
            f"OpenAI returned different sizes, which cannot form a batch. The files are in {path.parent}."
        )
    batch = torch.from_numpy(np.stack(pictures))
    subfolder = os.path.relpath(path.parent, folder_paths.get_output_directory())
    subfolder = "" if subfolder == "." else subfolder
    saved = [ui.SavedResult(name, subfolder, io.FolderType.output) for name in record["files"]]
    return io.NodeOutput(batch[..., :3], 1 - batch[..., 3], ui=ui.SavedImages(saved))


class MMH3GPTImage(io.ComfyNode):
    @classmethod
    def define_schema(cls):
        return io.Schema(
            node_id="MMH3GPTImage",
            display_name="MMH3 • GPT Image",
            category="MMH3/Cockpit",
            description="OpenAI's gpt-image-2.6: generates with no images connected, edits with them. Each new "
            "request is billed to the OpenAI account.",
            is_output_node=True,
            inputs=[
                io.String.Input("prompt", multiline=True, default=""),
                io.Combo.Input(
                    "model",
                    options=MODELS,
                    tooltip=(
                        "Sunburst: detailed work, and details hold better from edit to edit at medium or high quality. "
                        "Flare: fast iteration. The same price per token, though token counts can differ."
                    ),
                ),
                io.Int.Input(
                    "width",
                    default=1440,
                    min=0,
                    max=3840,
                    step=16,
                    tooltip=(
                        "Both sides multiples of 16, at most 3840, ratio up to 3:1, 655,360 to 8,294,400 pixels in all. "
                        "OpenAI calls anything above 2560x1440 experimental. 0 and 0: the size of image_1 when editing, "
                        "otherwise auto. 1440x2560 is exactly 9:16, the shape of the video canvases."
                    ),
                ),
                io.Int.Input("height", default=2560, min=0, max=3840, step=16),
                io.Combo.Input(
                    "quality",
                    options=["low", "medium", "high", "xhigh", "max", "auto"],
                    default="high",
                    tooltip=(
                        "How much visual detail can render. Output per image at 1536x2688: low $0.03, "
                        "medium $0.05, high $0.06, xhigh $0.11, max $0.24. At 768x1344: $0.01, $0.03, "
                        "$0.03, $0.05, $0.12. Input images cost extra on an edit."
                    ),
                ),
                io.Combo.Input(
                    "complexity",
                    options=["low", "medium", "high"],
                    default="high",
                    tooltip=(
                        "How much the model plans before rendering, at no extra fee. High suits an open composition. Low "
                        "suits changing one detail, since high can add latency and unwanted changes."
                    ),
                ),
                io.Combo.Input(
                    "background",
                    options=["auto", "opaque", "transparent"],
                    tooltip=(
                        "Transparent comes out through the alpha socket as well as in the saved PNG."
                    ),
                ),
                io.Combo.Input(
                    "moderation",
                    options=["low", "auto"],
                    tooltip=(
                        "Low filters less than auto. OpenAI's content policy applies either way."
                    ),
                ),
                io.Int.Input(
                    "count",
                    default=1,
                    min=1,
                    max=10,
                    tooltip="Images in this request. Each one is billed.",
                ),
                # Not named seed: the frontend gives a seed a randomize control, which would bill every queue.
                io.Int.Input(
                    "take",
                    default=1,
                    min=1,
                    max=9999,
                    tooltip=(
                        "The API has no seed, so change this for a new attempt. The same take with the same settings and "
                        "inputs is read back from the output folder at no charge."
                    ),
                ),
                io.String.Input(
                    "filename_prefix",
                    default="gpt-image/still",
                    tooltip=(
                        "Folder and name under output. Changing it alone is not a new request."
                    ),
                ),
                io.Autogrow.Input(
                    "images",
                    optional=True,
                    tooltip=(
                        "None: generate. Connected: edit. image_1 is the frame that changes and the rest are references, "
                        f"{MAX_INPUT_IMAGES} in all."
                    ),
                    template=io.Autogrow.TemplateNames(
                        io.Image.Input("image"),
                        names=[f"image_{n}" for n in range(1, MAX_INPUT_IMAGES + 1)],
                        min=0,
                    ),
                ),
                io.Mask.Input(
                    "mask",
                    optional=True,
                    tooltip=(
                        "The part of image_1 to change, at its size. The API treats it as guidance, so changes can stray "
                        "outside it: composite the result back if pixels must hold."
                    ),
                ),
                io.Image.Input(
                    "markup",
                    optional=True,
                    tooltip=(
                        "Circles, arrows or notes on transparency, at the size of image_1, for the prompt to refer to. "
                        "Not with mask."
                    ),
                ),
                io.Mask.Input(
                    "markup_mask",
                    optional=True,
                    tooltip=(
                        "LoadImage's MASK for the markup PNG, which carries its transparency."
                    ),
                ),
            ],
            outputs=[io.Image.Output("images"), io.Mask.Output("alpha")],
            hidden=[io.Hidden.unique_id],
        )

    @classmethod
    def execute(
        cls,
        prompt,
        model,
        width,
        height,
        quality,
        complexity,
        background,
        moderation,
        count,
        take,
        filename_prefix,
        images=None,
        mask=None,
        markup=None,
        markup_mask=None,
    ) -> io.NodeOutput:
        if not prompt.strip():
            raise ValueError("Write a prompt first.")
        frames = input_frames(images)
        if not frames and (mask is not None or markup is not None):
            raise ValueError("A mask or markup applies to image_1, and no image is connected.")
        if mask is not None and markup is not None:
            raise ValueError("OpenAI takes a mask or markup, not both.")

        uploads = []
        for number, frame in enumerate(frames, 1):
            uploads.append(("image[]", (f"image_{number}.png", png(as_bytes(frame)), "image/png")))
        if frames:
            first_size = (frames[0].shape[1], frames[0].shape[0])
            if mask is not None:
                uploads.append(("mask", ("mask.png", mask_upload(mask, first_size), "image/png")))
            if markup is not None:
                uploads.append(
                    (
                        "markup",
                        ("markup.png", markup_upload(markup, markup_mask, first_size), "image/png"),
                    )
                )

        def show(text):
            if cls.hidden.unique_id is not None:
                PromptServer.instance.send_progress_text(text, cls.hidden.unique_id)

        def report(text):
            logging.info(f"MMH3 GPT Image: {text}")
            show(text)

        path = "edits" if frames else "generations"
        fields = {
            "model": model,
            "prompt": prompt,
            "size": request_size(width, height, frames),
            "quality": quality,
            "complexity": complexity,
            "background": background,
            "moderation": moderation,
            "n": count,
            "output_format": "png",
        }
        request = {"endpoint": path, **fields}
        key = request_key(request, uploads, take)
        found, record = stored(key)
        if found:
            report(
                f"Already paid for, so read back: {record['files'][0]}. Change take for a new attempt."
            )
            return node_output(found, record)

        # Both fail here, before anything is uploaded or billed.
        api_key()
        folder, name, _, _, _ = folder_paths.get_save_image_path(
            filename_prefix, folder_paths.get_output_directory()
        )

        def work():
            response, started = post(path, {**fields, **STREAMING}, uploads, report)
            return store(response, started, show, request, key, Path(folder), name, take)

        found, record = wait_for(work, model, show, key)  # the log only gets what's worth keeping
        cost = record["estimated_dollars"]
        report(
            f"{record['files'][0]}: "
            + ("no usage returned" if cost is None else f"about ${cost:.3f}")
        )
        return node_output(found, record)
