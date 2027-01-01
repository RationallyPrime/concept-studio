"""Take-local experiment with the joint transformer's generated-row residual."""

import math

import torch


def reuse_report(config):
    """Either skip named steps (see CleanEstimates) or test the older residual experiment."""
    if isinstance(config, dict) and config.get("mode") == "estimate":
        if config.keys() != {"mode", "skip"} or not isinstance(config["skip"], list):
            raise ValueError("Expected a list of steps to skip")
        return dict(config)
    if not isinstance(config, dict) or config.keys() != {"mode", "threshold"}:
        raise ValueError("Expected reuse mode and threshold")
    mode, threshold = config["mode"], config["threshold"]
    if mode not in ("measure", "reuse"):
        raise ValueError("Expected measure or reuse mode")
    if type(threshold) not in (float, int) or not math.isfinite(threshold) or threshold <= 0:
        raise ValueError("Expected a positive finite reuse threshold")
    return dict(
        mode=mode,
        threshold=threshold,
        video_stride=64,
        projected_hits=0,
        actual_hits=0,
        steps=[],
    )


def _relative(current, reference, order):
    reference = reference.float()
    error = torch.linalg.vector_norm(current.float() - reference, ord=order)
    return error / torch.linalg.vector_norm(reference, ord=order).clamp_min(1e-12)


class ResidualReuse:
    """Only generated audio followed by generated video enters this cache."""

    def __init__(self, report, audio_rows, steps):
        self.report = report
        self.audio_rows = audio_rows
        self.steps = steps
        self.previous = self.phase = self.delta = None
        self.video = self.audio = 0.0

    def begin(self, step, modulated, targets, phase):
        # Clone both slices so neither sample holds the entire block input alive.
        samples = (
            modulated[self.audio_rows :: self.report["video_stride"]].clone(),
            modulated[: self.audio_rows].clone(),
        )
        video = audio = 0.0
        if self.previous is not None:
            video, audio = torch.stack(
                [_relative(x, y, 1) for x, y in zip(samples, self.previous, strict=True)]
            ).tolist()
        self.previous = samples
        self.video += video
        self.audio += audio
        if step <= 5:
            reason = "start"
        elif step == self.steps:
            reason = "final"
        elif phase != self.phase:
            reason = "transition"
        elif self.report["steps"][-1]["projected"]:
            reason = "consecutive"
        elif self.video < self.report["threshold"] and self.audio < self.report["threshold"]:
            reason = "candidate"
        else:
            reason = "threshold"
        self.phase = phase
        projected = reason == "candidate"
        hit = projected and self.report["mode"] == "reuse"
        self.report["projected_hits"] += int(projected)
        self.report["actual_hits"] += int(hit)
        self.report["steps"].append(
            dict(
                step=step,
                video_l1=video,
                audio_l1=audio,
                accumulated_video_l1=self.video,
                accumulated_audio_l1=self.audio,
                projected=projected,
                hit=hit,
                reason=reason,
            )
        )
        if projected:
            # The next step always refreshes, so measure can consume the delta
            # in place without changing the real inputs or allocating a second copy.
            if hit:
                targets.add_(self.delta)
            else:
                self.delta.add_(targets)
        else:
            self.video = self.audio = 0.0
            if self.delta is None:
                self.delta = torch.empty_like(targets)
            self.delta.copy_(targets)
        return hit

    def finish(self, targets, heads):
        row = self.report["steps"][-1]
        if not row["projected"]:
            torch.sub(targets, self.delta, out=self.delta)
        actual = heads(targets)
        if row["projected"] and not row["hit"]:
            shadow = heads(self.delta)
            row["video_relative_l2"], row["audio_relative_l2"] = torch.stack(
                [_relative(x, y, 2) for x, y in zip(shadow, actual, strict=True)]
            ).tolist()
        return actual
