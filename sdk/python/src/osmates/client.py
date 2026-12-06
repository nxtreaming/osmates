from __future__ import annotations

import base64
import math
import time
from collections.abc import Iterable, Mapping, Sequence
from typing import Any, Callable

from .errors import ApprovalPendingError, OSMatesError, ProtocolError
from .results import (
    ActionsResult,
    ExecResult,
    MachineStatus,
    RunResult,
    Screenshot,
    Snapshot,
    StopResult,
    Template,
    TypingResult,
    Verification,
)
from .transport import CommandLine, ToolResult, Transport

Point = tuple[float, float]
Paths = Sequence[tuple[str, str]]

# A long tool answers within wait_seconds, at most 30, or with its job; job_status waits as long for it.
LONG_WAIT = 30
# job_cancel returns before the job has ended, so a cancelled job gets a short wait for its final state and output.
CANCEL_WAIT = 5
# What a question on the Mac waits for before it expires (https://osmates.com/docs/sdk).
APPROVAL_TIMEOUT = 600.0
EXEC_TIMEOUT_LIMIT = 3600
OUTPUT_PAGE = 32768


def _is_pending_job(content: Mapping[str, Any]) -> bool:
    return set(content) == {"job", "state"} and content.get("state") == "running"


def _payload(fields: Any) -> bytes:
    if not isinstance(fields, Mapping):
        return b""
    value = str(fields.get("guestData", ""))
    if fields.get("encoding") == "base64":
        return base64.b64decode(value)
    return value.encode("utf-8")


def _shown(fields: Any) -> tuple[int, int]:
    if not isinstance(fields, Mapping):
        return 0, 0
    return int(fields.get("shown", 0)), int(fields.get("bytes", 0))


def _pairs(paths: Paths | None, first: str, second: str) -> list[dict[str, str]]:
    return [{first: str(a), second: str(b)} for a, b in paths or ()]


def _drop_none(arguments: Mapping[str, Any]) -> dict[str, Any]:
    return {key: value for key, value in arguments.items() if value is not None}


def _exec_arguments(
    argv: Sequence[str],
    cwd: str | None,
    env: Mapping[str, str] | None,
    user: str | None,
    stdin: str | None,
    desktop: bool | None,
    architecture: str | None,
    timeout: float | None,
) -> dict[str, Any]:
    return {
        "argv": list(argv),
        "cwd": cwd,
        "env": [f"{key}={value}" for key, value in (env or {}).items()] or None,
        "user": user,
        "stdin": stdin,
        "desktop": desktop,
        "architecture": architecture,
        "timeout_seconds": max(1, math.ceil(timeout)) if timeout is not None else None,
    }


def _exec_result(client: OSMates, content: dict[str, Any]) -> ExecResult:
    stdout, stderr = client._full_output(content)
    return ExecResult(
        exit_code=content.get("exitCode"),
        stdout=stdout,
        stderr=stderr,
        timed_out=bool(content.get("timedOut", False)),
        signal=content.get("signal"),
        job=str(content.get("job", "")),
        raw=content,
    )


class OSMates:
    def __init__(
        self,
        transport: Transport | None = None,
        *,
        approval_timeout: float = APPROVAL_TIMEOUT,
        clock: Callable[[], float] = time.monotonic,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        self.transport: Transport = transport if transport is not None else CommandLine()
        self.approval_timeout = approval_timeout
        self._clock = clock
        self._sleep = sleep

    # The person answers OSMates' question on the Mac; the same call again finds it and waits for the answer.
    def call_result(self, tool: str, arguments: Mapping[str, Any] | None = None, *, follow: bool = True) -> ToolResult:
        arguments = dict(arguments or {})
        deadline = self._clock() + self.approval_timeout
        while True:
            try:
                result = self.transport.call(tool, arguments)
                break
            except ApprovalPendingError:
                if self._clock() >= deadline:
                    raise
                self._sleep(1.0)
        while follow and _is_pending_job(result.content):
            result = self.call_result(
                "job_status", {"job": result.content["job"], "wait_seconds": LONG_WAIT}, follow=False
            )
        return result

    def call(self, tool: str, arguments: Mapping[str, Any] | None = None, *, follow: bool = True) -> dict[str, Any]:
        return self.call_result(tool, arguments, follow=follow).content

    def machines(self, *, include_stopped: bool = True) -> list[MachineStatus]:
        content = self.call("vm_list", {"include_stopped": include_stopped})
        return [MachineStatus.from_json(fields) for fields in content.get("machines", [])]

    def templates(self) -> list[Template]:
        content = self.call("vm_list", {"include_stopped": True})
        return [Template.from_json(fields) for fields in content.get("templates", [])]

    def machine(self, name: str) -> Machine:
        return Machine(self, name)

    def create(self, name: str, *, image: str | None = None, template: str | None = None, **options: Any) -> Machine:
        if template is not None:
            if image is not None:
                raise ValueError("Give an image or a template, not both.")
            return self.clone(template, name, **options)
        arguments = _drop_none({"name": name, "image": image, **options})
        arguments.setdefault("wait_seconds", LONG_WAIT)
        content = self.call("vm_create", arguments)
        return Machine(self, str(content.get("name", name)))

    def clone(
        self,
        source: str | None,
        name: str,
        *,
        snapshot: str | None = None,
        ephemeral: bool | None = None,
        bind_to_session: bool | None = None,
        preset: str | None = None,
        egress_mode: str | None = None,
    ) -> Machine:
        content = self.call(
            "vm_clone",
            _drop_none(
                {
                    "source": source,
                    "name": name,
                    "snapshot": snapshot,
                    "ephemeral": ephemeral,
                    "bind_to_session": bind_to_session,
                    "preset": preset,
                    "egress_mode": egress_mode,
                }
            ),
        )
        return Machine(self, str(content.get("name", name)))

    def run(
        self,
        argv: Sequence[str],
        *,
        source: str | None = None,
        snapshot: str | None = None,
        copy_in: Paths | None = None,
        copy_out: Paths | None = None,
        workspace: Mapping[str, str] | None = None,
        cwd: str | None = None,
        env: Mapping[str, str] | None = None,
        user: str | None = None,
        desktop: bool | None = None,
        timeout: int | None = None,
        queue: bool | None = None,
    ) -> RunResult:
        arguments = _drop_none(
            {
                "argv": list(argv),
                "source": source,
                "snapshot": snapshot,
                "copy_in": _pairs(copy_in, "host_path", "guest_path") or None,
                "copy_out": [{"guest_path": str(guest), "host_path": str(host)} for guest, host in copy_out or ()]
                or None,
                "workspace": dict(workspace) if workspace else None,
                "cwd": cwd,
                "env": [f"{key}={value}" for key, value in (env or {}).items()] or None,
                "user": user,
                "desktop": desktop,
                "timeout_seconds": timeout,
                "queue": queue,
                "wait_seconds": LONG_WAIT,
            }
        )
        content = self.call("vm_run", arguments)
        stdout, stderr = self._full_output(content)
        return RunResult(
            exit_code=content.get("exitCode"),
            stdout=stdout,
            stderr=stderr,
            timed_out=bool(content.get("timedOut", False)),
            signal=content.get("signal"),
            job=str(content.get("job", "")),
            raw=content,
            clone=str(content.get("clone", "")),
            machine=str(content.get("machine", "")),
        )

    def job_status(self, job: str, *, wait_seconds: int = 0) -> dict[str, Any]:
        return self.call("job_status", {"job": job, "wait_seconds": wait_seconds}, follow=False)

    def cancel_job(self, job: str) -> dict[str, Any]:
        return self.call("job_cancel", {"job": job})

    def _full_output(self, content: Mapping[str, Any]) -> tuple[bytes, bytes]:
        return self._stream(content, "stdout"), self._stream(content, "stderr")

    # A stream the result does not carry, as after a cancel, is read from its start until its end.
    def _stream(self, content: Mapping[str, Any], stream: str) -> bytes:
        fields = content.get(stream)
        data = _payload(fields)
        shown, total = _shown(fields)
        known = isinstance(fields, Mapping)
        job = content.get("job")
        offset = shown
        while job and (offset < total or not known):
            page = self.call(
                "job_output", {"job": job, "stream": stream, "offset": offset, "max_bytes": OUTPUT_PAGE}, follow=False
            )
            data += _payload(page.get("data"))
            following = int(page.get("nextOffset", offset))
            if following <= offset or page.get("end"):
                break
            offset = following
        return data


class Machine:
    def __init__(self, client: OSMates, name: str) -> None:
        self.client = client
        self.name = name

    def __repr__(self) -> str:
        return f"Machine({self.name!r})"

    def _call(self, tool: str, arguments: Mapping[str, Any] | None = None, **kwargs: Any) -> dict[str, Any]:
        return self.client.call(tool, {"vm": self.name, **_drop_none(dict(arguments or {}))}, **kwargs)

    def info(self) -> dict[str, Any]:
        return self._call("vm_info")

    def status(self) -> MachineStatus:
        return MachineStatus.from_json(self.info().get("status", {}))

    def start(
        self,
        *,
        open_window: bool | None = None,
        wait_for: str | None = None,
        queue: bool | None = None,
        network: bool | None = None,
        recovery: bool | None = None,
    ) -> MachineStatus:
        content = self.client.call(
            "vm_start",
            _drop_none(
                {
                    "name": self.name,
                    "open_window": open_window,
                    "wait_for": wait_for,
                    "queue": queue,
                    "network": network,
                    "recovery": recovery,
                    "wait_seconds": LONG_WAIT,
                }
            ),
        )
        return MachineStatus.from_json(content)

    def stop(self, *, force: bool | None = None, discard_memory: bool | None = None) -> StopResult:
        content = self._call("vm_stop", {"force": force, "discard_memory": discard_memory})
        return StopResult(str(content.get("outcome", "")), content.get("detail"))

    def delete(self) -> None:
        self._call("vm_delete", {"wait_seconds": LONG_WAIT})

    def snapshot(self, name: str | None = None, *, include_memory: bool | None = None) -> Snapshot:
        content = self._call("vm_snapshot", {"name": name, "include_memory": include_memory, "wait_seconds": LONG_WAIT})
        return Snapshot.from_json(content)

    def snapshots(self) -> list[Snapshot]:
        content = self._call("vm_snapshots")
        return [Snapshot.from_json(item.get("record", {})) for item in content.get("snapshots", [])]

    def revert(self, snapshot: str) -> dict[str, Any]:
        return self._call("vm_revert", {"snapshot": snapshot, "wait_seconds": LONG_WAIT})

    def clone(self, name: str, **options: Any) -> Machine:
        return self.client.clone(self.name, name, **options)

    def exec(
        self,
        argv: Sequence[str],
        *,
        cwd: str | None = None,
        env: Mapping[str, str] | None = None,
        user: str | None = None,
        stdin: str | None = None,
        timeout: float | None = 600,
        desktop: bool | None = None,
        architecture: str | None = None,
    ) -> ExecResult:
        # Without a limit, or past what vm_exec takes, the program runs as a background job that this call follows.
        if timeout is None or timeout > EXEC_TIMEOUT_LIMIT:
            started = self.start_exec(
                argv, cwd=cwd, env=env, user=user, stdin=stdin, desktop=desktop, architecture=architecture
            )
            return started.result(timeout)
        arguments = _exec_arguments(argv, cwd, env, user, stdin, desktop, architecture, timeout)
        arguments["wait_seconds"] = LONG_WAIT
        return _exec_result(self.client, self._call("vm_exec", arguments))

    def start_exec(
        self,
        argv: Sequence[str],
        *,
        cwd: str | None = None,
        env: Mapping[str, str] | None = None,
        user: str | None = None,
        stdin: str | None = None,
        timeout: float | None = None,
        desktop: bool | None = None,
        architecture: str | None = None,
    ) -> Execution:
        if timeout is not None and not 0 < timeout <= EXEC_TIMEOUT_LIMIT:
            raise ValueError(f"timeout is more than 0 and at most {EXEC_TIMEOUT_LIMIT} seconds, or None.")
        arguments = _exec_arguments(argv, cwd, env, user, stdin, desktop, architecture, timeout)
        arguments["background"] = True
        started = self._call("vm_exec", arguments, follow=False)
        job = started.get("job")
        if not isinstance(job, str) or not job:
            raise ProtocolError("vm_exec started no job.", tool="vm_exec")
        return Execution(self, job)

    def screenshot(
        self,
        *,
        max_long_edge: int | None = None,
        format: str | None = None,
        region: Sequence[float] | None = None,
        coordinate_space: str | None = None,
        screenshot_width: int | None = None,
    ) -> Screenshot:
        result = self.client.call_result(
            "screen_capture",
            _drop_none(
                {
                    "vm": self.name,
                    "max_long_edge": max_long_edge,
                    "format": format,
                    "region": list(region) if region is not None else None,
                    "coordinate_space": coordinate_space,
                    "screenshot_width": screenshot_width,
                }
            ),
        )
        if not result.images:
            raise OSMatesError("screen_capture returned no image.", tool="screen_capture")
        return Screenshot.from_result(result.content, result.images[0])

    def wait_screen(
        self,
        *,
        until: str | None = None,
        timeout: int | None = None,
        quiet_ms: int | None = None,
        since_frame: str | None = None,
    ) -> dict[str, Any]:
        return self._call(
            "screen_wait",
            {
                "until": until,
                "timeout_seconds": timeout,
                "quiet_ms": quiet_ms,
                "since_frame": since_frame,
                "screenshot": False,
            },
        )

    def actions(
        self,
        actions: Iterable[Mapping[str, Any]],
        *,
        frame_id: str | None = None,
        coordinate_space: str | None = None,
        screenshot_width: int | None = None,
        screenshot_after: bool | None = None,
        max_long_edge: int | None = None,
        format: str | None = None,
    ) -> ActionsResult:
        result = self.client.call_result(
            "input_actions",
            _drop_none(
                {
                    "vm": self.name,
                    "actions": [dict(action) for action in actions],
                    "frame_id": frame_id,
                    "coordinate_space": coordinate_space,
                    "screenshot_width": screenshot_width,
                    "screenshot_after": screenshot_after,
                    "max_long_edge": max_long_edge,
                    "format": format,
                }
            ),
        )
        content = result.content
        cursor = content.get("cursor")
        shots = content.get("screenshots", [])
        return ActionsResult(
            performed=int(content.get("performed", 0)),
            verification=Verification.from_json(content.get("verification")),
            cursor=(int(cursor["x"]), int(cursor["y"])) if isinstance(cursor, Mapping) else None,
            screenshots=tuple(Screenshot.from_result(fields, image) for fields, image in zip(shots, result.images)),
            raw=content,
        )

    def click(
        self,
        x: float,
        y: float,
        *,
        button: str | None = None,
        count: int = 1,
        holding: str | Sequence[str] | None = None,
        **options: Any,
    ) -> ActionsResult:
        names = {1: "click", 2: "double_click", 3: "triple_click"}
        if count not in names:
            raise ValueError("count is 1, 2 or 3.")
        action: dict[str, Any] = {"action": names[count], "coordinate": [x, y]}
        if button is not None:
            action["button"] = button
        if holding:
            action["keys"] = holding.split("+") if isinstance(holding, str) else list(holding)
        return self.actions([action], **options)

    def move(self, x: float, y: float, **options: Any) -> ActionsResult:
        return self.actions([{"action": "mouse_move", "coordinate": [x, y]}], **options)

    def drag(
        self, points: Sequence[Point], *, holding: str | Sequence[str] | None = None, **options: Any
    ) -> ActionsResult:
        if len(points) < 2:
            raise ValueError("A drag needs at least two points.")
        action: dict[str, Any] = {"action": "left_click_drag", "path": [{"x": x, "y": y} for x, y in points]}
        if holding:
            action["keys"] = holding.split("+") if isinstance(holding, str) else list(holding)
        return self.actions([action], **options)

    def scroll(self, x: float, y: float, *, dx: float = 0, dy: float = 0, **options: Any) -> ActionsResult:
        # dx and dy count wheel notches, as `osmates agent scroll` does; input_actions takes 100 pixels a notch.
        return self.actions(
            [{"action": "scroll", "coordinate": [x, y], "scroll_x": dx * 100, "scroll_y": dy * 100}], **options
        )

    def key(self, *keys: str, repeat: int = 1, **options: Any) -> ActionsResult:
        if not keys:
            raise ValueError("Name at least one key, such as ctrl+c.")
        steps: list[dict[str, Any]] = []
        for key in keys:
            step: dict[str, Any] = {"action": "key", "text": key}
            if repeat != 1:
                step["repeat"] = repeat
            steps.append(step)
        return self.actions(steps, **options)

    def type_text(self, text: str, *, submit: bool | None = None, method: str | None = None) -> TypingResult:
        content = self._call("type_text", {"text": text, "submit": submit, "method": method})
        return TypingResult(str(content.get("method", "")), Verification.from_json(content.get("verification")))

    def resize(self, width: int, height: int, *, scale: int | None = None) -> dict[str, Any]:
        return self._call("vm_resize", {"width": width, "height": height, "scale": scale})

    def push(self, host_path: str, guest_path: str, *, owner: str | None = None) -> dict[str, Any]:
        return self._call(
            "vm_push",
            {"host_path": str(host_path), "guest_path": guest_path, "owner": owner, "wait_seconds": LONG_WAIT},
        )

    def pull(self, guest_path: str, host_path: str) -> dict[str, Any]:
        return self._call("vm_pull", {"guest_path": guest_path, "host_path": str(host_path), "wait_seconds": LONG_WAIT})

    def egress(self, **arguments: Any) -> dict[str, Any]:
        return self._call("vm_egress", arguments)

    def acquire_control(self, *, minutes: int | None = None, wait_seconds: int | None = None) -> dict[str, Any]:
        return self._call("control_acquire", {"minutes": minutes, "wait_seconds": wait_seconds})

    def release_control(self) -> dict[str, Any]:
        return self._call("control_release")


class Execution:
    # A program vm_exec runs as a background job: it goes on in the machine until it ends or cancel() stops it.
    def __init__(self, machine: Machine, job: str) -> None:
        self.machine = machine
        self.job = job

    def __repr__(self) -> str:
        return f"Execution({self.machine.name!r}, {self.job!r})"

    # Past timeout the job is cancelled and the result says it timed out; a cancel() raises JobCancelledError here.
    def result(self, timeout: float | None = None) -> ExecResult:
        return _exec_result(self.machine.client, self._follow(timeout))

    def cancel(self) -> None:
        self.machine.client.cancel_job(self.job)

    def _follow(self, timeout: float | None) -> dict[str, Any]:
        client = self.machine.client
        deadline = None if timeout is None else client._clock() + timeout
        while True:
            # Ask the job for no longer than the call has left, so a short timeout does not wait a full poll past it.
            wait = LONG_WAIT
            if deadline is not None:
                remaining = deadline - client._clock()
                wait = 0 if remaining <= 0 else min(LONG_WAIT, max(1, math.ceil(remaining)))
            content = client.job_status(self.job, wait_seconds=wait)
            if not _is_pending_job(content):
                return content
            if deadline is not None and client._clock() >= deadline:
                client.cancel_job(self.job)
                try:
                    content = client.job_status(self.job, wait_seconds=CANCEL_WAIT)
                except OSMatesError:
                    content = {"job": self.job}
                return {**content, "timedOut": True}
