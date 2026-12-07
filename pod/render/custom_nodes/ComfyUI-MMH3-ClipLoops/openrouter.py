"""The shot prompt writer's hosted backend: one chat request to a model on OpenRouter instead of the local vLLM server.

The request is the one vllm_server.chat sends, with the same system prompt, user message, pictures and sampling, so a
hosted model and the local one write from identical input. The key comes from the OPENROUTER_API_KEY environment
variable. It is never written to a
graph, a log or a progress message."""

import json
import os
import time
import urllib.error
import urllib.request

from .vllm_server import SAMPLING, image_part

URL = "https://openrouter.ai/api/v1/chat/completions"
DEFAULT_MODEL = "x-ai/grok-4.7"
TIMEOUT = 900
RETRIES = (
    3  # a provider's 429 or 5xx, or a dropped connection, before the request has produced a token
)


def api_key():
    key = os.environ.get("OPENROUTER_API_KEY", "").strip()
    if not key:
        raise ValueError("Set OPENROUTER_API_KEY in the environment ComfyUI starts in.")
    return key


def request_body(model, system, user, pictures, max_tokens, temperature, seed, reasoning=None):
    content = []
    for caption, picture in pictures:
        content += [{"type": "text", "text": caption}, image_part(picture)]
    content.append({"type": "text", "text": user})
    # Reasoning is off, as on the local server (enable_thinking False): the reply is the sections and nothing else.
    # A model that cannot run without it (Grok 4.7) is asked for the least it allows instead.
    # Sampling is the local server's; a provider that ignores a field ignores it.
    return {
        "model": model,
        "stream": True,
        "stream_options": {"include_usage": True},
        "usage": {"include": True},
        "max_tokens": max_tokens,
        "temperature": temperature,
        "seed": seed,
        "reasoning": reasoning or {"enabled": False},
        **SAMPLING,
        "messages": [{"role": "system", "content": system}, {"role": "user", "content": content}],
    }


def chat(model, system, user, pictures, max_tokens, temperature, seed, report, stats=None):
    """pictures: (name, picture) pairs, as vllm_server.chat takes them. Returns the reply text. When stats is a dict it
    is filled with timings, token counts, the cost in dollars and the provider that served the request."""
    if not model.strip():
        raise ValueError("Name the OpenRouter model (for example x-ai/grok-4.3).")

    def build(reasoning=None):
        return urllib.request.Request(
            URL,
            data=json.dumps(
                request_body(
                    model.strip(), system, user, pictures, max_tokens, temperature, seed, reasoning
                )
            ).encode(),
            headers={
                "Content-Type": "application/json",
                "Authorization": f"Bearer {api_key()}",
                "X-Title": "MMH3 shot prompt writer",
            },
        )

    request = build()
    for attempt in range(RETRIES + 1):
        started, first, text, usage, provider, finish = time.time(), None, "", {}, None, None
        try:
            with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
                for raw in response:
                    line = raw.strip()
                    if not line.startswith(b"data: ") or line == b"data: [DONE]":
                        continue
                    chunk = json.loads(line[6:])
                    if chunk.get("error"):
                        raise ValueError(
                            f"OpenRouter ({model}): {chunk['error'].get('message') or chunk['error']}"
                        )
                    usage = chunk.get("usage") or usage
                    provider = chunk.get("provider") or provider
                    for choice in chunk.get("choices", []):
                        piece = (choice.get("delta") or {}).get("content")
                        if piece:
                            first = first or time.time()
                            text += piece
                        finish = choice.get("finish_reason") or finish
            break
        except urllib.error.HTTPError as error:
            detail = error.read().decode("utf-8", "replace")[:600]
            if error.code == 400 and "Reasoning is mandatory" in detail and attempt < RETRIES:
                request = build({"effort": "minimal"})
                continue
            if error.code in (408, 429, 500, 502, 503, 504) and attempt < RETRIES:
                time.sleep(2 * 2**attempt)
                continue
            raise ValueError(f"OpenRouter answered {error.code} for {model}: {detail}") from None
        except (urllib.error.URLError, ConnectionError, TimeoutError) as error:
            if first is None and attempt < RETRIES:
                time.sleep(2 * 2**attempt)
                continue
            raise ValueError(f"OpenRouter ({model}) connection failed: {error}") from None
    ended = time.time()
    if stats is not None:
        out = usage.get("completion_tokens") or 0
        stats.update(
            model=model,
            provider=provider,
            finish=finish,
            prompt_tokens=usage.get("prompt_tokens"),
            cached_tokens=(usage.get("prompt_tokens_details") or {}).get("cached_tokens"),
            out_tokens=out,
            cost=usage.get("cost"),
            ttft_s=round((first or ended) - started, 2),
            total_s=round(ended - started, 2),
            decode_tok_s=round(out / max(ended - (first or ended), 1e-6), 1),
        )
    report(f"OpenRouter {model}: {round(ended - started, 1)} s.")
    return text.split("</think>")[-1].strip()
