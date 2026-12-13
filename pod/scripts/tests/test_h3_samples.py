"""H3 training samples: the untrained model is drawn first, with one seed for every prompt."""

import importlib.util
from pathlib import Path

import pytest


def load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).parents[1] / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


recipe = load("h3_recipe")
wrapper = load("launch_aitoolkit")
PROMPTS = ["NORA7, portrait", "NORA7, profile", "NORA7 in a market", "NORA7 laughing"]


def process(tmp_path, monkeypatch, **settings):
    monkeypatch.setenv("PODAGENT_WORKSPACE", str(tmp_path))
    root = tmp_path / "datasets/approved"
    root.mkdir(parents=True, exist_ok=True)
    (root / "still.png").write_bytes(b"synthetic media boundary")
    (root / "still.txt").write_text("NORA7 in an approved target")
    run = tmp_path / "runs/new"
    run.mkdir(parents=True, exist_ok=True)
    cfg = wrapper.validate_run_config(
        {
            "run_id": "new",
            "dataset": {"path": str(root)},
            "base_model": recipe.MODEL,
            "triggers": ["NORA7"],
            "steps": 1000,
            "rank": 32,
            "resolution": [768, 1024],
            "seed": 7,
            **settings,
        },
        tmp_path,
    )
    return wrapper.build_native_config(cfg, run)["config"]["process"][0]


@pytest.mark.parametrize(
    ("settings", "base_row"),
    [
        ({"sample_every": 250, "sample_prompts": PROMPTS}, True),
        ({"sample_every": 0, "sample_prompts": PROMPTS}, False),
        ({"sample_every": 250, "sample_prompts": []}, False),
        # A recipe that asks to skip the first sample keeps its choice.
        (
            {
                "sample_every": 250,
                "sample_prompts": PROMPTS,
                "extra": {"train": {"skip_first_sample": True}},
            },
            False,
        ),
    ],
)
def test_a_sampled_h3_run_draws_the_untrained_model_first(
    tmp_path, monkeypatch, settings, base_row
):
    native = process(tmp_path, monkeypatch, **settings)
    assert native["train"]["skip_first_sample"] is not base_row
    if base_row:
        # Every row is drawn with the same prompts in the same order and the same seed.
        assert native["sample"]["prompts"] == PROMPTS
        assert native["sample"]["seed"] == 7 and native["sample"]["sample_every"] == 250
        assert native["train"]["disable_sampling"] is False


@pytest.mark.parametrize("override", [None, "avoid text"])
def test_cached_h3_sample_prompts_always_have_text_on_both_sides(tmp_path, monkeypatch, override):
    native = process(
        tmp_path,
        monkeypatch,
        sample_every=250,
        sample_prompts=PROMPTS,
        extra={"sample": {"neg": override}} if override is not None else {},
    )
    # AI Toolkit's SampleConfig defaults a missing neg to False. H3 strips both prompts.
    assert native["sample"].get("neg", False) == (override or "")


def test_h3_rejects_boolean_negative_prompt_before_launch(tmp_path, monkeypatch):
    with pytest.raises(wrapper.ConfigError, match=r"sample\.neg must be text"):
        process(
            tmp_path,
            monkeypatch,
            sample_prompts=PROMPTS,
            sample_every=1,
            extra={"sample": {"neg": False}},
        )


def test_overrides_can_enable_samples_independently_of_the_app_switch(tmp_path, monkeypatch):
    native = process(
        tmp_path,
        monkeypatch,
        sample_prompts=PROMPTS,
        sample_every=0,
        extra={"train": {"disable_sampling": False}},
    )
    assert native["sample"]["neg"] == ""


@pytest.mark.parametrize("value", [False, None])
def test_h3_rejects_non_text_per_picture_overrides(tmp_path, monkeypatch, value):
    with pytest.raises(wrapper.ConfigError, match="neg must be text"):
        process(
            tmp_path,
            monkeypatch,
            sample_prompts=PROMPTS,
            sample_every=1,
            extra={"sample": {"samples": [{"prompt": "portrait", "neg": value}]}},
        )
