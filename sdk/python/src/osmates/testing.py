from __future__ import annotations

import copy
from collections.abc import Mapping, Sequence
from typing import Any, Callable, Union

from .errors import OSMatesError, error_from
from .transport import Image, ToolResult

Answer = Union[ToolResult, Mapping[str, Any], OSMatesError, Callable[[dict[str, Any]], Any]]

PNG = (
    b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89"
    b"\x00\x00\x00\rIDATx\x9cc\xf8\x0f\x00\x00\x01\x01\x00\x05\x18\xd8N\x00\x00\x00\x00IEND\xaeB`\x82"
)


def failure(code: str, *, kind: str = "failed", message: str | None = None, **fields: Any) -> OSMatesError:
    return error_from({"error": {"code": code, "kind": kind, "message": message or code, "actions": []}, **fields})


def screenshot(width: int = 1280, height: int = 800, *, frame_id: str = "e1-1", scale: float = 1.5) -> ToolResult:
    return ToolResult(
        {
            "frameId": frame_id,
            "width": width,
            "height": height,
            "displayWidth": int(width * scale),
            "displayHeight": int(height * scale),
            "scale": scale,
            "format": "png",
        },
        (Image(PNG, "image/png"),),
    )


def exec_result(
    stdout: str | bytes = "", stderr: str | bytes = "", *, exit_code: int = 0, job: str = "job-1"
) -> dict[str, Any]:
    def stream(value: str | bytes) -> dict[str, Any]:
        data = value.encode() if isinstance(value, str) else value
        return {"guestData": data.decode("utf-8", "replace"), "bytes": len(data), "shown": len(data)}

    return {
        "job": job,
        "exitCode": exit_code,
        "stdout": stream(stdout),
        "stderr": stream(stderr),
        "timedOut": False,
        "verification": {"status": "verified", "evidence": "exit"},
    }


class FakeTransport:
    # Answers each tool from a queue the test fills, or from a default per tool, and keeps every call it got.
    def __init__(self, defaults: Mapping[str, Answer] | None = None) -> None:
        self.calls: list[tuple[str, dict[str, Any]]] = []
        self._queues: dict[str, list[Answer]] = {}
        self._defaults: dict[str, Answer] = dict(defaults or {})

    def answer(self, tool: str, *answers: Answer) -> FakeTransport:
        self._queues.setdefault(tool, []).extend(answers)
        return self

    def default(self, tool: str, answer: Answer) -> FakeTransport:
        self._defaults[tool] = answer
        return self

    def tools(self) -> list[str]:
        return [tool for tool, _ in self.calls]

    def arguments(self, tool: str) -> list[dict[str, Any]]:
        return [arguments for name, arguments in self.calls if name == tool]

    def pending(self) -> dict[str, int]:
        return {tool: len(queue) for tool, queue in self._queues.items() if queue}

    def call(self, tool: str, arguments: Mapping[str, Any]) -> ToolResult:
        given = copy.deepcopy(dict(arguments))
        self.calls.append((tool, given))
        queue = self._queues.get(tool)
        if queue:
            answer = queue.pop(0)
        elif tool in self._defaults:
            answer = self._defaults[tool]
        else:
            raise AssertionError(f"FakeTransport has no answer for {tool} {given}")
        if callable(answer) and not isinstance(answer, (ToolResult, OSMatesError)):
            answer = answer(given)
        if isinstance(answer, OSMatesError):
            raise answer
        if isinstance(answer, ToolResult):
            return answer
        return ToolResult(dict(answer))


def calls_of(transport: FakeTransport, tools: Sequence[str]) -> list[str]:
    return [tool for tool in transport.tools() if tool in tools]
