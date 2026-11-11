from __future__ import annotations

import base64
from collections.abc import Mapping
from dataclasses import dataclass, field
from typing import Any

from .transport import Image


@dataclass(frozen=True)
class MachineStatus:
    name: str
    id: str
    state: str
    raw: dict[str, Any] = field(repr=False)

    @classmethod
    def from_json(cls, fields: Mapping[str, Any]) -> MachineStatus:
        return cls(str(fields.get("name", "")), str(fields.get("id", "")), str(fields.get("state", "")), dict(fields))


@dataclass(frozen=True)
class Template:
    name: str
    id: str
    operating_system: str
    raw: dict[str, Any] = field(repr=False)

    @classmethod
    def from_json(cls, fields: Mapping[str, Any]) -> Template:
        return cls(
            str(fields.get("name", "")),
            str(fields.get("id", "")),
            str(fields.get("operatingSystem", "")),
            dict(fields),
        )


@dataclass(frozen=True)
class Snapshot:
    name: str
    id: str
    includes_memory: bool
    created_at: str
    raw: dict[str, Any] = field(repr=False)

    @classmethod
    def from_json(cls, fields: Mapping[str, Any]) -> Snapshot:
        return cls(
            str(fields.get("name", "")),
            str(fields.get("id", "")),
            bool(fields.get("includesMemory", False)),
            str(fields.get("createdAt", "")),
            dict(fields),
        )


@dataclass(frozen=True)
class Screenshot:
    data: bytes = field(repr=False)
    media_type: str
    width: int
    height: int
    frame_id: str | None
    display_width: int
    display_height: int
    scale: float
    region: tuple[int, ...] | None = None

    @classmethod
    def from_result(cls, fields: Mapping[str, Any], image: Image) -> Screenshot:
        region = fields.get("region")
        return cls(
            image.data,
            image.media_type,
            int(fields.get("width", 0)),
            int(fields.get("height", 0)),
            fields.get("frameId"),
            int(fields.get("displayWidth", 0)),
            int(fields.get("displayHeight", 0)),
            float(fields.get("scale", 1)),
            tuple(int(value) for value in region) if isinstance(region, list) else None,
        )

    def base64(self) -> str:
        return base64.b64encode(self.data).decode("ascii")

    def data_url(self) -> str:
        return f"data:{self.media_type};base64,{self.base64()}"


@dataclass(frozen=True)
class Verification:
    status: str
    evidence: str

    @classmethod
    def from_json(cls, fields: Any) -> Verification | None:
        if not isinstance(fields, Mapping):
            return None
        return cls(str(fields.get("status", "")), str(fields.get("evidence", "")))


@dataclass(frozen=True)
class ActionsResult:
    performed: int
    verification: Verification | None
    cursor: tuple[int, int] | None
    screenshots: tuple[Screenshot, ...]
    raw: dict[str, Any] = field(repr=False)


@dataclass(frozen=True)
class TypingResult:
    method: str
    verification: Verification | None


@dataclass(frozen=True)
class ExecResult:
    exit_code: int | None
    stdout: bytes
    stderr: bytes
    timed_out: bool
    signal: int | None
    job: str
    raw: dict[str, Any] = field(repr=False)

    @property
    def ok(self) -> bool:
        return self.exit_code == 0 and not self.timed_out and self.signal is None

    @property
    def stdout_text(self) -> str:
        return self.stdout.decode("utf-8", "replace")

    @property
    def stderr_text(self) -> str:
        return self.stderr.decode("utf-8", "replace")


@dataclass(frozen=True)
class RunResult(ExecResult):
    clone: str = ""
    machine: str = ""


@dataclass(frozen=True)
class StopResult:
    outcome: str
    detail: str | None
