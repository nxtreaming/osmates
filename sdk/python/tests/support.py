from __future__ import annotations

import importlib.metadata
import sys
from pathlib import Path

SOURCE = Path(__file__).resolve().parents[1] / "src"
if str(SOURCE) not in sys.path:
    sys.path.insert(0, str(SOURCE))

REPOSITORY = Path(__file__).resolve().parents[3]


class Clock:
    def __init__(self) -> None:
        self.now = 0.0
        self.slept: list = []

    def __call__(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.slept.append(seconds)
        self.now += seconds


# The vendor tests run against the versions pyproject.toml pins, and skip otherwise.
PINNED = {"anthropic": "2.8.0", "openai": "3.49.0", "harbor": "0.25.0"}


def pinned(package: str) -> bool:
    try:
        return importlib.metadata.version(package) == PINNED[package]
    except importlib.metadata.PackageNotFoundError:
        return False
