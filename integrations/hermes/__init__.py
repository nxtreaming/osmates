from __future__ import annotations

from typing import Any


def register(ctx: Any) -> None:
    from .provider import OSMatesProvider

    ctx.register_terminal_environment_provider(OSMatesProvider())
