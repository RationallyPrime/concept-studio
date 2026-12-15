"""Shared fixtures for the agent test suite.

Test-only catalog entries launch stand-in children in a temporary workspace.
"""

from __future__ import annotations

import socket
from collections.abc import Iterator
from dataclasses import replace
from functools import partial
from pathlib import Path

import pytest
from fakes import FakeBackend, fake_argv
from fastapi import FastAPI
from fastapi.testclient import TestClient
from watchdog_fixtures import POD_ID

from podagent.app import create_app
from podagent.catalog import CATALOG
from podagent.settings import Paths, Settings

TOKEN = "test-token-0123456789"
AUTH = {"Authorization": f"Bearer {TOKEN}"}
GPU_COUNT = 2


@pytest.fixture
def settings(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Settings:
    monkeypatch.setenv("RUNPOD_POD_ID", POD_ID)
    return Settings(
        token=TOKEN,
        paths=Paths(workspace=tmp_path / "workspace", prefix=tmp_path / "opt"),
    )


@pytest.fixture
def simulated_services(monkeypatch: pytest.MonkeyPatch) -> None:
    """Keep production validation, preparation, environment and process management."""
    for name, spec in CATALOG.items():
        monkeypatch.setitem(
            CATALOG, name, replace(spec, available=lambda _: True, argv=partial(fake_argv, name))
        )


@pytest.fixture
def stubborn_vllm(simulated_services: None, monkeypatch: pytest.MonkeyPatch) -> None:
    spec = CATALOG["vllm"]
    monkeypatch.setitem(
        CATALOG, "vllm", replace(spec, argv=partial(fake_argv, "vllm", ignore_sigterm=True))
    )


@pytest.fixture
def app(settings: Settings, simulated_services: None) -> FastAPI:
    return create_app(settings, FakeBackend(GPU_COUNT))


@pytest.fixture
def client(app: FastAPI) -> Iterator[TestClient]:
    """Authenticated client over the 2-GPU fake app; leaving it runs the shutdown hook."""
    with TestClient(app, headers=AUTH) as client:
        yield client


@pytest.fixture
def anon_client(settings: Settings, simulated_services: None) -> Iterator[TestClient]:
    """No default bearer, over its own app (nothing is ever started through it)."""
    with TestClient(create_app(settings, FakeBackend(GPU_COUNT))) as client:
        yield client


@pytest.fixture
def tensorboard_port(monkeypatch: pytest.MonkeyPatch) -> int:
    """TensorBoard's port is fixed by the catalog (6006 on a pod, and the proxy's target); tests
    that start one move it to a free port so they never collide with each other or the host."""
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        port = int(sock.getsockname()[1])
    monkeypatch.setitem(CATALOG, "tensorboard", replace(CATALOG["tensorboard"], port=port))
    return port
