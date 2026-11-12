from __future__ import annotations

from collections.abc import Mapping
from dataclasses import dataclass
from typing import Any

PLUGIN = "osmates"


def _section(value: Any, key: str) -> Mapping[str, Any]:
    found = value.get(key) if isinstance(value, Mapping) else None
    return found if isinstance(found, Mapping) else {}


def _text(value: Any) -> str:
    return value.strip() if isinstance(value, str) else ""


def flag(value: Any, default: bool) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, str) and value.strip():
        return value.strip().lower() not in {"0", "false", "no", "off"}
    return default


# plugins.entries.osmates.settings in Hermes' config.yaml, as plugin.yaml's config_schema declares them.
@dataclass(frozen=True)
class Settings:
    machine: str = ""
    snapshot: str = ""
    user: str = ""
    sandbox: bool = False
    persistent: bool = True

    @classmethod
    def from_config(cls, config: Mapping[str, Any]) -> Settings:
        values = _section(_section(_section(config, "plugins"), "entries").get(PLUGIN), "settings")
        persistent = _section(config, "terminal").get("container_persistent", True)
        return cls(
            machine=_text(values.get("machine")),
            snapshot=_text(values.get("snapshot")),
            user=_text(values.get("user")),
            sandbox=flag(values.get("sandbox"), False),
            persistent=flag(persistent, True),
        )

    @property
    def source(self) -> str:
        return self.machine or "the template for agents"


def read_settings() -> Settings:
    from hermes_cli.config import load_config_readonly

    return Settings.from_config(load_config_readonly())
