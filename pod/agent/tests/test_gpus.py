"""GPU inventory backends (POD-SPEC §5): the pure parser on fixtures, and ``NvidiaSmiBackend``
with ``subprocess.run`` monkeypatched so no test ever runs a binary."""

from __future__ import annotations

import subprocess
from unittest.mock import Mock

import pytest

from podagent.gpus import (
    NVIDIA_SMI_ARGV,
    NVIDIA_SMI_TIMEOUT_S,
    InventoryUnavailable,
    NvidiaSmiBackend,
    parse_nvidia_smi,
)

# --- fixtures: what `nvidia-smi --query-gpu=index,name,memory.total,memory.used,uuid
# --format=csv,noheader,nounits` prints -------------------------------------------------------

ONE_GPU = "0, NVIDIA A100 80GB PCIe, 81920, 61440, GPU-0a1b2c3d-0000-1111-2222-333344445555\n"

TWO_GPUS = (
    "0, NVIDIA A100 80GB PCIe, 81920, 61440, GPU-0a1b2c3d-0000-1111-2222-333344445555\n"
    "1, NVIDIA A100 80GB PCIe, 81920, 0, GPU-0a1b2c3d-0000-1111-2222-333344445556\n"
)


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("", []),
        ("  \n\n", []),
        (ONE_GPU, [(0, 61440, "GPU-0a1b2c3d-0000-1111-2222-333344445555")]),
        (
            "\n  " + TWO_GPUS.strip().replace("\n", "  \r\n\n"),
            [
                (0, 61440, "GPU-0a1b2c3d-0000-1111-2222-333344445555"),
                (1, 0, "GPU-0a1b2c3d-0000-1111-2222-333344445556"),
            ],
        ),
    ],
)
def test_parse_inventory(text, expected):
    gpus = parse_nvidia_smi(text)
    assert [(g.index, g.memory_used_mib, g.uuid) for g in gpus] == expected
    assert all(g.name == "NVIDIA A100 80GB PCIe" and g.memory_total_mib == 81920 for g in gpus)


def test_parse_unavailable_uuid_becomes_none() -> None:
    for token in ("[N/A]", "[Not Supported]", "N/A"):
        (gpu,) = parse_nvidia_smi(f"0, NVIDIA A100 80GB PCIe, 81920, 0, {token}\n")
        assert gpu.uuid is None, token
    (gpu,) = parse_nvidia_smi("0, NVIDIA A100 80GB PCIe, 81920, 0, \n")
    assert gpu.uuid is None


@pytest.mark.parametrize(
    "bad_line",
    [
        "0, NVIDIA A100 80GB PCIe, 81920, 61440",  # 4 fields
        "0, NVIDIA A100 80GB PCIe, 81920, 61440, GPU-x, extra",  # 6 fields
        "garbage",  # 1 field
        "x, NVIDIA A100 80GB PCIe, 81920, 61440, GPU-x",  # index not an integer
        "0, NVIDIA A100 80GB PCIe, 81920 MiB, 61440, GPU-x",  # units slipped in
        "0, NVIDIA A100 80GB PCIe, 81920, [N/A], GPU-x",  # memory.used unavailable
        "0, , 81920, 61440, GPU-x",  # empty name
    ],
)
def test_parse_malformed_line_raises_naming_it(bad_line: str) -> None:
    with pytest.raises(ValueError, match="nvidia-smi line 2") as info:
        parse_nvidia_smi(ONE_GPU + bad_line + "\n")
    assert bad_line.strip() in str(info.value)


def test_parse_names_with_commas_are_not_supported() -> None:
    # nvidia-smi does not quote CSV fields; a comma inside a name (MIG-style instance names)
    # breaks the field count. Quoting does not rescue it either: treated as malformed.
    unquoted = "0, NVIDIA A100 80GB PCIe MIG 1g.10gb, Instance 3, 9728, 0, MIG-abc\n"
    quoted = '0, "NVIDIA A100 80GB PCIe, MIG 1g.10gb", 9728, 0, MIG-abc\n'
    for text in (unquoted, quoted):
        with pytest.raises(ValueError, match="expected 5 fields"):
            parse_nvidia_smi(text)


def test_backend_reads_each_time_and_distinguishes_empty_inventory(monkeypatch):
    run = Mock(
        side_effect=[
            subprocess.CompletedProcess([], 0, stdout=""),
            subprocess.CompletedProcess([], 0, stdout=TWO_GPUS),
        ]
    )
    monkeypatch.setattr(subprocess, "run", run)
    backend = NvidiaSmiBackend()
    assert backend.list_gpus() == []
    assert [gpu.index for gpu in backend.list_gpus()] == [0, 1]
    assert run.call_args.args == (list(NVIDIA_SMI_ARGV),)
    assert not run.call_args.kwargs.get("shell")
    assert run.call_args.kwargs["timeout"] == NVIDIA_SMI_TIMEOUT_S


@pytest.mark.parametrize(
    ("outcome", "reason"),
    [
        (FileNotFoundError(), "not found"),
        (PermissionError("denied"), "denied"),
        (subprocess.TimeoutExpired(NVIDIA_SMI_ARGV, NVIDIA_SMI_TIMEOUT_S), "10 s"),
        (subprocess.CompletedProcess([], 9, stdout="", stderr="driver error"), "driver error"),
        (subprocess.CompletedProcess([], 1, stdout=ONE_GPU, stderr=""), "status 1"),
        (subprocess.CompletedProcess([], 0, stdout="No devices were found"), "not understood"),
    ],
)
def test_driver_failure_never_reports_an_empty_inventory(monkeypatch, outcome, reason):
    monkeypatch.setattr(subprocess, "run", Mock(side_effect=[outcome]))
    with pytest.raises(InventoryUnavailable, match=reason):
        NvidiaSmiBackend().list_gpus()
