"""Exercise every script copied by Dockerfile.base under python -I --help without runpod."""

from __future__ import annotations

import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
SCRIPTS = REPO / "pod/scripts"
SERVERLESS_WORKERS = ("refpack_serverless.py", "render_serverless.py", "ltx_serverless.py")


def test_every_dockerfile_base_script_answers_isolated_help(tmp_path: Path) -> None:
    # Mirror the exact /opt/pod layout that pod/images/Dockerfile.base builds before its --help loop.
    staged_scripts = tmp_path / "opt/pod/scripts"
    staged_podagent = tmp_path / "opt/pod/agent/src/podagent"
    staged_scripts.mkdir(parents=True)
    staged_podagent.mkdir(parents=True)

    copied_scripts = sorted(SCRIPTS.glob("*.py"))
    assert copied_scripts
    for script in copied_scripts:
        shutil.copy2(script, staged_scripts / script.name)

    for resource in (
        "app/Sources/ConceptStudio/Resources/Training/h3-recipe-fields.json",
        "app/Sources/ConceptStudio/Resources/Training/model-table.json",
    ):
        source = REPO / resource
        shutil.copy2(source, staged_scripts / source.name)

    for rule_file in ("ltx_rules.py", "musubi_rules.py", "checkpoint_spool.py"):
        shutil.copy2(REPO / "pod/agent/src/podagent" / rule_file, staged_podagent / rule_file)

    failures: list[str] = []
    for script in sorted(staged_scripts.glob("*.py")):
        result = subprocess.run(
            [sys.executable, "-I", str(script), "--help"],
            cwd=tmp_path,
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode != 0:
            failures.append(f"{script.name}: exit {result.returncode}\n{result.stderr.strip()}")
    # Also verify the serverless workers with -S (no site-packages, so third-party SDKs like runpod cannot load).
    for worker_name in SERVERLESS_WORKERS:
        worker = staged_scripts / worker_name
        assert worker.is_file()
        result = subprocess.run(
            [sys.executable, "-I", "-S", str(worker), "--help"],
            cwd=tmp_path,
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode != 0:
            failures.append(
                f"{worker_name} (-I -S): exit {result.returncode}\n{result.stderr.strip()}"
            )
    assert not failures, "\n".join(failures)
