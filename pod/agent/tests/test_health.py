from __future__ import annotations

import os

import pytest

from podagent.settings import SettingsError, load_settings


def test_workspace_directories_are_created(client, settings) -> None:
    client.get("/health")
    for name in ("datasets", "runs", "models/hf-cache", "logs"):
        assert (settings.paths.workspace / name).is_dir()


def test_settings_refuse_without_token() -> None:
    with pytest.raises(SettingsError):
        load_settings({})
    with pytest.raises(SettingsError):
        load_settings({"PODAGENT_TOKEN": "short"})


def test_settings_captures_runpod_api_key_without_repr_leak() -> None:
    secret = "rpa_startup_secret_12345"
    settings = load_settings({"PODAGENT_TOKEN": "x" * 16, "RUNPOD_API_KEY": secret})
    assert settings.runpod_api_key == secret
    assert secret not in repr(settings)
    assert (
        load_settings({"PODAGENT_TOKEN": "x" * 16, "RUNPOD_API_KEY": "bad\nkey"}).runpod_api_key
        is None
    )


def test_startup_consumes_runpod_key_before_spawning_inventory(monkeypatch) -> None:
    monkeypatch.setenv("PODAGENT_TOKEN", "x" * 16)
    monkeypatch.setenv("RUNPOD_API_KEY", "fixture-only")
    assert load_settings().runpod_api_key == "fixture-only"
    assert "RUNPOD_API_KEY" not in os.environ
