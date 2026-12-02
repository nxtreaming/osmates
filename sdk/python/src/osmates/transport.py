from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
from collections.abc import Mapping, Sequence
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Protocol

from .errors import CommandLineError, InterruptedCallError, OSMatesNotFoundError, ProtocolError, error_from

IMAGE_PREFIX = "image: "
CANCEL_WAIT = 5.0


@dataclass(frozen=True)
class Image:
    data: bytes
    media_type: str


@dataclass(frozen=True)
class ToolResult:
    content: dict[str, Any]
    images: tuple[Image, ...] = field(default_factory=tuple)


class Transport(Protocol):
    def call(self, tool: str, arguments: Mapping[str, Any]) -> ToolResult: ...


def find_executable() -> str | None:
    found = shutil.which("osmates")
    if found:
        return found
    for candidate in (
        Path.home() / ".local/bin/osmates",
        Path("/Applications/OSMates.app/Contents/Helpers/osmates"),
    ):
        if os.access(candidate, os.X_OK):
            return str(candidate)
    return None


def _media_type(path: str) -> str:
    return "image/png" if path.endswith(".png") else "image/jpeg"


class CommandLine:
    # The agent command line of https://osmates.com/docs/agent-cli, with the arguments on standard input.
    def __init__(
        self,
        executable: str | os.PathLike[str] | None = None,
        *,
        timeout: float | None = None,
        keep_images: bool = False,
    ) -> None:
        self._executable = os.fspath(executable) if executable is not None else None
        self.timeout = timeout
        self.keep_images = keep_images

    @property
    def executable(self) -> str:
        if self._executable is None:
            self._executable = find_executable()
        if self._executable is None:
            raise OSMatesNotFoundError(
                "The osmates command was not found. Turn on osmates in Terminal in OSMates > Settings… > Command Line, "
                "or pass its path."
            )
        return self._executable

    def argv(self, tool: str) -> list[str]:
        return [self.executable, "agent", "call", tool, "-", "--json"]

    def call(self, tool: str, arguments: Mapping[str, Any]) -> ToolResult:
        payload = json.dumps(dict(arguments), ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        try:
            process = subprocess.Popen(
                self.argv(tool), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE
            )
        except OSError as error:
            raise OSMatesNotFoundError(f"The osmates command could not run: {error.strerror}.", tool=tool) from None
        with process:
            try:
                stdout, stderr = process.communicate(payload, timeout=self.timeout)
            except subprocess.TimeoutExpired:
                # SIGINT cancels the call so that held keys go up (ADR-0143 point 2); SIGKILL would leave them down.
                process.send_signal(signal.SIGINT)
                try:
                    process.communicate(timeout=CANCEL_WAIT)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.communicate()
                raise InterruptedCallError(f"{tool} did not finish within {self.timeout} seconds.", tool=tool) from None
        return parse_output(
            tool,
            process.returncode,
            stdout.decode("utf-8", "replace"),
            stderr.decode("utf-8", "replace"),
            keep_images=self.keep_images,
        )


def _json_line(text: str) -> dict[str, Any] | None:
    try:
        value = json.loads(text)
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


def _read_images(lines: Sequence[str], keep: bool) -> tuple[Image, ...]:
    images = []
    for line in lines:
        if not line.startswith(IMAGE_PREFIX):
            continue
        path = line[len(IMAGE_PREFIX) :]
        with open(path, "rb") as file:
            images.append(Image(file.read(), _media_type(path)))
        if not keep:
            try:
                os.unlink(path)
            except OSError:
                pass
    return tuple(images)


def parse_output(tool: str, status: int, stdout: str, stderr: str, *, keep_images: bool = False) -> ToolResult:
    lines = [line for line in stderr.splitlines() if line.strip()]
    if status == 0:
        content = _json_line(stdout.strip())
        if content is None:
            raise ProtocolError(f"{tool} printed no JSON object.", tool=tool, exit_status=status)
        return ToolResult(content, _read_images(lines, keep_images))
    if status == 64:
        raise CommandLineError(
            stderr.strip() or f"osmates refused the command line for {tool}.",
            kind="wrongInput",
            tool=tool,
            exit_status=status,
        )
    if status >= 128 or status < 0:
        raise InterruptedCallError(f"{tool} was ended by a signal.", tool=tool, exit_status=status)
    payload = _json_line(lines[-1]) if lines else None
    if payload is None:
        raise ProtocolError(
            f"{tool} exited {status} without an error object: {stderr.strip()[:500]}", tool=tool, exit_status=status
        )
    result = _json_line(stdout.strip()) if stdout.strip() else None
    raise error_from(payload, tool=tool, result=result, exit_status=status)
