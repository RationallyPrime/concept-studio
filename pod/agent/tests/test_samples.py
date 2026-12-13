"""The sample grid: the same prompt down a column, the same step across a row, holes shown."""

from __future__ import annotations

import json
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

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


def checkpoint(run: Path, step: int) -> str:
    path = run / "output" / RUN / f"{RUN}_{step:09d}.safetensors"
    path.write_bytes(f"weights at {step}".encode())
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


def test_a_run_still_training_on_musubi_names_is_read_the_same_way(
    client: TestClient, run: Path
) -> None:
    folder = run / "output" / "sample"
    folder.mkdir()
    (folder / f"{RUN}_000100_01_20261212235959.png").write_bytes(b"x")
    (run / "output" / f"{RUN}-step00000100.safetensors").write_bytes(b"w")
    (run / "output" / f"{RUN}.safetensors").write_bytes(b"final")
    rows = {row["step"]: row for row in client.get(f"/runs/{RUN}/samples").json()["rows"]}
    assert rows[100]["cells"][1]["path"] == f"sample/{RUN}_000100_01_20261212235959.png"
    assert rows[100]["checkpoint"] == f"{RUN}-step00000100.safetensors"
    # The final file has no step in its name: it is the run's last step.
    assert rows[750]["checkpoint"] == f"{RUN}.safetensors"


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
    assert kept.status_code == 200 and kept.json() == {"path": f"kept/{RUN}_000000250.safetensors"}
    # Keeping twice changes nothing.
    assert client.post(f"/runs/{RUN}/kept-checkpoints", json={"path": saved}).status_code == 200
    [row] = [row for row in client.get(f"/runs/{RUN}/samples").json()["rows"] if row["step"] == 250]
    assert row["kept"] is True and row["checkpoint"] == saved

    (run / "output" / saved).unlink()  # the trainer prunes its own copy
    assert client.get(f"/runs/{RUN}/files/kept/{RUN}_000000250.safetensors").content == (
        b"weights at 250"
    )
    files = [file["path"] for file in client.get(f"/runs/{RUN}/files").json()["files"]]
    assert f"kept/{RUN}_000000250.safetensors" in files


@pytest.mark.parametrize(
    "path", ["../../run.json", f"{RUN}/samples/1765500000__000000250_0.jpg", "kept/x.safetensors"]
)
def test_only_a_saved_checkpoint_of_this_run_can_be_kept(
    client: TestClient, run: Path, path: str
) -> None:
    sample(run, 250, 0)
    (run / "output" / "kept").mkdir()
    (run / "output" / "kept" / "x.safetensors").write_bytes(b"already kept")
    response = client.post(f"/runs/{RUN}/kept-checkpoints", json={"path": path})
    assert response.status_code in (404, 422)
    assert sorted(p.name for p in (run / "output" / "kept").iterdir()) == ["x.safetensors"]
