from __future__ import annotations

import json
import os
import subprocess
from collections.abc import Callable, Iterable, Sequence
from dataclasses import dataclass, field
from typing import Any

from .errors import CommandLineError, InterruptedCallError, OSMatesNotFoundError, ProtocolError, error_from
from .transport import find_executable

# The person's `osmates trajectory run` and `export` with --json, whose output schemas are in docs/reference (ADR-0203).
# Entries stay where these write them: nothing here uploads.

Runner = Callable[[Sequence[str]], "subprocess.CompletedProcess[str]"]


@dataclass(frozen=True)
class TrajectoryClone:
    index: int
    clone: str
    # passed, failed, error or cancelled
    outcome: str
    # 1 passed, 0 failed, None when the run never got that far.
    score: float | None
    entries: tuple[str, ...]
    deleted: bool
    problems: tuple[str, ...]

    @property
    def collected(self) -> bool:
        return self.deleted and bool(self.entries) and self.outcome in ("passed", "failed")


@dataclass(frozen=True)
class TrajectoryRun:
    folder: str
    task_id: str
    instruction: str
    source: str
    concurrent: int
    passed: int
    failed: int
    collected: int
    clones: tuple[TrajectoryClone, ...]
    # True when every clone gave an entry and was deleted, as exit 0 says.
    complete: bool
    raw: dict[str, Any] = field(repr=False, compare=False, default_factory=dict)

    def entries(self) -> list[str]:
        return [os.path.join(self.folder, name) for clone in self.clones for name in clone.entries]


@dataclass(frozen=True)
class TrajectoryExport:
    folder: str
    manifest: str
    checksums: str
    entries: int
    files: int
    bytes: int
    skipped: tuple[tuple[str, str], ...]
    raw: dict[str, Any] = field(repr=False, compare=False, default_factory=dict)


def _run(argv: Sequence[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(list(argv), capture_output=True, text=True, stdin=subprocess.DEVNULL)


class Trajectories:
    def __init__(self, executable: str | os.PathLike[str] | None = None, *, runner: Runner | None = None) -> None:
        self._executable = os.fspath(executable) if executable is not None else None
        self._runner = runner or _run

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

    def run(
        self,
        machine: str,
        task: str,
        agent: Sequence[str],
        *,
        count: int = 1,
        task_id: str | None = None,
        check: str | os.PathLike[str] | None = None,
        parallel: int | None = None,
        timeout: int | None = None,
        to: str | os.PathLike[str] | None = None,
    ) -> TrajectoryRun:
        if not agent:
            raise ValueError("agent is the program to run and its arguments.")
        argv = [self.executable, "trajectory", "run", machine, "--task", task, "--count", str(count), "--json"]
        if task_id is not None:
            argv += ["--task-id", task_id]
        if check is not None:
            argv += ["--check", os.fspath(check)]
        if parallel is not None:
            argv += ["--parallel", str(parallel)]
        if timeout is not None:
            argv += ["--timeout", str(timeout)]
        if to is not None:
            argv += ["--to", os.fspath(to)]
        argv += ["--", *agent]
        status, content = self._call(argv, "trajectory run")
        return _run_result(content, complete=status == 0)

    def export(
        self,
        folders: Iterable[str | os.PathLike[str]],
        *,
        to: str | os.PathLike[str] | None = None,
        outcomes: Iterable[str] = (),
    ) -> TrajectoryExport:
        argv = [self.executable, "trajectory", "export", *[os.fspath(folder) for folder in folders], "--json"]
        if to is not None:
            argv += ["--to", os.fspath(to)]
        for outcome in outcomes:
            argv += ["--outcome", outcome]
        _, content = self._call(argv, "trajectory export")
        return TrajectoryExport(
            folder=content["folder"],
            manifest=content["manifest"],
            checksums=content["checksums"],
            entries=int(content["entries"]),
            files=int(content["files"]),
            bytes=int(content["bytes"]),
            skipped=tuple((item["path"], item["problem"]) for item in content.get("skipped", [])),
            raw=content,
        )

    # Exit 1 with the result on standard output is a run that is not complete, or an export that left an entry out;
    # anything else is the command's error object, the last line of standard error.
    def _call(self, argv: Sequence[str], command: str) -> tuple[int, dict[str, Any]]:
        try:
            completed = self._runner(argv)
        except OSError as error:
            raise OSMatesNotFoundError(f"The osmates command could not run: {error.strerror}.") from None
        status = completed.returncode
        content = _json_object(completed.stdout.strip())
        if content is not None and status in (0, 1):
            return status, content
        lines = [line for line in completed.stderr.splitlines() if line.strip()]
        if status == 64:
            raise CommandLineError(
                completed.stderr.strip() or f"osmates refused the command line for {command}.",
                kind="wrongInput",
                exit_status=status,
            )
        if status >= 128 or status < 0:
            raise InterruptedCallError(f"{command} was ended by a signal.", exit_status=status)
        payload = _json_object(lines[-1]) if lines else None
        if payload is None:
            raise ProtocolError(
                f"{command} exited {status} without its JSON: {completed.stderr.strip()[:500]}", exit_status=status
            )
        raise error_from(payload, exit_status=status)


def _json_object(text: str) -> dict[str, Any] | None:
    if not text:
        return None
    try:
        value = json.loads(text)
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


def _run_result(content: dict[str, Any], *, complete: bool) -> TrajectoryRun:
    task = content.get("task", {})
    clones = tuple(
        TrajectoryClone(
            index=int(clone["index"]),
            clone=clone["clone"],
            outcome=clone["outcome"]["result"],
            score=clone["outcome"].get("score"),
            entries=tuple(clone.get("entries", [])),
            deleted=bool(clone.get("deleted", False)),
            problems=tuple(clone.get("problems", [])),
        )
        for clone in content.get("clones", [])
    )
    return TrajectoryRun(
        folder=content["folder"],
        task_id=task.get("id", ""),
        instruction=task.get("instruction", ""),
        source=content.get("source", ""),
        concurrent=int(content.get("concurrent", 1)),
        passed=int(content.get("passed", 0)),
        failed=int(content.get("failed", 0)),
        collected=int(content.get("collected", 0)),
        clones=clones,
        complete=complete,
        raw=content,
    )
