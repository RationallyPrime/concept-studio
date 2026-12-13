"""The sample grid: the same prompt down a column, the same step across a row, holes shown."""

from __future__ import annotations

import json
import struct
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from podagent import samples
from podagent.checkpoints import latest_checkpoint
from podagent.samples import keep_checkpoint
from podagent.settings import Settings

RUN = "nora7-h3-001"
PROMPTS = ["portrait", "profile", "in a market", "laughing"]


@pytest.fixture
def run(settings: Settings) -> Path:
    settings.paths.ensure()
    run = settings.paths.run_dir(RUN)
    (run / "output" / RUN / "samples").mkdir(parents=True)
    (run / "run.json").write_text(
        json.dumps({"sample_prompts": PROMPTS, "sample_every": 250, "seed": 42, "steps": 750})
    )
    return run


def sample(run: Path, step: int, prompt: int, folder: str = "samples") -> str:
    path = run / "output" / RUN / folder / f"1765500000__{step:09d}_{prompt}.jpg"
    path.parent.mkdir(exist_ok=True)
    path.write_bytes(f"{step}/{prompt}".encode())
    return path.relative_to(run / "output").as_posix()


def weights(step: int | None, body: bytes = b"w") -> bytes:
    """A whole safetensors file with one tensor, saying which step it holds when given one."""
    meta = {} if step is None else {"training_info": json.dumps({"step": step, "epoch": 1})}
    tensor = {"dtype": "U8", "shape": [len(body)], "data_offsets": [0, len(body)]}
    header = json.dumps({"__metadata__": meta, "t": tensor}).encode()
    return struct.pack("<Q", len(header)) + header + body


def checkpoint(run: Path, step: int) -> str:
    path = run / "output" / RUN / f"{RUN}_{step:09d}.safetensors"
    path.write_bytes(weights(None, f"weights at {step}".encode()))
    return path.relative_to(run / "output").as_posix()


def test_rows_are_steps_columns_are_prompts_and_missing_pictures_stay_empty(
    client: TestClient, run: Path
) -> None:
    drawn = {(step, prompt): sample(run, step, prompt) for step in (0, 250) for prompt in range(4)}
    # Step 500 lost one picture and its checkpoint was pruned; step 750 is saved but not sampled.
    drawn |= {(500, prompt): sample(run, 500, prompt) for prompt in (0, 1, 3)}
    saved = {step: checkpoint(run, step) for step in (250, 750)}

    grid = client.get(f"/runs/{RUN}/samples").json()
    assert grid["prompts"] == PROMPTS and grid["seed"] == 42 and grid["sample_every"] == 250
    rows = {row["step"]: row for row in grid["rows"]}
    assert list(rows) == [0, 250, 500, 750]
    assert [row["base"] for row in grid["rows"]] == [True, False, False, False]
    for step, row in rows.items():
        assert [cell["prompt"] for cell in row["cells"]] == [0, 1, 2, 3]
        assert [cell["path"] for cell in row["cells"]] == [
            drawn.get((step, prompt)) for prompt in range(4)
        ]
        assert row["checkpoint"] == saved.get(step)
    # Every cell that names a picture serves exactly that picture.
    path = rows[250]["cells"][2]["path"]
    assert client.get(f"/runs/{RUN}/files/{path}").content == b"250/2"


def test_musubi_baseline_and_samples_keep_their_columns_across_the_final_rename(
    client: TestClient, run: Path
) -> None:
    folder = run / "output" / "sample"
    folder.mkdir()
    for step in ("e000000", "000100"):
        for column in range(4):
            name = f"{RUN}_{step}_{column:02d}_20261212235959_{42 + column}_000.png"
            (folder / name).write_bytes(f"{step}/{column}".encode())
    (run / "output" / f"{RUN}-step00000100.safetensors").write_bytes(b"w")
    (run / "output" / f"{RUN}.safetensors").write_bytes(b"final")
    for location in ("sample", "samples"):
        if location == "samples":
            folder.rename(folder.with_name(location))
        grid = client.get(f"/runs/{RUN}/samples").json()
        rows = {row["step"]: row for row in grid["rows"]}
        assert rows[0]["base"] and rows[100]["checkpoint"] == f"{RUN}-step00000100.safetensors"
        assert rows[750]["checkpoint"] == f"{RUN}.safetensors"
        for step, label in ((0, "e000000"), (100, "000100")):
            assert [c["path"] for c in rows[step]["cells"]] == [
                f"{location}/{RUN}_{label}_{i:02d}_20261212235959_{42 + i}_000.png"
                for i in range(4)
            ]


def test_ltx_uses_one_based_filenames_and_native_validation_samples(
    client: TestClient, run: Path
) -> None:
    validation = {
        "prompts": ["overridden"],
        "samples": [{"prompt": prompt} for prompt in PROMPTS],
        "interval": 100,
        "seed": 73,
        "skip_initial_validation": True,
    }
    (run / "config.yaml").write_text(json.dumps({"validation": validation}))
    folder = run / "output" / "samples"
    folder.mkdir()
    for index in (1, 3, 4):
        (folder / f"step_000200_{index}.mp4").write_bytes(b"movie")
    grid = client.get(f"/runs/{RUN}/samples").json()
    assert grid["prompts"] == PROMPTS and grid["sample_every"] == 100 and grid["seed"] == 73
    assert [row["step"] for row in grid["rows"]] == [100, 200]
    assert [c["path"] for c in grid["rows"][1]["cells"]] == [
        "samples/step_000200_1.mp4",
        None,
        "samples/step_000200_3.mp4",
        "samples/step_000200_4.mp4",
    ]


def test_ai_toolkit_staging_is_invisible_until_the_sample_is_published(
    client: TestClient, run: Path
) -> None:
    folder = run / "output" / RUN / "samples"
    staging = folder / ".tmp"
    staging.mkdir()
    name = "1797120000000__000000100_0.jpg"
    (staging / name).write_bytes(b"image")
    (folder / ".1797120000000__000000100_1.jpg").write_bytes(b"incomplete")
    checkpoint(run, 100)
    native = {
        "train": {"skip_first_sample": True},
        "sample": {
            "prompts": ["overridden"],
            "samples": [{"prompt": "face"}, {"prompt": "profile"}],
            "sample_every": 50,
            "sample_start_step": 100,
            "seed": 77,
        },
    }
    (run / "native-config.json").write_text(json.dumps({"config": {"process": [native]}}))
    grid = client.get(f"/runs/{RUN}/samples").json()
    assert grid["prompts"] == ["face", "profile"] and grid["seed"] == 77
    assert grid["sample_every"] == 50 and [row["step"] for row in grid["rows"]] == [100]
    assert [c["path"] for c in grid["rows"][0]["cells"]] == [None, None]
    (staging / name).rename(folder / name)
    [row] = client.get(f"/runs/{RUN}/samples").json()["rows"]
    assert [c["path"] for c in row["cells"]] == [f"{RUN}/samples/{name}", None]


def test_a_run_without_sampling_lists_its_checkpoints_and_expects_no_pictures(
    client: TestClient, run: Path
) -> None:
    (run / "run.json").write_text(json.dumps({"sample_every": 0, "sample_prompts": []}))
    saved = checkpoint(run, 250)
    grid = client.get(f"/runs/{RUN}/samples").json()
    assert grid["sample_every"] == 0
    assert [(row["step"], row["checkpoint"], row["cells"]) for row in grid["rows"]] == [
        (250, saved, [])
    ]


def test_a_kept_checkpoint_survives_the_trainer_pruning_it(client: TestClient, run: Path) -> None:
    saved = checkpoint(run, 250)
    sample(run, 250, 0)
    kept = client.post(f"/runs/{RUN}/kept-checkpoints", json={"path": saved})
    assert kept.status_code == 200 and kept.json() == {"path": f"_kept/{RUN}_000000250.safetensors"}
    # Keeping twice changes nothing.
    assert client.post(f"/runs/{RUN}/kept-checkpoints", json={"path": saved}).status_code == 200
    [row] = [row for row in client.get(f"/runs/{RUN}/samples").json()["rows"] if row["step"] == 250]
    assert row["kept"] is True and row["checkpoint"] == saved

    (run / "output" / saved).unlink()  # the trainer prunes its own copy
    # Rebuilt from the files alone, the row still has its checkpoint: the kept link.
    [row] = [row for row in client.get(f"/runs/{RUN}/samples").json()["rows"] if row["step"] == 250]
    assert row["kept"] is True and row["checkpoint"] == f"_kept/{RUN}_000000250.safetensors"
    # Keeping it again from that row changes nothing.
    again = client.post(f"/runs/{RUN}/kept-checkpoints", json={"path": row["checkpoint"]})
    assert again.status_code == 200 and again.json() == {"path": row["checkpoint"]}
    assert client.get(f"/runs/{RUN}/files/_kept/{RUN}_000000250.safetensors").content == (
        weights(None, b"weights at 250")
    )
    files = [file["path"] for file in client.get(f"/runs/{RUN}/files").json()["files"]]
    assert f"_kept/{RUN}_000000250.safetensors" in files


@pytest.mark.parametrize(
    "path",
    ["../../run.json", f"{RUN}/samples/1765500000__000000250_0.jpg", "_kept/missing.safetensors"],
)
def test_only_a_saved_checkpoint_of_this_run_can_be_kept(
    client: TestClient, run: Path, path: str
) -> None:
    sample(run, 250, 0)
    (run / "output" / "_kept").mkdir()
    (run / "output" / "_kept" / "x.safetensors").write_bytes(b"already kept")
    response = client.post(f"/runs/{RUN}/kept-checkpoints", json={"path": path})
    assert response.status_code in (404, 422)
    assert sorted(p.name for p in (run / "output" / "_kept").iterdir()) == ["x.safetensors"]


def test_a_run_id_ending_in_digits_does_not_turn_its_final_file_into_a_step(
    client: TestClient, settings: Settings
) -> None:
    dated = "portrait_20261213"
    run = settings.paths.run_dir(dated)
    (run / "output" / dated).mkdir(parents=True)
    (run / "run.json").write_text(
        json.dumps({"sample_prompts": PROMPTS, "sample_every": 250, "seed": 1, "steps": 500})
    )
    (run / "output" / dated / f"{dated}.safetensors").write_bytes(b"final")
    (run / "output" / dated / f"{dated}_000000250.safetensors").write_bytes(b"w")
    rows = client.get(f"/runs/{dated}/samples").json()["rows"]
    assert [row["step"] for row in rows] == [0, 250, 500]
    assert rows[2]["checkpoint"] == f"{dated}/{dated}.safetensors"
    assert rows[1]["checkpoint"] == f"{dated}/{dated}_000000250.safetensors"


def test_a_kept_ltx_checkpoint_is_never_the_resume_point(settings: Settings) -> None:
    settings.paths.ensure()
    run = settings.paths.run_dir(RUN)
    folder = run / "output" / "checkpoints"
    folder.mkdir(parents=True)
    newest = folder / "lora_weights_step_00250.safetensors"
    newest.write_bytes(weights(None))
    assert keep_checkpoint(RUN, run, "checkpoints/lora_weights_step_00250.safetensors") == (
        "_kept/lora_weights_step_00250.safetensors"
    )
    # The link shares the original's modification time and sorts after it by path.
    assert latest_checkpoint(run, "ltx", RUN) == newest.resolve()


def test_keeping_an_older_checkpoint_does_not_change_which_one_resume_picks(
    settings: Settings, run: Path
) -> None:
    old, new = checkpoint(run, 250), checkpoint(run, 500)
    # Creation order as AI Toolkit sees it: 250, then 500.
    before = {p: (run / "output" / p).stat().st_ctime_ns for p in (old, new)}
    picked = latest_checkpoint(run, "aitoolkit", RUN)
    assert picked == (run / "output" / new).resolve()

    keep_checkpoint(RUN, run, old)

    assert {p: (run / "output" / p).stat().st_ctime_ns for p in (old, new)} == before
    assert (run / "output" / old).stat().st_nlink == 1
    assert latest_checkpoint(run, "aitoolkit", RUN) == picked


def test_a_final_file_stays_at_the_step_it_was_saved_at_after_a_longer_resume(
    client: TestClient, run: Path
) -> None:
    # A sidecar with the same stem is visited first. Only the weights record their save step.
    (run / "output" / f"{RUN}.json").write_text("{}")
    final = run / "output" / RUN / f"{RUN}.safetensors"
    final.write_bytes(weights(750))
    kept = client.post(f"/runs/{RUN}/kept-checkpoints", json={"path": f"{RUN}/{RUN}.safetensors"})
    assert kept.json() == {"path": f"_kept/{RUN}_000000750.safetensors"}
    # The run is resumed toward 1500 steps: run.json changes, the old final file does not.
    (run / "run.json").write_text(
        json.dumps({"sample_prompts": PROMPTS, "sample_every": 250, "seed": 42, "steps": 1500})
    )
    rows = {row["step"]: row for row in client.get(f"/runs/{RUN}/samples").json()["rows"]}
    assert max(rows) == 750  # no rows for progress that has not happened
    assert rows[750]["kept"] is True and rows[750]["checkpoint"] == f"{RUN}/{RUN}.safetensors"
    # The trainer overwrites its final file at 1500; the kept copy still holds step 750.
    final.write_bytes(weights(1500, b"later"))
    rows = {row["step"]: row for row in client.get(f"/runs/{RUN}/samples").json()["rows"]}
    assert rows[750]["checkpoint"] == f"_kept/{RUN}_000000750.safetensors" and rows[750]["kept"]
    assert rows[1500]["checkpoint"] == f"{RUN}/{RUN}.safetensors" and not rows[1500]["kept"]


def test_a_checkpoint_still_being_written_is_not_kept(client: TestClient, run: Path) -> None:
    saved = checkpoint(run, 250)
    whole = (run / "output" / saved).read_bytes()
    (run / "output" / saved).write_bytes(whole[:-5])  # the trainer has not finished saving it
    early = client.post(f"/runs/{RUN}/kept-checkpoints", json={"path": saved})
    assert early.status_code == 422 and "still being written" in early.text
    assert not list((run / "output" / "_kept").iterdir())
    # Once the save is complete, keeping it works and holds the whole file.
    (run / "output" / saved).write_bytes(whole)
    assert client.post(f"/runs/{RUN}/kept-checkpoints", json={"path": saved}).status_code == 200
    assert (run / "output" / "_kept" / f"{RUN}_000000250.safetensors").read_bytes() == whole


def test_the_grid_shows_what_the_trainer_was_actually_told_to_sample(
    client: TestClient, run: Path
) -> None:
    # The request said four prompts every 250 steps on seed 42; the recipe overrode all three.
    native = {
        "config": {
            "process": [
                {
                    "train": {"disable_sampling": False},
                    "sample": {"prompts": ["profile"], "sample_every": 100, "seed": 99},
                }
            ]
        }
    }
    (run / "native-config.json").write_text(json.dumps(native))
    sample(run, 100, 0)
    grid = client.get(f"/runs/{RUN}/samples").json()
    assert (grid["prompts"], grid["sample_every"], grid["seed"]) == (["profile"], 100, 99)
    assert [row["step"] for row in grid["rows"]] == [0, 100]
    native["config"]["process"][0]["train"]["disable_sampling"] = True
    (run / "native-config.json").write_text(json.dumps(native))
    assert client.get(f"/runs/{RUN}/samples").json()["sample_every"] == 0


def test_two_keeps_of_one_checkpoint_at_once_both_succeed(run: Path) -> None:
    saved = checkpoint(run, 250)
    with ThreadPoolExecutor(max_workers=8) as pool:
        kept = list(pool.map(lambda _: keep_checkpoint(RUN, run, saved), range(8)))
    assert set(kept) == {f"_kept/{RUN}_000000250.safetensors"}
    # One whole copy and no leftovers from the requests that waited.
    assert [p.name for p in (run / "output" / "_kept").iterdir()] == [
        f"{RUN}_000000250.safetensors"
    ]
    assert (run / "output" / kept[0]).read_bytes() == (run / "output" / saved).read_bytes()


def test_a_run_named_kept_still_gets_a_real_copy(client: TestClient, settings: Settings) -> None:
    settings.paths.ensure()
    run = settings.paths.run_dir("kept")
    (run / "output" / "kept").mkdir(parents=True)
    (run / "run.json").write_text(json.dumps({"steps": 500}))
    own = run / "output" / "kept" / "kept_000000250.safetensors"
    own.write_bytes(weights(None))
    [row] = client.get("/runs/kept/samples").json()["rows"]
    assert row["kept"] is False and row["checkpoint"] == "kept/kept_000000250.safetensors"
    reply = client.post("/runs/kept/kept-checkpoints", json={"path": row["checkpoint"]})
    assert reply.json() == {"path": "_kept/kept_000000250.safetensors"}
    own.unlink()  # the trainer prunes its own file
    [row] = client.get("/runs/kept/samples").json()["rows"]
    assert row["kept"] is True and row["checkpoint"] == "_kept/kept_000000250.safetensors"


def test_a_file_pruned_while_the_grid_is_read_is_simply_absent(
    client: TestClient, run: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    gone, stays = checkpoint(run, 250), checkpoint(run, 500)
    real = Path.lstat

    def pruned_meanwhile(self: Path):  # type: ignore[no-untyped-def]
        if self.name == Path(gone).name:
            raise FileNotFoundError(self)
        return real(self)

    monkeypatch.setattr(Path, "lstat", pruned_meanwhile)
    reply = client.get(f"/runs/{RUN}/samples")
    assert reply.status_code == 200
    saved = {row["step"]: row["checkpoint"] for row in reply.json()["rows"]}
    assert saved[500] == stays and saved.get(250) is None


def test_an_ltx_run_shows_the_validation_settings_its_trainer_was_given(
    client: TestClient, run: Path
) -> None:
    yaml = pytest.importorskip("yaml")
    validation = {"prompts": ["profile"], "interval": 100, "seed": 99}
    (run / "config.yaml").write_text(yaml.safe_dump({"validation": validation}))
    grid = client.get(f"/runs/{RUN}/samples").json()
    assert (grid["prompts"], grid["sample_every"], grid["seed"]) == (["profile"], 100, 99)
    # A null interval is how the LTX trainer is told not to validate.
    (run / "config.yaml").write_text(
        yaml.safe_dump({"validation": {**validation, "interval": None}})
    )
    assert client.get(f"/runs/{RUN}/samples").json()["sample_every"] == 0


def test_a_final_file_overwritten_while_a_keep_waits_is_kept_under_its_own_step(
    run: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    final = run / "output" / RUN / f"{RUN}.safetensors"
    final.write_bytes(weights(500))

    class Waiting:
        """The wait behind another keep, during which the resumed trainer finishes at 1000."""

        def __enter__(self) -> None:
            final.write_bytes(weights(1000, b"later"))

        def __exit__(self, *exc: object) -> None:
            return None

    monkeypatch.setattr(samples, "_KEEPING", Waiting())
    kept = keep_checkpoint(RUN, run, f"{RUN}/{RUN}.safetensors")
    # The name says what the kept bytes are.
    assert kept == f"_kept/{RUN}_000001000.safetensors"
    assert (run / "output" / kept).read_bytes() == weights(1000, b"later")
