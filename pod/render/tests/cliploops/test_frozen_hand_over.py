"""The frozen hand-over of one takes: bounds from the window plan, setting validation, and the staged sampling."""

import importlib.util
import sys
import unittest
from pathlib import Path

try:
    import torch
except ImportError:  # the CI image may not carry torch; the planning tests still run
    torch = None

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_long_take_handoff import WithHandoff, load_takes

NODE = Path(__file__).resolve().parents[2] / "custom_nodes" / "ComfyUI-MMH3-ClipLoops"
# The 30.7 s take of the doorway test: three windows of 90 latents starting 0, 64 and 127.
PLAN = {
    "count": 3,
    "window": 90,
    "overlap": 21,
    "stagger": True,
    "freenoise": True,
    "latent_t": 217,
    "starts": [0, 64, 127],
}


class PlanningTests(unittest.TestCase):
    def setUp(self):
        self.takes = load_takes(WithHandoff)

    def test_bounds_come_from_the_window_plan(self):
        self.assertEqual(self.takes.frozen_bounds(PLAN), [90, 154])
        self.assertEqual(
            self.takes.frozen_hand_overs(PLAN, {"frozen_steps": 16}, 30), (16, [90, 154])
        )

    def test_bounds_follow_other_plans(self):
        plan = {**PLAN, "count": 2, "window": 120, "starts": [0, 97], "latent_t": 217}
        self.assertEqual(self.takes.frozen_hand_overs(plan, {"frozen_steps": 10}, 30), (10, [120]))

    def test_automatic_is_about_half_the_steps(self):
        for steps, frozen in ((30, 16), (8, 4), (6, 3)):
            self.assertEqual(
                self.takes.frozen_hand_overs(PLAN, {"frozen_steps": -1}, steps), (frozen, [90, 154])
            )
        self.assertIsNone(self.takes.frozen_hand_overs(PLAN, {"frozen_steps": -1}, 1))
        one = {"count": 1, "window": 217, "starts": [0], "latent_t": 217}
        self.assertIsNone(self.takes.frozen_hand_overs(one, {"frozen_steps": -1}, 30))

    def test_off_when_zero_missing_or_one_window(self):
        for settings in ({"frozen_steps": 0}, {}, {"frozen_steps": None}):
            self.assertIsNone(self.takes.frozen_hand_overs(PLAN, settings, 30))
        one = {"count": 1, "window": 217, "starts": [0], "latent_t": 217}
        self.assertIsNone(self.takes.frozen_hand_overs(one, {"frozen_steps": 16}, 30))

    def test_must_be_fewer_than_the_steps(self):
        self.assertEqual(self.takes.frozen_hand_overs(PLAN, {"frozen_steps": 29}, 30)[0], 29)
        for frozen in (30, 31):
            with self.assertRaisesRegex(ValueError, "fewer than the 30"):
                self.takes.frozen_hand_overs(PLAN, {"frozen_steps": frozen}, 30)

    def test_overlap_too_small_is_refused(self):
        tight = {
            **PLAN,
            "starts": [0, 90, 127],
        }  # the later window starts where the earlier one ends
        with self.assertRaisesRegex(ValueError, "share too little"):
            self.takes.frozen_hand_overs(tight, {"frozen_steps": 16}, 30)

    def test_describe_names_the_hand_over(self):
        plan = {**PLAN, "frames": 737, "frame_cuts": [0, 250, 500, 737], "shared": 26}
        frozen = self.takes.frozen_hand_overs(plan, {"frozen_steps": 16}, 30)
        text = "\n".join(self.takes.describe(plan, 384, 672, frozen=frozen, steps=30))
        self.assertIn("Frozen hand-over: 16 steps shared", text)
        self.assertIn("90, 154", text)
        self.assertIn("at most 2.1×", text)
        self.assertIn("reads badly", text)
        self.assertNotIn("Frozen", "\n".join(self.takes.describe(plan, 384, 672)))


class Nested:
    def __init__(self, tensors):
        self.tensors = tuple(tensors)

    def unbind(self):
        return self.tensors


def load_frozen():
    spec = importlib.util.spec_from_file_location("frozen_under_test", NODE / "frozen.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@unittest.skipIf(torch is None, "needs torch")
class SamplingTests(unittest.TestCase):
    """A stand-in sampler: each call adds 1 to every unmasked latent (masked ones stay) and records itself."""

    T, AUDIO = 20, 40

    def setUp(self):
        self.frozen = load_frozen()
        self.calls = []

    def sampler(self, noise, sigmas, latent):
        mask = latent.get("noise_mask")
        video, audio = latent["samples"].unbind()
        self.calls.append((noise, len(sigmas), mask is not None))
        if mask is None:
            keep_video, keep_audio = torch.ones_like(video), torch.ones_like(audio)
        else:
            keep_video, keep_audio = mask.unbind()
        denoised = Nested((video + keep_video, audio + keep_audio))
        noisy = Nested((video + 10 * keep_video, audio + 10 * keep_audio))
        return {"samples": noisy}, {"samples": denoised}

    def latent(self, **extra):
        return {
            "samples": Nested((torch.zeros(1, 2, self.T, 3, 3), torch.zeros(1, 2, self.AUDIO))),
            **extra,
        }

    def test_stages_and_stitching(self):
        sigmas = torch.linspace(1, 0, 31)
        out, moved = self.frozen.frozen_sample(
            self.sampler,
            "noise",
            "silence",
            sigmas,
            self.latent(),
            16,
            [8, 14],
            Nested,
            redo_above=None,
        )
        # one shared head, one redo per bound, one tail
        self.assertEqual([c[0] for c in self.calls], ["noise", "noise", "noise", "silence"])
        self.assertEqual([c[1] for c in self.calls], [17, 17, 17, 15])
        self.assertEqual([c[2] for c in self.calls], [False, True, True, False])
        self.assertEqual([change is not None for reading, change in moved], [True, True])
        video, audio = out["samples"].unbind()
        # the tail adds 1 to the stitched noisy picture: 10 from the head, redone parts start from the earlier guess
        self.assertTrue(torch.all(video[:, :, :8] == 11))
        self.assertTrue(torch.all(video[:, :, 8:14] == 12))
        self.assertTrue(torch.all(video[:, :, 14:] == 13))
        self.assertEqual(audio.shape[-1], self.AUDIO)

    def test_frozen_part_is_the_earlier_guess(self):
        sigmas = torch.linspace(1, 0, 11)
        masks = []
        original = self.frozen.hand_over_masks

        def spy(*args, **kwargs):
            masks.append(original(*args, **kwargs))
            return masks[-1]

        self.frozen.hand_over_masks = spy
        self.frozen.frozen_sample(
            self.sampler, "n", "s", sigmas, self.latent(), 4, [10], Nested, redo_above=None
        )
        video_mask, audio_mask, audio_bound = masks[0]
        # the held video is shown at half the step's noise, the held audio finished
        self.assertEqual(self.frozen.HELD_NOISE, 0.5)
        self.assertTrue(
            torch.all(video_mask[:, :, :10] == 0.5) and torch.all(video_mask[:, :, 10:] == 1)
        )
        self.assertEqual(audio_bound, 20)  # half of the take, so half of the audio
        self.assertTrue(
            torch.all(audio_mask[..., :20] == 0) and torch.all(audio_mask[..., 20:] == 1)
        )

    def test_existing_mask_is_kept_and_restored(self):
        sigmas = torch.linspace(1, 0, 11)
        base = Nested((torch.ones(1, 2, self.T, 3, 3), torch.ones(1, 2, self.AUDIO)))
        base.tensors[0][:, :, 0] = 0  # e.g. a held first latent
        latent = self.latent(noise_mask=base)
        self.frozen.frozen_sample(
            self.sampler, "n", "s", sigmas, latent, 4, [10], Nested, redo_above=None
        )
        self.assertEqual([c[2] for c in self.calls], [True, True, True])
        masks = self.frozen.hand_over_masks(
            torch.zeros(1, 2, self.T, 3, 3), torch.zeros(1, 2, self.AUDIO), 10, base
        )
        self.assertTrue(torch.all(masks[0][:, :, 0] == 0) and torch.all(masks[0][:, :, 10:] == 1))

    def draft(self, jumps):
        """A draft that drifts evenly, with an extra step at each latent in `jumps`."""
        video = (
            torch.arange(self.T, dtype=torch.float32)
            .reshape(1, 1, self.T, 1, 1)
            .repeat(1, 2, 1, 3, 3)
        )
        for at in jumps:
            video[:, :, at:] += 4
        return video

    def test_reading_is_one_on_an_even_draft_and_high_at_a_jump(self):
        self.assertAlmostEqual(self.frozen.hand_over_reading(self.draft([]), 8), 1.0, places=5)
        jumped = self.draft([9])  # the change from latent 8 to 9, one after the bound
        self.assertGreater(self.frozen.hand_over_reading(jumped, 8), self.frozen.REDO_ABOVE)
        # a jump more than a cadence away from the bound is not this hand-over's
        self.assertLess(self.frozen.hand_over_reading(jumped, 14), self.frozen.REDO_ABOVE)
        self.assertEqual(self.frozen.hand_over_reading(torch.zeros(1, 2, self.T, 3, 3), 8), 0.0)

    def test_only_a_hand_over_that_reads_badly_is_redone(self):
        sigmas = torch.linspace(1, 0, 31)
        draft = self.draft([9])

        def sampler(noise, sigmas, latent):
            noisy, denoised = self.sampler(noise, sigmas, latent)
            if len(self.calls) == 1:  # the shared head draws the draft
                denoised = {"samples": Nested((draft.clone(), denoised["samples"].unbind()[1]))}
            return noisy, denoised

        _out, moved = self.frozen.frozen_sample(
            sampler, "noise", "silence", sigmas, self.latent(), 16, [8, 14], Nested
        )
        # the head, one redo for the bound at 8, the tail; the bound at 14 is left as drawn
        self.assertEqual([c[0] for c in self.calls], ["noise", "noise", "silence"])
        self.assertGreater(moved[0][0], self.frozen.REDO_ABOVE)
        self.assertIsNotNone(moved[0][1])
        self.assertIsNone(moved[1][1])

    def test_smooth_draft_costs_no_redo(self):
        sigmas = torch.linspace(1, 0, 31)
        out, moved = self.frozen.frozen_sample(
            self.sampler, "noise", "silence", sigmas, self.latent(), 16, [8, 14], Nested
        )
        self.assertEqual([c[0] for c in self.calls], ["noise", "silence"])
        self.assertEqual([change for reading, change in moved], [None, None])
        self.assertTrue(torch.all(out["samples"].unbind()[0] == 11))

    def test_sigma_split(self):
        head, tail = self.frozen.frozen_sigmas(list(range(31)), 16)
        self.assertEqual((len(head), len(tail), head[-1], tail[0]), (17, 15, 16, 16))


if __name__ == "__main__":
    unittest.main()
